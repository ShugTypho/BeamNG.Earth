local M = {}
local stages = require('earthRally/stages')
local startzone = require('earthRally/startzone').new()
local scores = require('earthRally/scores').new()
local rivalLib = require('earthRally/rival')
local roster = require('earthRally/roster')
local rival = rivalLib.new()
local aitestLib = require('earthRally/aitest')
local aitest = aitestLib.new()
local routeMod = require('earthRally/main/route')
local packMod = require('earthRally/main/pack')
local sessionMod = require('earthRally/main/session')
local pacenotesLib = require('earthRally/pacenotes/scheduler')
local pacenotes = pacenotesLib.new()
local parTime = require('earthRally/parTime')

local CFG = {
  STAGE_FILE = '/art/earthRally/stages.json',
  COUNTDOWN = 3,
  TELEPORT_TIMEOUT = 180,
  START_RADIUS = 60,
  START_MARKER_RADIUS = 30,
  JUMP_PENALTY = 30,
  RIVAL_TIMEOUT = 20,
}

local st = {
  list = {},
  selected = 1,
  state = 'idle',
  message = '',
  elapsed = 0,
  countdown = 0,
  nextCheckpoint = 1,
  previous = nil,
  teleportTime = nil,
  teleportDone = nil,
  heldId = nil,
  runVehicle = nil,
  alignPending = false,
  adhocStage = nil,
  adhocTeleported = false,
  activeStage = nil,
  markerWarning = nil,
  penalty = 0,
  splits = {},
  runBest = nil,
  splitDelta = nil,
  splitIndex = nil,
  blockedCheckpoint = false,
  scoreWarning = nil,
  rivals = {},
  rivalCount = 0,
  opponentMode = 'match',
  raceMode = false,
  watchMode = false,
  logRival = false,
  loggingRival = false,
  lastWatchCrashes = 0,
  raceResult = nil,
  rivalDelta = nil,
  rivalWait = 0,
  rivalNote = nil,
  standings = nil,
  raceClass = nil,
  racePlayerPI = nil,
  paceTrack = nil,
  paceHint = nil,
  parTarget = nil,
  parMedal = nil,
}

local ctx

local function warnScore(why)
  st.scoreWarning = why
  if why and log then log('W', 'earthRally', why) end
end

local function resetResult()
  st.penalty, st.splits, st.runBest, st.splitDelta, st.splitIndex, st.blockedCheckpoint = 0, {}, nil, nil, nil, false
  st.raceResult, st.rivalDelta, st.rivalNote, st.standings, st.parMedal = nil, nil, nil, nil, nil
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
  if not st.heldId then return true end
  local v = rawget(_G, 'getObjectByID') and getObjectByID(st.heldId) or nil
  if not v then st.heldId = nil return true end
  local bridge = rawget(_G, 'core_vehicleBridge')
  if not (bridge and bridge.executeAction) then return false, 'Vehicle freeze control is unavailable.' end
  local ok, result = pcall(bridge.executeAction, v, 'setFreeze', false)
  if not ok then return false, 'Could not release the vehicle: ' .. tostring(result) end
  if result == false then return false, 'Could not release the vehicle.' end
  st.heldId = nil
  return true
end

local function cancel(reason)
  if st.loggingRival and st.state == 'running' then
    local tel = rival.telemetry()
    local splits = st.watchMode and st.splits or rival.status().splits
    aitest.finish('cancelled', st.elapsed, splits, tel.s, tel.total)
  else
    aitest.cancel()
  end
  if st.loggingRival then rival.setTelemetry(false) end
  pacenotes.stop()
  st.paceTrack, st.paceHint = nil, nil
  packMod.despawnRivals(ctx)
  st.raceMode, st.watchMode, st.loggingRival, st.lastWatchCrashes = false, false, false, 0
  local ok, why = release()
  st.previous, st.teleportDone, st.teleportTime, st.runVehicle = nil, nil, nil, nil
  st.alignPending, st.adhocTeleported = false, false
  st.parTarget, st.parMedal = nil, nil
  st.state = 'idle'
  st.message = ok and reason or (reason .. ' ' .. why .. ' Press Cancel to retry.')
  if not ok and log then log('E', 'earthRally', why) end
  return ok, st.message
end

ctx = {
  CFG = CFG,
  st = st,
  stages = stages,
  scores = scores,
  rivalLib = rivalLib,
  roster = roster,
  rival = rival,
  aitestLib = aitestLib,
  aitest = aitest,
  routeMod = routeMod,
  packMod = packMod,
  pacenotes = pacenotes,
  parTime = parTime,
  api = api,
  vehicle = vehicle,
  release = release,
  cancel = cancel,
  resetResult = resetResult,
  warnScore = warnScore,
}

