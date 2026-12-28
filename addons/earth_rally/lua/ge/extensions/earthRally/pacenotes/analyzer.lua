-- Pure-Lua road-geometry -> structured rally pacenote analyzer.
-- Reuses raceline.lua's C2 natural cubic spline resampling and signed Menger curvature (centerline only,
-- never the QP-flattened racing line) to segment a route into discrete corners, crests, dips, cautions,
-- and link distances compatible with BeamNG's stock Rally Mode compositors.

local raceline = require('earthRally/raceline')
local trackMod = require('earthRally/rival/track')

local M = {}

M.CFG = {
  STEP_M = 5.0,
  K_ENTER = 1.0 / 320.0,       -- curvature threshold to enter a corner (R <= 320 m)
  K_EXIT = 1.0 / 420.0,        -- hysteresis exit threshold (R > 420 m)
  MERGE_GAP_M = 15.0,          -- merge same-direction corners separated by < 15 m
  MIN_ANGLE_DEG = 12.0,        -- ignore tiny kinks below 12 deg unless sharp
  MIN_SHARP_K = 1.0 / 180.0,   -- keep brief sharp bends (R <= 180 m) even if small total angle
  HAIRPIN_R_MAX = 16.0,
  HAIRPIN_TIGHT_R = 10.0,
  HAIRPIN_OPEN_R = 13.5,
  HAIRPIN_ANGLE_MIN = 135.0,
  SQUARE_R_MAX = 20.0,
  SQUARE_ANGLE_MIN = 75.0,
  SQUARE_ANGLE_MAX = 115.0,
  FLAT_DIAMETER_MIN = 340.0,
  FLAT_ANGLE_MAX = 22.0,
  SHAPE_MIN_ARC_M = 25.0,
  SHAPE_RATIO = 1.45,
  SHAPE_K_DELTA = 0.006,
  KZ_SPAN_STATIONS = 4,        -- 20 m half-span for vertical curvature d2z/ds2
  KZ_CREST = -0.0045,          -- convex vertical curvature (R_v < ~220 m)
  KZ_JUMP = -0.0095,           -- sharp crest / jump (R_v < ~105 m)
  KZ_DIP = 0.0060,             -- concave dip (R_v < ~165 m)
  FEATURE_MIN_GAP_M = 35.0,    -- min distance from corners for standalone crest/dip notes
  CAUTION_STRAIGHT_M = 140.0,
  DOUBLE_CAUTION_STRAIGHT_M = 220.0,
  CARE_STRAIGHT_M = 180.0,
  BRAKE_STRAIGHT_M = 180.0,
  BRAKE_HAIRPIN_STRAIGHT_M = 140.0,
  TWISTY_MIN_CORNERS = 3,
  TWISTY_GAP_M = 30.0,
  TWISTY_MAX_DIAMETER = 190.0,
  JUNCTION_MATCH_M = 20.0,
  NARROWS_DROP_M = 1.5,
}

local JUNCTION_STEP_TYPES = {
  turn = true,
  ['end of road'] = true,
  fork = true,
  ['on ramp'] = true,
  ['off ramp'] = true,
  merge = true,
}

