local raceline = require('earthRally/raceline')

local M = {}

local function shouldReplan(cfg, trackMod, st, obj, s, speed)
  local activeEnd = (st.racingLine and st.rlCommittedEndS) or st.planEnd
  local stalled = (st.grace <= 0) and (speed or 0) < 3.0 and (not st.holding)
  local needReplan
  if st.customDriver then
    -- Cap high-speed horizon so 190+ km/h sections don't spam 1-2 s replans, require >= 80 m spacing
    -- for non-urgent replans near streamed tile edges, and defer eager replans while loaded in a corner.
    local eagerHorizon = math.min(cfg.CHAIN_SPAN_M * 0.60, math.max(cfg.REPLAN_BELOW_M, (speed or 0) * 4.5))
    local forcedHorizon = math.min(cfg.CHAIN_SPAN_M * 0.40, math.max(120.0, (speed or 0) * 3.0))
    local runway = (st.planEnd and (st.planEnd - s)) or -1
    local hasMore = st.planEnd and st.planEnd < st.track.total
    if stalled or not st.planEnd then
      needReplan = true
    elseif hasMore and runway <= forcedHorizon then
      needReplan = true
    elseif hasMore and runway <= eagerHorizon and (s - (st.ext.lastReplanS or -1e9)) >= 80.0 then
      local inCorner = trackMod.trackKappaAt(st.track, s, 20) > 0.004
      if not inCorner and obj.getVelocity and obj.getDirectionVector then
        local vel, dir = obj:getVelocity(), obj:getDirectionVector()
        if vel and dir then
          local dl = math.sqrt(dir.x * dir.x + dir.y * dir.y)
          if dl > 1e-4 then
            local vLat = math.abs(vel.x * (dir.y / dl) - vel.y * (dir.x / dl))
            if vLat > 1.0 then inCorner = true end
          end
        end
      end
      needReplan = not inCorner
    else
      needReplan = false
    end
  else
    local horizon = math.max(cfg.REPLAN_BELOW_M, (speed or 0) * 6)
    needReplan = stalled or not activeEnd or (st.planEnd and st.planEnd < st.track.total and activeEnd - s <= horizon) or (not st.planEnd)
  end
  return needReplan, stalled
end

local function vehicleWidth(obj)
  local carW = raceline.DEFAULT_CAR_WIDTH
  if obj.getInitialWidth then
    local okW, w = pcall(obj.getInitialWidth, obj)
    if okW and type(w) == 'number' and w > 0.5 and w < 5 then carW = w end
  end
  return carW
end