function M.reload()
  if st.state == 'countdown' or st.state == 'running' or st.state == 'teleporting' or st.heldId then
    return false, 'Cancel the current stage first.'
  end
  if type(jsonReadFile) ~= 'function' then
    st.list, st.message = {}, 'The game JSON reader is unavailable.'
    return false, st.message
  end
  local ok, data = pcall(jsonReadFile, CFG.STAGE_FILE)
  if not ok then
    st.list, st.message = {}, 'Could not read stage file: ' .. tostring(data)
    return false, st.message
  end
  local found, why = stages.validate(data)
  if not found then st.list, st.message = {}, why return false, why end
  st.list, st.selected, st.state, st.message = found, 1, 'idle', 'Select a stage and teleport to its start.'
  st.elapsed, st.nextCheckpoint, st.previous = 0, 1, nil
  st.alignPending, st.adhocStage, st.adhocTeleported, st.activeStage, st.parTarget = false, nil, false, nil, nil
  resetResult()
  return true
end

function M.select(index)
  if st.state == 'countdown' or st.state == 'running' or st.state == 'teleporting' or st.heldId then
    return false, 'Cancel the current stage first.'
  end
  index = tonumber(index)
  if not index or index ~= math.floor(index) then return false, 'Invalid stage.' end
  if index == 0 then
    st.selected, st.state, st.message = 0, 'idle', 'Plot a route on the map, stop, then press Start.'
    st.elapsed, st.nextCheckpoint, st.previous = 0, 1, nil
    st.alignPending, st.adhocStage, st.adhocTeleported, st.activeStage, st.parTarget = false, nil, false, nil, nil
    resetResult()
    return true
  end
  if not st.list[index] then return false, 'Invalid stage.' end
  st.selected, st.state, st.message = index, 'idle', 'Teleport to the start.'
  st.elapsed, st.nextCheckpoint, st.previous = 0, 1, nil
  st.alignPending, st.adhocStage, st.adhocTeleported, st.activeStage, st.parTarget = false, nil, false, nil, nil
  resetResult()
  return true
end

function M.teleport()
  if st.state == 'countdown' or st.state == 'running' or st.state == 'teleporting' or st.heldId then
    return false, 'Cancel the current stage first.'
  end
  local stage = (st.selected == 0) and st.adhocStage or st.list[st.selected]
  if not stage then
    return false, st.selected == 0 and 'Plot a GPS route on the map and press Start.' or 'No stage selected.'
  end
  local a, why = api()
  if not a then return false, why end
  if not a.ready() then return false, 'Wait for BeamNG.Earth to finish loading.' end
  local p = a.pose()
  if not p or p.camera or not vehicle() then return false, 'Enter a vehicle first.' end
  local ok
  ok, why = a.teleport(stage.start.lat, stage.start.lon, stage.name .. ' start')
  if not ok then return false, why or 'Teleport refused.' end
  st.state, st.message = 'teleporting', 'Loading the stage start...'
  st.teleportTime, st.teleportDone, st.elapsed, st.nextCheckpoint, st.previous = 0, false, 0, 1, nil
  st.alignPending, st.adhocTeleported, st.parTarget = false, (st.selected == 0), nil
  resetResult()
  return true
end

function M.start() return sessionMod.begin(ctx, st.rivalCount > 0, false) end
function M.race() return sessionMod.begin(ctx, true, false) end
function M.watch() return sessionMod.begin(ctx, st.rivalCount > 0, true) end
function M.cancel() return cancel('Stage cancelled.') end

function M.status()
  local names = {}
  for i, stage in ipairs(st.list) do names[i] = stage.name end
  local gpsMode = (st.selected == 0)
  local stage = gpsMode and st.activeStage or st.list[st.selected]
  local a = api()
  local g = a and a.gps and a.gps() or nil
  local best = stage and not stage.adhoc and scores.best(stage)
  local rs = rival.status()
  local readyRoute = false
  if a then
    if gpsMode then readyRoute = routeMod.gpsRouteReady(st, a)
    elseif stage then readyRoute = routeMod.routeReady(stage, a) end
  end
  return { stages = names, selected = st.selected, gpsMode = gpsMode, gpsName = g and g.name or nil,
    canTeleport = (not gpsMode and st.list[st.selected] ~= nil) or (gpsMode and st.adhocStage ~= nil),
    state = st.state, message = st.message, elapsed = st.elapsed + st.penalty,
    countdown = math.ceil(st.countdown), nextCheckpoint = st.nextCheckpoint,
    checkpointCount = stage and #stage.checkpoints or 0, held = st.heldId ~= nil,
    routeReady = readyRoute, markerWarning = st.markerWarning,
    penalty = st.penalty, bestTime = best and best.time or nil, splitDelta = st.splitDelta, splitIndex = st.splitIndex,
    scoreWarning = st.scoreWarning, race = M.raceStatus(), watchMode = st.watchMode,
    logRival = st.logRival, loggingRival = st.loggingRival,
    rivalCount = st.rivalCount, opponentMode = st.opponentMode, raceClass = st.raceClass, racePlayerPI = st.racePlayerPI,
    aggression = rs.aggression, avoidCars = rs.avoidCars, racing = rs.racing, rubberBand = rs.rubberBand,
    aiParams = rs.aiParams, pedalAssist = rs.pedalAssist, customDriver = rs.customDriver, racingLine = rs.racingLine,
    ai = rival.aiConfig(), aiTest = aitest.summary(), pacenotes = pacenotes.status(),
    parTarget = st.parTarget, parMedal = st.parMedal }
