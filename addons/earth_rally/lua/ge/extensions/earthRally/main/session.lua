local M = {}

function M.begin(ctx, withRival, withWatch)
  local st = ctx.st
  if st.heldId then return false, 'Cancel the current stage first.' end
  local gpsMode = (st.selected == 0)
  if not gpsMode and st.state ~= 'ready' and st.state ~= 'finished' then
    return false, 'Teleport to the stage start first.'
  end
  if gpsMode and st.state ~= 'idle' and st.state ~= 'ready' and st.state ~= 'finished' then
    return false, 'Cancel the current stage first.'
  end
  local a, why = ctx.api()
  if not a then return false, why end
  if not a.ready() or a.rebasing() then return false, 'Wait for the world to finish loading.' end
  local p, v = a.pose(), ctx.vehicle()
  if not p or p.camera or not v then return false, 'Enter a vehicle first.' end
  if p.speed > 1 then return false, 'Stop the vehicle before starting.' end
  local stage, adhocTrack
  if gpsMode then
    if st.adhocTeleported and st.adhocStage then
      stage = st.adhocStage
      if ctx.stages.distance(p, stage.start) > ctx.CFG.START_RADIUS then
        return false, 'Move closer to the start or teleport again.'
      end
      if not ctx.routeMod.routeReady(stage, a) then
        return false, 'GPS route is not ready or was changed. Check the map or teleport again.'
      end
    else
      stage, adhocTrack, why = ctx.routeMod.buildGpsStage(ctx.rivalLib, a, p)
      if not stage then return false, why end
    end
  else
    stage = st.list[st.selected]
    if not stage then return false, 'No stage selected.' end
    if ctx.stages.distance(p, stage.start) > ctx.CFG.START_RADIUS then
      return false, 'Move closer to the start or teleport again.'
    end
    if not ctx.routeMod.routeReady(stage, a) then
      return false, 'GPS route is not ready or was changed. Check the map or teleport again.'
    end
  end
  local bridge = rawget(_G, 'core_vehicleBridge')
  if not (bridge and bridge.executeAction) then return false, 'Vehicle freeze control is unavailable.' end
  local ok, result = pcall(bridge.executeAction, v, 'setFreeze', true)
  if not ok then return false, 'Could not hold the vehicle: ' .. tostring(result) end
  if result == false then return false, 'Could not hold the vehicle for the countdown.' end
  st.heldId, st.runVehicle = v:getID(), v:getID()
  st.countdown, st.elapsed, st.nextCheckpoint, st.previous = ctx.CFG.COUNTDOWN, 0, 1, nil
  ctx.resetResult()
  st.runBest = (not stage.adhoc) and ctx.scores.best(stage) or nil
  st.raceMode, st.watchMode, st.loggingRival, st.lastWatchCrashes, st.rivalWait = false, false, false, 0, 0
  ctx.packMod.despawnRivals(ctx)
  local rt = a.gpsRoute and a.gpsRoute()
  local routeTrack = adhocTrack or (rt and ctx.rivalLib.track(rt.points))
  if withRival or withWatch then
    local readyOk
    readyOk, why = ctx.packMod.spawnPack(ctx, a, v, stage, routeTrack, p, withWatch)
    if not readyOk then
      ctx.release()
      st.runVehicle = nil
      return false, why
    end
    st.raceMode = withRival and true or false
    st.watchMode = withWatch and true or false
  end
  if ctx.pacenotes then
    st.paceTrack, st.paceHint = routeTrack, nil
    if routeTrack then
      local startS = ctx.rivalLib.progress(routeTrack, p) or 0
      ctx.pacenotes.loadRoute(routeTrack, rt and rt.elev, startS, rt and rt.steps)
    else
      ctx.pacenotes.stop()
    end
  end
  if gpsMode then st.adhocStage = stage end
  st.activeStage, st.alignPending, st.alignTimer, st.roadAligned = stage, false, nil, false
  st.state = 'countdown'
  if withWatch then
    st.message = 'AI taking over...'
  elseif withRival then
    st.message = #st.rivals > 1 and ('Placing ' .. #st.rivals .. ' rivals...') or 'Placing the rival...'
  else
    st.message = 'Get ready.'
  end
  return true
end

