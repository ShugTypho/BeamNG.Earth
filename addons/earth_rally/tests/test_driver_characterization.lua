-- Characterization tests pinning earthRallyDriver.lua public API, lifecycle,
-- bridge payloads, debug draw, TTL/guard behaviors, setParams thresholds, and mu smoothing.
-- Run: python addons/earth_rally/tests/run_lua_tests.py addons/earth_rally/tests/test_driver_characterization.lua

package.path = 'addons/earth_rally/lua/vehicle/extensions/?.lua;' .. package.path

local passed, failed = 0, 0
local function check(cond, msg)
  if cond then
    passed = passed + 1
  else
    failed = failed + 1
    io.stderr:write('FAIL: ' .. tostring(msg) .. '\n')
  end
end

local function makeVec3(x, y, z)
  local v = { x = x or 0, y = y or 0, z = z or 0 }
  function v:dot(o) return self.x * o.x + self.y * o.y + self.z * o.z end
  return v
end
_G.vec3 = makeVec3
_G.color = function(r, g, b, a) return { r = r, g = g, b = b, a = a } end

-- Mock Vehicle-VM environment
local car = { x = 0, y = 0, z = 0, heading = 0, v = 10, yawRate = 0, mu = 1.4, upZ = 1.0 }
local inputCalls = {}
local lastCmd = { steering = 0, throttle = 0, brake = 0, parkingbrake = 0 }
local geLuaQueue = {}
local drawLines = {}
local aiModes = {}
local gearboxCalls = {}

local function resetMocks()
  car = { x = 0, y = 0, z = 0, heading = 0, v = 10, yawRate = 0, mu = 1.4, upZ = 1.0 }
  inputCalls = {}
  lastCmd = { steering = 0, throttle = 0, brake = 0, parkingbrake = 0 }
  geLuaQueue = {}
  drawLines = {}
  aiModes = {}
  gearboxCalls = {}
  _G.electrics = { values = { gearboxMode = 'realistic' } }
  _G.mapmgr = { objects = {} }
  _G.beamstate = { damage = 12.5 }
end