end

function M.setAggression(value) return packMod.applyToRivals(ctx, function(r) return r.setAggression(value) end) end
function M.setAvoidCars(value) return packMod.applyToRivals(ctx, function(r) return r.setAvoidCars(value) end) end
function M.setRacing(value) return packMod.applyToRivals(ctx, function(r) return r.setRacing(value) end) end
function M.setRubberBand(value) return packMod.applyToRivals(ctx, function(r) return r.setRubberBand(value) end) end
function M.setAiParams(value) return packMod.applyToRivals(ctx, function(r) return r.setAiParams(value) end) end
function M.setPedalAssist(value) return packMod.applyToRivals(ctx, function(r) return r.setPedalAssist(value) end) end
function M.setCustomDriver(value) return packMod.applyToRivals(ctx, function(r) return r.setCustomDriver(value) end) end
function M.setRacingLine(value) return packMod.applyToRivals(ctx, function(r) return r.setRacingLine(value) end) end
function M.setParam(name, value) return packMod.applyToRivals(ctx, function(r) return r.setParam(name, value) end) end
function M.setDebugDraw(mode) return packMod.applyToRivals(ctx, function(r) return r.setDebugDraw(mode) end) end
function M.applyPreset(name) return packMod.applyToRivals(ctx, function(r) return r.applyPreset(name) end) end

function M.setRivalCount(value)
  value = tonumber(value)
  if not value or value ~= math.floor(value) then return false, 'Invalid rival count.' end
  st.rivalCount = math.max(0, math.min(roster.MAX_RIVALS, value))
  return true
end

function M.setOpponentMode(mode)
  if not roster.MODES[mode] then return false, 'Invalid opponent mode.' end
  st.opponentMode = mode
  return true
end

function M.setLogRival(value)
  st.logRival = value and true or false
  return true
end

function M.setPacenotesEnabled(value) return pacenotes.setEnabled(value) end
function M.setPacenotesAudio(value) return pacenotes.setAudioEnabled(value) end
function M.setPacenotesVisual(value) return pacenotes.setVisualEnabled(value) end
function M.setPacenotesVoice(id) return pacenotes.setVoice(id) end
function M.setPacenotesStyle(style) return pacenotes.setStyle(style) end
function M.setPacenotesLeadTime(sec) return pacenotes.setLeadTime(sec) end

