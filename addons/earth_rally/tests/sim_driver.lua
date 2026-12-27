-- Headless simulation of earthRallyDriver.lua and raceline.lua against a simplified tyre-limited bicycle
-- model. Prints measurements (no pass/fail); figures show failure modes, not exact in-game values.
-- Run: luajit addons/earth_rally/tests/sim_driver.lua
local dir = arg[0]:match('^(.*)[/\\]') or '.'
local root = dir .. '/..'
package.path = root .. '/lua/ge/extensions/?.lua;' .. root .. '/lua/vehicle/extensions/?.lua;' .. package.path
local raceline = require('earthRally/raceline')

local car, cmd
local function V(x, y, z) return { x = x, y = y, z = z or 0 } end
obj = {
  getPosition = function() return V(car.x, car.y) end,
  getFrontPosition = function() return V(car.x + 1.3 * math.cos(car.h), car.y + 1.3 * math.sin(car.h)) end,
  getVelocity = function()
    local c, s = math.cos(car.h), math.sin(car.h)
    return V(car.u * c - car.v * s, car.u * s + car.v * c)
  end,
  getDirectionVector = function() return V(math.cos(car.h), math.sin(car.h)) end,
  getDirectionVectorUp = function() return V(0, 0, 1) end,
  getYawAngularVelocity = function() return -car.r end, -- BeamNG: positive = turning right
  getStaticFrictionCoef = function() return car.mu end,
}
input = { event = function(k, v) cmd[k] = v end }

local function driver()
  return assert(loadfile(root .. '/lua/vehicle/extensions/earthRallyDriver.lua'))()
end

-- x, y, heading (rad, CCW), forward speed, tyre friction coefficient
local function newCar(x, y, h, u, mu)
  car = { x = x, y = y, h = h, u = u, v = 0, r = 0, mu = mu or 1.0, st = 0 }
  cmd = { steering = 0, throttle = 0, brake = 0 }
end

local function step(dt)
  local n = 20
  local h = dt / n
  local rate = 4.0 * h -- approximates the FILTER_AI steering smoother in BeamNG's input.lua
  for _ = 1, n do
    car.st = car.st + math.max(-rate, math.min(rate, cmd.steering - car.st))
    local delta = -car.st * 0.56 -- CCW positive
    local m, a, b, Iz, g, mu = 1300, 1.3, 1.3, 2100, 9.81, car.mu
    local ax = cmd.throttle * 5.5 - cmd.brake * 11.0
    ax = math.max(-mu * g, math.min(mu * g, ax))
    if car.u < 0.2 and ax < 0 then ax = 0 end
    local lat = math.sqrt(math.max(0.05, 1 - (ax / (mu * g)) ^ 2))
    local u = math.max(car.u, 3)
    local af = delta - math.atan((car.v + a * car.r) / u)
    local ar = -math.atan((car.v - b * car.r) / u)
    local function tyre(al) return mu * m * g * 0.5 * lat * math.sin(1.4 * math.atan(9 * al / mu)) end
    local Ff, Fr = tyre(af), tyre(ar)
    car.u = math.max(0, car.u + h * (ax - 0.0004 * car.u ^ 2 + car.v * car.r))
    car.v = car.v + h * ((Ff * math.cos(delta) + Fr) / m - car.u * car.r)
    car.r = car.r + h * ((a * Ff * math.cos(delta) - b * Fr) / Iz)
    car.h = car.h + h * car.r
    local c, s = math.cos(car.h), math.sin(car.h)
    car.x = car.x + h * (car.u * c - car.v * s)
    car.y = car.y + h * (car.u * s + car.v * c)
  end
end

local function distToPoly(pts, x, y)
  local best = 1e18
  for i = 1, #pts - 1 do
    local a, b = pts[i], pts[i + 1]
    local dx, dy = b.x - a.x, b.y - a.y
    local t = math.max(0, math.min(1, ((x - a.x) * dx + (y - a.y) * dy) / (dx * dx + dy * dy)))
    local d = math.sqrt((x - a.x - t * dx) ^ 2 + (y - a.y - t * dy) ^ 2)
    if d < best then best = d end
  end
  return best
end

