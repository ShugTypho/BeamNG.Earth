local M = {}

function M.hold(st, cmdMod, obj, holdSpeed)
  st.holding = true
  st.ext.pendingLineLaunch = nil
  if st.customDriver then
    -- Keep earthRallyDriver active so the car stays on the road while slowing to holdSpeed (50 km/h ahead, 0 on finish/edge).
    local cap = tonumber(holdSpeed) or 0.0
    st.lastSpeedCap = cap
    cmdMod.command(obj, string.format('if earthRallyDriver then earthRallyDriver.setParams({speedCap=%.2f}); earthRallyDriver.heartbeat() end', cap))
  else
    st.planEnd, st.lastChain, st.lastRawIds, st.lastTail = nil, nil, nil, nil
    st.rlCommitted, st.rlCommittedEndS, st.rlForceStart, st.lastSpeedCap = nil, nil, false, nil
    cmdMod.command(obj, "ai.setMode('stop')")
  end
end

function M.tickHold(cfg, st, cmdMod, obj, stepReal)
  if not st.customDriver then return end
  st.driveTimer = st.driveTimer + stepReal
  if st.driveTimer >= cfg.DRIVE_INTERVAL_S then
    st.driveTimer = 0
    cmdMod.command(obj, 'if earthRallyDriver then earthRallyDriver.heartbeat() end')
  end
end

-- Put the vehicle back on the route at targetS, upright and moving at launchSpeed, with skipped
-- checkpoints counted as passed. Used when far behind, stuck or flipped. Returns true on success.
function M.respawn(cfg, trackMod, cmdMod, st, a, obj, targetS, speed, runTime, behindPlayer, isReposition)
  local s = math.max(0, math.min(st.track.total, targetS))
  local pt = trackMod.pointAt(st.track, s)
  local x, y = a.toGame(pt.lat, pt.lon, 0)
  local dx, dy = trackMod.direction(a, st.track, s)
  local teleporter = rawget(_G, 'spawn')
  if not (x and dx and teleporter and teleporter.safeTeleport) then return false end
  local ground, kind
  if a.groundHeight then ground, kind = a.groundHeight(x, y) end
  if not (type(ground) == 'number' and ground == ground and math.abs(ground) < math.huge) then return false end
  if kind and kind ~= 'terrain' then return false end
  local ok = pcall(teleporter.safeTeleport, obj, vec3(x, y, ground + 1),
    quatFromDir(vec3(dx, dy, 0), vec3(0, 0, 1)), nil, nil, false, nil, true)
  if not ok then return false end
  -- Launch once the reset has settled, alongside the first steer command.
  -- Clean behind-bubble reposition launches at the rival's own raceline speed (no playerSpeed cap);
  -- crash recovery uses the conservative RESPAWN_SPEED_SCALE.
  if st.customDriver then
    st.kick = nil
    local scale = isReposition and (cfg.REPOSITION_SPEED_SCALE or 0.85) or cfg.RESPAWN_SPEED_SCALE
    st.ext.pendingLineLaunch = {
      scale = scale,
      maxSpeed = (behindPlayer and not isReposition) and math.max(12, (tonumber(speed) or 0) + 5) or nil,
    }
  else
    local launchV = st.owned and math.min(cfg.RESPAWN_MAX_SPEED, math.max(0, tonumber(speed) or 0)) or 0
    st.kick = launchV > 1 and { x = dx * launchV, y = dy * launchV, speed = launchV } or nil
    st.ext.pendingLineLaunch = nil
  end
  st.prev, st.planEnd, st.lastChain, st.lastRawIds, st.lastTail = nil, nil, nil, nil, nil
  st.rlCommitted, st.rlCommittedEndS, st.rlForceStart, st.lastSpeedCap, st.assisted, st.holding = nil, nil, false, nil, true, false
  st.driveTimer, st.speedTimer, st.respawnWait, st.grace, st.stuckT, st.flipT = 0, 0, cfg.RESPAWN_SETTLE_S, cfg.GRACE_S, 0, 0
  if st.customDriver then
    cmdMod.command(obj, 'if earthRallyDriver then earthRallyDriver.setActive(false) end')
  end
  if st.owned then
    while st.cps[st.nextCp] and st.cpS[st.nextCp] <= s do
      st.splits[st.nextCp] = runTime
      st.nextCp = st.nextCp + 1
    end
    if not st.cps[st.nextCp] then
      st.finishTime, st.state = runTime, 'finished'
      M.hold(st, cmdMod, obj)
    end
  end
  return true
end

