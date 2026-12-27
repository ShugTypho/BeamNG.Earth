-- Wheel-to-wheel multi-rival overtaking planner for earthRallyDriver.lua.
-- Combines:
--   1. Physics-constrained 2.5 s Frenet rollout of nearby vehicles (from mapmgr.objects / GE fallback).
--   2. 4-state tactical machine (RACELINE / TRAILING / OVERTAKING_LEFT / OVERTAKING_RIGHT / MERGING)
--      with side-choice hysteresis lock and side-by-side "leave a car width" rule.
--   3. C2 Hermite quintic lateral polynomial d(s), d'(s), d''(s) fed cleanly into Stanley + FF.
--   4. Hard low-level current-separation braking safety net underneath the tactical planner.

local M = {}

local ROLLOUT_STEPS = 10      -- 10 x 0.25 s = 2.5 s prediction horizon
local ROLLOUT_DT = 0.25
local HALF_CAR = 0.95         -- half vehicle width for rival clearance checks (m; ~1.9 m car)
local EDGE_PAD = 0.0          -- allow outer tires right up to nominal asphalt edge during overtakes (m)
local MIN_PASS_ROOM = 1.90    -- minimum center-to-center lateral clearance beside rival to commit overtake (m)
local STAY_PASS_ROOM = 1.75   -- hysteresis floor to stay in an already-committed overtake (m)
local HARD_BRAKE_LAT = 1.90   -- matches MIN_PASS_ROOM so committed overtakes can never deadlock on 6 m roads (m)
local MOVE_FOLLOW_GAP = 5.0   -- bumper-to-bumper following gap for moving rivals (m)
local OVERLAP_AHEAD_S = 3.5   -- longitudinal overlap ahead of front bumper for side-by-side rule (m)
local OVERLAP_BEHIND_S = 6.5  -- longitudinal overlap behind front bumper (covers full car length + rival half-length)
local MERGE_CLEAR_S = 8.5     -- distance our front bumper must be ahead of rival center before merging back (m)
local SIDE_LOCK_S = 1.25      -- hysteresis lock duration on committed overtaking side (s)
local HAIRPIN_K_BLOCK = 0.045 -- do not initiate a new overtake inside tight hairpins (R < 22 m)
local DPP_LEAD_TAU = 0.12     -- smoothing time constant (s) on previewed quintic curvature d''(s + curvLead)

local function clamp(x, lo, hi)
  if x < lo then return lo end
  if x > hi then return hi end
  return x
end

local function followGap(cfg, vFwd, oSpdS)
  if vFwd < 5.0 then
    return math.min(cfg.AVOID_STOP_GAP, 4.2 + 0.3 * vFwd)
  end
  if oSpdS > 3.0 then
    return MOVE_FOLLOW_GAP
  end
  return cfg.AVOID_STOP_GAP
end

function M.newState()
  return {
    mode = 'RACELINE',
    side = 0,          -- -1 = left, +1 = right, 0 = none
    lockTimer = 0.0,
    s0 = 0.0,
    L = 25.0,
    d0 = 0.0,
    dp0 = 0.0,
    dpp0 = 0.0,
    dTarget = 0.0,
    dCur = 0.0,
    dpCur = 0.0,
    dppCur = 0.0,
    dppLeadEma = 0.0,
    lastCarS = 0.0,
    needReanchor = false,
  }
end

function M.reset(st)
  st.overtake = M.newState()
end

-- Called by setPath() when path arc-length resets to 0: preserves active quintic progress.
function M.onPathReset(st)
  if not st.overtake then
    st.overtake = M.newState()
    return
  end
  st.overtake.needReanchor = true
end

-- Evaluate C2 Hermite quintic polynomial from (d0, dp0, dpp0) at s0 to (dTarget, 0, 0) at s0 + L.
local function evalQuintic(ot, s)
  local L = math.max(1.0, ot.L)
  local u = clamp((s - ot.s0) / L, 0.0, 1.0)
  if u >= 1.0 then
    return ot.dTarget, 0.0, 0.0
  end
  local D = ot.dTarget - ot.d0
  local v0 = ot.dp0 * L
  local a0 = ot.dpp0 * L * L
  local c0 = ot.d0
  local c1 = v0
  local c2 = 0.5 * a0
  local c3 = 10.0 * D - 6.0 * v0 - 1.5 * a0
  local c4 = -15.0 * D + 8.0 * v0 + 1.5 * a0
  local c5 = 6.0 * D - 3.0 * v0 - 0.5 * a0

  local u2 = u * u
  local u3 = u2 * u
  local u4 = u3 * u
  local u5 = u4 * u

  local d = c0 + c1 * u + c2 * u2 + c3 * u3 + c4 * u4 + c5 * u5
  local du = c1 + 2.0 * c2 * u + 3.0 * c3 * u2 + 4.0 * c4 * u3 + 5.0 * c5 * u4
  local d2u = 2.0 * c2 + 6.0 * c3 * u + 12.0 * c4 * u2 + 20.0 * c5 * u3

  local dp = clamp(du / L, -0.35, 0.35)
  local dpp = clamp(d2u / (L * L), -0.04, 0.04)
  return d, dp, dpp
