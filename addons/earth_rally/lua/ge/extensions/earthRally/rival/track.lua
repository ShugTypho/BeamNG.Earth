local stages = require('earthRally/stages')
local EARTH_M = 6371000

local M = {}

local function offset(p, origin)
  local dlon = (p.lon - origin.lon + 180) % 360 - 180
  return math.rad(dlon) * EARTH_M * math.cos(math.rad(origin.lat)), math.rad(p.lat - origin.lat) * EARTH_M
end
M.offset = offset

-- The route as lat/lon points with the distance along it at each point.
function M.track(points)
  local pts, cum = {}, {}
  for _, p in ipairs(points or {}) do
    -- the Earth API gives {lat, lon} pairs; accept named fields too
    if type(p) == 'table' and type(p[1]) == 'number' and type(p[2]) == 'number' then
      p = { lat = p[1], lon = p[2] }
    end
    if type(p) == 'table' and type(p.lat) == 'number' and type(p.lon) == 'number' then
      local last = pts[#pts]
      if not last then
        pts[1], cum[1] = { lat = p.lat, lon = p.lon }, 0
      else
        local d = stages.distance(p, last)
        if d > 0.5 then
          pts[#pts + 1], cum[#cum + 1] = { lat = p.lat, lon = p.lon }, cum[#cum] + d
        end
      end
    end
  end
  if #pts < 2 then return nil end
  return { pts = pts, cum = cum, total = cum[#cum] }
end

local function scan(track, p, first, last)
  local bestS, bestI, bestD
  for i = first, last do
    local ax, ay = offset(track.pts[i], p)
    local bx, by = offset(track.pts[i + 1], p)
    local dx, dy = bx - ax, by - ay
    local len2 = dx * dx + dy * dy
    local t = len2 > 0 and math.max(0, math.min(1, -(ax * dx + ay * dy) / len2)) or 0
    local qx, qy = ax + t * dx, ay + t * dy
    local d = math.sqrt(qx * qx + qy * qy)
    if not bestD or d < bestD then
      bestD, bestI = d, i
      bestS = track.cum[i] + t * (track.cum[i + 1] - track.cum[i])
    end
  end
  return bestS, bestI, bestD
end

-- Distance along the track of the point nearest to p. hint: the segment index of an earlier answer, which
-- narrows the search unless p is far from it.
function M.progress(track, p, hint)
  local n = #track.pts - 1
  if hint then
    local s, i, d = scan(track, p, math.max(1, hint - 5), math.min(n, hint + 80))
    if d and d < 150 then return s, i, d end
  end
  return scan(track, p, 1, n)
end

-- Distance along the track of the point nearest to p within [0, maxS].
function M.progressInRange(track, p, maxS)
  local n = #track.pts - 1
  if n < 1 then return nil end
  local last = n
  if maxS and maxS < track.total then
    last = 1
    while last < n and track.cum[last] < maxS do
      last = last + 1
    end
  end
  return scan(track, p, 1, last)
end

function M.pointAt(track, s)
  s = math.max(0, math.min(track.total, s))
  local lo, hi = 1, #track.pts - 1
  while lo < hi do
    local mid = math.floor((lo + hi + 1) / 2)
    if track.cum[mid] <= s then lo = mid else hi = mid - 1 end
  end
  local a, b = track.pts[lo], track.pts[lo + 1]
  local span = track.cum[lo + 1] - track.cum[lo]
  local t = span > 0 and (s - track.cum[lo]) / span or 0
  return { lat = a.lat + t * (b.lat - a.lat), lon = a.lon + t * (b.lon - a.lon) }
end

local function normalize(dx, dy)
  local l = math.sqrt(dx * dx + dy * dy)
  if l < 1e-6 then return 0, 1 end
  return dx / l, dy / l
end
M.normalize = normalize

-- Game-frame travel direction of the track at distance s.
function M.direction(a, track, s)
  local span = math.min(10, track.total)
  local s0 = math.max(0, math.min(s, track.total - span))
  local s1 = math.min(track.total, s0 + span)
  local p0, p1 = M.pointAt(track, s0), M.pointAt(track, s1)
  local x0, y0 = a.toGame(p0.lat, p0.lon, 0)
  local x1, y1 = a.toGame(p1.lat, p1.lon, 0)
  if not (x0 and x1) then return nil end
  return normalize(x1 - x0, y1 - y0)
end

-- Speed cap (m/s) when the rival is ahead of the player, or nil for unrestricted pace.
-- Smoothly tapers toward the player's speed so the rival stays inside the streamed terrain block
-- instead of braking to a stop at a hard threshold.
function M.paceSpeed(cfg, gapVal, playerSpeed, slot)
  local slotOff = ((tonumber(slot) or 1) - 1) * (cfg.PACK_STAGGER_M or 0)
  local startM = cfg.PACE_START_M + slotOff
  local fullM = cfg.PACE_FULL_M + slotOff
  if not gapVal or gapVal <= startM then return nil end
  local ps = math.max(0, tonumber(playerSpeed) or 0)
  local lo = math.max(cfg.PACE_MIN_SPEED, ps * 0.85)
  if gapVal >= fullM then return lo end
  local t = (gapVal - startM) / math.max(1, fullM - startM)
  local hi = math.max(cfg.PACE_MAX_SPEED, ps + 15)
  return hi + t * (lo - hi)
end

-- Proportional planned-speed multiplier in [PACE_MIN_SCALE, 1.0] for Custom AI when ahead:
-- scales the rival's own planned speed (straights + corners together) instead of clamping to playerSpeed.
function M.paceScale(cfg, gapVal, slot, nearFinish)
  if nearFinish or not gapVal then return 1.0 end
  local slotOff = ((tonumber(slot) or 1) - 1) * (cfg.PACK_STAGGER_M or 0)
  local startM = cfg.PACE_START_M + slotOff
  local fullM = cfg.PACE_FULL_M + slotOff
  if gapVal <= startM then return 1.0 end
  local minScale = cfg.PACE_MIN_SCALE or 0.72
  if gapVal >= fullM then return minScale end
  local t = (gapVal - startM) / math.max(1, fullM - startM)
  return 1.0 + t * (minScale - 1.0)
end

-- Catch-up tailwind (m/s^2): always active whenever behind > RB_BEHIND_START_M (50 m), ramping 1.5..4.0 m/s^2.
function M.catchupBoost(cfg, gapVal, slot)
  if not gapVal or gapVal >= 0 then return 0.0 end
  local slotOff = ((tonumber(slot) or 1) - 1) * (cfg.PACK_STAGGER_M or 0)
  local bStart = (cfg.RB_BEHIND_START_M or 50) + slotOff
  local bFull = (cfg.RB_BEHIND_FULL_M or 130) + 50 + slotOff
  local behind = -gapVal
  if behind <= bStart then return 0.0 end
  local t = math.min(1.0, (behind - bStart) / math.max(1.0, bFull - bStart))
  local lo = cfg.RB_BOOST_MIN or 1.5
  local hi = cfg.RB_BOOST_MAX or 4.0
  return lo + t * (hi - lo)
end

-- Proximity rubberband skill modulation in [0.60, 1.00]:
-- eases cornering/throttle skill down when ahead (>PACE_START_M) and boosts toward 1.00 when behind (<-RB_BEHIND_START_M),
-- leaving wheel-to-wheel racing inside [-50 m, +80 m] untouched.
function M.rubberBandSkill(cfg, baseSkill, gapVal, slot, nearFinish)
  local base = math.max(0.60, math.min(1.00, tonumber(baseSkill) or 1.00))
  if not gapVal then return base end
  local slotOff = ((tonumber(slot) or 1) - 1) * (cfg.PACK_STAGGER_M or 0)
  if gapVal > 0 then
    if nearFinish then return base end
    local startM = cfg.PACE_START_M + slotOff
    local fullM = cfg.PACE_FULL_M + slotOff
    if gapVal <= startM then return base end
    local t = math.min(1, (gapVal - startM) / math.max(1, fullM - startM))
    return math.max(0.60, base - t * (cfg.RB_AHEAD_DROP or 0.18))
  else
    local behind = -gapVal
    local bStart = (cfg.RB_BEHIND_START_M or 50) + slotOff
    local bFull = (cfg.RB_BEHIND_FULL_M or 130) + slotOff
    if behind <= bStart then return base end
    local t = math.min(1, (behind - bStart) / math.max(1, bFull - bStart))
    return base + t * (1.00 - base)
  end
end

-- 3-point Menger curvature (1/m) of the GPS track around distance s.
local function trackKappaAt(track, s, halfW)
  local w = halfW or 20
  local s1 = math.max(0, math.min(track.total, s))
  local s0 = math.max(0, s1 - w)
  local s2 = math.min(track.total, s1 + w)
  if s2 - s0 < 10 then return 0 end
  local p0, p1, p2 = M.pointAt(track, s0), M.pointAt(track, s1), M.pointAt(track, s2)
  local ax, ay = offset(p0, p1)
  local bx, by = offset(p2, p1)
  local a = math.sqrt(ax * ax + ay * ay)
  local b = math.sqrt(bx * bx + by * by)
  local cx, cy = bx - ax, by - ay
  local c = math.sqrt(cx * cx + cy * cy)
  local denom = a * b * c
  if denom < 1e-3 then return 0 end
  return 2 * math.abs(ay * bx - ax * by) / denom
end
M.trackKappaAt = trackKappaAt

-- Safe exit speed (m/s) for the tail waypoint of a rolling chain, computed from 3-point Menger curvature
-- around distance s. Prevents stock AI dead-end braking (0 m/s) on straights without overcooking corners.
function M.tailSpeed(cfg, track, s)
  if not (track and track.total) then return cfg.TAIL_SPEED_MAX end
  local kappa = trackKappaAt(track, s, 20)
  if kappa < 1e-4 then return cfg.TAIL_SPEED_MAX end
  local v = math.sqrt(cfg.TAIL_GRIP / kappa)
  return math.max(cfg.TAIL_SPEED_MIN, math.min(cfg.TAIL_SPEED_MAX, v))
end

-- Braking-discounted effective curvature (1/m) at `endS` for corners up to 100 m beyond a truncated
-- path window. Independent of tire mu/skill: aLat / k_eff = aLat / k + 1.6 * d * aLat.
function M.tailCurvature(track, endS)
  if not (track and track.total and endS) or endS >= track.total - 5 then return 0 end
  local maxEff = 0
  for _, d in ipairs({ 0, 15, 30, 45, 60, 80, 100 }) do
    local at = endS + d
    if at > track.total then break end
    local k = trackKappaAt(track, at, 20)
    if k > 1e-4 then
      local eff = k / (1 + 1.6 * d * k)
      if eff > maxEff then maxEff = eff end
    end
  end
  return maxEff
end

-- Peak upcoming track curvature (1/m) over a speed-scaled lookahead window (100-180 m).
function M.curvatureAhead(track, s, speed)
  if not (track and track.total and s) then return 0 end
  local lookM = math.max(100, math.min(180, (speed or 25) * 4.5))
  local maxK = 0
  local step = 20
  for d = 15, lookM, step do
    local at = s + d
    if at > track.total then break end
    local k = trackKappaAt(track, at, 20)
    if k > maxK then maxK = k end
  end
  return maxK
end

-- Scale base aggression up on straights/fast sweepers and down before tight corners.
function M.scheduledAggression(cfg, baseAgg, maxKappa, straightBonus)
  local span = cfg.AGG_KAPPA_TIGHT - cfg.AGG_KAPPA_FAST
  local t = span > 1e-6 and math.max(0, math.min(1, ((maxKappa or 0) - cfg.AGG_KAPPA_FAST) / span)) or 0
  local bonus = straightBonus ~= nil and straightBonus or cfg.AGG_STRAIGHT_BONUS
  local delta = bonus * (1 - t) - cfg.AGG_TIGHT_DROP * t
  return math.max(cfg.AGGRESSION_MIN, math.min(cfg.AGGRESSION_MAX, baseAgg + delta))
end

-- Dynamic awareness force coefficient: relax on high-speed straights (>40 m/s) to prevent
-- phantom braking/swerving, and raise when another car is alongside (especially on the inside of a bend).
function M.dynamicAwareness(cfg, baseAware, speed, sideState)
  local base = tonumber(baseAware) or cfg.AWARENESS_FORCE
  if sideState == 'inside' then
    return math.max(base, 0.60)
  elseif sideState == 'side' then
    return math.max(base, 0.35)
  end
  local v = tonumber(speed) or 0
  if v > 40 then
    local scaled = base * (40 / v) ^ 2
    return math.min(base, math.max(0.05, scaled))
  end
  return base
end

-- Signed bend indicator over 20-80 m ahead in (east, north) frame: >0 left bend, <0 right bend.
local function signedBendAhead(track, s)
  if not (track and track.total and s) or track.total - s < 25 then return 0 end
  local p0 = M.pointAt(track, s)
  local p1 = M.pointAt(track, math.min(track.total, s + 20))
  local p2 = M.pointAt(track, math.min(track.total, s + 80))
  local x1, y1 = offset(p1, p0)
  local x2, y2 = offset(p2, p1)
  local t1x, t1y = normalize(x1, y1)
  local t2x, t2y = normalize(x2, y2)
  if not (t1x and t2x) then return 0 end
  return t1x * t2y - t1y * t2x
end

-- Determine whether any other vehicle is alongside ('side') or alongside on the inside of an upcoming bend ('inside').
function M.computeSideState(track, s, here, nearby, selfId)
  if not (track and s and here and nearby and #nearby > 0) then return nil end
  local pNext = M.pointAt(track, math.min(track.total, s + 10))
  local fx, fy = normalize(offset(pNext, M.pointAt(track, s)))
  if not fx then return nil end
  local lx, ly = -fy, fx -- left unit vector in (east, north)
  local bend = signedBendAhead(track, s)
  local state = nil
  for i = 1, #nearby do
    local other = nearby[i]
    if other and other.id ~= selfId and other.lat and other.lon then
      local dx, dy = offset(other, here)
      local along = dx * fx + dy * fy
      local lat = dx * lx + dy * ly
      if math.abs(along) <= 8.0 and math.abs(lat) <= 5.5 then
        if math.abs(bend) > 0.12 and (lat * bend) > 0 then
          return 'inside'
        end
        state = 'side'
      end
    end
  end
  return state
end

return M
