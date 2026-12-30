local raceline = require('earthRally/raceline')

local M = {}

M.CUSTOM_BASE_GRIP = 0.95
M.CUSTOM_SKILL_MIN = 0.60
M.CUSTOM_SKILL_MAX = 1.00
M.CUSTOM_THROTTLE_MIN = 0.75

M.PARAM_LIMITS = {
  turnForceCoef = { 0, 5 },
  edgeDist = { -2, 2 },
  awarenessForceCoef = { 0, 2 },
  lookAheadKv = { 0.3, 1.0 },
  staticFrictionCoefMult = { 0.75, 1.5 },
  lineMargin = { raceline.MARGIN_MIN, raceline.MARGIN_MAX },
  aggStraightBonus = { 0.1, 0.9 },
}

M.DEBUG_MODES = { off = true, trajectory = true, speeds = true }

-- Release the vehicle-side mapmgr.setMap hold (used on rebase, Racing line Off, respawn, or despawn)
-- and flush any deferred navgraph swap so stock mapmgr state stays completely clean.
M.RL_RELEASE_CMD =
  "_earthRallyRLHold=false; "
  .. "local md=mapmgr and mapmgr.mapData; "
  .. "if md and _earthRallyRLMap==md and _earthRallyRLIds then "
  .. "for i=1,#_earthRallyRLIds do local nid=_earthRallyRLIds[i]; md.graph[nid]=nil; md.positions[nid]=nil; md.radius[nid]=nil end; "
  .. "_earthRallyRLIds=nil; _earthRallyRLMap=nil; _earthRallyRLTailId=nil end; "
  .. "if _earthRallyDeferredSerial and _earthRallyOrigSetMap then "
  .. "local s=_earthRallyDeferredSerial; _earthRallyDeferredSerial=nil; _earthRallyOrigSetMap(s) "
  .. "elseif mapmgr and mapmgr.requestMap then mapmgr.requestMap() end"

M.RL_RESTORE_CMD =
  M.RL_RELEASE_CMD
  .. "; if _earthRallyOrigSetMap and mapmgr then mapmgr.setMap=_earthRallyOrigSetMap; _earthRallyOrigSetMap=nil end"

function M.bridge()
  local b = rawget(_G, 'core_vehicleBridge')
  return b and b.executeAction and b or nil
end

function M.object(id)
  local find = rawget(_G, 'getObjectByID')
  return id and find and find(id) or nil
end

function M.freeze(obj, value)
  local b = M.bridge()
  if not b then return false, 'Vehicle freeze control is unavailable.' end
  local ok, result = pcall(b.executeAction, obj, 'setFreeze', value)
  if not ok then return false, tostring(result) end
  if result == false then return false, 'The rival could not be ' .. (value and 'held.' or 'released.') end
  return true
end

function M.command(obj, text)
  pcall(obj.queueLuaCommand, obj, text)
end

function M.speedSnippet(cfg, cap)
  return string.format("ai.setSpeedMode('limit'); ai.setSpeed(%.2f)", cap or cfg.UNLIMITED_SPEED)
end

function M.debugDrawSnippet(mode)
  return string.format("if ai.setVehicleDebugMode then ai.setVehicleDebugMode({debugMode='%s'}) end", mode)
end

function M.effectiveAggression(cfg, st)
  return math.max(cfg.AGGRESSION_MIN, math.min(cfg.AGGRESSION_MAX, st.aggression + (st.aggressionOffset or 0)))
end

-- Custom AI difficulty skill in [0.60, 1.00]: spreads multi-rival packs downward from the
-- chosen difficulty and applies always-on proximity rubberband modulation for owned rivals.
function M.customSkill(st, cfg, trackMod, s)
  local base = math.max(M.CUSTOM_SKILL_MIN, math.min(M.CUSTOM_SKILL_MAX, st.aggression))
  local spread = 0
  if (st.ext.packSize or 1) > 1 and (st.ext.packSlot or 1) > 1 then
    spread = -((st.ext.packSlot - 1) * (0.12 / (st.ext.packSize - 1)))
  end
  local skill = math.max(M.CUSTOM_SKILL_MIN, math.min(M.CUSTOM_SKILL_MAX, base + spread))
  if st.owned and cfg and trackMod and st.gap ~= nil then
    local nearFinish = st.track and s and (st.track.total - s) < (cfg.FINISH_EXEMPT_M or 200)
    skill = trackMod.rubberBandSkill(cfg, skill, st.gap, st.ext.packSlot, nearFinish)
  end
  return skill
end