local function extractJunctionOffsets(steps)
  local out = {}
  if type(steps) ~= 'table' then return out end
  for _, step in ipairs(steps) do
    if type(step) == 'table' and JUNCTION_STEP_TYPES[step.type] and type(step.offset) == 'number' then
      out[#out + 1] = step.offset
    end
  end
  table.sort(out)
  return out
end

local function hasJunctionNear(juncOffsets, s0, s1, padM)
  for _, off in ipairs(juncOffsets) do
    if off >= s0 - padM and off <= s1 + padM then return true end
    if off > s1 + padM then break end
  end
  return false
end

local function smoothCurvature(st)
  local n = #st
  local ks = {}
  for i = 1, n do ks[i] = st[i].k or 0 end
  if n < 3 then return ks end
  local out = { ks[1] }
  for i = 2, n - 1 do
    out[i] = 0.25 * ks[i - 1] + 0.5 * ks[i] + 0.25 * ks[i + 1]
  end
  out[n] = ks[n]
  return out
end

-- Interpolate elevation (m) at route distance `s` from `elev = { { distM, elevM }, ... }`.
local function sampleElev(elev, s)
  if type(elev) ~= 'table' or #elev == 0 then return 0 end
  if #elev == 1 then return tonumber(elev[1][2]) or 0 end
  if s <= (elev[1][1] or 0) then return tonumber(elev[1][2]) or 0 end
  local last = elev[#elev]
  if s >= (last[1] or 0) then return tonumber(last[2]) or 0 end
  local lo, hi = 1, #elev - 1
  while lo < hi do
    local mid = math.floor((lo + hi + 1) / 2)
    if (elev[mid][1] or 0) <= s then lo = mid else hi = mid - 1 end
  end
  local a, b = elev[lo], elev[lo + 1]
  local d0, d1 = a[1] or 0, b[1] or 0
  local span = d1 - d0
  local t = span > 1e-6 and math.max(0, math.min(1, (s - d0) / span)) or 0
  return (a[2] or 0) + t * ((b[2] or 0) - (a[2] or 0))
end

-- Convert a geodetic track (from track.lua) + optional DEM elevation profile into uniform C2 stations
-- using raceline.resampleCenterline. Elevation is sampled onto the uniform 5 m stations after resampling
-- so crests/dips between sparse OSM vertices are preserved.
function M.resampleTrack(track, elev, opts)
  if not (track and track.pts and #track.pts >= 2 and (track.total or 0) >= 12) then return nil end
  local origin = track.pts[1]
  local pts, cum = {}, {}
  for i = 1, #track.pts do
    local p = track.pts[i]
    local x, y = trackMod.offset(p, origin)
    local s = track.cum[i] or 0
    pts[i] = { x = x, y = y, z = 0, r = 3.5, junc = false }
    cum[i] = s
  end
  local res = raceline.resampleCenterline(pts, cum, track.total, opts)
  if res and type(elev) == 'table' and #elev > 0 then
    for k = 1, #res.points do
      res.points[k].z = sampleElev(elev, res.points[k].s)
    end
  end
  return res
end

-- Compute vertical curvature kz = d2z/ds2 over a smoothed span (negative = convex crest, positive = dip).
local function computeVerticalCurvature(st, h, span)
  local n = #st
  local kz = {}
  for i = 1, n do kz[i] = 0 end
  if n < 2 * span + 1 or h <= 1e-6 then return kz end
  local ds = span * h
  local ds2 = ds * ds
  for i = 1 + span, n - span do
    local z0 = st[i - span].z or 0
    local z1 = st[i].z or 0
    local z2 = st[i + span].z or 0
    kz[i] = (z2 - 2.0 * z1 + z0) / ds2
  end
  return kz
end

local function segmentCorners(st, ks, h, cfg)
  local n = #st
  local raw = {}
  local i = 1
  while i <= n do
    if math.abs(ks[i]) >= cfg.K_ENTER then
      local dir = ks[i] > 0 and 1 or -1
      local startI = i
      -- Walk backward to hysteresis exit while same sign.
      while startI > 1 and (ks[startI - 1] * dir) >= cfg.K_EXIT do
        startI = startI - 1
      end
      local endI = i
      while endI < n and (ks[endI + 1] * dir) >= cfg.K_EXIT do
        endI = endI + 1
      end
      raw[#raw + 1] = { startI = startI, endI = endI, dir = dir }
      i = endI + 1
    else
      i = i + 1
    end
  end

  -- Merge consecutive same-direction corners separated by a short gap.
  local merged = {}
  for _, seg in ipairs(raw) do
    local prev = merged[#merged]
    if prev and prev.dir == seg.dir then
      local gap = (st[seg.startI].s - st[prev.endI].s)
      if gap <= cfg.MERGE_GAP_M then
        prev.endI = seg.endI
      else
        merged[#merged + 1] = seg
      end
    else
      merged[#merged + 1] = seg
    end
  end
  return merged
end

local function makeSlotMap(cautionLevel, preMod, cornerItem, postMod)
  return {
    ['1'] = cautionLevel and { type = 'caution', level = cautionLevel } or {},
    ['2'] = preMod and { type = preMod } or {},
    ['3'] = {},
    ['4'] = cornerItem or {},
    ['5'] = postMod and { type = postMod } or {},
    ['6'] = {},
  }
end

-- Analyze uniform centerline stations `{ points = { { s, x, y, z, r, k }... }, totalLen, stepM }`
-- into an ordered array of structured pacenote descriptors.
function M.analyze(resampled, opts)
  if not (resampled and resampled.points and #resampled.points >= 5) then return {} end
  opts = opts or {}
  local cfg = M.CFG
  local st = resampled.points
  local n = #st
  local h = resampled.stepM or ((st[n].s - st[1].s) / math.max(1, n - 1))
  local totalLen = resampled.totalLen or st[n].s
  local ks = smoothCurvature(st)
  local kz = computeVerticalCurvature(st, h, cfg.KZ_SPAN_STATIONS)

  local segs = segmentCorners(st, ks, h, cfg)
  local events = {}

  for _, seg in ipairs(segs) do
    local s0, s1 = st[seg.startI].s, st[seg.endI].s
    local arcM = math.max(h, s1 - s0)
    local peakK = 0
    local angleRad = 0
    local minKz = 0
    local maxR, minR = 0, math.huge
    local spanIdx = seg.endI - seg.startI
    local midI = math.floor(0.5 * (seg.startI + seg.endI))
    local outerSpan = math.floor(0.4 * spanIdx)
    local entryEnd = seg.startI + outerSpan
    local exitStart = seg.endI - outerSpan
    local entryK, exitK = 0, 0

    for j = seg.startI, seg.endI do
      local ak = math.abs(ks[j])
      if ak > peakK then peakK = ak end
      local alignedK = ks[j] * seg.dir
      if alignedK > 0 then angleRad = angleRad + alignedK * h end
      if spanIdx >= 4 and entryEnd < exitStart then
        if j <= entryEnd and ak > entryK then entryK = ak end
        if j >= exitStart and ak > exitK then exitK = ak end
      end
      if kz[j] < minKz then minKz = kz[j] end
      local r = st[j].r or 3.5
      if r > maxR then maxR = r end
      if r < minR then minR = r end
    end

    local angleDeg = math.deg(angleRad)
    if angleDeg >= cfg.MIN_ANGLE_DEG or peakK >= cfg.MIN_SHARP_K then
      local minRadius = peakK > 1e-6 and (1.0 / peakK) or 9999.0
      local diameter = 2.0 * minRadius

      -- Descriptor classification (hairpin / square / flat / numeric 1-6 via diameter).
      local descriptor = nil
      if minRadius <= cfg.HAIRPIN_R_MAX and angleDeg >= cfg.HAIRPIN_ANGLE_MIN then
        if minRadius <= cfg.HAIRPIN_TIGHT_R then
          descriptor = 'tightHairpin'
        elseif minRadius >= cfg.HAIRPIN_OPEN_R then
          descriptor = 'openHairpin'
        else
          descriptor = 'hairpin'
        end
      elseif minRadius <= cfg.SQUARE_R_MAX and angleDeg >= cfg.SQUARE_ANGLE_MIN and angleDeg <= cfg.SQUARE_ANGLE_MAX then
        descriptor = 'square'
      elseif diameter >= cfg.FLAT_DIAMETER_MIN and angleDeg <= cfg.FLAT_ANGLE_MAX then
        descriptor = 'flat'
      end

      -- Shape classification (tightens / opens / overCrest combinations).
      local shape = nil
      if arcM >= cfg.SHAPE_MIN_ARC_M and entryK > 1e-5 and exitK > 1e-5 then
        if (exitK / entryK) >= cfg.SHAPE_RATIO and (exitK - entryK) >= cfg.SHAPE_K_DELTA then
          shape = 'tightens'
        elseif (entryK / exitK) >= cfg.SHAPE_RATIO and (entryK - exitK) >= cfg.SHAPE_K_DELTA then
          shape = 'opens'
        end
      end

      local hasCrest = minKz <= cfg.KZ_CREST
      if hasCrest then
        if shape == 'tightens' then
          shape = 'tightensOverCrest'
        elseif shape == 'opens' then
          shape = 'opensOverCrest'
        else
          shape = 'overCrest'
        end
      end

      local postMod = nil
      if (maxR - minR) >= cfg.NARROWS_DROP_M then
        postMod = 'narrows'
      end

      local cornerItem = {
        type = 'corner',
        direction = seg.dir, -- -1 = left, 1 = right
        intensity = diameter,
        arcMeters = arcM,
        descriptor = descriptor,
        shape = shape,
      }

      events[#events + 1] = {
        kind = 'corner',
        startS = s0,
        endS = s1,
        apexS = st[midI].s,
        direction = seg.dir,
        minRadius = minRadius,
        diameter = diameter,
        arcMeters = arcM,
        angleDeg = angleDeg,
        hasCrest = hasCrest,
        cornerItem = cornerItem,
        postMod = postMod,
      }
    end
  end

  -- Detect standalone crests / jumps / dips on straights well clear of corners.
  local function farFromCorners(sVal)
    for _, ev in ipairs(events) do
      if sVal >= ev.startS - cfg.FEATURE_MIN_GAP_M and sVal <= ev.endS + cfg.FEATURE_MIN_GAP_M then
        return false
      end
    end
    return true
  end

  local features = {}
  local i = 1 + cfg.KZ_SPAN_STATIONS
  while i <= n - cfg.KZ_SPAN_STATIONS do
    if kz[i] <= cfg.KZ_CREST or kz[i] >= cfg.KZ_DIP then
      local isCrest = kz[i] <= cfg.KZ_CREST
      local bestI, bestV = i, kz[i]
      local j = i + 1
      while j <= n - cfg.KZ_SPAN_STATIONS and ((isCrest and kz[j] <= cfg.KZ_CREST) or (not isCrest and kz[j] >= cfg.KZ_DIP)) do
        if (isCrest and kz[j] < bestV) or (not isCrest and kz[j] > bestV) then
          bestI, bestV = j, kz[j]
        end
        j = j + 1
      end
      local sPeak = st[bestI].s
      if farFromCorners(sPeak) then
        local modType = isCrest and (bestV <= cfg.KZ_JUMP and 'jump' or 'crest') or 'dip'
        features[#features + 1] = {
          kind = 'feature',
          startS = math.max(0, sPeak - 10),
          endS = math.min(totalLen, sPeak + 10),
          apexS = sPeak,
          preMod = modType,
        }
      end
      i = j
    else
      i = i + 1
    end
  end

  for _, f in ipairs(features) do events[#events + 1] = f end
  table.sort(events, function(a, b) return a.startS < b.startS end)

  -- Tag the first corner of any 3+ alternating tight/medium corner run (gaps < 30 m) as "twisty".
  local cornerIdxs = {}
  for idx, ev in ipairs(events) do
    if ev.kind == 'corner' then cornerIdxs[#cornerIdxs + 1] = idx end
  end
  local ci = 1
  while ci <= #cornerIdxs do
    local firstEv = events[cornerIdxs[ci]]
    if firstEv.diameter and firstEv.diameter < cfg.TWISTY_MAX_DIAMETER then
      local runLen = 1
      local prevEv = firstEv
      local cj = ci + 1
      while cj <= #cornerIdxs do
        local curEv = events[cornerIdxs[cj]]
        local gap = curEv.startS - prevEv.endS
        if curEv.diameter and curEv.diameter < cfg.TWISTY_MAX_DIAMETER
            and curEv.direction ~= prevEv.direction and gap <= cfg.TWISTY_GAP_M then
          runLen = runLen + 1
          prevEv = curEv
          cj = cj + 1
        else
          break
        end
      end
      if runLen >= cfg.TWISTY_MIN_CORNERS then
        firstEv.isTwistyStart = true
        ci = cj
      else
        ci = ci + 1
      end
    else
      ci = ci + 1
    end
  end

  local juncOffsets = extractJunctionOffsets(opts.steps)

  -- Finalize distances, cautions, pace calls, junctions, and canonical 6-slot structured tables.
  local notes = {}
  local lastCornerEndS = nil
  for idx, ev in ipairs(events) do
    local prev = events[idx - 1]
    local nxt = events[idx + 1]
    local distBefore = prev and math.max(0, ev.startS - prev.endS) or nil
    local approachDist = lastCornerEndS and math.max(0, ev.startS - lastCornerEndS) or ev.startS
    local distAfter = nxt and math.max(0, nxt.startS - ev.endS) or (opts.includeFinish ~= false and math.max(0, totalLen - ev.endS) or nil)

    local cautionLevel = nil
    local preMod = ev.preMod
    local postMod = ev.postMod
    if ev.kind == 'corner' then
      local desc = ev.cornerItem.descriptor
      local isHairpin = desc == 'hairpin' or desc == 'tightHairpin' or desc == 'openHairpin'
      local isTight = (ev.diameter < 65) or desc == 'square' or isHairpin
      local isThree = (not isTight) and (not desc) and ev.diameter >= 65 and ev.diameter < 116
      if isHairpin and approachDist >= cfg.DOUBLE_CAUTION_STRAIGHT_M then
        cautionLevel = 3
      elseif isTight and (approachDist >= cfg.CAUTION_STRAIGHT_M or ev.hasCrest) then
        cautionLevel = 2
      elseif isThree and (approachDist >= cfg.CARE_STRAIGHT_M or ev.hasCrest) then
        cautionLevel = 1
      end

      if not preMod then
        if isTight and ev.hasCrest then
          preMod = 'brakeOverCrest'
        elseif (isHairpin and approachDist >= cfg.BRAKE_HAIRPIN_STRAIGHT_M)
            or (isTight and approachDist >= cfg.BRAKE_STRAIGHT_M) then
          preMod = 'brake'
        elseif ev.isTwistyStart then
          preMod = 'twisty'
        end
      end

      if not postMod and #juncOffsets > 0 and hasJunctionNear(juncOffsets, ev.startS, ev.endS, cfg.JUNCTION_MATCH_M) then
        postMod = 'atJunction'
      end

      lastCornerEndS = ev.endS
    end

    notes[#notes + 1] = {
      id = idx,
      name = 'pn_' .. tostring(idx),
      kind = ev.kind,
      startS = ev.startS,
      endS = ev.endS,
      apexS = ev.apexS,
      distBefore = distBefore,
      distAfter = distAfter,
      minRadius = ev.minRadius,
      diameter = ev.diameter,
      arcMeters = ev.arcMeters,
      angleDeg = ev.angleDeg,
      structured = {
        items = makeSlotMap(cautionLevel, preMod, ev.cornerItem, postMod),
      },
    }
  end

  if opts.includeFinish ~= false and totalLen >= 50 then
    local last = notes[#notes]
    local distBefore = last and math.max(0, totalLen - last.endS) or totalLen
    local idx = #notes + 1
    notes[idx] = {
      id = idx,
      name = 'pn_finish',
      kind = 'finish',
      startS = math.max(0, totalLen - 5),
      endS = totalLen,
      apexS = totalLen,
      distBefore = distBefore,
      distAfter = nil,
      structured = {
        items = makeSlotMap(nil, nil, nil, 'finish'),
      },
    }
  end

  return notes
end

return M
