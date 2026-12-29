-- Racing-line + feasible lateral-gap offset controller for earthRallyDriver.lua.
-- Base path is always the racing line (d = 0); when traffic is present, overtakeScan.lua
-- computes the closest feasible open lateral offset `dGoal` every tick, and a grip-bounded
-- 2nd-order smoother tracks `dGoal` cleanly at every speed (0..60 m/s) with zero v=0 deadlock.

local M = {}

local function loadSub(name)
  local ok, mod = pcall(require, 'earthRallyDriver/' .. name)
  if ok then return mod end
  return require('extensions/earthRallyDriver/' .. name)
end

local scan = loadSub('overtakeScan')

local DPP_LEAD_TAU = 0.12 -- smoothing time constant (s) on previewed lateral curvature d''

local function clamp(x, lo, hi)
  if x < lo then return lo end
  if x > hi then return hi end
  return x
end

function M.newState()
  return {
    dGoal = 0.0,
    dCur = 0.0,
    dDot = 0.0,
    dDDot = 0.0,
    dppLeadEma = 0.0,
    lastCarLat = 0.0,
    needReanchor = false,
    egoMeasured = false,
    myHalfW = 0.95,
    myLen = 4.6,
    myH = 1.5,
    avoidCapSmooth = nil,
    passing = false,
  }
end

function M.reset(st)
  st.overtake = M.newState()
end

function M.onPathReset(st)
  if not st.overtake then
    st.overtake = M.newState()
    return
  end
  st.overtake.needReanchor = true
end

-- Advance grip-bounded critically-damped 2nd-order lateral smoother toward `dGoal`.
-- Linear inner zone eliminates sqrt(|err|) chatter near dGoal; parabolic outer cap keeps lane changes crisp.
local function stepSmoother(ot, st, dt, vFwd, kHere, dGoal, lo, hi)
  local aBudget = scan.latAccelBudget(st, vFwd, kHere)
  local vLatMax = scan.latVelMax(vFwd)

  local err = dGoal - ot.dCur
  local absErr = math.abs(err)
  local tauV = 0.125
  local kPos = 0.25 / tauV -- critical damping (zeta = 1.0) in the linear inner zone
  local vBrake = math.sqrt(2.0 * aBudget * 0.60 * absErr)
  local vMag = math.min(vLatMax, math.min(kPos * absErr, vBrake))
  local vWant = (err >= 0.0 and 1.0 or -1.0) * vMag
  local aCmd = clamp((vWant - ot.dDot) / tauV, -aBudget, aBudget)

  local stepDt = clamp(dt or 0.02, 0.0, 0.1)
  local dDot = clamp(ot.dDot + aCmd * stepDt, -vLatMax, vLatMax)
  local dCur = ot.dCur + dDot * stepDt
  if dCur <= lo then
    dCur = lo
    if dDot < 0.0 then dDot, aCmd = 0.0, 0.0 end
  elseif dCur >= hi then
    dCur = hi
    if dDot > 0.0 then dDot, aCmd = 0.0, 0.0 end
  end
  if math.abs(dGoal) < 1e-4 and math.abs(dCur) < 0.02 and math.abs(dDot) < 0.05 then
    dCur, dDot, aCmd = 0.0, 0.0, 0.0
  end

  ot.dGoal, ot.dCur, ot.dDot, ot.dDDot = dGoal, dCur, dDot, aCmd

  -- Convert time derivatives (dDot, aCmd) to spatial Frenet derivatives (dp, dpp) for Stanley + FF.
  local vSafe = math.max(vFwd, 4.0)
  local dp = clamp(dDot / vSafe, -0.35, 0.35)
  local dpp = vFwd > 3.0 and clamp(aCmd / (vSafe * vSafe), -0.04, 0.04) or 0.0
  local alpha = stepDt > 0.0 and clamp(stepDt / DPP_LEAD_TAU, 0.0, 1.0) or 1.0
  ot.dppLeadEma = ot.dppLeadEma + alpha * (dpp - ot.dppLeadEma)
  return dCur, dp, dpp, ot.dppLeadEma
end

