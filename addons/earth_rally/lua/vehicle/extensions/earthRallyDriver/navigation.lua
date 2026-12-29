-- Switchback-safe path projection & Path-Frenet obstacle avoidance for earthRallyDriver.lua.

local M = {}

local function clamp(x, lo, hi)
  if x < lo then return lo end
  if x > hi then return hi end
  return x
end

local function vertexTangent(path, idx, n)
  local p0 = path[math.max(1, idx - 1)]
  local p1 = path[math.min(n, idx + 1)]
  local dx, dy = p1.x - p0.x, p1.y - p0.y
  local l = math.sqrt(dx * dx + dy * dy)
  if l > 1e-6 then return dx / l, dy / l end
  return 1.0, 0.0
end

-- Project any point (px, py) onto `path` near `hintIdx` (falls back to global search if far away).
-- When `fx, fy` (unit heading) is given, penalizes opposite-heading segments so switchback return legs
-- can never hijack projection and trigger a sudden U-turn.
function M.projectPoint(path, px, py, hintIdx, forceFull, fx, fy)
  local n = #path
  local bestI, bestT, bestD2, bestScore = clamp(hintIdx or 1, 1, n - 1), 0, math.huge, math.huge
  local lo = math.max(1, bestI - 3)
  local hi = math.min(n - 1, bestI + 16)

  local function searchRange(iStart, iEnd)
    for i = iStart, iEnd do
      local a, b = path[i], path[i + 1]
      local abx, aby = b.x - a.x, b.y - a.y
      local l2 = abx * abx + aby * aby
      local t = l2 > 1e-6 and clamp(((px - a.x) * abx + (py - a.y) * aby) / l2, 0, 1) or 0
      local cx, cy = a.x + t * abx, a.y + t * aby
      local dx, dy = px - cx, py - cy
      local d2 = dx * dx + dy * dy
      local score = d2
      if fx and fy and l2 > 1e-6 then
        local invL = 1.0 / math.sqrt(l2)
        local dot = (abx * invL) * fx + (aby * invL) * fy
        if dot < 0.2 then
          score = score + 400.0 + (0.2 - dot) * 400.0
        end
      end
      if score < bestScore then
        bestScore, bestD2, bestI, bestT = score, d2, i, t
      end
    end
  end

  if forceFull then
    searchRange(1, n - 1)
  else
    searchRange(lo, hi)
    if bestD2 > 225 then -- > 15 m away: search full path
      searchRange(1, n - 1)
    end
  end

  local a, b = path[bestI], path[bestI + 1]
  local cx = a.x + bestT * (b.x - a.x)
  local cy = a.y + bestT * (b.y - a.y)
  -- Blend vertex tangents across [bestI, bestI+1] so psiE has zero step jumps at 5 m waypoints.
  local t0x, t0y = vertexTangent(path, bestI, n)
  local t1x, t1y = vertexTangent(path, bestI + 1, n)
  local bx, by = t0x + bestT * (t1x - t0x), t0y + bestT * (t1y - t0y)
  local bl = math.sqrt(bx * bx + by * by)
  local tx, ty
  if bl > 1e-6 then
    tx, ty = bx / bl, by / bl
  else
    local abx, aby = b.x - a.x, b.y - a.y
    local segLen = math.sqrt(abx * abx + aby * aby)
    tx, ty = segLen > 1e-6 and (abx / segLen) or 1, segLen > 1e-6 and (aby / segLen) or 0
  end
  local sAt = a.s + bestT * (b.s - a.s)
  local rL = a.rL + bestT * (b.rL - a.rL)
  local rR = a.rR + bestT * (b.rR - a.rR)
  return cx, cy, tx, ty, sAt, rL, rR, bestI, bestD2
end

function M.projectToPath(st, px, py, fx, fy)
  local cx, cy, tx, ty, sAt, rL, rR, idx = M.projectPoint(st.path, px, py, st.curIdx, st.needFullSearch, fx, fy)
  st.needFullSearch = false
  st.curIdx = idx
  return cx, cy, tx, ty, sAt, rL, rR
end

-- Project an obstacle onto `path` across [curIdx - 3 .. maxS] without a local-window blind spot.
function M.projectInRange(path, px, py, startIdx, maxS)
  local n = #path
  local lo = math.max(1, (startIdx or 1) - 3)
  local hi = lo
  while hi < n - 1 and path[hi].s <= maxS do
    hi = hi + 1
  end
  local bestI, bestT, bestD2 = lo, 0, math.huge
  for i = lo, hi do
    local a, b = path[i], path[i + 1]
    local abx, aby = b.x - a.x, b.y - a.y
    local l2 = abx * abx + aby * aby
    local t = l2 > 1e-6 and clamp(((px - a.x) * abx + (py - a.y) * aby) / l2, 0, 1) or 0
    local cx, cy = a.x + t * abx, a.y + t * aby
    local dx, dy = px - cx, py - cy
    local d2 = dx * dx + dy * dy
    if d2 < bestD2 then
      bestD2, bestI, bestT = d2, i, t
    end
  end
  local a, b = path[bestI], path[bestI + 1]
  local cx = a.x + bestT * (b.x - a.x)
  local cy = a.y + bestT * (b.y - a.y)
  -- Blend vertex tangents across [bestI, bestI+1] so psiE has zero step jumps at 5 m waypoints.
  local t0x, t0y = vertexTangent(path, bestI, n)
  local t1x, t1y = vertexTangent(path, bestI + 1, n)
  local bx, by = t0x + bestT * (t1x - t0x), t0y + bestT * (t1y - t0y)
  local bl = math.sqrt(bx * bx + by * by)
  local tx, ty
  if bl > 1e-6 then
    tx, ty = bx / bl, by / bl
  else
    local abx, aby = b.x - a.x, b.y - a.y
    local segLen = math.sqrt(abx * abx + aby * aby)
    tx, ty = segLen > 1e-6 and (abx / segLen) or 1, segLen > 1e-6 and (aby / segLen) or 0
  end
  local cz = (a.z or 0) + bestT * ((b.z or 0) - (a.z or 0))
  local sAt = a.s + bestT * (b.s - a.s)
  return cx, cy, tx, ty, sAt, bestI, bestD2, cz
end

return M
