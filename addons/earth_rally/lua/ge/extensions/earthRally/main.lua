local M = {}
local stages = require('earthRally/stages')
local startzone = require('earthRally/startzone').new()
local scores = require('earthRally/scores').new()
local rivalLib = require('earthRally/rival')
local roster = require('earthRally/roster')
local rival = rivalLib.new()
local aitestLib = require('earthRally/aitest')
local aitest = aitestLib.new()
local STAGE_FILE = '/art/earthRally/stages.json'
local COUNTDOWN = 3
local TELEPORT_TIMEOUT = 180
local START_RADIUS = 60
local START_MARKER_RADIUS = 30
local JUMP_PENALTY = 30

local list, selected, state, message = {}, 1, 'idle', ''
local elapsed, countdown, nextCheckpoint, previous = 0, 0, 1, nil
local teleportTime, teleportDone, heldId, runVehicle
local alignPending, adhocStage, adhocTeleported, activeStage = false, nil, false, nil
local markerWarning
local penalty, splits, runBest, splitDelta, splitIndex, blockedCheckpoint = 0, {}, nil, nil, nil, false
local scoreWarning
local RIVAL_TIMEOUT = 20
local rivals = {}
local rivalCount, opponentMode = 0, 'match'
local raceMode, watchMode, lastWatchCrashes, raceResult, rivalDelta, rivalWait, rivalNote = false, false, 0, nil, nil, 0, nil
local standings, raceClass, racePlayerPI = nil, nil, nil

local function despawnRivals()
  local seen = {}
  for _, r in ipairs(rivals) do
    seen[r] = true
    r.despawn()
  end
  if not seen[rival] then rival.despawn() end
  rivals = {}
end

local function applyToRivals(fn)
  local ok, why = fn(rival)
  if not ok then return false, why end
  for i = 2, #rivals do fn(rivals[i]) end
  return true
end

local function ordinal(n)
  if n == 1 then return '1st'
  elseif n == 2 then return '2nd'
  elseif n == 3 then return '3rd'
  else return tostring(n) .. 'th' end
end

local function aggOffset(slot, total)
  if total <= 1 then return 0 end
  return -0.06 + (slot - 1) * (0.12 / (total - 1))
end

local function warnScore(why)
  scoreWarning = why
  if why and log then log('W', 'earthRally', why) end
end

local function resetResult()
  penalty, splits, runBest, splitDelta, splitIndex, blockedCheckpoint = 0, {}, nil, nil, nil, false
  raceResult, rivalDelta, rivalNote, standings = nil, nil, nil, nil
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
  if watchMode and state == 'running' then
    local tel = rival.telemetry()
    aitest.finish('cancelled', elapsed, splits, tel.s, tel.total)
  else
    aitest.cancel()
  end
  rival.setTelemetry(false)
  despawnRivals()
  raceMode, watchMode, lastWatchCrashes = false, false, 0
  local ok, why = release()
  previous, teleportDone, teleportTime, runVehicle = nil, nil, nil, nil
  alignPending, adhocTeleported = false, false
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

local function gpsRouteReady(a)
  if adhocTeleported and adhocStage then return routeReady(adhocStage, a) end
  local current = a.gps and a.gps()
  if not (current and not current.planning and (current.routeVersion or 0) > 0) then return false end
  local rt = a.gpsRoute and a.gpsRoute()
  return rt ~= nil and type(rt.points) == 'table' and #rt.points >= 2
end