function M.paramsSnippet(st)
  if not st.aiParams then return '' end
  if st.racingLine then
    return string.format(
      'if ai.setParameters then ai.setParameters({edgeDist=%.2f, turnForceCoef=0, springForceIntegratorDispLim=0, awarenessForceCoef=%.2f, lookAheadKv=%.2f, staticFrictionCoefMult=%.2f}) end; ',
      st.params.edgeDist, st.params.awarenessForceCoef, st.params.lookAheadKv, st.params.staticFrictionCoefMult)
  end
  return string.format(
    'if ai.setParameters then ai.setParameters({edgeDist=%.2f, turnForceCoef=%.2f, springForceIntegratorDispLim=0.1, awarenessForceCoef=%.2f, lookAheadKv=%.2f, staticFrictionCoefMult=%.2f}) end; ',
    st.params.edgeDist, st.params.turnForceCoef, st.params.awarenessForceCoef, st.params.lookAheadKv, st.params.staticFrictionCoefMult)
end

function M.speedProfileSnippet(cfg, st)
  if not st.aiParams or not cfg.SPEED_PROFILE then return '' end
  return string.format("if ai.setSpeedProfileMode then ai.setSpeedProfileMode('%s') end; ", cfg.SPEED_PROFILE)
end

function M.pedalAssistCmd(enable)
  if enable then
    return "if extensions and extensions.load then extensions.load('earthRallyAssist') end"
  end
  return "if extensions and extensions.unload then extensions.unload('earthRallyAssist') end"
end

function M.customDriverCmd(enable)
  if enable then
    return "if extensions and extensions.load then extensions.load('earthRallyDriver') end"
  end
  return "if earthRallyDriver and earthRallyDriver.setActive then earthRallyDriver.setActive(false) end; "
    .. "if extensions and extensions.unload then extensions.unload('earthRallyDriver') end"
end

function M.applySpeed(cfg, st, obj, cap, paceScale, boostAccel)
  if st.customDriver then
    local ps = paceScale or 1.0
    local ba = boostAccel or 0.0
    local psChanged = (st.lastPaceScale == nil and ps < 0.995)
      or (st.lastPaceScale ~= nil and math.abs(ps - st.lastPaceScale) >= 0.02)
    local baChanged = (st.lastBoostAccel == nil and ba > 0.1)
      or (st.lastBoostAccel ~= nil and math.abs(ba - st.lastBoostAccel) >= 0.2)
    local capChanged = (cap == nil) ~= (st.lastSpeedCap == nil)
      or (cap and st.lastSpeedCap and math.abs(cap - st.lastSpeedCap) >= 0.5)
    if not (psChanged or baChanged or capChanged) then return end
    st.lastPaceScale = ps < 0.995 and ps or nil
    st.lastBoostAccel = ba > 0.1 and ba or nil
    st.lastSpeedCap = cap
    M.command(obj, string.format('if earthRallyDriver then earthRallyDriver.setParams({paceScale=%.3f, boostAccel=%.2f, speedCap=%.2f}) end',
      ps, ba, cap or cfg.UNLIMITED_SPEED))
    return
  end
  local changed = (cap == nil) ~= (st.lastSpeedCap == nil)
    or (cap and st.lastSpeedCap and math.abs(cap - st.lastSpeedCap) >= 0.5)
  if not changed then return end
  st.lastSpeedCap = cap
  M.command(obj, M.speedSnippet(cfg, cap))
end

function M.applyAggression(cfg, trackMod, st, obj, s, speed)
  if st.rubberBand and not st.customDriver then return end
  local target = st.customDriver and M.customSkill(st, cfg, trackMod, s)
    or trackMod.scheduledAggression(cfg, M.effectiveAggression(cfg, st), trackMod.curvatureAhead(st.track, s, speed), st.aggStraightBonus)
  if st.lastSentAgg and math.abs(target - st.lastSentAgg) < 0.02 then return end
  st.lastSentAgg = target
  if st.customDriver then
    M.command(obj, string.format('if earthRallyDriver then earthRallyDriver.setParams({aggression=%.2f}) end', target))
  else
    M.command(obj, string.format('ai.setAggression(%.2f)', target))
  end
end

function M.applyAwareness(cfg, trackMod, st, obj, s, speed, here, nearby)
  if not st.avoidCars then return end
  if st.customDriver then return end
  local baseAware = st.aiParams and st.params.awarenessForceCoef or 0.25
  local sideState = trackMod.computeSideState(st.track, s, here, nearby, st.id)
  local target = trackMod.dynamicAwareness(cfg, baseAware, speed, sideState)
  if st.lastSentAware and math.abs(target - st.lastSentAware) < 0.02 then return end
  st.lastSentAware = target
  M.command(obj, string.format('if ai.setParameters then ai.setParameters({awarenessForceCoef=%.2f}) end', target))