_G.input = {
  event = function(name, val, filter, a3, a4, a5, src)
    lastCmd[name] = val
    inputCalls[#inputCalls + 1] = {
      name = name, val = val, filter = filter, a3 = a3, a4 = a4, a5 = a5, src = src,
    }
  end,
}
_G.electrics = { values = { gearboxMode = 'realistic' } }
_G.controller = {
  mainController = {
    setGearboxMode = function(m)
      gearboxCalls[#gearboxCalls + 1] = m
      _G.electrics.values.gearboxMode = m
    end,
  },
}
_G.ai = {
  setMode = function(m) aiModes[#aiModes + 1] = m end,
}
_G.wheels = {
  wheels = {
    [0] = { node1 = 1 },
    [1] = { node1 = 2 },
  },
}
_G.mapmgr = { objects = {} }
_G.beamstate = { damage = 12.5 }
_G.obj = {
  getId = function() return 42 end,
  getPosition = function() return makeVec3(car.x, car.y, car.z) end,
  getFrontPosition = function()
    return makeVec3(car.x + math.sin(car.heading) * 1.3, car.y + math.cos(car.heading) * 1.3, car.z)
  end,
  getDirectionVector = function() return makeVec3(math.sin(car.heading), math.cos(car.heading), 0) end,
  getDirectionVectorUp = function() return makeVec3(0, 0, car.upZ) end,
  getVelocity = function() return makeVec3(math.sin(car.heading) * car.v, math.cos(car.heading) * car.v, 0) end,
  getYawAngularVelocity = function() return car.yawRate end,
  getStaticFrictionCoef = function() return car.mu end,
  getNodePosition = function(_, idx)
    local d = idx == 1 and 1.3 or -1.3
    return makeVec3(math.sin(car.heading) * d, math.cos(car.heading) * d, 0)
  end,
  queueGameEngineLua = function(_, code) geLuaQueue[#geLuaQueue + 1] = code end,
  debugDrawProxy = {
    drawLine = function(_, a, b, col)
      drawLines[#drawLines + 1] = { a = a, b = b, col = col }
    end,
  },
}

local driver = require('earthRallyDriver')

local function makeStraight(len, step, zVal)
  local flat = {}
  for y = 0, len, step do
    flat[#flat + 1] = 0; flat[#flat + 1] = y; flat[#flat + 1] = zVal or 0
    flat[#flat + 1] = 0; flat[#flat + 1] = 3.5; flat[#flat + 1] = 3.5
  end
  return flat
end

-- 1. Exact exported API surface
do
  local expected = {
    'updateGFX', 'setPath', 'setParams', 'setObstacles', 'setActive',
    'setTelemetry', 'heartbeat', 'launchAtTargetSpeed', 'isActive',
    'onExtensionLoaded', 'onExtensionUnloaded', 'onReset',
  }
  local expectedSet = {}
  for _, name in ipairs(expected) do
    expectedSet[name] = true
    check(type(driver[name]) == 'function', 'exports function ' .. name)
  end
  local extraCount = 0
  for k in pairs(driver) do
    if not expectedSet[k] then extraCount = extraCount + 1 end
  end
  check(extraCount == 0, 'no unexpected extra exports on earthRallyDriver module')
end

-- 2. Lifecycle: onExtensionLoaded, setActive(true/false), onReset, onExtensionUnloaded
do
  resetMocks()
  driver.onExtensionLoaded()
  check(driver.isActive() == false, 'onExtensionLoaded sets inactive')

  -- Idempotent deactivate when already inactive does nothing
  driver.setActive(false)
  check(#gearboxCalls == 0 and #inputCalls == 0, 'setActive(false) when inactive is a no-op')

  -- Activate: disables stock AI, saves gearboxMode, switches to arcade
  driver.setActive(true)
  check(driver.isActive() == true, 'setActive(true) activates driver')
  check(aiModes[#aiModes] == 'disabled', 'setActive(true) calls ai.setMode("disabled")')
  check(_G.electrics.values.gearboxMode == 'arcade', 'setActive(true) switches gearbox to arcade')
  check(#gearboxCalls == 1 and gearboxCalls[1] == 'arcade', 'setActive(true) sets arcade once')

  -- Idempotent activate does not re-trigger
  driver.setActive(true)
  check(#aiModes == 1 and #gearboxCalls == 1, 'setActive(true) when active is a no-op')

  -- onReset while active re-applies arcade gearbox mode
  _G.electrics.values.gearboxMode = 'realistic'
  driver.onReset()
  check(_G.electrics.values.gearboxMode == 'arcade', 'onReset while active restores arcade gearbox')

  -- Enable telemetry + path + obstacles, then deactivate
  driver.setTelemetry(true)
  driver.setPath(makeStraight(100, 10))
  driver.setObstacles({ 0, 40, 0, 0 })
  inputCalls = {}
  driver.setActive(false)
  check(driver.isActive() == false, 'setActive(false) deactivates driver')
  check(_G.electrics.values.gearboxMode == 'realistic', 'setActive(false) restores savedGearboxMode')
  check(#inputCalls == 4, 'setActive(false) zeroes all 4 input channels')
  check(lastCmd.steering == 0 and lastCmd.throttle == 0 and lastCmd.brake == 0 and lastCmd.parkingbrake == 0,
    'setActive(false) sends zeroed controls')
  check(inputCalls[1].filter == 'FILTER_AI' and inputCalls[1].src == 'ai',
    'driveCar uses FILTER_AI and source="ai"')

  -- Telemetry was cleared by setActive(false), and path/obstacles were cleared
  geLuaQueue = {}
  driver.setActive(true)
  driver.updateGFX(0.30) -- no path -> brakes, but telemetry should still be disabled
  check(#geLuaQueue == 0, 'setActive(false) cleared telemetryEnabled')
  check(lastCmd.brake == 0.6 and lastCmd.throttle == 0, 'setActive(false) cleared path (no path -> 0.6 brake)')

  -- onExtensionUnloaded delegates to setActive(false)
  driver.onExtensionUnloaded()
  check(driver.isActive() == false, 'onExtensionUnloaded deactivates driver')
  check(_G.electrics.values.gearboxMode == 'realistic', 'onExtensionUnloaded restores gearbox mode')

  -- onReset while inactive does not switch gearbox to arcade
  gearboxCalls = {}
  driver.onReset()
  check(#gearboxCalls == 0, 'onReset while inactive does not touch gearbox')
end

-- 3. pushTelemetry: exact GE Lua payload format, 4 Hz gating, disabled silence
do
  resetMocks()
  driver.onExtensionLoaded()
  driver.setActive(true)
  driver.setParams({ aggression = 1.0, speedCap = 50, avoidCars = false, debugDraw = 'off' })
  driver.setPath(makeStraight(200, 10))
  car.y = 10; car.v = 15; car.mu = 1.4

  -- Disabled by default: zero calls even over 1.0 s
  for _ = 1, 10 do driver.updateGFX(0.1) end
  check(#geLuaQueue == 0, 'telemetry emits zero calls when disabled')

  -- Enable telemetry: first updateGFX emits immediately (telemetryTimer primed to 0.25)
  driver.setTelemetry(true)
  driver.updateGFX(0.02)
  check(#geLuaQueue == 1, 'telemetry emits immediately on first tick after setTelemetry(true)')
  local msg = geLuaQueue[1]
  check(msg:find('^if earthRally_main and earthRally_main%.onDriverTelemetry then earthRally_main%.onDriverTelemetry%(42,{') ~= nil,
    'telemetry payload has exact GE callback prefix and vehicleId=42')
  for _, field in ipairs({
    'thr=', 'brk=', 'str=', 'pbrk=', 'psiE=', 'eY=', 'k=', 'vTgt=',
    'pathS=', 'pathLen=200%.0', 'rL=3%.50', 'rR=3%.50', 'avoidCap=nil',
    'avoidShift=0%.00', 'dmg=12%.5', 'mu=1%.400',
  }) do
    check(msg:find(field) ~= nil, 'telemetry payload contains ' .. field)
  end
  check(msg:find('}%) end$') ~= nil, 'telemetry payload ends with "}) end"')

  -- 4 Hz gating: 0.10 + 0.10 = 0.20 < 0.25 -> no emit; + 0.06 = 0.26 >= 0.25 -> emit
  geLuaQueue = {}
  driver.updateGFX(0.10)
  driver.updateGFX(0.10)
  check(#geLuaQueue == 0, 'telemetry gated below 0.25 s interval')
  driver.updateGFX(0.06)
  check(#geLuaQueue == 1, 'telemetry emits once elapsed >= 0.25 s')
end

-- 4. drawDebug: color classification (red braking, yellow cornering, green straight) and +0.35 m Z lift
do
  resetMocks()
  driver.onExtensionLoaded()
  driver.setActive(true)
  driver.setParams({ aggression = 1.0, speedCap = 50, avoidCars = false, debugDraw = 'full' })

  -- Path with straight (green), braking into corner (red), and steady corner (yellow)
  local flat = {}
  for i = 0, 24 do
    local y = i * 10
    local k = i >= 18 and 0.05 or 0.0 -- sharp corner starts at y=180 after long straight
    flat[#flat + 1] = 0; flat[#flat + 1] = y; flat[#flat + 1] = 2.0
    flat[#flat + 1] = k; flat[#flat + 1] = 3.5; flat[#flat + 1] = 3.5
  end
  driver.setPath(flat)
  car.y = 5; car.v = 10
  drawLines = {}
  driver.updateGFX(0.02)
  check(#drawLines > 0, 'drawDebug draws segments when debugDraw ~= "off"')

  local hasGreen, hasYellow, hasRed = false, false, false
  local allLifted = true
  for _, ln in ipairs(drawLines) do
    if math.abs(ln.a.z - 2.35) > 1e-6 or math.abs(ln.b.z - 2.35) > 1e-6 then
      allLifted = false
    end
    local c = ln.col
    if c.r == 40 and c.g == 220 and c.b == 80 and c.a == 220 then hasGreen = true end
    if c.r == 245 and c.g == 200 and c.b == 40 and c.a == 220 then hasYellow = true end
    if c.r == 235 and c.g == 50 and c.b == 50 and c.a == 220 then hasRed = true end
  end
  check(allLifted, 'drawDebug lifts all segment endpoints by +0.35 m Z')
  check(hasGreen, 'drawDebug uses green (40,220,80,220) for straight/accel segments')
  check(hasRed, 'drawDebug uses red (235,50,50,220) for braking segments')
  check(hasYellow, 'drawDebug uses yellow (245,200,40,220) for cornering segments')

  -- Turning debugDraw off emits zero lines
  driver.setParams({ debugDraw = 'off' })
  drawLines = {}
  driver.updateGFX(0.02)
  check(#drawLines == 0, 'drawDebug emits nothing when debugDraw == "off"')
end

-- 5. PATH_TTL_S (8.0 s) & heartbeat(), OBSTACLE_TTL_S (1.5 s), upside-down guard, end-of-path stop
do
  resetMocks()
  driver.onExtensionLoaded()
  driver.setActive(true)
  driver.setParams({ aggression = 1.0, speedCap = 50, avoidCars = true, debugDraw = 'off' })
  driver.setPath(makeStraight(200, 10))
  car.y = 10; car.v = 10

  -- heartbeat resets pathAge: 20 x 0.5 s with heartbeat every 5 s never expires
  for i = 1, 20 do
    if i % 10 == 0 then driver.heartbeat() end
    driver.updateGFX(0.5)
  end
  check(lastCmd.throttle > 0.1 and lastCmd.brake == 0, 'heartbeat() prevents PATH_TTL_S expiry')

  -- Without heartbeat, > 8.0 s expires path -> brake 0.6
  for _ = 1, 17 do driver.updateGFX(0.5) end -- 8.5 s
  check(lastCmd.throttle == 0 and lastCmd.brake == 0.6, 'PATH_TTL_S > 8.0 s triggers clean brake stop')

  -- OBSTACLE_TTL_S (1.5 s) expiry for GE-pushed obstacles
  driver.setPath(makeStraight(200, 10))
  driver.setObstacles({ 0, 25, 0, 0 }) -- parked car 15 m ahead
  car.y = 10; car.v = 20
  driver.updateGFX(0.02)
  local brkWithObs = lastCmd.brake
  check(brkWithObs > 0.1, 'fresh GE obstacle triggers braking')
  -- Advance past 1.5 s without refreshing obstacles (keep path alive)
  for _ = 1, 16 do driver.updateGFX(0.1) end -- 1.6 s > 1.5 s
  check(lastCmd.brake == 0 and lastCmd.throttle > 0.1, 'GE obstacle expires after OBSTACLE_TTL_S (1.5 s)')

  -- Upside-down guard (up.z < 0.35): releases all controls to 0
  car.upZ = 0.20
  driver.updateGFX(0.02)
  check(lastCmd.steering == 0 and lastCmd.throttle == 0 and lastCmd.brake == 0 and lastCmd.parkingbrake == 0,
    'upside-down guard (up.z < 0.35) releases all controls')
  car.upZ = 1.0

  -- End-of-path clean stop (sAt >= pathLen - 1.0)
  car.y = 198.2; car.v = 10 -- front axle at y = 199.5 >= 199.0
  driver.updateGFX(0.02)
  check(lastCmd.throttle == 0 and lastCmd.brake == 0.6 and lastCmd.parkingbrake == 0,
    'end-of-path at speed > 2 m/s brakes without parking brake')
  car.v = 1.0
  driver.updateGFX(0.02)
  check(lastCmd.brake == 0.6 and lastCmd.parkingbrake == 1,
    'end-of-path at speed < 2 m/s engages parking brake')
end

-- 6. setParams rebuild thresholds (|dAgg| >= 0.01, |dCap| >= 0.5) & muSmooth EMA vs >= 20% snap
do
  resetMocks()
  driver.onExtensionLoaded()
  driver.setActive(true)
  driver.setParams({ aggression = 0.80, speedCap = 40.0, avoidCars = false })
  driver.setPath(makeStraight(200, 10))
  driver.setTelemetry(true)
  car.y = 10; car.v = 10; car.mu = 1.50

  local function sampleVTgtAndMu(dt)
    geLuaQueue = {}
    driver.updateGFX(dt or 0.30)
    local msg = geLuaQueue[#geLuaQueue] or ''
    local vt = tonumber(msg:match('vTgt=([%-%d%.]+)'))
    local mu = tonumber(msg:match('mu=([%-%d%.]+)'))
    return vt, mu
  end

  local vt0 = sampleVTgtAndMu(0.02)
  check(vt0 and math.abs(vt0 - 40.0) < 0.1, 'initial vTgt matches speedCap 40.0')

  -- Below threshold |dCap| = 0.4 < 0.5: ignored (speedCap stays 40.0)
  driver.setParams({ speedCap = 40.4 })
  local vtSmallCap = sampleVTgtAndMu(0.30)
  check(vtSmallCap and math.abs(vtSmallCap - 40.0) < 0.1, 'setParams ignores |dSpeedCap| < 0.5')

  -- At/above threshold |dCap| = 0.6 >= 0.5: rebuilds to 40.6
  driver.setParams({ speedCap = 40.6 })
  local vtBigCap = sampleVTgtAndMu(0.30)
  check(vtBigCap and math.abs(vtBigCap - 40.6) < 0.1, 'setParams applies |dSpeedCap| >= 0.5')

  -- Below threshold |dAgg| = 0.005 < 0.01: ignored; >= 0.01: rebuilds
  local flatCorner = {}
  for i = 0, 20 do
    flatCorner[#flatCorner + 1] = 0; flatCorner[#flatCorner + 1] = i * 10; flatCorner[#flatCorner + 1] = 0
    flatCorner[#flatCorner + 1] = 0.02; flatCorner[#flatCorner + 1] = 3.5; flatCorner[#flatCorner + 1] = 3.5
  end
  driver.setParams({ aggression = 0.80, speedCap = 60.0 })
  driver.setPath(flatCorner)
  local vtAgg0 = sampleVTgtAndMu(0.30)
  driver.setParams({ aggression = 0.805 })
  local vtAggSmall = sampleVTgtAndMu(0.30)
  check(vtAgg0 and vtAggSmall and math.abs(vtAggSmall - vtAgg0) < 1e-4,
    'setParams ignores |dAggression| < 0.01')
  driver.setParams({ aggression = 0.90 })
  local vtAggBig = sampleVTgtAndMu(0.30)
  check(vtAggBig and vtAggBig > vtAgg0 + 0.5,
    'setParams rebuilds speed profile when |dAggression| >= 0.01')

  -- muSmooth: 10% drop (< 20% snap threshold) uses slow EMA (does NOT snap immediately)
  car.mu = 1.50
  driver.setActive(false); driver.setActive(true)
  driver.setTelemetry(true)
  driver.setPath(flatCorner)
  local _, muInit = sampleVTgtAndMu(0.02)
  check(muInit and math.abs(muInit - 1.50) < 0.01, 'muSmooth initializes to raw mu 1.50')

  car.mu = 1.35 -- 10% drop (< 20% MU_SNAP_REL)
  local _, muAfterSmallDrop = sampleVTgtAndMu(0.30)
  -- After 0.30 s, alpha = 0.30/1.5 = 0.20 -> muSmooth = 1.47 (< 10% shift from 1.50 so lastMu stays 1.50)
  check(muAfterSmallDrop and math.abs(muAfterSmallDrop - 1.50) < 0.01,
    'muSmooth EMA filters 10% drop without immediate snap or rebuild')

  -- muSmooth: 40% drop (>= 20% MU_SNAP_REL) snaps immediately and rebuilds on poll
  car.mu = 0.80
  local _, muAfterSnap = sampleVTgtAndMu(0.30)
  check(muAfterSnap and math.abs(muAfterSnap - 0.80) < 0.01,
    'muSmooth snaps immediately on >= 20% surface change and rebuilds')
end

driver.setActive(false)
print(string.format('earth rally driver characterization: %d passed, %d failed', passed, failed))
os.exit(failed == 0 and 0 or 1)
