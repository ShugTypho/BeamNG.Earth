local dir = arg[0]:match('^(.*)[/\\]') or '.'
package.path = dir .. '/../lua/ge/extensions/?.lua;' .. package.path
local zone = require('earthRally/startzone').new()
local passed, failed = 0, 0
local function check(ok, label)
  if ok then passed = passed + 1 else failed = failed + 1; print('FAIL: ' .. label) end
end
local drawn, heights, rebasing, missing = {}, 0, false, false
function vec3(x, y, z) return { x = x, y = y, z = z } end
function ColorF(r, g, b, a) return { r, g, b, a } end
debugDrawer = { drawLineInstance = function(_, a, b, width, color)
  drawn[#drawn + 1] = { a = a, b = b, width = width, color = color }
end }
local api = {
  rebasing = function() return rebasing end,
  toGame = function() return 10, 20, 0 end,
  has = function(name) return name == 'groundHeight' end,
  groundHeight = function(x, y)
    heights = heights + 1
    if not missing then return x / 100 + y / 100 end
  end,
}
local pose = { alt = 100, anchorLat = 1, anchorLon = 2 }
local start = { lat = 34, lon = -118 }
check(zone.draw(api, pose, start, 5, .01) and #drawn == 48, 'draws a closed 48-segment ring')
local first = drawn[1].a
check(math.abs(first.x - 15) < 1e-8 and math.abs(first.y - 20) < 1e-8
  and math.abs(first.z - .95) < 1e-8, 'uses a 5 m radius and terrain height')
check(drawn[1].width == 2 and drawn[1].color[1] == 1 and drawn[1].color[2] == 0
  and drawn[1].color[3] == 0, 'draws a thicker red ring')
check(drawn[48].b == drawn[1].a, 'connects the last segment to the first')
drawn = {}
check(zone.draw(api, pose, start, 5, .1) and heights == 48 and #drawn == 48,
  'redraws without sampling terrain every frame')
pose.anchorLat = 3
zone.draw(api, pose, start, 5, .1)
check(heights == 96, 'recomputes positions for a new origin')
rebasing = true
drawn = {}
check(zone.draw(api, pose, start, 5, .1) and #drawn == 0, 'does not draw in the middle of a rebase')
rebasing, missing = false, true
local ok, why = zone.draw(api, pose, start, 5, .1)
check(not ok and why:find('terrain height', 1, true), 'reports unavailable height')
local before = heights
zone.draw(api, pose, start, 5, .1)
check(heights == before, 'rate-limits retries while height is unavailable')
missing = false
check(zone.draw(api, pose, start, 5, 1) and heights == before + 48, 'retries and draws after height becomes available')
debugDrawer = nil
ok, why = zone.draw(api, pose, start, 5, .1)
check(not ok and why:find('unavailable', 1, true), 'reports unavailable renderer')
print(string.format('earth rally start zone: %d passed, %d failed', passed, failed))
os.exit(failed == 0 and 0 or 1)
