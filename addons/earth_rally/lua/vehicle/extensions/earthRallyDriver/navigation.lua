-- Switchback-safe path projection & Path-Frenet obstacle avoidance for earthRallyDriver.lua.

local M = {}

local function clamp(x, lo, hi)
  if x < lo then return lo end
  if x > hi then return hi end
  return x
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
  local abx, aby = b.x - a.x, b.y - a.y
  local segLen = math.sqrt(abx * abx + aby * aby)
  local tx, ty = segLen > 1e-6 and (abx / segLen) or 1, segLen > 1e-6 and (aby / segLen) or 0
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

-- Path-Frenet obstacle check (works around corners, covers traffic + finished rivals via mapmgr.objects).
-- Returns lateral shift (m, positive = right) and optional speed cap (m/s, down to 0 for parked cars).
function M.checkObstacles(st, cfg, carS, carLat, vFwd, rL, rR)
  if not st.params.avoidCars then return 0.0, nil end
  local selfId = obj and obj.getId and obj:getId() or nil
  local list = nil
  if mapmgr and type(mapmgr.objects) == 'table' then
    list = {}
    for oid, o in pairs(mapmgr.objects) do
      if oid ~= selfId and o and o.pos then
        local ov = o.vel
        list[#list + 1] = {
          x = o.pos.x,
          y = o.pos.y,
          vx = ov and ov.x or 0,
          vy = ov and ov.y or 0,
        }
      end
    end
  end
  if (not list or #list == 0) and st.obstacles and #st.obstacles > 0 then
    list = st.obstacles
  end
  if not list or #list == 0 then return 0.0, nil end

  local latShift = 0.0
  local bestAlong = math.huge
  local capV = nil
  local halfCar = 1.05
  local maxLeftShift = -math.max(0.0, (rL or 2.5) - halfCar)
  local maxRightShift = math.max(0.0, (rR or 2.5) - halfCar)

  for i = 1, #list do
    local o = list[i]
    local ocx, ocy, otx, oty, oS, _, _, _, oD2 = M.projectPoint(st.path, o.x, o.y, st.curIdx, false)
    if oD2 < 100 then -- within 10 m of our path corridor
      local along = oS - carS
      if along > -4.0 and along < cfg.AVOID_DIST_MAX then
        local onx, ony = oty, -otx
        local oLat = (o.x - ocx) * onx + (o.y - ocy) * ony -- obstacle rightward offset from path
        local rightRel = oLat - carLat
        local oSpd = math.max(0.0, (o.vx or 0) * otx + (o.vy or 0) * oty)
        local stopDist = math.max(0.0, vFwd * vFwd - oSpd * oSpd) / (2.0 * st.currentABrk * 0.75) + cfg.AVOID_STOP_GAP + 6.0
        local checkDist = math.min(cfg.AVOID_DIST_MAX, math.max(20.0, stopDist))

        if along < checkDist and math.abs(rightRel) < cfg.AVOID_LAT_MAX then
          local distKey = math.abs(along)
          if distKey < bestAlong then
            bestAlong = distKey
            -- Pick the side we are already biased toward unless it lacks clearance and the other side has more room.
            local roomRight = maxRightShift - oLat
            local roomLeft = oLat - maxLeftShift
            local wantRight = rightRel < 0
            if wantRight and roomRight < 2.1 and roomLeft > roomRight then
              wantRight = false
            elseif (not wantRight) and roomLeft < 2.1 and roomRight > roomLeft then
              wantRight = true
            end
            local targetLat = wantRight and (oLat + cfg.AVOID_LAT_MAX) or (oLat - cfg.AVOID_LAT_MAX)
            latShift = clamp(targetLat, maxLeftShift, maxRightShift)
          end
          -- Judge clearance on CURRENT lateral separation (never the requested shift) so braking starts
          -- immediately when a car is dead ahead and only releases once we have actually moved clear.
          local cleared = math.abs(rightRel) >= 2.3
          if along > 0.0 and (not cleared or along < cfg.AVOID_STOP_GAP + 2.0) then
            local remDist = math.max(0.0, along - cfg.AVOID_STOP_GAP)
            local safeV = math.sqrt(math.max(0.0, oSpd * oSpd + 2.0 * st.currentABrk * 0.75 * remDist))
            if not capV or safeV < capV then capV = safeV end
          end
        end
      end
    end
  end
  return latShift, capV
end

return M