local function solveAndSendCustomDriver(cfg, cmdMod, pathMod, st, a, obj, nodes, rlIds, src, s, pos, speed, cap, tailK, paceScale)
  local carW = vehicleWidth(obj)
  local pinStart = nil
  local dirVec = obj.getDirectionVector and obj:getDirectionVector()
  if dirVec then
    local dl = math.sqrt(dirVec.x * dirVec.x + dirVec.y * dirVec.y)
    if dl > 1e-4 then
      pinStart = {
        x = pos.x,
        y = pos.y,
        prevX = pos.x - (dirVec.x / dl) * 5.0,
        prevY = pos.y - (dirVec.y / dl) * 5.0,
      }
    end
  end
  local skill = cmdMod.customSkill(st, cfg, trackMod, s)
  local qssLat = 9.81 * cmdMod.CUSTOM_BASE_GRIP * skill
  local tCap = cmdMod.CUSTOM_THROTTLE_MIN + (1.0 - cmdMod.CUSTOM_THROTTLE_MIN) * ((skill - cmdMod.CUSTOM_SKILL_MIN) / (cmdMod.CUSTOM_SKILL_MAX - cmdMod.CUSTOM_SKILL_MIN))
  local rl = (src ~= 'sample' and #rlIds >= 2) and raceline.solve(rlIds, nodes, pos, {
    carWidth = carW,
    safetyMargin = st.lineMargin,
    entrySpeed = speed,
    pinStart = pinStart,
    qssProfile = { lat = qssLat, brk = qssLat * 0.90, acc = math.min(qssLat * 0.65, 7.5) * tCap, top = cap or 55.0 },
    centerlineOnly = not st.racingLine,
    groundZ = function(gx, gy, fz) return pathMod.groundZ(a, gx, gy, fz) end,
  }) or nil
  local pts = rl and rl.points
  if not (pts and #pts >= 2) then
    pts = {}
    for i = 1, #rlIds do
      local nd = nodes[rlIds[i]]
      if nd and nd.pos then
        pts[#pts + 1] = { x = nd.pos.x, y = nd.pos.y, z = nd.pos.z or pos.z, k = 0, r = nd.radius or 3.5 }
      end
    end
    for i = 2, #pts - 1 do
      local ax, ay = pts[i].x - pts[i - 1].x, pts[i].y - pts[i - 1].y
      local bx, by = pts[i + 1].x - pts[i].x, pts[i + 1].y - pts[i].y
      local cx, cy = pts[i + 1].x - pts[i - 1].x, pts[i + 1].y - pts[i - 1].y
      local den = math.sqrt((ax * ax + ay * ay) * (bx * bx + by * by) * (cx * cx + cy * cy))
      pts[i].k = den > 1e-6 and (-2.0 * (ax * by - ay * bx) / den) or 0
    end
    if #pts >= 3 then pts[1].k, pts[#pts].k = pts[2].k, pts[#pts - 1].k end
  end
  if #pts < 2 then return end

  local flat = {}
  for i = 1, #pts do
    local pt = pts[i]
    local rL = pt.rL or pt.r or 3.5
    local rR = pt.rR or pt.r or 3.5
    flat[#flat + 1] = string.format('%.2f,%.2f,%.2f,%.5f,%.2f,%.2f', pt.x, pt.y, pt.z, pt.k or 0, rL, rR)
  end
  local launchCmd = ''
  if st.ext.pendingLineLaunch then
    local lp = st.ext.pendingLineLaunch
    st.ext.pendingLineLaunch = nil
    if lp.maxSpeed then
      launchCmd = string.format('; earthRallyDriver.launchAtTargetSpeed(%.2f, %.2f)', lp.scale or cfg.RESPAWN_SPEED_SCALE, lp.maxSpeed)
    else
      launchCmd = string.format('; earthRallyDriver.launchAtTargetSpeed(%.2f)', lp.scale or cfg.RESPAWN_SPEED_SCALE)
    end
  end
  cmdMod.command(obj, cmdMod.buildCustomDriverCommand(cfg, st, flat, skill, cap, launchCmd, tailK, paceScale))
  st.rlCommitted, st.rlCommittedEndS, st.rlForceStart = nil, nil, false
  st.ext.lastReplanS = s
  if st.ext.telemetryActive and a.toGeo then
    local function r5(v) return math.floor(v * 100000 + 0.5) / 100000 end
    local function r2(v) return math.floor(v * 100 + 0.5) / 100 end
    local function r1(v) return math.floor(v * 10 + 0.5) / 10 end
    local function r4(v) return math.floor(v * 10000 + 0.5) / 10000 end
    local tNodes, tLine = {}, {}
    for i = 1, #rlIds do
      local nd = nodes[rlIds[i]]
      if nd and nd.pos then
        local nLat, nLon = a.toGeo(nd.pos.x, nd.pos.y, nd.pos.z or pos.z)
        if nLat then
          tNodes[#tNodes + 1] = { lat = r5(nLat), lon = r5(nLon), z = r1(nd.pos.z or pos.z), r = r2(nd.radius or 3.5) }
        end
      end
    end
    for i = 1, #pts do
      local pt = pts[i]
      local pLat, pLon = a.toGeo(pt.x, pt.y, pt.z or pos.z)
      if pLat then
        tLine[#tLine + 1] = {
          lat = r5(pLat), lon = r5(pLon), z = r1(pt.z or pos.z),
          k = r4(pt.k or 0), rL = r2(pt.rL or pt.r or 3.5), rR = r2(pt.rR or pt.r or 3.5),
        }
      end
    end
    st.ext.lastTrace = { seq = st.replanSeq + 1, s = r1(s), src = src, nodes = tNodes, line = tLine }
  end
end

local function updateStockRacingLine(cfg, trackMod, pathMod, st, a, obj, nodes, rlIds, s, pos, speed, endS)
  local carW = vehicleWidth(obj)
  local startLead = math.max(15, (speed or 0) * 0.45)
  local atFinish = endS and endS >= st.track.total - 20
  local extending = (not st.rlForceStart) and st.rlCommitted and #st.rlCommitted >= 2 and st.rlCommittedEndS and st.rlCommittedEndS > s + startLead
  local rlAppendPts, rlDoRestart = nil, false
  if extending then
    local tail = st.rlCommitted[#st.rlCommitted]
    local prevTail = st.rlCommitted[#st.rlCommitted - 1]
    local rl = raceline.solve(rlIds, nodes, pos, {
      carWidth = carW,
      safetyMargin = st.lineMargin,
      entrySpeed = speed,
      pinStart = { x = tail.x, y = tail.y, prevX = prevTail.x, prevY = prevTail.y },
      groundZ = function(gx, gy, fz) return pathMod.groundZ(a, gx, gy, fz) end,
    })
    if rl and rl.points and #rl.points >= 2 then
      local minSafeRunway = math.max(180, (speed or 0) * 5)
      local commitCut
      if atFinish then
        commitCut = rl.totalLen
      elseif st.rlCommittedEndS - s < minSafeRunway then
        commitCut = math.max(rl.totalLen - 35, 30)
      elseif rl.totalLen >= cfg.RL_RESERVE_M + 30 then
        commitCut = rl.totalLen - cfg.RL_RESERVE_M
      else
        commitCut = 0
      end
      local tx, ty = trackMod.normalize(tail.x - prevTail.x, tail.y - prevTail.y)
      local app = {}
      local firstOk = false
      for i = 2, #rl.points do
        local pt = rl.points[i]
        if pt.s >= 3.0 and pt.s <= commitCut then
          -- Never append a station behind the committed tail (guards against backward zig-zag seams).
          if not firstOk and tx then
            local fwd = (pt.x - tail.x) * tx + (pt.y - tail.y) * ty
            if fwd <= 2.0 then
              pt = nil
            else
              firstOk = true
            end
          end
          if pt then
            local entry = { x = pt.x, y = pt.y, z = pt.z, r = pt.r, s = st.rlCommittedEndS + pt.s }
            st.rlCommitted[#st.rlCommitted + 1] = entry
            app[#app + 1] = entry
          end
        end
      end
      if #app >= 1 then
        rlAppendPts = app
        st.rlCommittedEndS = st.rlCommitted[#st.rlCommitted].s
        st.rlAppends = st.rlAppends + 1
      end
    end
  else
    local rl = raceline.solve(rlIds, nodes, pos, {
      carWidth = carW,
      safetyMargin = st.lineMargin,
      entrySpeed = speed,
      groundZ = function(gx, gy, fz) return pathMod.groundZ(a, gx, gy, fz) end,
    })
    if rl and rl.points and #rl.points >= 4 then
      local commitCut = atFinish and rl.totalLen
        or math.max(rl.totalLen - cfg.RL_RESERVE_M, startLead + 80)
      local fresh = {}
      for i = 1, #rl.points do
        local pt = rl.points[i]
        if pt.s >= startLead and pt.s <= commitCut then
          fresh[#fresh + 1] = { x = pt.x, y = pt.y, z = pt.z, r = pt.r, s = s + pt.s }
        end
      end
      if #fresh >= 3 then
        st.rlCommitted = fresh
        st.rlCommittedEndS = fresh[#fresh].s
        st.rlForceStart = false
        rlDoRestart = true
        st.rlRestarts = st.rlRestarts + 1
      else
        st.rlCommitted, st.rlCommittedEndS = nil, nil
      end
    else
      st.rlCommitted, st.rlCommittedEndS = nil, nil
    end
  end
  -- Prune old committed stations well behind the car so the table stays compact.
  if st.rlCommitted then
    while #st.rlCommitted > 6 and st.rlCommitted[1].s < s - 20 do
      table.remove(st.rlCommitted, 1)
    end
  end
  return rlAppendPts, rlDoRestart
end

-- Send the AI a chain of road nodes along the route, so it plans a whole stretch instead of one target.
-- Prefers BeamNG's map.getPath (Dijkstra on the main road, immune to dead-end turnouts), falls back to
-- connected edge walking and then route sampling when the rival is off the graph.
function M.steer(cfg, trackMod, cmdMod, pathMod, st, a, obj, s, pos, speed, cap, playerSpeed, paceScale)
  local needReplan, stalled = shouldReplan(cfg, trackMod, st, obj, s, speed)
  local src, nodeCount = 'keep', 0
  local rlAppendPts, rlDoRestart = nil, false
  if needReplan then
    local mp = rawget(_G, 'map')
    if not (mp and mp.getMap and mp.findClosestRoad) then return end
    local nodes = mp.getMap().nodes
    local dx, dy = trackMod.direction(a, st.track, s)
    local rawIds, chain, endS, fullIds = pathMod.pathGraph(cfg, trackMod, st, a, nodes, mp, s, pos, dx, dy, speed)
    if rawIds then
      src = 'getPath'
    else
      rawIds, chain, endS, fullIds = pathMod.walkGraph(cfg, trackMod, st, a, nodes, mp, s, pos, dx, dy, speed)
      if rawIds then src = 'walk' end
    end
    if not rawIds then
      src = 'sample'
      rawIds, chain, endS = pathMod.sampleGraph(cfg, trackMod, a, nodes, mp, st.track, s, pos, dx, dy)
    end
    nodeCount = #chain
    if #chain == 0 then
      if st.customDriver then
        st.ext.emptyChainCount = (st.ext.emptyChainCount or 0) + 1
        local shouldStop = (st.planEnd and (st.planEnd - s) < 40) or ((not st.planEnd) and st.ext.emptyChainCount >= 3)
        if shouldStop then
          st.planEnd = nil
          cmdMod.command(obj, "if earthRallyDriver then earthRallyDriver.setActive(false) end; ai.setMode('stop')")
        end
        st.driveTimer = cfg.DRIVE_INTERVAL_S * 0.5
      end
      if cfg.DEBUG_LOG and st.logging and log then
        log('I', 'earthRally', string.format(
          'rival: gap=%+.0f pSpd=%.1f rSpd=%.1f cap=%s runway=0 nodes=0 src=%s replan=fail',
          st.gap or 0, playerSpeed or 0, speed or 0, cap and string.format('%.1f', cap) or 'off', src))
      end
      return
    end
    st.ext.emptyChainCount = 0
    local regressiveCustom = st.customDriver and not stalled and st.planEnd and st.planEnd > s + 40
      and endS and endS < st.planEnd - 15
    if regressiveCustom then
      needReplan = false
    else
      if not stalled and st.lastTail and rawIds[#rawIds] == st.lastTail then
        needReplan = false
      end
      if stalled then st.rlForceStart = true end
      st.planEnd = endS
      st.lastRawIds = rawIds
      st.lastChain = table.concat(chain, ',')
      st.lastTail = rawIds[#rawIds]
      local rlIds = fullIds or rawIds
      if st.customDriver then
        if needReplan then
          local tailK = trackMod.tailCurvature(st.track, endS)
          solveAndSendCustomDriver(cfg, cmdMod, pathMod, st, a, obj, nodes, rlIds, src, s, pos, speed, cap, tailK, paceScale)
        end
      elseif st.racingLine and src ~= 'sample' and #rlIds >= 2 then
        rlAppendPts, rlDoRestart = updateStockRacingLine(cfg, trackMod, pathMod, st, a, obj, nodes, rlIds, s, pos, speed, endS)
      elseif not st.racingLine then
        st.rlCommitted, st.rlCommittedEndS, st.rlForceStart = nil, nil, false
      end
    end
  elseif st.lastRawIds and #st.lastRawIds > 2 then
    local mp = rawget(_G, 'map')
    local nodes = mp and mp.getMap and mp.getMap().nodes
    pathMod.trimChainPrefix(cfg, trackMod, st, a, nodes, s, speed)
    if st.rlCommitted then
      while #st.rlCommitted > 6 and st.rlCommitted[1].s < s - 20 do
        table.remove(st.rlCommitted, 1)
      end
    end
  end
  if not st.lastChain then return end
  if st.customDriver then
    local effRunway = (st.planEnd or s) - s
    if needReplan then
      st.replanSeq = st.replanSeq + 1
      st.lastDiag = { runway = effRunway, tailV = trackMod.tailSpeed(cfg, st.track, st.planEnd or s), src = src, replanSeq = st.replanSeq,
        rlAppends = st.rlAppends, rlRestarts = st.rlRestarts, mapSwaps = st.mapSwaps }
      st.lastSpeedCap = cap
    else
      cmdMod.command(obj, 'if earthRallyDriver then earthRallyDriver.heartbeat() end')
      if st.lastDiag then
        st.lastDiag.runway = effRunway
      else
        st.lastDiag = { runway = effRunway, tailV = trackMod.tailSpeed(cfg, st.track, st.planEnd or s), src = src, replanSeq = st.replanSeq,
          rlAppends = st.rlAppends, rlRestarts = st.rlRestarts, mapSwaps = st.mapSwaps }
      end
    end
    return
  end
  local tailV = trackMod.tailSpeed(cfg, st.track, st.planEnd or s)
  local effRunway = ((st.racingLine and st.rlCommittedEndS) or st.planEnd or s) - s
  if needReplan then
    st.replanSeq = st.replanSeq + 1
    st.lastDiag = { runway = effRunway, tailV = tailV, src = src, replanSeq = st.replanSeq,
      rlAppends = st.rlAppends, rlRestarts = st.rlRestarts, mapSwaps = st.mapSwaps }
  elseif st.lastDiag then
    st.lastDiag.runway = effRunway
    st.lastDiag.tailV = tailV
    st.lastDiag.rlAppends = st.rlAppends
    st.lastDiag.rlRestarts = st.rlRestarts
    st.lastDiag.mapSwaps = st.mapSwaps
  else
    st.lastDiag = { runway = effRunway, tailV = tailV, src = src, replanSeq = st.replanSeq,
      rlAppends = st.rlAppends, rlRestarts = st.rlRestarts, mapSwaps = st.mapSwaps }
  end
  if cfg.DEBUG_LOG and st.logging and log then
    log('I', 'earthRally', string.format(
      'rival: gap=%+.0f pSpd=%.1f rSpd=%.1f cap=%s tailV=%.0f runway=%.0f nodes=%d src=%s replan=%s rl=%s app=%d rst=%d swap=%d',
      st.gap or 0, playerSpeed or 0, speed or 0, cap and string.format('%.1f', cap) or 'off',
      tailV, effRunway, nodeCount, src, tostring(needReplan), tostring(st.rlCommitted ~= nil), st.rlAppends, st.rlRestarts, st.mapSwaps))
  end
  if needReplan then st.lastSpeedCap = cap end
  local targetSpeed = cap or cfg.UNLIMITED_SPEED
  local rbMode = st.rubberBand and 'rubberBand' or 'off'
  local effAgg = st.rubberBand and cmdMod.effectiveAggression(cfg, st)
    or trackMod.scheduledAggression(cfg, cmdMod.effectiveAggression(cfg, st), trackMod.curvatureAhead(st.track, s, speed), st.aggStraightBonus)
  local paramsArg = cmdMod.paramsSnippet(st) .. cmdMod.speedProfileSnippet(cfg, st)
  local dbgArg = st.debugDraw ~= 'off' and (cmdMod.debugDrawSnippet(st.debugDraw) .. '; ') or ''
  if st.racingLine and st.rlCommitted and #st.rlCommitted >= 3 then
    local startLead = math.max(15, (speed or 0) * 0.45)
    local restartSlice = {}
    for i = 1, #st.rlCommitted do
      if st.rlCommitted[i].s >= s + startLead or (#st.rlCommitted - i < 3) then
        restartSlice[#restartSlice + 1] = st.rlCommitted[i]
      end
    end
    if #restartSlice >= 3 then
      local fullStr = cmdMod.packRacingLinePts(restartSlice)
      local appStr = rlAppendPts and cmdMod.packRacingLinePts(rlAppendPts) or ''
      cmdMod.command(obj, cmdMod.buildRacingLineCommand(st, rlDoRestart, appStr, fullStr, effAgg, targetSpeed, rbMode, paramsArg, dbgArg))
      return
    end
  end
  cmdMod.command(obj, cmdMod.buildStockDriveCommand(st, needReplan, tailV, effAgg, targetSpeed, rbMode, paramsArg, dbgArg))
end

return M