function M.stepTeleporting(ctx, a, dtReal)
  local st = ctx.st
  st.teleportTime = st.teleportTime + math.max(0, dtReal or 0)
  if st.teleportTime > ctx.CFG.TELEPORT_TIMEOUT then ctx.cancel('Stage start did not load; try again.') return end
  if not st.teleportDone or not a.ready() then return end
  local p = a.pose()
  local stage = (st.selected == 0) and st.adhocStage or st.list[st.selected]
  if not stage or not p or p.camera or ctx.stages.distance(p, stage.start) > ctx.CFG.START_RADIUS then
    ctx.cancel('Could not place the vehicle near the start; try again.')
    return
  end
  local ok, why = ctx.routeMod.route(stage, a)
  if not ok then ctx.cancel('GPS route refused: ' .. (why or 'unknown error')) return end
  st.state, st.message, st.teleportTime, st.teleportDone, st.alignPending, st.alignTimer, st.roadAligned =
    'ready', 'Waiting for the GPS route. Check the map for errors.', nil, nil, true, 0, false
  ctx.routeMod.tryAlignToRoute(ctx, 0)
end

function M.stepCountdown(ctx, a, v, dtReal, dtSim)
  local st = ctx.st
  if st.raceMode then
    local allReady = true
    for _, r in ipairs(st.rivals) do
      if not r.isReady() then
        allReady = false
        local okR, whyR = r.update(a, dtReal, dtSim, nil, 0)
        if not okR then ctx.cancel('Stage cancelled: ' .. whyR) return end
      end
    end
    if not allReady then
      st.rivalWait = st.rivalWait + math.max(0, dtReal or 0)
      if st.rivalWait > ctx.CFG.RIVAL_TIMEOUT then ctx.cancel('Stage cancelled: the rival did not load.') return end
      return
    end
  end
  st.countdown = math.max(0, st.countdown - dtSim)
  if ctx.pacenotes then
    ctx.pacenotes.onCountdown(st.countdown)
    ctx.pacenotes.update(dtReal, nil, 0)
  end
  if st.raceMode and st.countdown > 0 and st.countdown <= 1.0 then
    for _, r in ipairs(st.rivals) do r.revForLaunch() end
  end
  if st.countdown == 0 then
    local p = a.pose()
    if not p or p.camera then ctx.cancel('Stage cancelled: vehicle position unavailable.') return end
    local ok, why = ctx.release()
    if not ok then
      if ctx.pacenotes then ctx.pacenotes.stop() end
      st.paceTrack, st.paceHint = nil, nil
      ctx.packMod.despawnRivals(ctx)
      st.raceMode, st.watchMode, st.loggingRival, st.lastWatchCrashes = false, false, false, 0
      st.state, st.message = 'idle', why .. ' Press Cancel to retry.'
      return
    end
    if ctx.pacenotes then ctx.pacenotes.onGo() end
    if st.raceMode or st.watchMode then
      for _, r in ipairs(st.rivals) do
        local okR, whyR = r.go()
        if not okR then ctx.cancel('Stage cancelled: ' .. whyR) return end
      end
    end
    st.loggingRival = st.watchMode or (st.raceMode and st.logRival)
    if st.loggingRival then
      local logVeh = v
      if not st.watchMode then
        local rid = ctx.rival.status().id
        local rv = rid and rawget(_G, 'getObjectByID') and getObjectByID(rid) or nil
        if rv then logVeh = rv end
      end
      local model = logVeh.JBeam or (logVeh.getJBeamFilename and logVeh:getJBeamFilename())
      local stg = st.activeStage or st.list[st.selected]
      local meta = ctx.aitestLib.routeMeta(stg and stg.name, ctx.rival.track())
      ctx.rival.setTelemetry(true)
      ctx.aitest.start(stg and stg.name, { model = model, config = logVeh.partConfig }, ctx.rival.aiConfig(), meta)
      st.lastWatchCrashes = 0
    end
    st.adhocTeleported = false
    st.state, st.message, st.elapsed, st.previous = 'running', st.watchMode and 'Watching AI...' or 'Go!', 0, p
  end
end

