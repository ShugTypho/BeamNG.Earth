local M = {}

-- Attach live tuning setters, presets, telemetry, and status methods onto the rival instance.
function M.attach(self, cfg, trackMod, cmdMod, st)
  -- How hard the AI drives (0.3 to 2.0); applies to the running rival at once.
  function self.setAggression(value)
    value = tonumber(value)
    if not value or value ~= value then return false, 'Invalid aggression.' end
    st.aggression = math.max(cfg.AGGRESSION_MIN, math.min(cfg.AGGRESSION_MAX, value))
    st.lastSentAgg = nil
    local obj = cmdMod.object(st.id)
    if obj and st.state == 'racing' and not st.holding then
      local target = st.customDriver and cmdMod.customSkill(st)
        or (st.rubberBand and cmdMod.effectiveAggression(cfg, st)
        or trackMod.scheduledAggression(cfg, cmdMod.effectiveAggression(cfg, st), trackMod.curvatureAhead(st.track, st.lastS, st.lastSpeed), st.aggStraightBonus))
      st.lastSentAgg = target
      if st.customDriver then
        cmdMod.command(obj, string.format('if earthRallyDriver then earthRallyDriver.setParams({aggression=%.2f}) end', target))
      else
        cmdMod.command(obj, string.format('ai.setAggression(%.2f)', target))
      end
    end
    return true
  end

  -- Whether the AI brakes/swerves for other vehicles; applies to the running rival at once.
  function self.setAvoidCars(value)
    if type(value) ~= 'boolean' then return false, 'Invalid avoid-cars setting.' end
    st.avoidCars = value
    st.lastSentAware = nil
    local obj = cmdMod.object(st.id)
    if obj and st.state == 'racing' and not st.holding then
      if st.customDriver then
        cmdMod.command(obj, string.format('if earthRallyDriver then earthRallyDriver.setParams({avoidCars=%s})%s end',
          st.avoidCars and 'true' or 'false', st.avoidCars and '' or '; earthRallyDriver.setObstacles(nil)'))
      else
        local mode = st.avoidCars and 'on' or 'off'
        cmdMod.command(obj, string.format("if ai.setAvoidCars then ai.setAvoidCars('%s') end", mode))
      end
    end
    return true
  end

  -- Whether BeamNG's AI racing mode is enabled; applies to the running rival at once.
  function self.setRacing(value)
    if type(value) ~= 'boolean' then return false, 'Invalid race-mode setting.' end
    st.racing = value
    local obj = cmdMod.object(st.id)
    if obj and st.state == 'racing' and not st.holding then
      cmdMod.command(obj, string.format('if ai.setRacing then ai.setRacing(%s) end', st.racing and 'true' or 'false'))
    end
    return true
  end

  -- Whether BeamNG's AI rubber-banding aggression mode is enabled; applies to the running rival at once.
  function self.setRubberBand(value)
    if type(value) ~= 'boolean' then return false, 'Invalid rubber-band setting.' end
    st.rubberBand = value
    local obj = cmdMod.object(st.id)
    if obj and st.state == 'racing' and not st.holding then
      local mode = st.rubberBand and 'rubberBand' or 'off'
      cmdMod.command(obj, string.format("if ai.setAggressionMode then ai.setAggressionMode('%s') end", mode))
    end
    return true
  end

  -- Whether BeamNG's raceAiParameters tuning is applied.
  function self.setAiParams(value)
    if type(value) ~= 'boolean' then return false, 'Invalid AI-params setting.' end
    st.aiParams = value
    st.lastSentAware = nil
    local obj = cmdMod.object(st.id)
    if obj and st.state == 'racing' and not st.holding then
      if st.customDriver then
        -- Custom AI uses its own calibrated BASE_GRIP * skill; Stock AI params toggle does not alter it.
      elseif st.aiParams then
        cmdMod.command(obj, cmdMod.paramsSnippet(st) .. cmdMod.speedProfileSnippet(cfg, st))
      elseif st.racingLine then
        cmdMod.command(obj, 'if ai.setParameters then ai.setParameters({edgeDist=0, turnForceCoef=0, springForceIntegratorDispLim=0, awarenessForceCoef=0.25, lookAheadKv=0.6, staticFrictionCoefMult=0.95}) end; if ai.setSpeedProfileMode then ai.setSpeedProfileMode(nil) end')
      else
        cmdMod.command(obj, 'if ai.setParameters then ai.setParameters({edgeDist=0, turnForceCoef=2, springForceIntegratorDispLim=0.1, awarenessForceCoef=0.25, lookAheadKv=0.6, staticFrictionCoefMult=0.95}) end; if ai.setSpeedProfileMode then ai.setSpeedProfileMode(nil) end')
      end
    end
    return true
  end

  -- Whether per-axle AI pedal assist (earthRallyAssist) is loaded on the rival vehicle.
  function self.setPedalAssist(value)
    if type(value) ~= 'boolean' then return false, 'Invalid pedal-assist setting.' end
    st.pedalAssist = value
    local obj = cmdMod.object(st.id)
    if obj and (st.state == 'racing' or st.state == 'held') then
      cmdMod.command(obj, cmdMod.pedalAssistCmd(st.pedalAssist))
    end
    return true
  end

  -- Whether the custom vehicle-Lua Stanley+QSS controller (earthRallyDriver) replaces stock ai.lua.
  function self.setCustomDriver(value)
    if type(value) ~= 'boolean' then return false, 'Invalid custom-driver setting.' end
    st.customDriver = value
    if st.customDriver then st.racingLine = true end
    st.planEnd, st.lastTail, st.rlCommitted, st.rlCommittedEndS, st.rlForceStart, st.lastSentAgg, st.lastSentAware = nil, nil, nil, nil, true, nil, nil
    local obj = cmdMod.object(st.id)
    if obj and (st.state == 'racing' or st.state == 'held') then
      if st.customDriver then
        cmdMod.command(obj, cmdMod.RL_RELEASE_CMD .. '; ' .. cmdMod.debugDrawSnippet('off') .. '; ' .. cmdMod.customDriverCmd(true))
      else
        cmdMod.command(obj, cmdMod.customDriverCmd(false) .. (st.debugDraw ~= 'off' and ('; ' .. cmdMod.debugDrawSnippet(st.debugDraw)) or ''))
      end
      if st.state == 'racing' and not st.holding then st.driveTimer = cfg.DRIVE_INTERVAL_S end
    end
    return true
  end

  -- Whether the online 450 m minimum-curvature racing-line solver is enabled.
  function self.setRacingLine(value)
    if type(value) ~= 'boolean' then return false, 'Invalid racing-line setting.' end
    st.racingLine = value
    st.planEnd, st.lastTail, st.rlCommitted, st.rlCommittedEndS, st.rlForceStart = nil, nil, nil, nil, true
    local obj = cmdMod.object(st.id)
    if obj and st.state == 'racing' and not st.holding then
      if not st.racingLine and not st.customDriver then
        local tf = st.aiParams and st.params.turnForceCoef or 2.0
        cmdMod.command(obj, cmdMod.RL_RELEASE_CMD .. string.format('; if ai.setParameters then ai.setParameters({turnForceCoef=%.2f, springForceIntegratorDispLim=0.1}) end', tf))
      end
      st.driveTimer = cfg.DRIVE_INTERVAL_S
    end
    return true
  end

  -- Live tuning for individual ai.setParameters keys and lineMargin.
  function self.setParam(name, value)
    local lim = cmdMod.PARAM_LIMITS[name]
    if not lim then return false, 'Unknown AI parameter.' end
    value = tonumber(value)
    if not value or value ~= value then return false, 'Invalid parameter value.' end
    value = math.max(lim[1], math.min(lim[2], value))
    if name == 'aggStraightBonus' then
      st.aggStraightBonus = value
      st.lastSentAgg = nil
      local obj = cmdMod.object(st.id)
      if obj and st.state == 'racing' and not st.holding and not st.rubberBand and not st.customDriver then
        local target = trackMod.scheduledAggression(cfg, cmdMod.effectiveAggression(cfg, st), trackMod.curvatureAhead(st.track, st.lastS, st.lastSpeed), st.aggStraightBonus)
        st.lastSentAgg = target
        cmdMod.command(obj, string.format('ai.setAggression(%.2f)', target))
      end
      return true
    end
    if name == 'lineMargin' then
      st.lineMargin = value
      if st.racingLine or st.customDriver then
        st.planEnd, st.lastTail, st.rlCommitted, st.rlCommittedEndS, st.rlForceStart = nil, nil, nil, nil, true
        if st.state == 'racing' and not st.holding then st.driveTimer = cfg.DRIVE_INTERVAL_S end
      end
      return true
    end
    st.params[name] = value
    local reenabled = not st.aiParams
    if reenabled then st.aiParams = true end
    if reenabled or name == 'awarenessForceCoef' then st.lastSentAware = nil end
    local obj = cmdMod.object(st.id)
    if obj and st.state == 'racing' and not st.holding then
      if st.customDriver then
        return true
      end
      if st.racingLine and name == 'turnForceCoef' then
        return true
      end
      if reenabled then
        cmdMod.command(obj, cmdMod.paramsSnippet(st) .. cmdMod.speedProfileSnippet(cfg, st))
      else
        cmdMod.command(obj, string.format('if ai.setParameters then ai.setParameters({%s=%.2f}) end', name, value))
      end
    end
    return true
  end

  -- Toggle BeamNG's in-world AI debug drawing ('off', 'trajectory', 'speeds').
  function self.setDebugDraw(mode)
    if not cmdMod.DEBUG_MODES[mode] then return false, 'Invalid debug draw mode.' end
    st.debugDraw = mode
    local obj = cmdMod.object(st.id)
    if obj and (st.state == 'racing' or st.state == 'held') then
      if st.customDriver then
        cmdMod.command(obj, string.format("if earthRallyDriver then earthRallyDriver.setParams({debugDraw='%s'}) end", st.debugDraw))
      else
        cmdMod.command(obj, cmdMod.debugDrawSnippet(st.debugDraw))
      end
    end
    return true
  end

  -- Quick presets for comparing stock AI and tuned rally AI.
  function self.applyPreset(name)
    if name == 'stock' then
      st.params.turnForceCoef, st.params.edgeDist, st.params.awarenessForceCoef, st.params.lookAheadKv, st.params.staticFrictionCoefMult = 2.0, 0.0, 0.25, 0.60, 0.95
      self.setAiParams(false)
      self.setPedalAssist(false)
      self.setCustomDriver(false)
      self.setRacing(true)
      return true
    elseif name == 'rally' then
      st.params.turnForceCoef, st.params.edgeDist, st.params.awarenessForceCoef, st.params.lookAheadKv, st.params.staticFrictionCoefMult = 2.2, 0.0, 0.25, 0.60, 1.10
      self.setAiParams(true)
      self.setPedalAssist(true)
      self.setRacing(true)
      return true
    end
    return false, 'Unknown AI preset.'
  end

  function self.aiConfig()
    return {
      aggression = st.aggression,
      avoidCars = st.avoidCars,
      racing = st.racing,
      rubberBand = st.rubberBand,
      aiParams = st.aiParams,
      pedalAssist = st.pedalAssist,
      customDriver = st.customDriver,
      racingLine = st.racingLine,
      lineMargin = st.lineMargin,
      aggStraightBonus = st.aggStraightBonus,
      debugDraw = st.debugDraw,
      turnForceCoef = st.params.turnForceCoef,
      edgeDist = st.params.edgeDist,
      awarenessForceCoef = st.params.awarenessForceCoef,
      lookAheadKv = st.params.lookAheadKv,
      staticFrictionCoefMult = st.params.staticFrictionCoefMult,
    }
  end

  function self.setTelemetry(on)
    st.ext.telemetryActive = on == true
    if not st.ext.telemetryActive then st.ext.driverState, st.ext.lastTrace = nil, nil end
    local obj = cmdMod.object(st.id)
    if obj and st.customDriver then
      cmdMod.command(obj, string.format('if earthRallyDriver and earthRallyDriver.setTelemetry then earthRallyDriver.setTelemetry(%s) end',
        st.ext.telemetryActive and 'true' or 'false'))
    end
  end

  function self.onDriverTelemetry(vehId, drvSt)
    if st.ext.telemetryActive and st.id and vehId == st.id and type(drvSt) == 'table' then
      st.ext.driverState = drvSt
      if type(drvSt.dmg) == 'number' then st.ext.lastDamage = drvSt.dmg end
    end
  end

  function self.track()
    return st.track
  end

  function self.telemetry()
    return {
      s = st.lastS,
      speed = st.lastSpeed,
      vLat = st.lastVLat,
      roadDist = st.lastRoadDist,
      lat = st.lastGeo and st.lastGeo.lat or nil,
      lon = st.lastGeo and st.lastGeo.lon or nil,
      z = st.ext.lastPosZ,
      dmg = (st.ext.driverState and st.ext.driverState.dmg) or st.ext.lastDamage,
      driver = st.ext.driverState,
      trace = st.ext.lastTrace,
      crashes = st.crashes,
      diag = st.lastDiag,
      total = st.track and st.track.total or nil,
    }
  end

  -- Copy all live tuning settings from another rival instance (used when spawning extra pack rivals).
  function self.copySettingsFrom(other)
    if not (other and other.aiConfig) then return end
    local c = other.aiConfig()
    st.aggression = c.aggression
    st.avoidCars = c.avoidCars
    st.racing = c.racing
    st.rubberBand = c.rubberBand
    st.aiParams = c.aiParams
    if c.pedalAssist ~= nil then st.pedalAssist = c.pedalAssist end
    if c.customDriver ~= nil then st.customDriver = c.customDriver end
    st.racingLine = c.racingLine
    st.lineMargin = c.lineMargin
    if c.aggStraightBonus ~= nil then st.aggStraightBonus = c.aggStraightBonus end
    st.debugDraw = c.debugDraw
    st.params.turnForceCoef = c.turnForceCoef
    st.params.edgeDist = c.edgeDist
    st.params.awarenessForceCoef = c.awarenessForceCoef
    st.params.lookAheadKv = c.lookAheadKv
    st.params.staticFrictionCoefMult = c.staticFrictionCoefMult
  end

  function self.status()
    local done = 0
    for _ in pairs(st.splits) do done = done + 1 end
    return { id = st.id, state = st.state, checkpoints = done, splits = st.splits, finishTime = st.finishTime, gap = st.gap,
      s = st.lastS, geo = st.lastGeo, label = st.label, className = st.className, pi = st.pi,
      holding = st.holding, assisted = st.assisted, aggression = st.aggression, avoidCars = st.avoidCars, racing = st.racing,
      rubberBand = st.rubberBand, aiParams = st.aiParams, pedalAssist = st.pedalAssist, customDriver = st.customDriver, racingLine = st.racingLine,
      lineMargin = st.lineMargin, aggStraightBonus = st.aggStraightBonus, speedCap = st.lastSpeedCap,
      debugDraw = st.debugDraw, owned = st.owned,
      turnForceCoef = st.params.turnForceCoef, edgeDist = st.params.edgeDist,
      awarenessForceCoef = st.params.awarenessForceCoef, lookAheadKv = st.params.lookAheadKv,
      staticFrictionCoefMult = st.params.staticFrictionCoefMult }
  end
end

return M
