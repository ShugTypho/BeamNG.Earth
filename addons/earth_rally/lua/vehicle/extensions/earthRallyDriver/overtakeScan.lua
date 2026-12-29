-- Unified multi-vehicle corridor scanner & feasible lateral-gap solver for earthRallyDriver.
-- Projects all nearby vehicles (same-direction & oncoming) into road-centerline coordinates,
-- subtracts their forbidden lateral intervals from the drivable road [maxLeft, maxRight],
-- and selects the closest feasible offset to the racing line (d = 0) with hysteresis.

local M = {}

local MAX_VEHICLES = 12
local MAX_GAPS = 16
local DEFAULT_MY_HALF_W = 0.95
local DEFAULT_MY_LEN = 4.6
local DEFAULT_MY_H = 1.5
local DEFAULT_OTHER_HALF_W = 0.95
local DEFAULT_OTHER_HALF_L = 2.4
local DEFAULT_OTHER_H = 1.5

local function clamp(x, lo, hi)
  if x < lo then return lo end
  if x > hi then return hi end
  return x
end

-- Pre-allocated pools (zero per-frame table creation).
local pool = {}
for i = 1, MAX_VEHICLES do
  pool[i] = {
    s = 0, lat = 0, roadOff = 0, along = 0, alongRear = 0, alongFront = 0, rightRel = 0,
    spdS = 0, idx = 1, halfW = DEFAULT_OTHER_HALF_W, halfL = DEFAULT_OTHER_HALF_L,
    height = DEFAULT_OTHER_H, isOncoming = false, isOverlap = false,
  }
end

local gapsA, gapsB, gapsHard, blockers = {}, {}, {}, {}
for i = 1, MAX_GAPS do
  gapsA[i] = { lo = 0, hi = 0 }
  gapsB[i] = { lo = 0, hi = 0 }
  gapsHard[i] = { lo = 0, hi = 0 }
end
for i = 1, MAX_VEHICLES do
  blockers[i] = { idx = 1, along = 0, uLat = 0, clearMin = 0, clearTight = 0 }
end

function M.egoDimensions(ot)
  if not ot.egoMeasured then
    ot.egoMeasured = true
    local w = obj and obj.getInitialWidth and obj:getInitialWidth() or nil
    local l = obj and obj.getInitialLength and obj:getInitialLength() or nil
    local h = obj and obj.getInitialHeight and obj:getInitialHeight() or nil
    ot.myHalfW = (type(w) == 'number' and w > 0.8 and w < 4.5) and (w * 0.5) or DEFAULT_MY_HALF_W
    ot.myLen = (type(l) == 'number' and l > 2.0 and l < 15.0) and l or DEFAULT_MY_LEN
    ot.myH = (type(h) == 'number' and h > 0.6 and h < 5.0) and h or DEFAULT_MY_H
  end
  return ot.myHalfW, ot.myLen, ot.myH
end

function M.latVelMax(vFwd)
  return clamp(2.2 + (vFwd or 0.0) * 0.035, 2.5, 4.0)
end

function M.latAccelBudget(st, vFwd, kHere)
  local aLat = st.currentALat or (st.currentABrk / 0.9) or 7.0
  local aUsed = (vFwd or 0.0) * (vFwd or 0.0) * math.abs(kHere or 0.0)
  return clamp(0.60 * aLat - 0.5 * aUsed, 2.0, 0.60 * aLat)
end

function M.latMargins(ot, vFwd, _absEy)
  local myHalfW = M.egoDimensions(ot)
  local trackBuf = math.min(myHalfW * 0.40, (vFwd or 0.0) * 0.0055)
  local minGap = myHalfW * 0.28 + trackBuf * 0.35
  local passPad = myHalfW * 0.65 + trackBuf
  local squeezeGap = myHalfW * 0.16 + math.min(myHalfW * 0.10, (vFwd or 0.0) * 0.002)
  return minGap, passPad, squeezeGap
end