-- Straight along +x, then a right turn of radius R through `ang`, then a straight tail; 10 m stations.
local function road(straight, R, ang, tail)
  local pts = {}
  for x = 0, straight, 10 do pts[#pts + 1] = { x = x, y = 0 } end
  local x0 = pts[#pts].x
  local nArc = math.max(1, math.floor(R * ang / 10 + 0.5))
  for i = 1, nArc do
    local t = ang * i / nArc
    pts[#pts + 1] = { x = x0 + R * math.sin(t), y = -R * (1 - math.cos(t)) }
  end
  local ex, ey = pts[#pts].x, pts[#pts].y
  local hx, hy = math.cos(ang), -math.sin(ang)
  for d = 10, tail, 10 do pts[#pts + 1] = { x = ex + hx * d, y = ey + hy * d } end
  return pts
end

-- The driver's setPath format: {x, y, z, curvature, half-width, ...}
local function flatten(pts)
  local flat = {}
  for i = 1, #pts do
    local k = 0
    if i > 1 and i < #pts then
      local a, b, c = pts[i - 1], pts[i], pts[i + 1]
      local ax, ay, bx, by, cx, cy = b.x - a.x, b.y - a.y, c.x - b.x, c.y - b.y, c.x - a.x, c.y - a.y
      local den = math.sqrt((ax * ax + ay * ay) * (bx * bx + by * by) * (cx * cx + cy * cy))
      k = den > 1e-6 and -2 * (ax * by - ay * bx) / den or 0
    end
    local p = pts[i]
    for _, v in ipairs({ p.x, p.y, 0, k, p.r or 3.5 }) do flat[#flat + 1] = v end
  end
  return flat
end

local function run(d, secs, fn)
  local dt = 1 / 60
  for i = 1, math.floor(secs / dt) do
    d.updateGFX(dt)
    step(dt)
    if fn and fn(i * dt) then break end
  end
end

local function tracking(label, R, mu, agg)
  local pts = road(200, R, math.pi / 2, 150)
  newCar(0, 0, 0, 20, mu)
  local d = driver()
  d.setActive(true)
  d.setParams({ aggression = agg, frictionMult = 1.10 })
  d.setPath(flatten(pts))
  local worst, entryV = 0, nil
  run(d, 20, function()
    if car.x < 320 then worst = math.max(worst, distToPoly(pts, car.x, car.y)) end
    if not entryV and car.x >= 200 then entryV = car.u end
    return car.y < -(R + 100)
  end)
  -- mirrors rebuildSpeeds(): friction below 0.2 is replaced by 1.0
  local plan = math.sqrt(math.min(agg, 1.10 * (mu < 0.2 and 1 or mu)) * 9.81 * R)
  print(string.format('%-34s R=%3d mu=%.2f planned apex %5.1f m/s, arrived %5.1f m/s, max off-line %5.1f m',
    label, R, mu, plan, entryV or -1, worst))
end

print('--- 1. corner tracking (straight 200 m, then 90 deg right; road half-width 3.5 m)')
tracking('default (agg 1.0)', 30, 1.0, 1.0)
tracking('default (agg 1.0)', 60, 1.0, 1.0)
tracking('default (agg 1.0)', 120, 1.0, 1.0)
tracking('straight bonus (agg 1.35)', 60, 1.0, 1.35)
tracking('85% grip (agg 0.85)', 30, 1.0, 0.85)
tracking('85% grip (agg 0.85)', 60, 1.0, 0.85)
tracking('85% grip (agg 0.85)', 120, 1.0, 0.85)
tracking('gravel', 60, 0.6, 1.0)
tracking('ice', 60, 0.15, 1.0)

local function obstacle(label, obsY, r)
  newCar(0, 0, 0, 35, 1.0)
  local pts = road(600, 1000, 0.01, 10)
  for _, p in ipairs(pts) do p.r = r end
  local d = driver()
  d.setActive(true)
  d.setParams({ aggression = 1.0 })
  d.setPath(flatten(pts))
  local ox = 200
  local minGap, hitV = 1e9, nil
  run(d, 12, function()
    d.setObstacles({ ox, obsY, 0, 0 })
    local dx, dy = ox - car.x, obsY - car.y
    if math.abs(dx) < 4.5 and math.abs(dy) < 1.9 then hitV = car.u; return true end
    if car.x > ox + 10 then return true end
    if math.abs(dx) < 4.5 then minGap = math.min(minGap, math.abs(dy)) end
  end)
  print(string.format('%-44s %s', label, hitV and string.format('COLLISION at %.1f m/s (%.0f km/h)', hitV, hitV * 3.6)
    or string.format('no collision, lateral gap %.2f m, speed %.1f', minGap, car.u)))
end

print('--- 2. stationary car 200 m ahead, starting at 35 m/s')
obstacle('centred, half-width 3.5', 0, 3.5)
obstacle('0.5 m off-line, half-width 3.5', 0.5, 3.5)
obstacle('0.5 m off-line, line near edge (r=1.25)', 0.5, 1.25)

print('--- 3. path from raceline.solve when the chain starts at a node ahead of the car')
for _, ahead in ipairs({ 40, 120 }) do
  local nodes, ids = {}, {}
  for i = 0, 30 do
    ids[#ids + 1] = 'n' .. i
    nodes['n' .. i] = { pos = V(ahead + i * 15, 0), radius = 3.5 }
  end
  local rl = raceline.solve(ids, nodes, V(0, 0), {})
  print(string.format('  car at x=0, first node %3d m ahead -> first path point x=%.1f', ahead, rl.points[1].x))
end

print('--- 4. rebase while the driver is active (path kept in the old frame)')
for _, shift in ipairs({ { 0, 150 }, { -150, 0 } }) do
  newCar(100, 0, 0, 35, 1.0)
  local d = driver()
  d.setActive(true)
  d.setPath(flatten(road(600, 1000, 0.01, 10)))
  run(d, 0.5)
  car.x, car.y = car.x + shift[1], car.y + shift[2]
  local y0 = car.y
  run(d, 1.0)
  print(string.format('  shift (%d,%d): after 1 s steering=%.2f throttle=%.2f brake=%.2f, heading %.0f deg, lateral move %.1f m',
    shift[1], shift[2], cmd.steering, cmd.throttle, cmd.brake, math.deg(car.h), car.y - y0))
end

print('--- 5. switchback (legs 8 m apart, car heading east, 4.5 m wide of its eastbound leg)')
do
  local pts = {}
  for x = 0, 100, 10 do pts[#pts + 1] = { x = x, y = 0 } end
  pts[#pts + 1] = { x = 104, y = -4 }
  for x = 100, 0, -10 do pts[#pts + 1] = { x = x, y = -8 } end
  newCar(50, -4.5, 0, 12, 1.0)
  local d = driver()
  d.setActive(true)
  d.setPath(flatten(pts))
  run(d, 1.0)
  print(string.format('  after 1 s steering=%.2f (negative = left), heading %.0f deg (0 = east, positive = left)',
    cmd.steering, math.deg(car.h)))
end
