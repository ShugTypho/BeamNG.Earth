-- Vehicle geometry & online parameter identification for earthRallyDriver.lua:
-- spawn mass, wheelbase, front wheel discovery, 3D CoG / Static Stability Factor (SSF),
-- live steering-lock calibration, aerodynamic downforce learning, and surface friction smoothing.

local M = {}

local function clamp(x, lo, hi)
  if x < lo then return lo end
  if x > hi then return hi end
  return x
end

function M.measureVehicleGeometry(st, cfg)
  st.wheelBaseMeasured = true
  st.frontWheels = {}
  st.rolloverALat = nil
  st.kFrontBase = cfg.K_FRONT_SLIP
  st.vehicleMass = nil

  -- Sum spawn mass from JBeam node table (matches BeamNG input.lua / esc.lua).
  local vd = rawget(_G, 'v')
  if vd and vd.data and type(vd.data.nodes) == 'table' then
    local mSum = 0.0
    for _, nd in pairs(vd.data.nodes) do
      if type(nd) == 'table' and type(nd.nodeWeight) == 'number' and nd.nodeWeight > 0 then
        mSum = mSum + nd.nodeWeight
      end
    end
    if mSum > 200.0 then st.vehicleMass = mSum end
  end

  if not (wheels and wheels.wheels and obj and obj.getNodePosition and obj.getDirectionVector) then
    return
  end
  local dir = obj:getDirectionVector()
  local up = obj.getDirectionVectorUp and obj:getDirectionVectorUp() or vec3(0, 0, 1)
  if not dir then return end
  -- Rightward unit vector in vehicle plane (dir x up).
  local rx = dir.y * up.z - dir.z * up.y
  local ry = dir.z * up.x - dir.x * up.z
  local rz = dir.x * up.y - dir.y * up.x
  local rLen = math.sqrt(rx * rx + ry * ry + rz * rz)
  if rLen > 1e-4 then rx, ry, rz = rx / rLen, ry / rLen, rz / rLen else rx, ry, rz = 1, 0, 0 end

  local minD, maxD = math.huge, -math.huge
  local minR, maxR = math.huge, -math.huge
  local wList = {}
  for _, wd in pairs(wheels.wheels) do
    if wd and wd.node1 ~= nil then
      local p1 = obj:getNodePosition(wd.node1)
      local p2 = wd.node2 ~= nil and obj:getNodePosition(wd.node2) or nil
      if p1 then
        local mx = p2 and (0.5 * (p1.x + p2.x)) or p1.x
        local my = p2 and (0.5 * (p1.y + p2.y)) or p1.y
        local mz = p2 and (0.5 * (p1.z + p2.z)) or p1.z
        local d = mx * dir.x + my * dir.y + mz * dir.z
        local lat = mx * rx + my * ry + mz * rz
        if d < minD then minD = d end
        if d > maxD then maxD = d end
        if lat < minR then minR = lat end
        if lat > maxR then maxR = lat end
        wList[#wList + 1] = { wd = wd, d = d, mx = mx, my = my, mz = mz, rad = wd.radius or 0.32 }
      end
    end
  end

  local span = maxD - minD
  if span > 1.2 and span < 6.0 then
    st.wheelBase = span
  end
  local midD = 0.5 * (minD + maxD)
  for i = 1, #wList do
    if wList[i].d >= midD + 0.1 * st.wheelBase then
      st.frontWheels[#st.frontWheels + 1] = wList[i].wd
    end
  end

  -- Exact 3D CoG relative to obj:getPosition() -> Static Stability Factor (rollover cap) & front weight prior.
  if obj.calcCenterOfGravityRel and #wList >= 2 then
    local okCog, cog = pcall(obj.calcCenterOfGravityRel, obj, false)
    if okCog and cog and type(cog.x) == 'number' then
      local hSum, hCnt = 0.0, 0
      for i = 1, #wList do
        local w = wList[i]
        local cpx = w.mx - up.x * w.rad
        local cpy = w.my - up.y * w.rad
        local cpz = w.mz - up.z * w.rad
        local h = (cog.x - cpx) * up.x + (cog.y - cpy) * up.y + (cog.z - cpz) * up.z
        if h > 0.1 and h < 3.5 then
          hSum = hSum + h
          hCnt = hCnt + 1
        end
      end
      local trackW = maxR - minR
      if hCnt >= 2 and trackW > 0.8 and trackW < 3.5 then
        local hCG = hSum / hCnt
        local ssf = trackW / (2.0 * hCG)
        st.rolloverALat = ssf * cfg.G * cfg.SSF_SAFETY
      end
      if span > 1.2 and span < 6.0 then
        local cogD = cog.x * dir.x + cog.y * dir.y + cog.z * dir.z
        local wF = clamp((cogD - minD) / span, 0.30, 0.70)
        st.kFrontBase = clamp(cfg.K_FRONT_SLIP * (wF / 0.50), 0.0045, 0.0135)
      end
    end
  end
end

function M.updateOnlineCalibration(st, speed, up, steerStep)
  -- 1. Online MAX_STEER_RAD calibration from live steered front-wheel angle (works on all vehicles).
  if #st.frontWheels > 0 and obj and obj.nodeVecPlanarCosRightForward and math.abs(steerStep) < 0.06 then
    local u = nil
    local vd = rawget(_G, 'v')
    local lockDeg = vd and vd.data and vd.data.input and vd.data.input.steeringWheelLock
    if electrics and electrics.values and type(electrics.values.steering) == 'number' and type(lockDeg) == 'number' and lockDeg > 10 then
      u = electrics.values.steering / lockDeg
    elseif input and type(input.steering) == 'number' then
      u = input.steering
    end
    if u and math.abs(u) > 0.15 then
      local angSum, angCnt = 0.0, 0
      for i = 1, #st.frontWheels do
        local wd = st.frontWheels[i]
        if wd and wd.node1 ~= nil and wd.node2 ~= nil then
          local cosA = obj:nodeVecPlanarCosRightForward(wd.node1, wd.node2)
          if type(cosA) == 'number' and cosA == cosA then
            local a = math.acos(clamp(cosA, -1.0, 1.0))
            if a > 1.5708 then a = math.pi - a end
            if a > 0.03 and a < 1.35 then
              angSum = angSum + a
              angCnt = angCnt + 1
            end
          end
        end
      end
      if angCnt > 0 then
        local est = clamp((angSum / angCnt) / math.abs(u), 0.25, 1.10)
        st.maxSteerRad = st.maxSteerRad + 0.08 * (est - st.maxSteerRad)
      end
    end
  end

  -- 2. Online aero downforce coefficient C_L / m from C++ net aerodynamic forces.
  if st.vehicleMass and speed > 15.0 and obj and obj.calcTotalAeroForces and up then
    local fAero = obj:calcTotalAeroForces()
    if fAero and type(fAero.x) == 'number' then
      local fDown = -(fAero.x * up.x + fAero.y * up.y + fAero.z * up.z)
      local sample = clamp(fDown / (st.vehicleMass * speed * speed), 0.0, 0.025)
      st.aeroDownCoef = st.aeroDownCoef + 0.04 * (sample - st.aeroDownCoef)
    end
  end
end

-- Online braking capability calibration: learns if a vehicle's real straight-line braking (e.g. non-ABS
-- or rear-unloaded race brakes) falls short of nominal 0.90*aLat, scaling `st.brkScale` down in [0.55, 1.0].
-- Returns true when `st.brkScale` shifted enough to warrant rebuilding the speed profile.
function M.updateBrakeCalibration(st, cfg, dt, speed, brake, kHere, pitchSin)
  local prevSpd = st.prevSpd
  st.prevSpd = speed
  if not (prevSpd and dt and dt > 0.002 and dt < 0.15) then return false end
  if brake < 0.85 or speed < 10.0 or math.abs(kHere or 0.0) > 0.012 then return false end
  local nom = st.nomABrk or 0.0
  if nom < 2.0 then return false end
  -- Convert observed decel to flat-equivalent tire braking (pitchSin < 0 when nose-down downhill).
  local flatDecel = (prevSpd - speed) / dt - cfg.G * clamp(pitchSin or 0.0, -0.30, 0.30)
  if flatDecel < 2.5 or flatDecel > nom * 1.35 then return false end
  local ratio = clamp(flatDecel / nom, 0.55, 1.0)
  local cur = st.brkScale or 1.0
  local tau = ratio < cur and 0.8 or 4.0
  st.brkScale = cur + clamp(dt / tau, 0.0, 0.25) * (ratio - cur)
  if math.abs(st.brkScale - (st.lastBrkScale or 1.0)) >= 0.06 then
    return true
  end
  return false
end

function M.readRawMu()
  local raw = (obj and obj.getStaticFrictionCoef and obj:getStaticFrictionCoef()) or nil
  if type(raw) ~= 'number' or raw ~= raw or raw <= 0 then return nil end
  return clamp(raw, 0.08, 2.5)
end

function M.updateMuSmooth(st, cfg, dt)
  local raw = M.readRawMu()
  if not raw then return st.muSmooth or 1.0 end
  if not st.muSmooth then
    st.muSmooth = raw
  elseif math.abs(raw - st.muSmooth) >= st.muSmooth * cfg.MU_SNAP_REL then
    st.muSmooth = raw
  elseif dt and dt > 0 then
    local alpha = clamp(dt / cfg.MU_EMA_TAU, 0.0, 1.0)
    st.muSmooth = st.muSmooth + alpha * (raw - st.muSmooth)
  end
  return st.muSmooth
end

return M
