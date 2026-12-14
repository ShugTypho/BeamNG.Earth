local M = {}
local stages = require('earthRally/stages')
local startzone = require('earthRally/startzone').new()
local scores = require('earthRally/scores').new()
local STAGE_FILE = '/art/earthRally/stages.json'
local COUNTDOWN = 3
local TELEPORT_TIMEOUT = 180
local START_RADIUS = 60
local START_MARKER_RADIUS = 30
local JUMP_PENALTY = 30

local list, selected, state, message = {}, 1, 'idle', ''
local elapsed, countdown, nextCheckpoint, previous = 0, 0, 1, nil
local teleportTime, teleportDone, heldId, runVehicle
local markerWarning
local penalty, splits, runBest, splitDelta, splitIndex, blockedCheckpoint = 0, {}, nil, nil, nil, false
local scoreWarning

local function warnScore(why)
  scoreWarning = why
  if why and log then log('W', 'earthRally', why) end
end

local function resetResult()
  penalty, splits, runBest, splitDelta, splitIndex, blockedCheckpoint = 0, {}, nil, nil, nil, false
end

local function api()
  local a = rawget(_G, 'beamngEarth_api')
  if not (a and a.version and a.version() == 1 and a.has and a.has('gpsRoute')
      and a.has('routeGeometry') and a.has('rebase')) then
    return nil, 'BeamNG.Earth API 1.7 or newer is required.'
  end
  return a
end

local function vehicle()
  return rawget(_G, 'getPlayerVehicle') and getPlayerVehicle(0) or nil
end

local function release()
  if not heldId then return true end
  local v = rawget(_G, 'getObjectByID') and getObjectByID(heldId) or nil
  if not v then heldId = nil return true end
  local bridge = rawget(_G, 'core_vehicleBridge')
  if not (bridge and bridge.executeAction) then return false, 'Vehicle freeze control is unavailable.' end
  local ok, result = pcall(bridge.executeAction, v, 'setFreeze', false)
  if not ok then return false, 'Could not release the vehicle: ' .. tostring(result) end
  if result == false then return false, 'Could not release the vehicle.' end
  heldId = nil
  return true
end

local function cancel(reason)
  local ok, why = release()
  previous, teleportDone, teleportTime, runVehicle = nil, nil, nil, nil
  state = 'idle'
  message = ok and reason or (reason .. ' ' .. why .. ' Press Cancel to retry.')
  if not ok and log then log('E', 'earthRally', why) end
  return ok, message
end

local function route(stage, a)
  local points = {}
  for i, p in ipairs(stage.checkpoints) do
    points[i] = { lat = p.lat, lon = p.lon, name = p.name or ('Checkpoint ' .. i) }
  end
  return a.gpsSetRoute(points)
end