-- Compute smooth lateral offset (dRef, dpRef, dppRef, dppLead) and safety speed cap (capV).
-- Positive dRef = rightward offset from base racing line (matches earthRallyDriver.lua convention).
function M.update(st, cfg, navigation, speedplan, dt, carS, carLat, vFwd, rL, rR, _curvLead, _carZ, kHere)
  if not st.overtake then st.overtake = M.newState() end
  local ot = st.overtake

  if not st.params.avoidCars then
    ot.dGoal, ot.dCur, ot.dDot, ot.dDDot, ot.dppLeadEma = 0.0, 0.0, 0.0, 0.0, 0.0
    ot.lastCarLat, ot.needReanchor, ot.avoidCapSmooth, ot.passing = carLat, false, nil, false
    return 0.0, 0.0, 0.0, 0.0, nil
  end

  local myHalfW = scan.egoDimensions(ot)
  local pad = scan.edgePad(ot, rL, rR)
  local maxLeft = -((rL or 2.5) - myHalfW - pad)
  local maxRight = (rR or 2.5) - myHalfW - pad
  if maxLeft > maxRight then
    local mid = 0.5 * (maxLeft + maxRight)
    maxLeft, maxRight = mid, mid
  end

  if ot.needReanchor then
    local deltaLat = carLat - ot.lastCarLat
    if math.abs(deltaLat) > 0.05 then
      ot.dCur = clamp(ot.dCur + deltaLat, maxLeft, maxRight)
      ot.dGoal = clamp(ot.dGoal + deltaLat, maxLeft, maxRight)
    end
    ot.needReanchor = false
  end
  ot.lastCarLat = carLat

  local vehicles, count, hasAny = scan.scanCorridor(st, ot, navigation, speedplan, carS, carLat, vFwd)

  -- Solo fast path: exact 0, 0, 0, 0, nil when no other vehicles exist.
  if not hasAny then
    ot.passing = false
    if ot.dCur == 0.0 and ot.dDot == 0.0 and ot.dppLeadEma == 0.0 then
      return 0.0, 0.0, 0.0, 0.0, nil
    end
    local d, dp, dpp, dppLead = stepSmoother(ot, st, dt, vFwd, kHere, 0.0, maxLeft, maxRight)
    return d, dp, dpp, dppLead, nil
  end

  local absEy = math.abs(-carLat + ot.dCur)
  local dGoal, blocked, leadIdx, hasThreat =
    scan.solveFeasibleGoal(st, ot, vehicles, count, carLat, vFwd, rL, rR, kHere, absEy)

  -- When transitioning from racing line to a lateral offset, start from carLat so there is no wrong-way dip.
  if math.abs(ot.dCur) < 1e-4 and math.abs(ot.dDot) < 1e-4 and math.abs(dGoal) > 0.1 then
    ot.dCur = clamp(carLat, maxLeft, maxRight)
  end

  ot.passing = hasThreat and (not blocked) and math.abs(dGoal) > 0.3
  local d, dp, dpp, dppLead = stepSmoother(ot, st, dt, vFwd, kHere, dGoal, maxLeft, maxRight)

  local capV = scan.computeSafetyCap(st, ot, vehicles, count, carLat, vFwd, dGoal, blocked, leadIdx, absEy)
  return d, dp, dpp, dppLead, capV
end

-- Asymmetric avoidCap filter with 80 ms downward glitch debounce (including on initial engage)
-- so 1-2 frame phantom spikes never latch a 1-second full-brake stab, plus crisp release on clear.
function M.smoothAvoidCap(st, cfg, dt, avoidCap, vLine, vFwd)
  local ot = st.overtake
  if not ot then return avoidCap end
  local aLat = st.currentALat or 9.0
  local rate = (cfg and cfg.AVOID_CAP_RELEASE_RATE) or (aLat * 2.0)
  if avoidCap then
    local base = ot.avoidCapSmooth or math.min(vLine or avoidCap, math.max(vFwd or (vLine or avoidCap), avoidCap))
    if avoidCap < base then
      local alpha = dt and dt > 0.0 and clamp(dt / 0.08, 0.0, 1.0) or 1.0
      ot.avoidCapSmooth = base + alpha * (avoidCap - base)
    else
      ot.avoidCapSmooth = math.min(avoidCap, base + rate * (dt or 0.0))
    end
    return ot.avoidCapSmooth
  elseif ot.avoidCapSmooth then
    local mult = ot.passing and 3.5 or 2.5
    if vFwd and ot.avoidCapSmooth < vFwd - 2.0 then mult = 4.0 end
    ot.avoidCapSmooth = ot.avoidCapSmooth + (rate * mult) * (dt or 0.0)
    if ot.avoidCapSmooth >= vLine then
      ot.avoidCapSmooth = nil
      return nil
    end
    return ot.avoidCapSmooth
  end
  return nil
end

return M