function M.stepRunning(ctx, a, dtReal, dtSim)
  local st = ctx.st
  local p = a.pose()
  if not p or p.camera then ctx.cancel('Stage cancelled: vehicle position unavailable.') return end
  local beforeTime = st.elapsed
  st.elapsed = st.elapsed + dtSim
  if ctx.pacenotes and st.paceTrack then
    local ps, pi = ctx.rivalLib.progress(st.paceTrack, p, st.paceHint)
    st.paceHint = pi
    ctx.pacenotes.update(dtReal, ps, p.speed or 0)
  end
  if st.raceMode or st.watchMode then
    local nearby = ctx.packMod.collectNearby(ctx, p)
    for _, r in ipairs(st.rivals) do
      local okR, whyR = r.update(a, dtReal, dtSim, p, beforeTime, nearby)
      if not okR then st.rivalNote = whyR end
    end
    if st.loggingRival then
      local tel = ctx.rival.telemetry()
      while tel.crashes > st.lastWatchCrashes do
        ctx.aitest.noteCrash()
        st.lastWatchCrashes = st.lastWatchCrashes + 1
      end
      ctx.aitest.tick(dtSim, st.elapsed, tel.s, tel.speed, tel.vLat, tel.roadDist, tel.diag, {
        lat = tel.lat, lon = tel.lon, z = tel.z, dmg = tel.dmg, driver = tel.driver, trace = tel.trace,
      })
      if not st.watchMode then
        local rs = ctx.rival.status()
        if rs.finishTime ~= nil or rs.state == 'lost' then
          ctx.aitest.finish(rs.finishTime and 'finished' or 'lost', rs.finishTime or st.elapsed, rs.splits, tel.s, tel.total)
          ctx.rival.setTelemetry(false)
          st.loggingRival = false
        end
      end
    end
  end
  if st.previous then
    local stage = st.activeStage or st.list[st.selected]
    if not stage then ctx.cancel('Stage cancelled: stage unavailable.') return end
    if not st.watchMode then
      local travel = ctx.stages.distance(st.previous, p)
      local limit = math.max(20, math.max(st.previous.speed or 0, p.speed or 0) * dtSim * 3 + 10)
      if travel > limit then
        st.penalty = st.penalty + ctx.CFG.JUMP_PENALTY
        local checkpoint = stage.checkpoints[st.nextCheckpoint]
        st.blockedCheckpoint = ctx.stages.distance(p, checkpoint) <= (checkpoint.radius or 20)
        st.previous, st.message = p, 'Position jump: 30-second penalty.'
        return
      end
      if st.blockedCheckpoint then
        local checkpoint = stage.checkpoints[st.nextCheckpoint]
        if ctx.stages.distance(p, checkpoint) > (checkpoint.radius or 20) then st.blockedCheckpoint = false end
        st.previous = p
        return
      end
    end
    local t = 0
    local checkpoints = stage.checkpoints
    while checkpoints[st.nextCheckpoint] do
      local hit = ctx.stages.entry(st.previous, p, checkpoints[st.nextCheckpoint], t)
      if not hit then break end
      t = hit
      local splitTime = beforeTime + dtSim * hit + st.penalty
      st.splits[st.nextCheckpoint] = splitTime
      st.splitIndex = st.nextCheckpoint
      st.splitDelta = st.runBest and st.runBest.splits[st.nextCheckpoint]
        and splitTime - st.runBest.splits[st.nextCheckpoint] or nil
      if st.raceMode then
        local rivalSplit = ctx.rival.status().splits[st.nextCheckpoint]
        st.rivalDelta = rivalSplit and splitTime - rivalSplit or nil
      end
      st.nextCheckpoint = st.nextCheckpoint + 1
      if st.nextCheckpoint > #checkpoints then
        st.elapsed, st.state, st.message, st.previous = beforeTime + dtSim * hit, 'finished', 'Stage finished!', nil
        if ctx.parTime and st.parTarget then
          st.parMedal = ctx.parTime.medalForTime(st.parTarget, splitTime)
        end
        st.parTarget = nil
        if ctx.pacenotes then ctx.pacenotes.finish() end
        st.paceTrack, st.paceHint = nil, nil
        if st.watchMode then
          local tel = ctx.rival.telemetry()
          ctx.aitest.finish('finished', splitTime, st.splits, tel.s, tel.total)
          ctx.rival.setTelemetry(false)
          ctx.packMod.despawnRivals(ctx)
          st.watchMode, st.loggingRival, st.lastWatchCrashes = false, false, 0
          local saved = not ctx.aitest.summary().warning
          st.message = saved and string.format('AI finished in %.2f s (saved to telemetry).', splitTime)
            or string.format('AI finished in %.2f s.', splitTime)
          return
        end
        if st.raceMode then
          if st.loggingRival then
            local tel = ctx.rival.telemetry()
            local rs = ctx.rival.status()
            ctx.aitest.finish('player_finished', st.elapsed, rs.splits, tel.s, tel.total)
            ctx.rival.setTelemetry(false)
            st.loggingRival, st.lastWatchCrashes = false, 0
          end
          st.raceResult = ctx.packMod.formatRaceResult(ctx, splitTime)
          ctx.packMod.despawnRivals(ctx)
          st.raceMode = false
        end
        if not stage.adhoc then
          local ok, why, newBest = ctx.scores.record(stage, splitTime, st.splits)
          if not ok then
            ctx.warnScore(why)
          elseif newBest then
            ctx.warnScore(nil)
            st.message = 'Stage finished: new personal best!'
          end
        end
        return
      end
      st.message = 'Checkpoint ' .. (st.nextCheckpoint - 1) .. ' reached.'
    end
  end
  st.previous = p
end

return M