local function buildGpsStage(a, p)
  local current = a.gps and a.gps()
  if not (current and not current.planning and (current.routeVersion or 0) > 0) then
    return nil, nil, 'Plot a GPS route on the map first.'
  end
  local rt = a.gpsRoute and a.gpsRoute()
  local track = rt and rivalLib.track(rt.points)
  if not track or track.total < 50 then
    return nil, nil, 'The GPS route is too short or not ready yet.'
  end
  local curS = rivalLib.progress(track, p) or 0
  local rem = track.total - curS
  if rem < 50 then
    return nil, nil, 'Already at the GPS destination. Plot a new route or teleport to retry.'
  end
  local checkpoints = {}
  local inter = math.min(4, math.floor(rem / 2000))
  for i = 1, inter do
    local pt = rivalLib.pointAt(track, curS + rem * i / (inter + 1))
    checkpoints[#checkpoints + 1] = { lat = pt.lat, lon = pt.lon, radius = 30, name = 'Checkpoint ' .. i }
  end
  local fin = track.pts[#track.pts]
  checkpoints[#checkpoints + 1] = { lat = fin.lat, lon = fin.lon, radius = 30, name = current.name or 'Finish' }
  local label = (type(current.name) == 'string' and current.name ~= '') and ('GPS: ' .. current.name) or 'GPS: Custom Route'
  return {
    name = label,
    start = { lat = p.lat, lon = p.lon },
    checkpoints = checkpoints,
    adhoc = true,
  }, track
end

local function alignVehicleToRoute(a, v, stage, p)
  local rt = a.gpsRoute and a.gpsRoute()
  local track = rt and rivalLib.track(rt.points)
  if not track or track.total < 10 then return false end
  local s = rivalLib.progress(track, p) or 0
  if s > START_RADIUS then s = 0 end
  local pt = rivalLib.pointAt(track, s)
  if stages.distance(pt, stage.start) > START_RADIUS - 5 then return false end
  local x, y = a.toGame(pt.lat, pt.lon, 0)
  local dx, dy = rivalLib.direction(a, track, s)
  local teleporter = rawget(_G, 'spawn')
  if not (x and dx and teleporter and teleporter.safeTeleport) then return false end
  local z, rayTop, rayLen = p.z or 0, (p.z or 0) + 2.5, 10
  if a.groundHeight then
    local g, kind = a.groundHeight(x, y)
    if kind and kind ~= 'terrain' then return false end
    if type(g) == 'number' and g == g and math.abs(g) < math.huge then
      if p.z and p.z > g + 2 then
        z, rayTop, rayLen = p.z, p.z + 2, math.max(15, (p.z - g) + 4)
      else
        z, rayTop, rayLen = g, g + 2.5, 10
      end
    end
  end
  local ray = rawget(_G, 'castRayStatic')
  if ray then
    local okR, hit = pcall(ray, vec3(x, y, rayTop), vec3(0, 0, -1), rayLen)
    if okR and type(hit) == 'number' and hit < rayLen then z = rayTop - hit end
  end
  local ok = pcall(teleporter.safeTeleport, v, vec3(x, y, z + 0.5),
    quatFromDir(vec3(dx, dy, 0), vec3(0, 0, 1)), nil, nil, false, nil, true)
  return ok == true
end

local function tryAlignToRoute()
  local stage = (selected == 0) and adhocStage or list[selected]
  local a = api()
  if not stage or not a or not a.inWorld() or not a.connected() or not a.ready() or a.rebasing() then return end
  local g = a.gps and a.gps()
  if g and g.planning then return end
  if not routeReady(stage, a) then return end
  local rt = a.gpsRoute and a.gpsRoute()
  if not (rt and type(rt.points) == 'table' and #rt.points >= 2) then return end
  local p, v = a.pose(), vehicle()
  if not p or p.camera or not v then return end
  if stages.distance(p, stage.start) > START_RADIUS then alignPending = false return end
  if (p.speed or 0) > 2 then return end
  alignPending = false
  alignVehicleToRoute(a, v, stage, p)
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
  alignPending, adhocStage, adhocTeleported, activeStage = false, nil, false, nil
  resetResult()
  return true
end

function M.select(index)
  if state == 'countdown' or state == 'running' or state == 'teleporting' or heldId then
    return false, 'Cancel the current stage first.'
  end
  index = tonumber(index)
  if not index or index ~= math.floor(index) then return false, 'Invalid stage.' end
  if index == 0 then
    selected, state, message = 0, 'idle', 'Plot a route on the map, stop, then press Start.'
    elapsed, nextCheckpoint, previous = 0, 1, nil
    alignPending, adhocStage, adhocTeleported, activeStage = false, nil, false, nil
    resetResult()
    return true
  end
  if not list[index] then return false, 'Invalid stage.' end
  selected, state, message = index, 'idle', 'Teleport to the start.'
  elapsed, nextCheckpoint, previous = 0, 1, nil
  alignPending, adhocStage, adhocTeleported, activeStage = false, nil, false, nil
  resetResult()
  return true
end

function M.teleport()
  if state == 'countdown' or state == 'running' or state == 'teleporting' or heldId then
    return false, 'Cancel the current stage first.'
  end
  local stage = (selected == 0) and adhocStage or list[selected]
  if not stage then
    return false, selected == 0 and 'Plot a GPS route on the map and press Start.' or 'No stage selected.'
  end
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
  alignPending, adhocTeleported = false, (selected == 0)
  resetResult()
  return true
end

local function begin(withRival, withWatch)
  if heldId then return false, 'Cancel the current stage first.' end
  local gpsMode = (selected == 0)
  if not gpsMode and state ~= 'ready' and state ~= 'finished' then
    return false, 'Teleport to the stage start first.'
  end
  if gpsMode and state ~= 'idle' and state ~= 'ready' and state ~= 'finished' then
    return false, 'Cancel the current stage first.'
  end
  local a, why = api()
  if not a then return false, why end
  if not a.ready() or a.rebasing() then return false, 'Wait for the world to finish loading.' end
  local p, v = a.pose(), vehicle()
  if not p or p.camera or not v then return false, 'Enter a vehicle first.' end
  if p.speed > 1 then return false, 'Stop the vehicle before starting.' end
  local stage, adhocTrack
  if gpsMode then
    if adhocTeleported and adhocStage then
      stage = adhocStage
      if stages.distance(p, stage.start) > START_RADIUS then return false, 'Move closer to the start or teleport again.' end
      if not routeReady(stage, a) then
        return false, 'GPS route is not ready or was changed. Check the map or teleport again.'
      end
    else
      stage, adhocTrack, why = buildGpsStage(a, p)
      if not stage then return false, why end
    end
  else
    stage = list[selected]
    if not stage then return false, 'No stage selected.' end
    if stages.distance(p, stage.start) > START_RADIUS then return false, 'Move closer to the start or teleport again.' end
    if not routeReady(stage, a) then
      return false, 'GPS route is not ready or was changed. Check the map or teleport again.'
    end
  end
  local bridge = rawget(_G, 'core_vehicleBridge')
  if not (bridge and bridge.executeAction) then return false, 'Vehicle freeze control is unavailable.' end
  local ok, result = pcall(bridge.executeAction, v, 'setFreeze', true)
  if not ok then return false, 'Could not hold the vehicle: ' .. tostring(result) end
  if result == false then return false, 'Could not hold the vehicle for the countdown.' end
  heldId, runVehicle = v:getID(), v:getID()
  countdown, elapsed, nextCheckpoint, previous = COUNTDOWN, 0, 1, nil
  resetResult()
  runBest = (not stage.adhoc) and scores.best(stage) or nil
  raceMode, watchMode, lastWatchCrashes, rivalWait = false, false, 0, 0
  despawnRivals()
  if withRival or withWatch then
    local track = adhocTrack
    if not track then
      local rt = a.gpsRoute and a.gpsRoute()
      track = rt and rivalLib.track(rt.points)
    end
    local readyOk
    if not track then
      readyOk, why = false, 'The route geometry is not ready yet. Wait for the GPS route and try again.'
    elseif withWatch then
      readyOk, why = rival.attach(a, v, stage, track)
      if readyOk then rivals = { rival } end
    else
      local count = rivalCount > 0 and rivalCount or 1
      local picked = roster.pick(v, count, opponentMode)
      raceClass, racePlayerPI = picked.playerClass, picked.playerPI
      local n = #picked.specs
      readyOk = true
      for i = 1, n do
        local inst = (i == 1) and rival or rivalLib.new()
        if i > 1 then inst.copySettingsFrom(rival) end
        local spec = picked.specs[i]
        spec.slot = i
        spec.packSize = n
        spec.aggressionOffset = aggOffset(i, n)
        spec.driveOffset = (i - 1) * (rivalLib.DRIVE_INTERVAL_S / n)
        local okS, whyS = inst.spawn(a, v, stage, track, p, spec)
        if not okS then
          readyOk, why = false, whyS
          despawnRivals()
          break
        end
        rivals[#rivals + 1] = inst
      end
    end
    if not readyOk then
      release()
      runVehicle = nil
      return false, why
    end
    raceMode = withRival and true or false
    watchMode = withWatch and true or false
  end
  if gpsMode then adhocStage = stage end
  activeStage, alignPending = stage, false
  state = 'countdown'
  if withWatch then
    message = 'AI taking over...'
  elseif withRival then
    message = #rivals > 1 and ('Placing ' .. #rivals .. ' rivals...') or 'Placing the rival...'
  else
    message = 'Get ready.'
  end
  return true
end

function M.start() return begin(rivalCount > 0, false) end
function M.race() return begin(true, false) end
function M.watch() return begin(false, true) end

function M.cancel() return cancel('Stage cancelled.') end

function M.status()
  local names = {}
  for i, stage in ipairs(list) do names[i] = stage.name end
  local gpsMode = (selected == 0)
  local stage = gpsMode and activeStage or list[selected]
  local a = api()
  local g = a and a.gps and a.gps() or nil
  local best = stage and not stage.adhoc and scores.best(stage)
  local rs = rival.status()
  local readyRoute = false
  if a then
    if gpsMode then readyRoute = gpsRouteReady(a)
    elseif stage then readyRoute = routeReady(stage, a) end
  end
  return { stages = names, selected = selected, gpsMode = gpsMode, gpsName = g and g.name or nil,
    canTeleport = (not gpsMode and list[selected] ~= nil) or (gpsMode and adhocStage ~= nil),
    state = state, message = message, elapsed = elapsed + penalty,
    countdown = math.ceil(countdown), nextCheckpoint = nextCheckpoint,
    checkpointCount = stage and #stage.checkpoints or 0, held = heldId ~= nil,
    routeReady = readyRoute, markerWarning = markerWarning,
    penalty = penalty, bestTime = best and best.time or nil, splitDelta = splitDelta, splitIndex = splitIndex,
    scoreWarning = scoreWarning, race = M.raceStatus(), watchMode = watchMode,
    rivalCount = rivalCount, opponentMode = opponentMode, raceClass = raceClass, racePlayerPI = racePlayerPI,
    aggression = rs.aggression, avoidCars = rs.avoidCars, racing = rs.racing, rubberBand = rs.rubberBand,
    aiParams = rs.aiParams, pedalAssist = rs.pedalAssist, customDriver = rs.customDriver, racingLine = rs.racingLine,
    ai = rival.aiConfig(), aiTest = aitest.summary() }
end

function M.setAggression(value) return applyToRivals(function(r) return r.setAggression(value) end) end
function M.setAvoidCars(value) return applyToRivals(function(r) return r.setAvoidCars(value) end) end
function M.setRacing(value) return applyToRivals(function(r) return r.setRacing(value) end) end
function M.setRubberBand(value) return applyToRivals(function(r) return r.setRubberBand(value) end) end
function M.setAiParams(value) return applyToRivals(function(r) return r.setAiParams(value) end) end
function M.setPedalAssist(value) return applyToRivals(function(r) return r.setPedalAssist(value) end) end
function M.setCustomDriver(value) return applyToRivals(function(r) return r.setCustomDriver(value) end) end
function M.setRacingLine(value) return applyToRivals(function(r) return r.setRacingLine(value) end) end
function M.setParam(name, value) return applyToRivals(function(r) return r.setParam(name, value) end) end
function M.setDebugDraw(mode) return applyToRivals(function(r) return r.setDebugDraw(mode) end) end
function M.applyPreset(name) return applyToRivals(function(r) return r.applyPreset(name) end) end

function M.setRivalCount(value)
  value = tonumber(value)
  if not value or value ~= math.floor(value) then return false, 'Invalid rival count.' end
  rivalCount = math.max(0, math.min(roster.MAX_RIVALS, value))
  return true
end

function M.setOpponentMode(mode)
  if not roster.MODES[mode] then return false, 'Invalid opponent mode.' end
  opponentMode = mode
  return true
end

local function buildStandings(playerTime)
  local listOut = {}
  listOut[#listOut + 1] = {
    name = 'You',
    isPlayer = true,
    finished = playerTime ~= nil,
    finishTime = playerTime,
    gap = 0,
    className = raceClass,
    pi = racePlayerPI and math.floor(racePlayerPI + 0.5) or nil,
  }
  for i, r in ipairs(rivals) do
    local rs = r.status()
    local isLost = rs.state == 'lost'
    listOut[#listOut + 1] = {
      name = rs.label or ('Rival #' .. i),
      isPlayer = false,
      finished = rs.finishTime ~= nil,
      lost = isLost,
      finishTime = rs.finishTime,
      gap = isLost and nil or rs.gap,
      className = rs.className,
      pi = rs.pi and math.floor(rs.pi + 0.5) or nil,
    }
  end
  table.sort(listOut, function(a, b)
    if a.finished ~= b.finished then return a.finished end
    if a.finished and b.finished then return a.finishTime < b.finishTime end
    if a.lost ~= b.lost then return not a.lost end
    return (a.gap or -math.huge) > (b.gap or -math.huge)
  end)
  return listOut
end

function M.raceStatus()
  if not raceMode and not raceResult then return nil end
  local r = rival.status()
  local activeCount = #rivals
  local pos, aheadGap, behindGap = 1, nil, nil
  if raceMode and activeCount > 0 then
    for _, inst in ipairs(rivals) do
      local rs = inst.status()
      if rs.state ~= 'lost' then
        if rs.finishTime ~= nil or (rs.gap and rs.gap > 0) then
          pos = pos + 1
        end
        if rs.finishTime == nil and rs.gap then
          if rs.gap > 0 then
            if not aheadGap or rs.gap < aheadGap then aheadGap = rs.gap end
          elseif rs.gap < 0 then
            if not behindGap or rs.gap > behindGap then behindGap = rs.gap end
          end
        end
      end
    end
  end
  return { active = raceMode, state = r.state, checkpoints = r.checkpoints, gap = r.gap, holding = r.holding,
    speedCap = r.speedCap, finishTime = r.finishTime, delta = rivalDelta, result = raceResult, note = rivalNote,
    count = activeCount, position = pos, total = activeCount + 1, aheadGap = aheadGap, behindGap = behindGap,
    standings = standings }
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
  for _, r in ipairs(rivals) do r.rebased() end
  if #rivals == 0 then rival.rebased() end
  if info and info.purpose == 'teleport' and (state == 'countdown' or state == 'running') then
    cancel('Stage cancelled: vehicle teleported.')
  end
end

function M.onBeamNGEarthContentChanged(info)
  if info and info.kinds and info.kinds.graph then
    for _, r in ipairs(rivals) do r.graphChanged() end
    if #rivals == 0 then rival.graphChanged() end
  end
end

function M.onVehicleMapmgrUpdate(id)
  for _, r in ipairs(rivals) do r.onMapUpdate(id) end
  if #rivals == 0 then rival.onMapUpdate(id) end
end
function M.onRivalStalePath(vehId)
  for _, r in ipairs(rivals) do r.requestReplan(vehId) end
  if #rivals == 0 then rival.requestReplan(vehId) end
end
function M.onDriverTelemetry(vehId, st)
  if watchMode then rival.onDriverTelemetry(vehId, st) end
end

function M.onVehicleSwitched(oldId, newId)
  if runVehicle and oldId == runVehicle and newId ~= oldId then cancel('Stage cancelled: vehicle changed.') end
end

function M.onVehicleDestroyed(id)
  if runVehicle and id == runVehicle then cancel('Stage cancelled: vehicle destroyed.') end
end

local function drawStartZone(dt)
  local stage = (selected == 0) and (adhocTeleported and adhocStage or nil) or list[selected]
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
  if state == 'ready' and alignPending then
    tryAlignToRoute()
  end
  if state ~= 'teleporting' and state ~= 'countdown' and state ~= 'running' then return end
  local a = api()
  if not a or not a.inWorld() or not a.connected() then cancel('Stage cancelled: Earth disconnected.') return end
  if state == 'teleporting' then
    teleportTime = teleportTime + math.max(0, dtReal or 0)
    if teleportTime > TELEPORT_TIMEOUT then cancel('Stage start did not load; try again.') return end
    if not teleportDone or not a.ready() then return end
    local p = a.pose()
    local stage = (selected == 0) and adhocStage or list[selected]
    if not stage or not p or p.camera or stages.distance(p, stage.start) > START_RADIUS then
      cancel('Could not place the vehicle near the start; try again.')
      return
    end
    local ok, why = route(stage, a)
    if not ok then cancel('GPS route refused: ' .. (why or 'unknown error')) return end
    state, message, teleportTime, teleportDone, alignPending = 'ready', 'Waiting for the GPS route. Check the map for errors.', nil, nil, true
    tryAlignToRoute()
    return
  end
  local v = vehicle()
  if not v or v:getID() ~= runVehicle then cancel('Stage cancelled: vehicle changed.') return end
  if not a.ready() then cancel('Stage cancelled: world is not ready.') return end
  dtSim = math.max(0, dtSim or 0)
  if dtSim == 0 then return end
  if a.rebasing() then
    previous = nil
    if raceMode or watchMode then
      for _, r in ipairs(rivals) do
        if r.onRebasing then r.onRebasing() end
      end
    end
    if state == 'running' then elapsed = elapsed + dtSim end
    return
  end
  if state == 'countdown' then
    if raceMode then
      local allReady = true
      for _, r in ipairs(rivals) do
        if not r.isReady() then
          allReady = false
          local okR, whyR = r.update(a, dtReal, dtSim, nil, 0)
          if not okR then cancel('Stage cancelled: ' .. whyR) return end
        end
      end
      if not allReady then
        rivalWait = rivalWait + math.max(0, dtReal or 0)
        if rivalWait > RIVAL_TIMEOUT then cancel('Stage cancelled: the rival did not load.') return end
        return
      end
    end
    countdown = math.max(0, countdown - dtSim)
    if raceMode and countdown > 0 and countdown <= 1.0 then
      for _, r in ipairs(rivals) do r.revForLaunch() end
    end
    if countdown == 0 then
      local p = a.pose()
      if not p or p.camera then cancel('Stage cancelled: vehicle position unavailable.') return end
      local ok, why = release()
      if not ok then
        despawnRivals()
        raceMode, watchMode, lastWatchCrashes = false, false, 0
        state, message = 'idle', why .. ' Press Cancel to retry.'
        return
      end
      if raceMode or watchMode then
        for _, r in ipairs(rivals) do
          local okR, whyR = r.go()
          if not okR then cancel('Stage cancelled: ' .. whyR) return end
        end
      end
      if watchMode then
        local model = v.JBeam or (v.getJBeamFilename and v:getJBeamFilename())
        local stg = activeStage or list[selected]
        local meta = aitestLib.routeMeta(stg and stg.name, rival.track())
        rival.setTelemetry(true)
        aitest.start(stg and stg.name, { model = model, config = v.partConfig }, rival.aiConfig(), meta)
        lastWatchCrashes = 0
      end
      adhocTeleported = false
      state, message, elapsed, previous = 'running', watchMode and 'Watching AI...' or 'Go!', 0, p
    end
    return
  end
  local p = a.pose()
  if not p or p.camera then cancel('Stage cancelled: vehicle position unavailable.') return end
  local beforeTime = elapsed
  elapsed = elapsed + dtSim
  if raceMode or watchMode then
    local nearby = nil
    if raceMode then
      nearby = {}
      if p and p.lat and p.lon then
        nearby[#nearby + 1] = { id = runVehicle, lat = p.lat, lon = p.lon }
      end
      for _, r in ipairs(rivals) do
        local rs = r.status()
        if (rs.state == 'racing' or rs.state == 'finished') and rs.geo then
          nearby[#nearby + 1] = { id = rs.id, lat = rs.geo.lat, lon = rs.geo.lon }
        end
      end
    end
    for _, r in ipairs(rivals) do
      local okR, whyR = r.update(a, dtReal, dtSim, p, beforeTime, nearby)
      if not okR then rivalNote = whyR end
    end
    if watchMode then
      local tel = rival.telemetry()
      while tel.crashes > lastWatchCrashes do
        aitest.noteCrash()
        lastWatchCrashes = lastWatchCrashes + 1
      end
      aitest.tick(dtSim, elapsed, tel.s, tel.speed, tel.vLat, tel.roadDist, tel.diag, {
        lat = tel.lat, lon = tel.lon, z = tel.z, dmg = tel.dmg, driver = tel.driver, trace = tel.trace,
      })
    end
  end
  if previous then
    local stage = activeStage or list[selected]
    if not stage then cancel('Stage cancelled: stage unavailable.') return end
    if not watchMode then
      local travel = stages.distance(previous, p)
      local limit = math.max(20, math.max(previous.speed or 0, p.speed or 0) * dtSim * 3 + 10)
      if travel > limit then
        penalty = penalty + JUMP_PENALTY
        local checkpoint = stage.checkpoints[nextCheckpoint]
        blockedCheckpoint = stages.distance(p, checkpoint) <= (checkpoint.radius or 20)
        previous, message = p, 'Position jump: 30-second penalty.'
        return
      end
      if blockedCheckpoint then
        local checkpoint = stage.checkpoints[nextCheckpoint]
        if stages.distance(p, checkpoint) > (checkpoint.radius or 20) then blockedCheckpoint = false end
        previous = p
        return
      end
    end
    local t = 0
    local checkpoints = stage.checkpoints
    while checkpoints[nextCheckpoint] do
      local hit = stages.entry(previous, p, checkpoints[nextCheckpoint], t)
      if not hit then break end
      t = hit
      local splitTime = beforeTime + dtSim * hit + penalty
      splits[nextCheckpoint] = splitTime
      splitIndex = nextCheckpoint
      splitDelta = runBest and runBest.splits[nextCheckpoint] and splitTime - runBest.splits[nextCheckpoint] or nil
      if raceMode then
        local rivalSplit = rival.status().splits[nextCheckpoint]
        rivalDelta = rivalSplit and splitTime - rivalSplit or nil
      end
      nextCheckpoint = nextCheckpoint + 1
      if nextCheckpoint > #checkpoints then
        elapsed, state, message, previous = beforeTime + dtSim * hit, 'finished', 'Stage finished!', nil
        if watchMode then
          local tel = rival.telemetry()
          aitest.finish('finished', splitTime, splits, tel.s, tel.total)
          rival.setTelemetry(false)
          despawnRivals()
          watchMode, lastWatchCrashes = false, 0
          local saved = not aitest.summary().warning
          message = saved and string.format('AI finished in %.2f s (saved to telemetry).', splitTime)
            or string.format('AI finished in %.2f s.', splitTime)
          return
        end
        if raceMode then
          standings = buildStandings(splitTime)
          if #rivals <= 1 then
            local rs = rival.status()
            if rs.finishTime then
              local diff = splitTime - rs.finishTime
              raceResult = diff < 0 and string.format('You beat the rival by %.2f s.', -diff)
                or string.format('The rival won by %.2f s.', diff)
            else
              raceResult = 'You won: the rival had not finished.'
            end
          else
            local myPos = 1
            for i, row in ipairs(standings) do
              if row.isPlayer then myPos = i break end
            end
            if myPos == 1 then
              raceResult = string.format('Finished 1st / %d!', #standings)
            else
              local leader = standings[1]
              local diff = leader and leader.finishTime and (splitTime - leader.finishTime) or nil
              raceResult = diff
                and string.format('Finished %s / %d (+%.2f s behind %s).', ordinal(myPos), #standings, diff, leader.name)
                or string.format('Finished %s / %d.', ordinal(myPos), #standings)
            end
          end
          despawnRivals()
          raceMode = false
        end
        if not stage.adhoc then
          local ok, why, newBest = scores.record(stage, splitTime, splits)
          if not ok then
            warnScore(why)
          elseif newBest then
            warnScore(nil)
            message = 'Stage finished: new personal best!'
          end
        end
        return
      end
      message = 'Checkpoint ' .. (nextCheckpoint - 1) .. ' reached.'
    end
  end
  previous = p
end

function M.onClientEndMission()
  adhocStage, activeStage = nil, nil
  cancel('Stage ended.')
end
function M.onExtensionLoaded()
  local ok, why = scores.load()
  if not ok then warnScore(why) end
  M.reload()
end
function M.onExtensionUnloaded()
  aitest.cancel()
  despawnRivals()
  startzone.clear()
  raceMode, watchMode, lastWatchCrashes = false, false, 0
  local ok, why = release()
  if not ok and log then log('E', 'earthRally', why) end
end

return M