function M.edgePad(ot, rL, rR)
  local myHalfW = M.egoDimensions(ot)
  local w = (rL or 3.5) + (rR or 3.5)
  if w <= (myHalfW * 2.0) * 3.8 then return 0.0 end
  return myHalfW * 0.20
end

function M.followGap(st, ot, vFwd, oSpdS)
  local _, myLen = M.egoDimensions(ot)
  local skill = clamp(st.params and st.params.aggression or 1.0, 0.6, 1.0)
  if oSpdS <= 2.0 then
    if vFwd < 5.0 then return myLen * 0.90 + 0.30 * vFwd end
    return myLen * 1.10 + vFwd * 0.08
  end
  return myLen * 0.60 + vFwd * (0.08 / skill)
end

function M.scanHorizon(st, ot, carS, vFwd)
  local _, myLen = M.egoDimensions(ot)
  local pathRem = math.max(0.0, st.path[#st.path].s - carS)
  local aEff = math.max(1.0, st.currentABrk * 0.88)
  local vRef = math.max(vFwd, 5.0)
  local stopDist = (vRef * vRef) / (2.0 * aEff) + myLen * 3.0 + vRef * 1.2
  return math.min(pathRem, math.max(myLen * 5.0, stopDist))
end

-- Subtract forbidden interval [fLo, fHi] from open interval list `src[1..nSrc]` into `dst`.
local function subtractInterval(src, nSrc, dst, fLo, fHi)
  local nDst = 0
  for i = 1, nSrc do
    local a, b = src[i].lo, src[i].hi
    if fHi <= a or fLo >= b then
      if nDst < MAX_GAPS then nDst = nDst + 1; dst[nDst].lo, dst[nDst].hi = a, b end
    else
      if fLo > a and nDst < MAX_GAPS then nDst = nDst + 1; dst[nDst].lo, dst[nDst].hi = a, fLo end
      if fHi < b and nDst < MAX_GAPS then nDst = nDst + 1; dst[nDst].lo, dst[nDst].hi = fHi, b end
    end
  end
  return nDst
end

-- Scan mapmgr.getObjects() (or mapmgr.objects / GE st.obstacles) into pre-allocated `pool`.
function M.scanCorridor(st, ot, navigation, speedplan, carS, carLat, vFwd)
  local myHalfW, myLen, myH = M.egoDimensions(ot)
  local selfId = obj and obj.getId and tonumber(obj:getId()) or nil
  local dScan = M.scanHorizon(st, ot, carS, vFwd)
  local maxProjS = carS + dScan + myLen * 2.0
  local count, hasAny = 0, false

  local function addVehicle(ox, oy, oz, ovx, ovy, odx, ody, w, l, h)
    hasAny = true
    local ocx, ocy, otx, oty, oS, oIdx, oD2, ocz =
      navigation.projectInRange(st.path, ox, oy, st.curIdx, maxProjS)
    local otherH = (type(h) == 'number' and h > 0.6 and h < 6.0) and h or DEFAULT_OTHER_H
    if type(oz) == 'number' and math.abs(oz - ocz) > (myH + otherH) then return end

    local _, _, rLO, rRO = speedplan.sampleAllAtS(st.path, oIdx, oS)
    local maxLatD = math.max(rLO, rRO) + myHalfW * 4.0
    if oD2 >= maxLatD * maxLatD then return end

    local onx, ony = oty, -otx
    local oLat = (ox - ocx) * onx + (oy - ocy) * ony
    local corrPad = myHalfW * 1.5
    local inCorridor = oLat >= -(rLO + corrPad) and oLat <= (rRO + corrPad)

    local halfW = (type(w) == 'number' and w > 0.8 and w < 4.5) and (w * 0.5) or DEFAULT_OTHER_HALF_W
    local halfL = (type(l) == 'number' and l > 1.5 and l < 22.0) and (l * 0.5) or DEFAULT_OTHER_HALF_L
    local oSpdMag = math.sqrt(ovx * ovx + ovy * ovy)
    local hx, hy = odx, ody
    if not (hx and hy) and oSpdMag > 0.5 then hx, hy = ovx / oSpdMag, ovy / oSpdMag end
    if hx and hy then
      local hl = math.sqrt(hx * hx + hy * hy)
      if hl > 0.1 then
        hx, hy = hx / hl, hy / hl
        local c = math.abs(hx * otx + hy * oty)
        local s = math.abs(hx * onx + hy * ony)
        halfL, halfW = c * halfL + s * halfW, s * halfL + c * halfW
      end
    end

    local oDot = ovx * otx + ovy * oty
    local dirDot = (hx and hy) and (hx * otx + hy * oty) or (oSpdMag > 0.5 and (oDot / oSpdMag) or 1.0)
    local isOncoming = (oSpdMag > 2.0 and (oDot / oSpdMag) < -0.3) or (oSpdMag <= 2.0 and dirDot < -0.5)
    if isOncoming and not inCorridor then return end

    local along = oS - carS
    local alongRear = along - halfL
    local alongFront = along + halfL + myLen
    if alongFront < -(myLen * 0.65) then return end
    if alongRear > dScan + myLen then return end
    if isOncoming and along < -halfL then return end

    local rightRel = oLat - carLat
    if count < MAX_VEHICLES then
      count = count + 1
    else
      local farI, farD = 1, math.abs(pool[1].along)
      for i = 2, MAX_VEHICLES do
        local d = math.abs(pool[i].along)
        if d > farD then farI, farD = i, d end
      end
      if math.abs(along) >= farD then return end
      count = farI
    end
    local slot = pool[count]
    slot.s, slot.lat = oS, oLat
    slot.roadOff = oLat - 0.5 * (rRO - rLO)
    slot.along, slot.alongRear, slot.alongFront, slot.rightRel = along, alongRear, alongFront, rightRel
    slot.spdS = isOncoming and math.min(0.0, oDot) or math.max(0.0, oDot)
    slot.idx = oIdx
    slot.halfW, slot.halfL, slot.height = halfW, halfL, otherH
    slot.isOncoming = isOncoming
    slot.isOverlap = (not isOncoming)
      and (alongRear <= myLen * 0.25 and alongFront >= -(myLen * 0.25))
      and (math.abs(rightRel) > myHalfW * 1.15 or alongRear < -(myLen * 0.45))
  end

  local usedMapmgr = false
  local objs = (mapmgr and mapmgr.getObjects and mapmgr.getObjects()) or (mapmgr and mapmgr.objects)
  if type(objs) == 'table' then
    local hasCenter = obj and type(obj.getObjectCenterPositionXYZ) == 'function'
    local hasDir = obj and type(obj.getObjectDirectionVectorXYZ) == 'function'
    local hasW = obj and type(obj.getObjectInitialWidth) == 'function'
    local hasL = obj and type(obj.getObjectInitialLength) == 'function'
    local hasH = obj and type(obj.getObjectInitialHeight) == 'function'
    for oid, o in pairs(objs) do
      local numId = tonumber(oid)
      if numId ~= selfId and o then
        local ox, oy, oz
        if hasCenter and numId then
          ox, oy, oz = obj:getObjectCenterPositionXYZ(numId)
        elseif o.pos and type(o.pos.x) == 'number' and type(o.pos.y) == 'number' then
          ox, oy, oz = o.pos.x, o.pos.y, o.pos.z
        end
        if type(ox) == 'number' and type(oy) == 'number' then
          usedMapmgr = true
          local ov = o.vel
          local odx, ody
          if hasDir and numId then
            odx, ody = obj:getObjectDirectionVectorXYZ(numId)
          elseif o.dirVec and type(o.dirVec.x) == 'number' then
            odx, ody = o.dirVec.x, o.dirVec.y
          end
          local w = (hasW and numId and obj:getObjectInitialWidth(numId)) or o.width
          local l = (hasL and numId and obj:getObjectInitialLength(numId)) or o.length
          local h = (hasH and numId and obj:getObjectInitialHeight(numId)) or o.height
          addVehicle(ox, oy, oz, ov and ov.x or 0.0, ov and ov.y or 0.0, odx, ody, w, l, h)
        end
      end
    end
  end
  if (not usedMapmgr) and st.obstacles and #st.obstacles > 0 then
    for i = 1, #st.obstacles do
      local o = st.obstacles[i]
      if o and type(o.x) == 'number' and type(o.y) == 'number' then
        addVehicle(o.x, o.y, o.z, o.vx or 0.0, o.vy or 0.0, nil, nil, nil, nil, nil)
      end
    end
  end

  return pool, count, hasAny
end

local function copyGaps(src, nSrc, dst)
  for i = 1, nSrc do dst[i].lo, dst[i].hi = src[i].lo, src[i].hi end
  return nSrc
end

local function subtractHard(cur, nxt, loLim, hiLim, vehicles, count, myHalfW, minGap, vFwd, roadCenter, blockHorizon)
  cur[1].lo, cur[1].hi = loLim, hiLim
  local n = 1
  for i = 1, count do
    local u = vehicles[i]
    local cMin = myHalfW + u.halfW + minGap
    if u.isOverlap then
      n = subtractInterval(cur, n, nxt, u.lat - cMin, u.lat + cMin)
      cur, nxt = nxt, cur
    elseif u.isOncoming and u.alongRear > -u.halfL and (u.alongRear / math.max(1.0, vFwd + math.abs(u.spdS))) < blockHorizon then
      local uLat = u.roadOff + roadCenter
      n = subtractInterval(cur, n, nxt, uLat - cMin, uLat + cMin)
      cur, nxt = nxt, cur
    end
  end
  return cur, n
end

local function pickBestGap(cur, nGaps, maxLeft, maxRight, extraPad, myHalfW, ot, immIncLat, immIncRightRel, immIncRoadOff, roadCenter)
  local bestD, bestCost, bestLo, bestHi = nil, math.huge, 0.0, 0.0
  for i = 1, nGaps do
    local lo, hi = cur[i].lo, cur[i].hi
    local prefLo = lo > maxLeft + 0.01 and math.min(hi, lo + extraPad) or lo
    local prefHi = hi < maxRight - 0.01 and math.max(lo, hi - extraPad) or hi
    if prefLo > prefHi then
      local mid = 0.5 * (lo + hi)
      prefLo, prefHi = mid, mid
    end
    local cand = clamp(0.0, prefLo, prefHi)
    local crossesLeft = immIncLat and (immIncRightRel <= 0.2) and (cand < immIncLat)
    if not crossesLeft then
      local cost = math.abs(cand) * 0.15 + math.abs(cand - ot.dCur) * 1.0
      if math.abs(ot.dGoal) > 0.5 and (cand * ot.dGoal > 0.0) then
        cost = cost - myHalfW * 1.2
      end
      if immIncRoadOff and immIncRoadOff <= 0.3 and cand > (immIncRoadOff + roadCenter) then
        cost = cost - myHalfW * 2.5
      end
      if cost < bestCost then
        bestCost, bestD, bestLo, bestHi = cost, cand, lo, hi
      end
    end
  end
  -- Deadband tiny jitter when previous dGoal is still safely inside the chosen open interval.
  if bestD ~= nil and ot.dGoal >= bestLo and ot.dGoal <= bestHi and math.abs(bestD - ot.dGoal) < myHalfW * 0.20 then
    return ot.dGoal
  end
  return bestD
end

local function tryBlockers(nHard, nBlk, useTight, loLim, hiLim, extraPad, myHalfW, minStagger, ot, immIncLat, immIncRightRel, immIncRoadOff, roadCenter)
  local cur, nxt = gapsA, gapsB
  for k = nBlk, 1, -1 do
    -- Never drop a car that is side-by-side with the nearest blocker (true wall, not staggered traffic).
    if k < nBlk and blockers[k + 1].along < blockers[1].along + minStagger then break end
    local nGaps = copyGaps(gapsHard, nHard, cur)
    for j = 1, k do
      local b = blockers[j]
      local clr = useTight and b.clearTight or b.clearMin
      nGaps = subtractInterval(cur, nGaps, nxt, b.uLat - clr, b.uLat + clr)
      cur, nxt = nxt, cur
    end
    local bestD = pickBestGap(cur, nGaps, loLim, hiLim, extraPad, myHalfW, ot, immIncLat, immIncRightRel, immIncRoadOff, roadCenter)
    if bestD ~= nil then return bestD end
  end
  return nil
end

local function aheadWin(st, ot, vFwd, u, aEff, myLen)
  local fGap = M.followGap(st, ot, vFwd, u.spdS)
  local stopDist = math.max(0.0, vFwd * vFwd - u.spdS * u.spdS) / (2.0 * aEff)
    + fGap + myLen * (u.spdS > 3.0 and 1.2 or 2.0)
  return math.max(myLen * 5.0, vFwd * 2.5, stopDist)
end

-- Unified feasible-gap solver: subtracts forbidden intervals of all relevant vehicles from
-- [maxLeft, maxRight] and returns (dGoal, blocked, leadIdx, hasThreat).
function M.solveFeasibleGoal(st, ot, vehicles, count, carLat, vFwd, rL, rR, kHere, absEy)
  local myHalfW, myLen = M.egoDimensions(ot)
  local minGap, passPad, squeezeGap = M.latMargins(ot, vFwd, absEy)
  local pad = M.edgePad(ot, rL, rR)
  local maxLeft, maxRight = -((rL or 2.5) - myHalfW - pad), (rR or 2.5) - myHalfW - pad
  if maxLeft > maxRight then local mid = 0.5 * (maxLeft + maxRight); maxLeft, maxRight = mid, mid end

  local cur, nxt = gapsA, gapsB
  cur[1].lo, cur[1].hi = maxLeft, maxRight
  local nGaps = 1
  local aEff = math.max(1.0, st.currentABrk * 0.88)
  local aLat = st.currentALat or (st.currentABrk / 0.9) or 7.0
  local cornerUtil = (vFwd * vFwd * math.abs(kHere or 0.0)) / math.max(aLat, 1.0)
  local roadCenter = 0.5 * ((rR or 2.5) - (rL or 2.5))

  local leadIdx, bestLeadS, hasThreat = nil, math.huge, false
  local immIncLat, immIncRightRel, immIncRoadOff, bestImmIncS = nil, nil, nil, math.huge

  -- First pass: find closest ahead same-direction vehicle to estimate pass duration tPass.
  local tPassEst = 2.5
  for i = 1, count do
    local u = vehicles[i]
    if (not u.isOncoming) and (not u.isOverlap) and u.alongRear > -(myLen * 0.4) then
      if u.alongRear < aheadWin(st, ot, vFwd, u, aEff, myLen) and u.alongRear < bestLeadS then
        bestLeadS, leadIdx = u.alongRear, i
        local vClose = math.max(2.5, math.max(vFwd, u.spdS + 5.0) - u.spdS)
        tPassEst = clamp((math.max(0.0, u.alongRear) + myLen * 2.0 + u.halfL * 2.0) / vClose + 0.6, 1.8, 5.5)
      end
    end
  end

  -- Second pass: subtract hard blockers (overlap + oncoming) and record ahead same-dir blockers.
  local nBlk = 0
  local blockHorizon = leadIdx and (tPassEst + 0.8) or 2.5
  for i = 1, count do
    local u = vehicles[i]
    local clearMin = myHalfW + u.halfW + minGap
    if u.isOverlap then
      hasThreat = true
      nGaps = subtractInterval(cur, nGaps, nxt, u.lat - clearMin, u.lat + clearMin)
      cur, nxt = nxt, cur
    elseif u.isOncoming then
      local tMeet = u.alongRear / math.max(1.0, vFwd + math.abs(u.spdS))
      if u.alongRear > -u.halfL and tMeet < blockHorizon then
        local uLat = u.roadOff + roadCenter
        if tMeet < 2.2 and math.abs(u.rightRel) < clearMin and u.alongRear < bestImmIncS then
          bestImmIncS, immIncLat, immIncRightRel, immIncRoadOff = u.alongRear, uLat, u.rightRel, u.roadOff
          hasThreat = true
        elseif math.abs(uLat) < clearMin or leadIdx then
          hasThreat = true
        end
        nGaps = subtractInterval(cur, nGaps, nxt, uLat - clearMin, uLat + clearMin)
        cur, nxt = nxt, cur
      end
    elseif u.alongRear > -(myLen * 0.4) and u.alongRear < aheadWin(st, ot, vFwd, u, aEff, myLen) then
      hasThreat = true
      nBlk = nBlk + 1
      local b = blockers[nBlk]
      b.idx, b.along, b.uLat = i, u.alongRear, u.roadOff + roadCenter
      b.clearMin, b.clearTight = clearMin, myHalfW + u.halfW + squeezeGap
    end
  end

  if not hasThreat then
    return 0.0, false, nil, false
  end

  -- Don't start a new pass against a moving car when cornering already uses >75% of live grip.
  if leadIdx and cornerUtil > 0.75 and vehicles[leadIdx].spdS > 2.0 and math.abs(ot.dCur) < myHalfW * 0.6 then
    local lt = vehicles[leadIdx]
    return clamp(lt.roadOff + roadCenter, maxLeft, maxRight), true, leadIdx, true
  end

  -- Save hard-only intervals (overlaps + oncoming) and sort ahead blockers nearest-first.
  local nHard = copyGaps(cur, nGaps, gapsHard)
  for i = 2, nBlk do
    local key = blockers[i]
    local j = i - 1
    while j >= 1 and blockers[j].along > key.along do
      blockers[j + 1] = blockers[j]
      j = j - 1
    end
    blockers[j + 1] = key
  end

  local extraPad, minStagger, bestD = math.max(0.0, passPad - minGap), myLen * 3.0, nil
  if nBlk == 0 then
    bestD = pickBestGap(cur, nGaps, maxLeft, maxRight, extraPad, myHalfW, ot, immIncLat, immIncRightRel, immIncRoadOff, roadCenter)
  else
    -- Tier 0 & 1: full horizon first, then drop staggered far blocker(s) to thread outer lanes.
    bestD = tryBlockers(nHard, nBlk, false, maxLeft, maxRight, extraPad, myHalfW, minStagger, ot, immIncLat, immIncRightRel, immIncRoadOff, roadCenter)
    -- Tier 2: tight-squeeze + full outer edge when straight and tracking cleanly.
    if bestD == nil and cornerUtil < 0.45 and (absEy or 0.0) < myHalfW * 0.45 then
      local tLeft, tRight = -((rL or 2.5) - myHalfW), (rR or 2.5) - myHalfW
      if tLeft > tRight then local m = 0.5 * (tLeft + tRight); tLeft, tRight = m, m end
      local tCur, nT = subtractHard(cur, nxt, tLeft, tRight, vehicles, count, myHalfW, minGap, vFwd, roadCenter, blockHorizon)
      bestD = tryBlockers(copyGaps(tCur, nT, gapsHard), nBlk, true, tLeft, tRight, 0.0, myHalfW, minStagger, ot, immIncLat, immIncRightRel, immIncRoadOff, roadCenter)
    end
  end

  if bestD ~= nil then
    return bestD, false, leadIdx, true
  end

  -- Tier 3: true wall — hold our current lane (align to laterally nearest blocker) instead of swerving across lanes.
  if nBlk > 0 then
    local bestIdx, bestLatD = blockers[1].idx, math.huge
    for i = 1, nBlk do
      local dLat = math.abs(blockers[i].uLat - ot.dCur)
      if dLat < bestLatD then bestLatD, bestIdx = dLat, blockers[i].idx end
    end
    local lt = vehicles[bestIdx]
    return clamp(lt.roadOff + roadCenter, maxLeft, maxRight), true, bestIdx, true
  end
  if immIncLat then
    return clamp(immIncRightRel <= 0.2 and maxRight or maxLeft, maxLeft, maxRight), true, nil, true
  end
  return clamp(0.0, maxLeft, maxRight), true, nil, true
end

-- Clean trajectory-aware braking safety net (with stopped-car crawl-out un-deadlock).
function M.computeSafetyCap(st, ot, vehicles, count, carLat, vFwd, dGoal, blocked, leadIdx, absEy)
  local myHalfW, myLen = M.egoDimensions(ot)
  local minGap, _, squeezeGap = M.latMargins(ot, vFwd, absEy)
  local aEff = math.max(1.0, st.currentABrk * 0.88)
  local capV = nil

  if blocked and leadIdx then
    local lt = vehicles[leadIdx]
    if lt.alongRear > 0.0 then
      local remDist = math.max(0.0, lt.alongRear - M.followGap(st, ot, vFwd, lt.spdS))
      capV = math.sqrt(math.max(0.0, lt.spdS * lt.spdS + 2.0 * aEff * 0.95 * remDist))
    end
  end

  local aBudget = M.latAccelBudget(st, vFwd, 0.0)
  local vLatGoal = M.latVelMax(vFwd)
  local dirToGoal = (dGoal - (ot.dCur or 0.0)) >= 0.0 and 1.0 or -1.0
  local tRamp = math.max(0.0, vLatGoal - math.max(0.0, dirToGoal * (ot.dDot or 0.0))) / aBudget
  for i = 1, count do
    local u = vehicles[i]
    local bodyLat = myHalfW + u.halfW
    if u.alongRear > -0.5 and math.abs(u.rightRel) < bodyLat then
      local fGap = M.followGap(st, ot, vFwd, u.isOncoming and 0.0 or u.spdS)
      local vInc = u.isOncoming and math.abs(u.spdS) or 0.0
      local tMeet = u.isOncoming and (u.alongRear / math.max(1.0, vFwd + vInc)) or 0.0
      local stopDist = u.isOncoming
        and ((vFwd * (vFwd + 2.0 * vInc)) / (2.0 * aEff) + fGap + myLen * 1.5)
        or (math.max(0.0, vFwd * vFwd - u.spdS * u.spdS) / (2.0 * aEff) + fGap + myLen * (u.spdS > 3.0 and 1.0 or 1.8))

      if u.alongRear < math.max(myLen * 5.0, stopDist) and ((not u.isOncoming) or tMeet < 2.0) then
        local remDist = math.max(0.0, u.alongRear - fGap)
        local safeV
        if u.isOncoming then
          safeV = math.max(0.0, math.sqrt(vInc * vInc + 2.0 * aEff * remDist) - vInc)
        else
          safeV = math.sqrt(math.max(0.0, u.spdS * u.spdS + 2.0 * aEff * remDist))
          local goalClears = (not blocked) and math.abs(u.lat - dGoal) >= bodyLat + squeezeGap
          if goalClears then
            local latNeeded = math.max(0.0, (bodyLat + minGap) - math.abs(u.rightRel))
            local tLat = (latNeeded / vLatGoal) + tRamp
            local tLong = math.max(0.0, u.alongRear - fGap) / math.max(1.0, vFwd - u.spdS)
            if u.alongRear > fGap + myLen * 0.5 and tLat < tLong * 0.72 then
              safeV = nil
            elseif u.alongRear > fGap + myLen * 0.5 and tLat < tLong * 1.05 then
              local f = clamp((tLong * 1.05 - tLat) / math.max(0.1, tLong * 0.33), 0.0, 1.0)
              safeV = safeV + f * math.max(0.0, vFwd - safeV)
            elseif u.spdS < 2.0 and vFwd < 6.0 and u.alongRear > myLen * 0.35 then
              safeV = math.max(safeV, 2.5)
            end
          end
        end
        if safeV and (not capV or safeV < capV) then capV = safeV end
      end
    end
  end
  return capV
end

return M
