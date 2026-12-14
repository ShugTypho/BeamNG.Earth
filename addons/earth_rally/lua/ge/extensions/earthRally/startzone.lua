local M = {}
local SEGMENTS = 48
local REFRESH_S = 1
local LIFT_M = 0.6

local function number(n)
  return type(n) == 'number' and n == n and math.abs(n) < math.huge
end

function M.new()
  local cache, refresh, color = nil, 0, nil
  local zone = {}

  function zone.clear()
    cache, refresh = nil, 0
  end

  function zone.draw(api, pose, start, radius, dt)
    if api.rebasing() then zone.clear(); return true end
    if not (rawget(_G, 'debugDrawer') and debugDrawer.drawLineInstance and rawget(_G, 'vec3')
        and rawget(_G, 'ColorF') and api.toGame) then
      return false, 'Start zone drawing is unavailable.'
    end
    refresh = refresh - math.max(0, dt or 0)
    local changed = not cache or cache.lat ~= start.lat or cache.lon ~= start.lon or cache.radius ~= radius
      or cache.anchorLat ~= pose.anchorLat or cache.anchorLon ~= pose.anchorLon
    if changed or refresh <= 0 then
      cache = { lat = start.lat, lon = start.lon, radius = radius,
        anchorLat = pose.anchorLat, anchorLon = pose.anchorLon }
      refresh = REFRESH_S
      local x, y = api.toGame(start.lat, start.lon, pose.alt)
      if not (number(x) and number(y)) then
        cache.error = 'Start zone position is unavailable.'
      else
        local points = {}
        for i = 1, SEGMENTS do
          local angle = (i - 1) * 2 * math.pi / SEGMENTS
          local px, py = x + radius * math.cos(angle), y + radius * math.sin(angle)
          local z
          if api.has('groundHeight') and api.groundHeight then z = api.groundHeight(px, py) end
          if not number(z) then
            local terrain = rawget(_G, 'core_terrain')
            if terrain and terrain.getTerrainHeight then z = terrain.getTerrainHeight(vec3(px, py, 0)) end
          end
          if not number(z) then
            cache.error = 'Start zone is waiting for terrain height.'
            break
          end
          points[i] = vec3(px, py, z + LIFT_M)
        end
        if not cache.error then cache.points = points end
      end
    end
    if cache.error then return false, cache.error end
    color = color or ColorF(1, 0, 0, 0.95)
    for i = 1, SEGMENTS do
      debugDrawer:drawLineInstance(cache.points[i], cache.points[i % SEGMENTS + 1], 2, color)
    end
    return true
  end

  return zone
end

return M