-- On-demand centerline par-time estimate (Gold/Silver/Bronze) from api.gpsRoute() + current car PI.
function M.estimatePar()
  local a, why = api()
  if not a then return false, why end
  local rt = a.gpsRoute and a.gpsRoute()
  if not (rt and type(rt.points) == 'table' and #rt.points >= 2) then
    return false, 'No GPS route is ready to estimate.'
  end
  local track = rivalLib.track(rt.points)
  if not track or track.total < 50 then
    return false, 'Route is too short to estimate.'
  end
  local stage = (st.selected == 0) and st.adhocStage or st.list[st.selected]
  local startS = 0
  local p = a.pose and a.pose() or nil
  if st.selected == 0 and not st.adhocTeleported and p and not p.camera then
    local curS = rivalLib.progress(track, p) or 0
    if track.total - curS >= 50 then startS = curS end
  end
  local veh = vehicle()
  local perf = veh and roster.playerPerformance(veh) or nil
  local est, err = parTime.estimate(track, rt.elev, {
    startS = startS,
    entrySpeed = 0,
    className = perf and perf.className or nil,
    pi = perf and perf.pi or nil,
    checkpoints = stage and stage.checkpoints or nil,
  })
  if not est then return false, err or 'Could not estimate par time.' end
  est.routeVersion = rt.version
  est.carLabel = perf and perf.label or nil
  st.parTarget = est
  return true
end

function M.raceStatus()
  return packMod.raceStatus(ctx)
end

function M.onBeamNGEarthTeleported()
  if st.state == 'teleporting' then
    st.teleportDone = true
  elseif st.state == 'countdown' or st.state == 'running' then
    cancel('Stage cancelled: vehicle teleported.')
  end
end

function M.onBeamNGEarthRebased(info)
  st.previous = nil
  for _, r in ipairs(st.rivals) do r.rebased() end
  if #st.rivals == 0 then rival.rebased() end
  if info and info.purpose == 'teleport' and (st.state == 'countdown' or st.state == 'running') then
    cancel('Stage cancelled: vehicle teleported.')
  end
end

function M.onBeamNGEarthContentChanged(info)
  if info and info.kinds and info.kinds.graph then
    for _, r in ipairs(st.rivals) do r.graphChanged() end
    if #st.rivals == 0 then rival.graphChanged() end
  end
end

function M.onVehicleMapmgrUpdate(id)
  for _, r in ipairs(st.rivals) do r.onMapUpdate(id) end
  if #st.rivals == 0 then rival.onMapUpdate(id) end
end
function M.onRivalStalePath(vehId)
  for _, r in ipairs(st.rivals) do r.requestReplan(vehId) end
  if #st.rivals == 0 then rival.requestReplan(vehId) end
end
function M.onDriverTelemetry(vehId, drvSt)
  if st.loggingRival then rival.onDriverTelemetry(vehId, drvSt) end
end

function M.onVehicleSwitched(oldId, newId)
  if st.runVehicle and oldId == st.runVehicle and newId ~= oldId then cancel('Stage cancelled: vehicle changed.') end
end

function M.onVehicleDestroyed(id)
  if st.runVehicle and id == st.runVehicle then cancel('Stage cancelled: vehicle destroyed.') end
end

local function drawStartZone(dt)
  local stage = (st.selected == 0) and (st.adhocTeleported and st.adhocStage or nil) or st.list[st.selected]
  local a = api()
  if (st.state ~= 'ready' and st.state ~= 'countdown') or not stage or not a or not a.inWorld()
      or not a.connected() or not a.ready() then
    startzone.clear()
    st.markerWarning = nil
    return
  end
  local p = a.pose()
  if not p or p.camera or stages.distance(p, stage.start) > CFG.START_RADIUS + 200 then
    startzone.clear()
    st.markerWarning = nil
    return
  end
  local called, ok, why = pcall(startzone.draw, a, p, stage.start, CFG.START_MARKER_RADIUS, dt)
  if not called then ok, why = false, 'Start zone drawing failed: ' .. tostring(ok) end
  if not ok and st.markerWarning ~= why and log then log('W', 'earthRally', why) end
  st.markerWarning = ok and nil or why
end

function M.onUpdate(dtReal, dtSim)
  drawStartZone(dtReal)
  if st.state == 'ready' and st.alignPending then
    routeMod.tryAlignToRoute(ctx)
  end
  if st.state ~= 'teleporting' and st.state ~= 'countdown' and st.state ~= 'running' then return end
  local a = api()
  if not a or not a.inWorld() or not a.connected() then cancel('Stage cancelled: Earth disconnected.') return end
  if st.state == 'teleporting' then
    sessionMod.stepTeleporting(ctx, a, dtReal)
    return
  end
  local v = vehicle()
  if not v or v:getID() ~= st.runVehicle then cancel('Stage cancelled: vehicle changed.') return end
  if not a.ready() then cancel('Stage cancelled: world is not ready.') return end
  dtSim = math.max(0, dtSim or 0)
  if dtSim == 0 then return end
  if a.rebasing() then
    st.previous = nil
    if st.raceMode or st.watchMode then
      for _, r in ipairs(st.rivals) do
        if r.onRebasing then r.onRebasing() end
      end
    end
    if st.state == 'running' then st.elapsed = st.elapsed + dtSim end
    return
  end
  if st.state == 'countdown' then
    sessionMod.stepCountdown(ctx, a, v, dtReal, dtSim)
    return
  end
  sessionMod.stepRunning(ctx, a, dtReal, dtSim)
end

function M.onClientEndMission()
  st.adhocStage, st.activeStage, st.parTarget = nil, nil, nil
  cancel('Stage ended.')
end

function M.onExtensionLoaded()
  local ok, why = scores.load()
  if not ok then warnScore(why) end
  M.reload()
end

function M.onExtensionUnloaded()
  aitest.cancel()
  pacenotes.stop()
  st.paceTrack, st.paceHint = nil, nil
  packMod.despawnRivals(ctx)
  startzone.clear()
  st.raceMode, st.watchMode, st.loggingRival, st.lastWatchCrashes = false, false, false, 0
  local ok, why = release()
  if not ok and log then log('E', 'earthRally', why) end
end

return M