end

local function startQuintic(ot, carS, targetD, laneLen)
  ot.s0 = carS
  ot.L = laneLen
  ot.d0 = ot.dCur
  ot.dp0 = ot.dpCur
  ot.dpp0 = ot.dppCur
  ot.dTarget = targetD
end

-- Clamp d to corridor bounds and zero outward derivatives so C2 state never steers past road edges.
local function evalClamped(ot, dt, carS, curvLead, lo, hi)
  local d, dp, dpp = evalQuintic(ot, carS)
  local _, _, dppLeadRaw = evalQuintic(ot, carS + (curvLead or 0.0))
  if d <= lo then
    d = lo
    if dp < 0.0 then dp, dpp, dppLeadRaw = 0.0, 0.0, 0.0 end
  elseif d >= hi then
    d = hi
    if dp > 0.0 then dp, dpp, dppLeadRaw = 0.0, 0.0, 0.0 end
  end
  local leadAlpha = dt and dt > 0.0 and clamp(dt / DPP_LEAD_TAU, 0.0, 1.0) or 1.0
  ot.dppLeadEma = ot.dppLeadEma + leadAlpha * (dppLeadRaw - ot.dppLeadEma)
  ot.dCur, ot.dpCur, ot.dppCur = d, dp, dpp
  return d, dp, dpp, ot.dppLeadEma
end

