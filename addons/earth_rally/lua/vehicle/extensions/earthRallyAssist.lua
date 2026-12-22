-- Per-axle AI pedal assist ("Driver's Feet") for BeamNG.Earth Rally.
-- Modulates AI-sourced throttle and brake commands only (never touches player input,
-- zero physics hacks) to prevent wheel lockup, rear wheelspin, and growing slides.

local M = {}

local SURFACE_INTERVAL = 0.25
local BRAKE_MIN = 0.2
local RELEASE = 10.0
local REAPPLY = 3.0
local LOOSE_ID_MIN = 14
local LOOSE_ID_MAX = 22

local ASPHALT = {
  slipBase = 1.5,
  slipV = 0.06,
  betaOn = math.rad(4),
  betaRate = math.rad(8),
  throttleMin = 0.2,
}

local LOOSE = {
  slipBase = 3.0,
  slipV = 0.15,
  betaOn = math.rad(25),
  betaRate = math.rad(30),
  throttleMin = 0.45,
}

local active = false
local origEvent = nil
local wrapper = nil

local kt = 1.0
local kb = 1.0
local cmdThrottle = 0.0
local cmdBrake = 0.0
local prevBeta = 0.0
local betaRate = 0.0
local surfaceTimer = 0.0
local isLoose = false

local axlesChecked = false
local frontWheels = {}
local rearWheels = {}

local function resetState()
  kt = 1.0
  kb = 1.0
  cmdThrottle = 0.0
  cmdBrake = 0.0
  prevBeta = 0.0
  betaRate = 0.0
  surfaceTimer = 0.0
  isLoose = false
  axlesChecked = false
  frontWheels = {}
  rearWheels = {}
end

local function installWrapper()
  if wrapper then
    active = true
    return
  end
  if not (input and type(input.event) == 'function') then return end
  origEvent = input.event
  active = true
  wrapper = function(itype, value, filter, angle, lockType, osTime, source, ...)
    if active and source == 'ai' and type(value) == 'number' then
      if itype == 'throttle' then
        cmdThrottle = value
        value = value * kt
      elseif itype == 'brake' then
        cmdBrake = value
        value = value * kb
      end
    end
    return origEvent(itype, value, filter, angle, lockType, osTime, source, ...)
  end
  input.event = wrapper
end

local function uninstallWrapper()
  active = false
  if wrapper and input and input.event == wrapper then
    input.event = origEvent
    origEvent = nil
    wrapper = nil
  end
end

local function detectAxles()
  axlesChecked = true
  frontWheels = {}
  rearWheels = {}
  if not (wheels and wheels.wheels and obj and obj.getNodePosition and obj.getDirectionVector) then
    return
  end
  local dir = obj:getDirectionVector()
  if not dir then return end
  local projs = {}
  local sum = 0
  local count = 0
  for _, wd in pairs(wheels.wheels) do
    if wd and wd.node1 ~= nil then
      local pos = obj:getNodePosition(wd.node1)
      if pos then
        local d = pos:dot(dir)
        count = count + 1
        sum = sum + d
        projs[count] = { wd = wd, d = d }
      end
    end
  end
  if count < 2 then return end
  local mean = sum / count
  for i = 1, count do
    if projs[i].d >= mean then
      frontWheels[#frontWheels + 1] = projs[i].wd
    else
      rearWheels[#rearWheels + 1] = projs[i].wd
    end
  end
end

local function updateSurface()
  if not (wheels and wheels.wheelRotators) then return end
  local count = wheels.wheelRotatorCount or 0
  local grounded, loose = 0, 0
  for i = 0, count - 1 do
    local wd = wheels.wheelRotators[i]
    local m = wd and wd.contactMaterialID1 or -1
    if m == 4 then m = wd and wd.contactMaterialID2 or -1 end
    if m >= 0 then
      grounded = grounded + 1
      if m >= LOOSE_ID_MIN and m <= LOOSE_ID_MAX then
        loose = loose + 1
      end
    end
  end
  if grounded > 0 then
    isLoose = (loose * 2 >= grounded)
  end
end

local function axleMaxSlip(list)
  local peak = 0
  for i = 1, #list do
    local wd = list[i]
    if wd and not wd.isBroken then
      local s = wd.lastSlip or 0
      if s > peak then peak = s end
    end
  end
  return peak
end

function M.updateGFX(dt)
  if not active or not dt or dt <= 0 then return end
  if ai and ai.mode == 'disabled' and not (earthRallyDriver and earthRallyDriver.isActive and earthRallyDriver.isActive()) then
    kt, kb, prevBeta, betaRate = 1.0, 1.0, 0.0, 0.0
    return
  end
  if not axlesChecked then detectAxles() end
  if #frontWheels == 0 or #rearWheels == 0 then return end

  surfaceTimer = surfaceTimer + dt
  if surfaceTimer >= SURFACE_INTERVAL then
    surfaceTimer = 0.0
    updateSurface()
  end

  local vel = obj:getVelocity()
  local dir = obj:getDirectionVector()
  local up = obj:getDirectionVectorUp()
  if not (vel and dir and up) then return end

  local vFwd = vel:dot(dir)
  if vFwd < 2.0 then
    kt = math.min(1.0, kt + REAPPLY * dt)
    kb = math.min(1.0, kb + REAPPLY * dt)
    prevBeta = 0.0
    betaRate = 0.0
    return
  end

  local right = dir:cross(up)
  local rLen = right:length()
  local vLat = rLen > 1e-4 and (vel:dot(right) / rLen) or 0.0
  local beta = math.abs(math.atan2(vLat, vFwd))
  local rawRate = (beta - prevBeta) / dt
  betaRate = 0.5 * betaRate + 0.5 * rawRate
  prevBeta = beta

  local prof = isLoose and LOOSE or ASPHALT
  local ok = prof.slipBase + prof.slipV * vFwd
  local sliding = (vFwd > 5.0) and (beta > prof.betaOn) and (betaRate > prof.betaRate)

  local frontSlip = axleMaxSlip(frontWheels)
  local rearSlip = axleMaxSlip(rearWheels)

  local lockup = (vFwd > 5.0) and (cmdBrake > 0.05) and (math.max(frontSlip, rearSlip) > ok)
  if lockup or (sliding and cmdBrake > 0.05) then
    kb = math.max(BRAKE_MIN, kb - RELEASE * dt)
  else
    kb = math.min(1.0, kb + REAPPLY * dt)
  end

  local wheelspin = (vFwd > 5.0) and (cmdThrottle > 0.1) and (cmdBrake <= 0.05)
    and (rearSlip > ok) and (rearSlip > frontSlip + ASPHALT.slipBase)
  if wheelspin or (sliding and cmdThrottle > 0.1) then
    kt = math.max(prof.throttleMin, kt - RELEASE * dt)
  else
    kt = math.min(1.0, kt + REAPPLY * dt)
  end
end

function M.onExtensionLoaded()
  resetState()
  installWrapper()
end

function M.onExtensionUnloaded()
  uninstallWrapper()
  resetState()
end

function M.onReset()
  resetState()
end

return M