function M.stuckOrFlipped(cfg, st, obj, dtSim)
  local vel = obj.getVelocity and obj:getVelocity()
  local up = obj.getDirectionVectorUp and obj:getDirectionVectorUp()
  local speed = vel and math.sqrt(vel.x ^ 2 + vel.y ^ 2 + vel.z ^ 2) or math.huge
  st.grace = math.max(0, st.grace - dtSim)
  if st.grace > 0 then return false end
  st.stuckT = speed < cfg.STUCK_SPEED and st.stuckT + dtSim or 0
  st.flipT = (up and up.z < cfg.FLIP_UP) and st.flipT + dtSim or 0
  return st.stuckT >= cfg.STUCK_S or st.flipT >= cfg.FLIP_S
end

-- The rival's vehicle VM received a new mapmgr.mapData (stock AI drops currentRoute on map swap):
-- re-send the trimmed path on the next frame instead of waiting up to 1 s for the heartbeat.
-- Custom AI tracks raw world (x, y, z) coordinates from setPath, so non-rebase map swaps don't need a replan.
function M.onMapUpdate(cfg, st, vehId)
  if st.id and vehId == st.id and st.state == 'racing' and not st.holding and st.respawnWait <= 0 then
    st.mapSwaps = st.mapSwaps + 1
    if not st.customDriver then
      st.driveTimer = cfg.DRIVE_INTERVAL_S
    end
  end
end

-- Vehicle Lua reported that our cached chain references nodes missing from its already-synced graph.
-- Rate-limited to 0.5 s so a transient map swap can never trigger an every-frame replan loop.
function M.requestReplan(cfg, st, vehId)
  if vehId and st.id and vehId ~= st.id then return end
  if st.staleCooldown > 0 then return end
  st.staleCooldown = 0.5
  st.planEnd, st.lastChain, st.lastRawIds, st.lastTail = nil, nil, nil, nil
  st.rlCommitted, st.rlCommittedEndS, st.rlForceStart = nil, nil, true
  st.ext.lastReplanS = nil
  if st.state == 'racing' and not st.holding and st.respawnWait <= 0 then
    st.driveTimer = cfg.DRIVE_INTERVAL_S
  end
end

-- The graph was replaced by a rebase or a streamed navgraph reload. On rebase, always replan;
-- on streamed graph updates, only replan if the current path's tail node was actually removed
-- (otherwise let the vehicle-Lua heartbeat re-bind the existing chain without mid-corner restarts).
function M.onRebasing(st, cmdMod)
  st.prev, st.planEnd, st.lastChain, st.lastRawIds, st.lastTail = nil, nil, nil, nil, nil
  st.rlCommitted, st.rlCommittedEndS, st.rlForceStart, st.lastSpeedCap = nil, nil, true, nil
  st.ext.emptyChainCount = 0
  st.ext.lastReplanS = nil
  st.ext.pendingLineLaunch = nil
  if st.customDriver and not st.wasRebasing then
    local obj = cmdMod.object(st.id)
    if obj then
      cmdMod.command(obj, 'if earthRallyDriver then earthRallyDriver.setObstacles(nil); earthRallyDriver.setActive(false) end')
    end
  end
  st.wasRebasing = true
end

function M.rebased(cfg, st, cmdMod)
  st.prev, st.planEnd, st.lastChain, st.lastRawIds, st.lastTail = nil, nil, nil, nil, nil
  st.rlCommitted, st.rlCommittedEndS, st.rlForceStart, st.lastSpeedCap = nil, nil, true, nil
  st.ext.emptyChainCount = 0
  st.ext.lastReplanS = nil
  st.ext.pendingLineLaunch = nil
  st.wasRebasing = false
  local obj = cmdMod.object(st.id)
  if obj then
    if st.customDriver then
      cmdMod.command(obj, 'if earthRallyDriver then earthRallyDriver.setObstacles(nil); earthRallyDriver.setActive(false) end')
    elseif st.racingLine then
      cmdMod.command(obj, cmdMod.RL_RELEASE_CMD)
    end
  end
  if st.state == 'racing' and not st.holding and st.respawnWait <= 0 then
    st.driveTimer = cfg.DRIVE_INTERVAL_S
  end
end

function M.graphChanged(st)
  -- Custom AI tracks raw world (x, y, z) coordinates from setPath, so non-rebase tile reloads
  -- never invalidate the active path (rebases still clear everything in onRebasing/rebased).
  if st.customDriver then return end
  local mp = rawget(_G, 'map')
  local nodes = mp and mp.getMap and mp.getMap().nodes
  if not (st.lastTail and nodes and nodes[st.lastTail]) then
    st.planEnd, st.lastChain, st.lastRawIds, st.lastTail = nil, nil, nil, nil
  end
end

return M