-- Physics-constrained 2.5 s Frenet rollout of one rival along `st.path`.
-- Returns physical left/right room (without clamping away r < HALF_CAR), max |k|, and predicted d_o.
local function rolloutPassZone(path, curIdx, speedplan, carS, vFwd, oS, oLat, oSpdS, oSpdD, oIdx)
  local sO = oS
  local dO = oLat
  local vdO = oSpdD
  local sE = carS
  local minRoomL = math.huge
  local minRoomR = math.huge
  local maxK = 0.0
  local minGap = math.abs(oS - carS)
  local passLat = oLat
  local idxO = oIdx
  local idxE = curIdx
  local pathEnd = path[#path].s

  for _ = 1, ROLLOUT_STEPS do
    local kO, vOPath, rLO, rRO, nextIdxO = speedplan.sampleAllAtS(path, idxO, math.min(sO, pathEnd))
    idxO = nextIdxO
    local vO = math.min(oSpdS, vOPath)
    sO = math.min(pathEnd, sO + vO * ROLLOUT_DT)
    vdO = vdO * 0.70
    local minDO = -(rLO - HALF_CAR)
    local maxDO = rRO - HALF_CAR
    if minDO > maxDO then
      local mid = 0.5 * (minDO + maxDO)
      minDO, maxDO = mid, mid
    end
    dO = clamp(dO + vdO * ROLLOUT_DT, minDO, maxDO)

    local _, vEPath, _, _, nextIdxE = speedplan.sampleAllAtS(path, idxE, math.min(sE, pathEnd))
    idxE = nextIdxE
    sE = math.min(pathEnd, sE + math.min(vFwd, vEPath) * ROLLOUT_DT)

    local gap = math.abs(sO - sE)
    if gap < minGap then
      minGap = gap
      passLat = dO
    end
    if sO >= sE - OVERLAP_BEHIND_S and sO <= sE + 35.0 then
      local roomL = dO + rLO - HALF_CAR
      local roomR = rRO - HALF_CAR - dO
      if roomL < minRoomL then minRoomL = roomL end
      if roomR < minRoomR then minRoomR = roomR end
      local ak = math.abs(kO)
      if ak > maxK then maxK = ak end
    end
  end

  if minRoomL == math.huge then
    local kO, _, rLO, rRO = speedplan.sampleAllAtS(path, oIdx, oS)
    minRoomL = oLat + rLO - HALF_CAR
    minRoomR = rRO - HALF_CAR - oLat
    maxK = math.abs(kO)
  end
  return minRoomL, minRoomR, maxK, passLat
end

-- Compute smooth C2 lateral reference (dRef, dpRef, dppRef, dppLead) and safety speed cap (capV).
-- Positive dRef = rightward offset from base racing line (matches earthRallyDriver.lua convention).
function M.update(st, cfg, navigation, speedplan, dt, carS, carLat, vFwd, rL, rR, curvLead)
  if not st.overtake then st.overtake = M.newState() end
  local ot = st.overtake

  if ot.needReanchor then
    local prevRel = ot.lastCarS - ot.s0
    ot.s0 = carS - prevRel
    ot.needReanchor = false
  end
  ot.lastCarS = carS

  if ot.lockTimer > 0.0 then
    ot.lockTimer = math.max(0.0, ot.lockTimer - dt)
  end

  if not st.params.avoidCars then
    ot.mode, ot.side, ot.lockTimer = 'RACELINE', 0, 0.0
    ot.dTarget, ot.dCur, ot.dpCur, ot.dppCur, ot.dppLeadEma = 0.0, 0.0, 0.0, 0.0, 0.0
    return 0.0, 0.0, 0.0, 0.0, nil
  end

  local maxLeftShift = -((rL or 2.5) - HALF_CAR - EDGE_PAD)
  local maxRightShift = (rR or 2.5) - HALF_CAR - EDGE_PAD
  if maxLeftShift > maxRightShift then
    local mid = 0.5 * (maxLeftShift + maxRightShift)
    maxLeftShift, maxRightShift = mid, mid
  end

  -- Zero-allocation scan over mapmgr.objects (or GE fallback st.obstacles).
  local selfId = obj and obj.getId and obj:getId() or nil
  local maxProjS = carS + cfg.AVOID_DIST_MAX + 15.0
  local hasAny = false

  local bestAlong = math.huge
  local tAlong, tOS, tOLat, tRightRel, tOSpdS, tOSpdD, tOIdx = nil, nil, nil, nil, nil, nil, nil
  local ovBestAbs = math.huge
  local ovAlong, ovOLat, ovRightRel = nil, nil, nil
  local capV = nil

  local function processVehicle(ox, oy, ovx, ovy)
    hasAny = true
    local ocx, ocy, otx, oty, oS, oIdx, oD2 = navigation.projectInRange(st.path, ox, oy, st.curIdx, maxProjS)
    if oD2 >= 100.0 then return end
    local along = oS - carS
    if along <= -MERGE_CLEAR_S or along >= cfg.AVOID_DIST_MAX then return end

    -- Reject moving vehicles traveling opposite to our path tangent (switchback return legs).
    local oSpdMag = math.sqrt(ovx * ovx + ovy * ovy)
    local oDot = ovx * otx + ovy * oty
    if oSpdMag > 2.0 and (oDot / oSpdMag) < -0.3 then return end

    local onx, ony = oty, -otx
    local oLat = (ox - ocx) * onx + (oy - ocy) * ony
    local rightRel = oLat - carLat
    local oSpdS = math.max(0.0, oDot)
    local oSpdD = ovx * onx + ovy * ony
    local fGap = followGap(cfg, vFwd, oSpdS)
    local stopDist = math.max(0.0, vFwd * vFwd - oSpdS * oSpdS) / (2.0 * st.currentABrk * 0.75)
      + fGap + (oSpdS > 3.0 and 4.0 or 8.0)
    local checkDist = math.min(cfg.AVOID_DIST_MAX, math.max(22.0, stopDist))

    -- Genuine side-by-side overlap (leave-a-car-width rule): excludes cars dead ahead while trailing.
    if along >= -OVERLAP_BEHIND_S and along <= OVERLAP_AHEAD_S
      and (along < 1.5 or math.abs(rightRel) > 1.3)
      and math.abs(rightRel) < cfg.AVOID_LAT_MAX + 0.8 then
      local absA = math.abs(along)
      if absA < ovBestAbs then
        ovBestAbs = absA
        ovAlong, ovOLat, ovRightRel = along, oLat, rightRel
      end
    end

    -- Ahead threat for tactical state machine (wider band while overtaking to prevent edge chatter).
    local latTrigger = (ot.mode == 'OVERTAKING_LEFT' or ot.mode == 'OVERTAKING_RIGHT')
      and (cfg.AVOID_LAT_MAX + 0.8) or (cfg.AVOID_LAT_MAX + 0.2)
    if along > -2.0 and along < checkDist and math.abs(rightRel) < latTrigger then
      if along < bestAlong then
        bestAlong = along
        tAlong, tOS, tOLat, tRightRel, tOSpdS, tOSpdD, tOIdx = along, oS, oLat, rightRel, oSpdS, oSpdD, oIdx
      end
    end

    -- Hard low-level safety net: only brake when NOT laterally cleared (|rightRel| < HARD_BRAKE_LAT).
    -- Uses tighter gap for grid-launch crawl (< 5 m/s) and moving rivals so overtakes keep closing speed.
    if along > 0.0 and along < checkDist and math.abs(rightRel) < HARD_BRAKE_LAT then
      local remDist = math.max(0.0, along - fGap)
      local safeV = math.sqrt(math.max(0.0, oSpdS * oSpdS + 2.0 * st.currentABrk * 0.75 * remDist))
      if not capV or safeV < capV then capV = safeV end
    end
  end

  local usedMapmgr = false
  if mapmgr and type(mapmgr.objects) == 'table' then
    for oid, o in pairs(mapmgr.objects) do
      if oid ~= selfId and o and o.active ~= false and o.pos
        and type(o.pos.x) == 'number' and type(o.pos.y) == 'number' then
        usedMapmgr = true
        local ov = o.vel
        processVehicle(o.pos.x, o.pos.y, ov and ov.x or 0.0, ov and ov.y or 0.0)
      end
    end
  end
  if (not usedMapmgr) and st.obstacles and #st.obstacles > 0 then
    for i = 1, #st.obstacles do
      local o = st.obstacles[i]
      if o and type(o.x) == 'number' and type(o.y) == 'number' then
        processVehicle(o.x, o.y, o.vx or 0.0, o.vy or 0.0)
      end
    end
  end

  if not hasAny then
    if ot.mode ~= 'RACELINE' then
      ot.mode, ot.side, ot.lockTimer = 'RACELINE', 0, 0.0
      startQuintic(ot, carS, 0.0, clamp(vFwd * 1.5, 18.0, 45.0))
    end
    local d, dp, dpp, dppLead = evalClamped(ot, dt, carS, curvLead, maxLeftShift, maxRightShift)
    return d, dp, dpp, dppLead, nil
  end

  -- Tactical state transitions & target offset computation.
  local desiredMode = ot.mode
  local desiredSide = ot.side
  local desiredTarget = ot.dTarget
  local laneLen = clamp(vFwd * 1.5, 18.0, 45.0)

  if ovAlong ~= nil then
    -- Fair-racing side-by-side rule: always hold the side opposite the overlapping rival's current position.
    local holdSide = ovRightRel < 0.0 and 1 or -1
    desiredSide = holdSide
    desiredMode = holdSide > 0 and 'OVERTAKING_RIGHT' or 'OVERTAKING_LEFT'
    local rawTarget = holdSide > 0 and (ovOLat + cfg.AVOID_LAT_MAX) or (ovOLat - cfg.AVOID_LAT_MAX)
    desiredTarget = clamp(rawTarget, maxLeftShift, maxRightShift)
    laneLen = clamp(vFwd * 1.0, 12.0, 30.0)
    -- If a second rival is also dead ahead while we are side-by-side, apply trailing speed cap cleanly.
    if tAlong and tAlong > OVERLAP_AHEAD_S and math.abs(tRightRel) < HARD_BRAKE_LAT then
      local fGap = followGap(cfg, vFwd, tOSpdS)
      local remDist = math.max(0.0, tAlong - fGap - 0.5)
      local trailV = math.sqrt(math.max(0.0, tOSpdS * tOSpdS + 2.0 * st.currentABrk * 0.65 * remDist))
      if not capV or trailV < capV then capV = trailV end
    end
  elseif tAlong ~= nil then
    local roomL, roomR, maxK, passLat = rolloutPassZone(
      st.path, st.curIdx, speedplan, carS, vFwd,
      tOS, tOLat, tOSpdS, tOSpdD, tOIdx
    )
    local stayL = roomL >= STAY_PASS_ROOM
    local stayR = roomR >= STAY_PASS_ROOM
    local canPassL = roomL >= MIN_PASS_ROOM
    local canPassR = roomR >= MIN_PASS_ROOM
    local stoppedAhead = tOSpdS < 2.0
    local hairpinBlock = (maxK > HAIRPIN_K_BLOCK) and (not stoppedAhead)

    local lockedValid = ot.lockTimer > 0.0 and ot.side ~= 0 and (
      (ot.side < 0 and stayL) or (ot.side > 0 and stayR)
    )

    if lockedValid then
      desiredSide = ot.side
      desiredMode = desiredSide > 0 and 'OVERTAKING_RIGHT' or 'OVERTAKING_LEFT'
    elseif (canPassL or canPassR) and (not hairpinBlock) then
      local wantRight
      if canPassR and not canPassL then
        wantRight = true
      elseif canPassL and not canPassR then
        wantRight = false
      elseif ot.side ~= 0 then
        wantRight = ot.side > 0
      else
        wantRight = tRightRel < 0.0
      end
      desiredSide = wantRight and 1 or -1
      desiredMode = wantRight and 'OVERTAKING_RIGHT' or 'OVERTAKING_LEFT'
    else
      desiredMode = 'TRAILING'
      desiredSide = 0
      desiredTarget = clamp(0.0, maxLeftShift, maxRightShift)
      if tAlong > 0.0 then
        local fGap = followGap(cfg, vFwd, tOSpdS)
        local remDist = math.max(0.0, tAlong - fGap - 0.5)
        local trailV = math.sqrt(math.max(0.0, tOSpdS * tOSpdS + 2.0 * st.currentABrk * 0.65 * remDist))
        if not capV or trailV < capV then capV = trailV end
      end
    end

    if desiredMode == 'OVERTAKING_LEFT' or desiredMode == 'OVERTAKING_RIGHT' then
      local refLat = math.abs(passLat - tOLat) < 1.5 and passLat or tOLat
      local rawTarget = desiredSide > 0 and (refLat + cfg.AVOID_LAT_MAX) or (refLat - cfg.AVOID_LAT_MAX)
      desiredTarget = clamp(rawTarget, maxLeftShift, maxRightShift)
      -- Avoid abrupt full-width opposite-side snaps (> 3.5 m swing at speed): trail instead of whipping across the road.
      if vFwd > 15.0 and ot.side ~= 0 and desiredSide == -ot.side and math.abs(desiredTarget - ot.dCur) > 3.5 then
        desiredMode = 'TRAILING'
        desiredSide = 0
        desiredTarget = clamp(0.0, maxLeftShift, maxRightShift)
        if tAlong > 0.0 then
          local fGap = followGap(cfg, vFwd, tOSpdS)
          local remDist = math.max(0.0, tAlong - fGap - 0.5)
          local trailV = math.sqrt(math.max(0.0, tOSpdS * tOSpdS + 2.0 * st.currentABrk * 0.65 * remDist))
          if not capV or trailV < capV then capV = trailV end
        end
      elseif tAlong > 0.0 then
        local minLaneLen = math.max(12.0, vFwd * 0.85)
        laneLen = clamp(math.min(laneLen, tAlong * 0.65), minLaneLen, 45.0)
      end
    end
  else
    if ot.mode == 'OVERTAKING_LEFT' or ot.mode == 'OVERTAKING_RIGHT' or ot.mode == 'TRAILING' then
      desiredMode = 'MERGING'
      desiredSide = 0
      desiredTarget = 0.0
    elseif ot.mode == 'MERGING' then
      desiredTarget = 0.0
      if math.abs(ot.dCur) < 0.05 and math.abs(ot.dpCur) < 0.01 then
        desiredMode = 'RACELINE'
        desiredSide = 0
      end
    else
      desiredMode = 'RACELINE'
      desiredSide = 0
      desiredTarget = 0.0
    end
  end

  local modeChanged = desiredMode ~= ot.mode
  local targetChanged = math.abs(desiredTarget - ot.dTarget) > 0.35
  local urgentShorten = (desiredMode == 'OVERTAKING_LEFT' or desiredMode == 'OVERTAKING_RIGHT')
    and (ot.s0 + ot.L - carS) > laneLen * 1.5
  if modeChanged or targetChanged or urgentShorten then
    if (desiredMode == 'OVERTAKING_LEFT' or desiredMode == 'OVERTAKING_RIGHT')
      and (ot.mode ~= desiredMode) then
      ot.lockTimer = SIDE_LOCK_S
    end
    ot.mode = desiredMode
    ot.side = desiredSide
    startQuintic(ot, carS, desiredTarget, laneLen)
  end

  local d, dp, dpp, dppLead = evalClamped(ot, dt, carS, curvLead, maxLeftShift, maxRightShift)
  return d, dp, dpp, dppLead, capV
end

return M