end

function M.applyCustomObstacles(st, a, obj, nearby)
  if not (st.customDriver and st.avoidCars) then return end
  if not (nearby and #nearby > 0) then
    M.command(obj, 'if earthRallyDriver then earthRallyDriver.setObstacles(nil) end')
    return
  end
  local find = rawget(_G, 'getObjectByID')
  local flat = {}
  for i = 1, #nearby do
    local o = nearby[i]
    if o and o.id ~= st.id and o.lat and o.lon then
      local ox, oy = a.toGame(o.lat, o.lon, 0)
      if ox then
        local vx, vy = o.vx or 0, o.vy or 0
        if o.id and o.id > 0 and find then
          local oVeh = find(o.id)
          local oVel = oVeh and oVeh.getVelocity and oVeh:getVelocity()
          if oVel then vx, vy = oVel.x or 0, oVel.y or 0 end
        end
        flat[#flat + 1] = string.format('%.2f,%.2f,%.2f,%.2f', ox, oy, vx, vy)
      end
    end
  end
  if #flat > 0 then
    M.command(obj, 'if earthRallyDriver then earthRallyDriver.setObstacles({' .. table.concat(flat, ',') .. '}) end')
  else
    M.command(obj, 'if earthRallyDriver then earthRallyDriver.setObstacles(nil) end')
  end
end

function M.packRacingLinePts(list)
  local flat = {}
  for i = 1, #list do
    local pt = list[i]
    flat[#flat + 1] = string.format('%.2f,%.2f,%.2f,%.2f', pt.x, pt.y, pt.z, pt.r)
  end
  return table.concat(flat, ',')
end

function M.buildCustomDriverCommand(cfg, st, flat, skill, cap, launchCmd, tailK, paceScale)
  return string.format(
    "if not earthRallyDriver and extensions and extensions.load then extensions.load('earthRallyDriver') end; "
      .. "if earthRallyDriver then "
      .. "earthRallyDriver.setParams({aggression=%.2f, speedCap=%.2f, paceScale=%.3f, avoidCars=%s, debugDraw='%s'}); "
      .. "earthRallyDriver.setTelemetry(%s); "
      .. "earthRallyDriver.setPath({%s}, %.5f); "
      .. "earthRallyDriver.setActive(true)%s end",
    skill, cap or cfg.UNLIMITED_SPEED, paceScale or 1.0, st.avoidCars and 'true' or 'false', st.debugDraw,
    st.ext.telemetryActive and 'true' or 'false', table.concat(flat, ','), tailK or 0, launchCmd)
end

function M.buildRacingLineCommand(st, rlDoRestart, appStr, fullStr, effAgg, targetSpeed, rbMode, paramsArg, dbgArg)
  return string.format(
    "if not _earthRallyOrigSetMap and mapmgr and mapmgr.setMap then "
      .. "_earthRallyOrigSetMap=mapmgr.setMap; "
      .. "mapmgr.setMap=function(serial) "
      .. "if _earthRallyRLHold and mapmgr.mapData and mapmgr.mapData.graph then _earthRallyDeferredSerial=serial; return end; "
      .. "_earthRallyDeferredSerial=nil; return _earthRallyOrigSetMap(serial) end end; "
      .. "local md=mapmgr and mapmgr.mapData; "
      .. "if not (md and md.graph) then _earthRallyRLHold=false; if mapmgr and mapmgr.requestMap then mapmgr.requestMap() end "
      .. "elseif (not %s) and ai.mode=='manual' and _earthRallyMap==md and _earthRallyRLMap==md and _earthRallyRLTailId then "
      .. "_earthRallyRLHold=true; "
      .. "local apts={%s}; if #apts>=4 then "
      .. "_earthRallyRLSeq=(_earthRallyRLSeq or 0)+1; local pfx='__erl'.._earthRallyRLSeq..'_'; "
      .. "local suf={_earthRallyRLTailId}; local prevId,prevP,prevR=_earthRallyRLTailId,_earthRallyRLTailPos,_earthRallyRLTailRad; "
      .. "for i=1,#apts,4 do local k=(i+3)/4; local nid=pfx..k; "
      .. "local p=vec3(apts[i],apts[i+1],apts[i+2]); local r=apts[i+3]; "
      .. "md:setPointPositionRadius(nid,p,r); "
      .. "local d=p:distance(prevP); if d<0.1 then d=0.1 end; "
      .. "md:uniEdge(prevId,nid,d,1,200,nil,false,false,prevP,prevR,p,r); "
      .. "suf[#suf+1]=nid; _earthRallyRLIds[#_earthRallyRLIds+1]=nid; prevId,prevP,prevR=nid,p,r end; "
      .. "_earthRallyRLTailId, _earthRallyRLTailPos, _earthRallyRLTailRad = prevId, prevP, prevR; "
      .. "ai.setPath(suf) end "
      .. "else "
      .. "local oldIds=(_earthRallyRLMap==md) and _earthRallyRLIds or nil; "
      .. "_earthRallyRLSeq=(_earthRallyRLSeq or 0)+1; local pfx='__erl'.._earthRallyRLSeq..'_'; "
      .. "local pts={%s}; local ids={}; local prevId,prevP,prevR; "
      .. "for i=1,#pts,4 do local k=(i+3)/4; local nid=pfx..k; "
      .. "local p=vec3(pts[i],pts[i+1],pts[i+2]); local r=pts[i+3]; "
      .. "md:setPointPositionRadius(nid,p,r); ids[k]=nid; "
      .. "if prevId then local d=p:distance(prevP); if d<0.1 then d=0.1 end; "
      .. "md:uniEdge(prevId,nid,d,1,200,nil,false,false,prevP,prevR,p,r) end; "
      .. "prevId,prevP,prevR=nid,p,r end; "
      .. "_earthRallyRLHold=true; "
      .. "ai.driveUsingPath{path=ids, driveInLane='off', avoidCars='%s', aggression=%.2f, routeSpeedMode='limit', routeSpeed=%.2f, turnForceCoef=0, springForceIntegratorDispLim=0}; "
      .. "ai.setAggression(%.2f); "
      .. "if ai.setAggressionMode then ai.setAggressionMode('%s') end; "
      .. "%s"
      .. "if ai.setParameters then ai.setParameters({turnForceCoef=0, springForceIntegratorDispLim=0}) end; "
      .. "%s"
      .. "if ai.setRacing then ai.setRacing(%s) end; "
      .. "if oldIds then for i=1,#oldIds do local nid=oldIds[i]; md.graph[nid]=nil; md.positions[nid]=nil; md.radius[nid]=nil end end; "
      .. "_earthRallyRLIds=ids; _earthRallyRLMap=md; _earthRallyRLTailId=prevId; _earthRallyRLTailPos=prevP; _earthRallyRLTailRad=prevR; _earthRallyMap=md end",
    rlDoRestart and 'true' or 'false', appStr, fullStr,
    st.avoidCars and 'on' or 'off', effAgg, targetSpeed,
    effAgg, rbMode, paramsArg, dbgArg, st.racing and 'true' or 'false')
end

function M.buildStockDriveCommand(st, needReplan, tailV, effAgg, targetSpeed, rbMode, paramsArg, dbgArg)
  return string.format(
    "if _earthRallyRLHold then " .. M.RL_RELEASE_CMD .. " end; "
      .. "local md=mapmgr and mapmgr.mapData; local wp={%s}; local ok=md and md.graph~=nil; "
      .. "if ok then for i=1,#wp do if not md.graph[wp[i]] then ok=false break end end end; "
      .. "if not ok then if md and md.graph and _earthRallyMap==md then "
      .. "obj:queueGameEngineLua('if earthRally_main and earthRally_main.onRivalStalePath then earthRally_main.onRivalStalePath(%s) end') "
      .. "elseif mapmgr and mapmgr.requestMap then mapmgr.requestMap() end "
      .. "elseif %s or ai.mode~='manual' or _earthRallyMap~=md then "
      .. "ai.driveUsingPath{wpTargetList=wp, wpSpeeds={[wp[#wp]]=%.1f}, driveInLane='off', avoidCars='%s', aggression=%.2f, routeSpeedMode='limit', routeSpeed=%.2f}; "
      .. "ai.setAggression(%.2f); "
      .. "if ai.setAggressionMode then ai.setAggressionMode('%s') end; "
      .. "%s"
      .. "%s"
      .. "if ai.setRacing then ai.setRacing(%s) end; "
      .. "if _earthRallyRLMap==md and _earthRallyRLIds then "
      .. "for i=1,#_earthRallyRLIds do local nid=_earthRallyRLIds[i]; md.graph[nid]=nil; md.positions[nid]=nil; md.radius[nid]=nil end; "
      .. "_earthRallyRLIds=nil; _earthRallyRLMap=nil; _earthRallyRLTailId=nil end; _earthRallyMap=md end",
    st.lastChain, tostring(st.id or ''), needReplan and 'true' or 'false', tailV, st.avoidCars and 'on' or 'off', effAgg, targetSpeed,
    effAgg, rbMode, paramsArg, dbgArg, st.racing and 'true' or 'false')
end

return M