local function routeReady(stage, a)
  local current = a.gps()
  local finish = stage.checkpoints[#stage.checkpoints]
  if not (current and current.lat and current.lon and math.abs(current.lat - finish.lat) <= 1e-7
      and math.abs(current.lon - finish.lon) <= 1e-7 and (current.routeVersion or 0) > 0) then return false end
  local waypoints = current.waypoints or {}
  if #waypoints ~= #stage.checkpoints - 1 then return false end
  for i, p in ipairs(waypoints) do
    local expected = stage.checkpoints[i]
    if not p.lat or not p.lon or math.abs(p.lat - expected.lat) > 1e-7
        or math.abs(p.lon - expected.lon) > 1e-7 then return false end
  end
  return true
end

function M.reload()
  if state == 'countdown' or state == 'running' or state == 'teleporting' or heldId then
    return false, 'Cancel the current stage first.'
  end
  if type(jsonReadFile) ~= 'function' then
    list, message = {}, 'The game JSON reader is unavailable.'
    return false, message
  end
  local ok, data = pcall(jsonReadFile, STAGE_FILE)
  if not ok then
    list, message = {}, 'Could not read stage file: ' .. tostring(data)
    return false, message
  end
  local found, why = stages.validate(data)
  if not found then list, message = {}, why return false, why end
  list, selected, state, message = found, 1, 'idle', 'Select a stage and teleport to its start.'
  elapsed, nextCheckpoint, previous = 0, 1, nil
  resetResult()
  return true
end

function M.select(index)
  if state == 'countdown' or state == 'running' or state == 'teleporting' or heldId then
    return false, 'Cancel the current stage first.'
  end
  index = tonumber(index)
  if not index or index ~= math.floor(index) or not list[index] then return false, 'Invalid stage.' end
  selected, state, message = index, 'idle', 'Teleport to the start.'
  elapsed, nextCheckpoint, previous = 0, 1, nil
  resetResult()
  return true
end

function M.teleport()
  if state == 'countdown' or state == 'running' or state == 'teleporting' or heldId then
    return false, 'Cancel the current stage first.'
  end
  local stage = list[selected]
  if not stage then return false, 'No stage selected.' end
  local a, why = api()
  if not a then return false, why end
  if not a.ready() then return false, 'Wait for BeamNG.Earth to finish loading.' end
  local p = a.pose()
  if not p or p.camera or not vehicle() then return false, 'Enter a vehicle first.' end
  local ok
  ok, why = a.teleport(stage.start.lat, stage.start.lon, stage.name .. ' start')
  if not ok then return false, why or 'Teleport refused.' end
  state, message = 'teleporting', 'Loading the stage start...'
  teleportTime, teleportDone, elapsed, nextCheckpoint, previous = 0, false, 0, 1, nil
  resetResult()
  return true
end

function M.start()
  if state ~= 'ready' and state ~= 'finished' then return false, 'Teleport to the stage start first.' end
  local a, why = api()
  if not a then return false, why end
  if not a.ready() or a.rebasing() then return false, 'Wait for the world to finish loading.' end
  local p, v, stage = a.pose(), vehicle(), list[selected]
  if not p or p.camera or not v then return false, 'Enter a vehicle first.' end
  if stages.distance(p, stage.start) > START_RADIUS then return false, 'Move closer to the start or teleport again.' end
  if p.speed > 1 then return false, 'Stop the vehicle before starting.' end
  if not routeReady(stage, a) then
    return false, 'GPS route is not ready or was changed. Check the map or teleport again.'
  end
  local bridge = rawget(_G, 'core_vehicleBridge')
  if not (bridge and bridge.executeAction) then return false, 'Vehicle freeze control is unavailable.' end
  local ok, result = pcall(bridge.executeAction, v, 'setFreeze', true)
  if not ok then return false, 'Could not hold the vehicle: ' .. tostring(result) end
  if result == false then return false, 'Could not hold the vehicle for the countdown.' end
  heldId, runVehicle = v:getID(), v:getID()
  countdown, elapsed, nextCheckpoint, previous = COUNTDOWN, 0, 1, nil
  resetResult()
  runBest = scores.best(stage)
  state, message = 'countdown', 'Get ready.'
  return true
end

function M.cancel() return cancel('Stage cancelled.') end

function M.status()
  local names = {}
  for i, stage in ipairs(list) do names[i] = stage.name end
  local stage = list[selected]
  local a = api()
  local best = stage and scores.best(stage)
  return { stages = names, selected = selected, state = state, message = message, elapsed = elapsed + penalty,
    countdown = math.ceil(countdown), nextCheckpoint = nextCheckpoint,
    checkpointCount = stage and #stage.checkpoints or 0, held = heldId ~= nil,
    routeReady = stage ~= nil and a ~= nil and routeReady(stage, a) or false, markerWarning = markerWarning,
    penalty = penalty, bestTime = best and best.time or nil, splitDelta = splitDelta, splitIndex = splitIndex,
    scoreWarning = scoreWarning }
end

function M.onBeamNGEarthTeleported()
  if state == 'teleporting' then
    teleportDone = true
  elseif state == 'countdown' or state == 'running' then
    cancel('Stage cancelled: vehicle teleported.')
  end
end

function M.onBeamNGEarthRebased(info)
  previous = nil
  if info and info.purpose == 'teleport' and (state == 'countdown' or state == 'running') then
    cancel('Stage cancelled: vehicle teleported.')
  end
end

function M.onVehicleSwitched(oldId, newId)
  if runVehicle and oldId == runVehicle and newId ~= oldId then cancel('Stage cancelled: vehicle changed.') end
end

function M.onVehicleDestroyed(id)
  if runVehicle and id == runVehicle then cancel('Stage cancelled: vehicle destroyed.') end
end

local function drawStartZone(dt)
  local stage = list[selected]
  local a = api()
  if (state ~= 'ready' and state ~= 'countdown') or not stage or not a or not a.inWorld()
      or not a.connected() or not a.ready() then
    startzone.clear()
    markerWarning = nil
    return
  end
  local p = a.pose()
  if not p or p.camera or stages.distance(p, stage.start) > START_RADIUS + 200 then
    startzone.clear()
    markerWarning = nil
    return
  end
  local called, ok, why = pcall(startzone.draw, a, p, stage.start, START_MARKER_RADIUS, dt)
  if not called then ok, why = false, 'Start zone drawing failed: ' .. tostring(ok) end
  if not ok and markerWarning ~= why and log then log('W', 'earthRally', why) end
  markerWarning = ok and nil or why
end

function M.onUpdate(dtReal, dtSim)
  drawStartZone(dtReal)
  if state ~= 'teleporting' and state ~= 'countdown' and state ~= 'running' then return end
  local a = api()
  if not a or not a.inWorld() or not a.connected() then cancel('Stage cancelled: Earth disconnected.') return end
  if state == 'teleporting' then
    teleportTime = teleportTime + math.max(0, dtReal or 0)
    if teleportTime > TELEPORT_TIMEOUT then cancel('Stage start did not load; try again.') return end
    if not teleportDone or not a.ready() then return end
    local p, stage = a.pose(), list[selected]
    if not p or p.camera or stages.distance(p, stage.start) > START_RADIUS then
      cancel('Could not place the vehicle near the start; try again.')
      return
    end
    local ok, why = route(stage, a)
    if not ok then cancel('GPS route refused: ' .. (why or 'unknown error')) return end
    state, message, teleportTime, teleportDone = 'ready', 'Waiting for the GPS route. Check the map for errors.', nil, nil
    return
  end
  local v = vehicle()
  if not v or v:getID() ~= runVehicle then cancel('Stage cancelled: vehicle changed.') return end
  if not a.ready() then cancel('Stage cancelled: world is not ready.') return end
  dtSim = math.max(0, dtSim or 0)
  if dtSim == 0 then return end
  if a.rebasing() then
    previous = nil
    if state == 'running' then elapsed = elapsed + dtSim end
    return
  end
  if state == 'countdown' then
    countdown = math.max(0, countdown - dtSim)
    if countdown == 0 then
      local p = a.pose()
      if not p or p.camera then cancel('Stage cancelled: vehicle position unavailable.') return end
      local ok, why = release()
      if not ok then state, message = 'idle', why .. ' Press Cancel to retry.' return end
      state, message, elapsed, previous = 'running', 'Go!', 0, p
    end
    return
  end
  local p = a.pose()
  if not p or p.camera then cancel('Stage cancelled: vehicle position unavailable.') return end
  local beforeTime = elapsed
  elapsed = elapsed + dtSim
  if previous then
    local travel = stages.distance(previous, p)
    local limit = math.max(20, math.max(previous.speed or 0, p.speed or 0) * dtSim * 3 + 10)
    if travel > limit then
      penalty = penalty + JUMP_PENALTY
      local checkpoint = list[selected].checkpoints[nextCheckpoint]
      blockedCheckpoint = stages.distance(p, checkpoint) <= (checkpoint.radius or 20)
      previous, message = p, 'Position jump: 30-second penalty.'
      return
    end
    if blockedCheckpoint then
      local checkpoint = list[selected].checkpoints[nextCheckpoint]
      if stages.distance(p, checkpoint) > (checkpoint.radius or 20) then blockedCheckpoint = false end
      previous = p
      return
    end
    local t = 0
    local checkpoints = list[selected].checkpoints
    while checkpoints[nextCheckpoint] do
      local hit = stages.entry(previous, p, checkpoints[nextCheckpoint], t)
      if not hit then break end
      t = hit
      local splitTime = beforeTime + dtSim * hit + penalty
      splits[nextCheckpoint] = splitTime
      splitIndex = nextCheckpoint
      splitDelta = runBest and runBest.splits[nextCheckpoint] and splitTime - runBest.splits[nextCheckpoint] or nil
      nextCheckpoint = nextCheckpoint + 1
      if nextCheckpoint > #checkpoints then
        elapsed, state, message, previous = beforeTime + dtSim * hit, 'finished', 'Stage finished!', nil
        local ok, why, newBest = scores.record(list[selected], splitTime, splits)
        if not ok then
          warnScore(why)
        elseif newBest then
          warnScore(nil)
          message = 'Stage finished: new personal best!'
        end
        return
      end
      message = 'Checkpoint ' .. (nextCheckpoint - 1) .. ' reached.'
    end
  end
  previous = p
end

function M.onClientEndMission() cancel('Stage ended.') end
function M.onExtensionLoaded()
  local ok, why = scores.load()
  if not ok then warnScore(why) end
  M.reload()
end
function M.onExtensionUnloaded()
  local ok, why = release()
  if not ok and log then log('E', 'earthRally', why) end
end

return M
