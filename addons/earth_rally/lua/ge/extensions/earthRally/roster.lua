local M = {}

M.MAX_RIVALS = 5
M.MODES = {
  match = true,
  mirror = true,
  D = true,
  C = true,
  B = true,
  A = true,
  S = true,
  X = true,
}

-- Distinct fallback paints when mirroring the player's car or when factory paints aren't available.
local FALLBACK_PAINTS = {
  { 0.10, 0.30, 1.00 }, -- blue
  { 0.90, 0.15, 0.15 }, -- red
  { 0.15, 0.78, 0.25 }, -- green
  { 0.96, 0.55, 0.08 }, -- orange
  { 0.68, 0.20, 0.92 }, -- purple
}

local MODEL_BLACKLIST = {
  atv = true,
  utv = true,
  us_semi = true,
  midtruck = true,
  citybus = true,
  racetruck = true,
  rockbouncer = true,
  simple_traffic = true,
  unicycle = true,
}

local CONFIG_TYPE_BLACKLIST = {
  Police = true,
  Service = true,
  Powerglow = true,
  Drag = true,
  Drift = true,
  Derby = true,
  Crawler = true,
  Stunt = true,
}

local BAD_NAME_PATTERNS = {
  'drag', 'drift', 'derby', 'crawler', 'police', 'taxi',
  'ambulance', 'fire', 'stunt', 'baja', 'stripped', 'gambler',
}

local function makeFallbackPaint(index)
  local paintFn = rawget(_G, 'createVehiclePaint')
  if not paintFn then return nil end
  local c = FALLBACK_PAINTS[((index - 1) % #FALLBACK_PAINTS) + 1]
  local ok, val = pcall(paintFn, { x = c[1], y = c[2], z = c[3], w = 1 }, { 0.3, 0.4, 0.8, 0 })
  return ok and val or nil
end

local function isBadConfigName(key, name)
  local s = (tostring(key or '') .. ' ' .. tostring(name or '')):lower()
  for _, pat in ipairs(BAD_NAME_PATTERNS) do
    if s:find(pat, 1, true) then return true end
  end
  return false
end

local function hasAcceptableBrakes(config)
  local pd = config['Performance Data'] or config['Drag Times']
  if pd and type(pd.brakingG) == 'number' and pd.brakingG > 0 and pd.brakingG < 0.85 then
    return false
  end
  return true
end

local function pickRandomPaintName(modelData)
  local paints = modelData and modelData.model and modelData.model.paints
  if type(paints) ~= 'table' then return nil end
  local keys = {}
  for k in pairs(paints) do keys[#keys + 1] = k end
  if #keys == 0 then return nil end
  return keys[math.random(#keys)]
end

local function shuffle(t)
  for i = #t, 2, -1 do
    local j = math.random(i)
    t[i], t[j] = t[j], t[i]
  end
end

local function vehicleModel(veh)
  if not veh then return nil end
  return veh.JBeam or (veh.getJBeamFilename and veh:getJBeamFilename()) or nil
end

-- Extract basename from 'vehicles/vivace/asphalt_SQ.pc' -> 'asphalt_SQ'
local function configKeyFromPath(path)
  if type(path) ~= 'string' then return nil end
  return path:match('([^/\\]+)%.pc$') or path
end

local function isFiniteNum(n)
  return type(n) == 'number' and n == n and math.abs(n) < math.huge
end

function M.playerPerformance(veh)
  local model = vehicleModel(veh)
  local configPath = veh and veh.partConfig or nil
  local configKey = configKeyFromPath(configPath)
  local info = {
    model = model,
    config = configPath,
    configKey = configKey,
    className = nil,
    pi = nil,
    label = model or 'Player',
  }
  local perf = rawget(_G, 'gameplay_vehiclePerformance')
  if perf and veh and veh.getID and perf.getClassFromVehId then
    local ok, data = pcall(perf.getClassFromVehId, veh:getID())
    if ok and type(data) == 'table' then
      info.className = data.class and data.class.name or nil
      info.pi = isFiniteNum(data.performanceIndex) and data.performanceIndex or nil
    end
  end
  if not info.pi and perf and model and configKey and perf.getClassFromConfig then
    local ok, data = pcall(perf.getClassFromConfig, model, configKey)
    if ok and type(data) == 'table' then
      info.className = data.class and data.class.name or nil
      info.pi = isFiniteNum(data.performanceIndex) and data.performanceIndex or nil
    end
  end
  local cv = rawget(_G, 'core_vehicles')
  if cv and model and cv.getModel then
    local ok, md = pcall(cv.getModel, model)
    if ok and md and md.model and md.model.Name then
      info.label = md.model.Name
    end
  end
  return info
end

local function collectCandidates()
  local cv = rawget(_G, 'core_vehicles')
  local perf = rawget(_G, 'gameplay_vehiclePerformance')
  if not (cv and cv.getModelList and cv.getModel and perf and perf.getClassFromConfig) then
    return {}
  end
  local okList, list = pcall(cv.getModelList)
  if not (okList and type(list) == 'table' and type(list.models) == 'table') then
    return {}
  end
  local out = {}
  for _, model in pairs(list.models) do
    local key = model.key
    if key and model.Type == 'Car' and model.isAuxiliary ~= true and not MODEL_BLACKLIST[key] then
      local okM, md = pcall(cv.getModel, key)
      if okM and md and type(md.configs) == 'table' then
        local modelName = (md.model and md.model.Name) or model.Name or key
        for _, cfg in pairs(md.configs) do
          local cfgKey = cfg.key
          local cfgType = cfg['Config Type'] or 'Unknown'
          if cfgKey and not CONFIG_TYPE_BLACKLIST[cfgType]
              and not isBadConfigName(cfgKey, cfg.Configuration or cfg.Name)
              and hasAcceptableBrakes(cfg) then
            local okC, classData = pcall(perf.getClassFromConfig, key, cfgKey)
            if okC and type(classData) == 'table' and classData.class and classData.class.name
                and isFiniteNum(classData.performanceIndex) then
              local cfgName = cfg.Configuration or cfgKey
              out[#out + 1] = {
                model = key,
                config = cfgKey,
                label = modelName .. ' ' .. cfgName,
                className = classData.class.name,
                pi = classData.performanceIndex,
                paintName = pickRandomPaintName(md),
              }
            end
          end
        end
      end
    end
  end
  return out
end

-- Pick up to `count` distinct-model entries from `pool`, falling back to distinct configs if pool has fewer models.
local function selectDistinct(pool, count, avoidModel, avoidConfigKey)
  local chosen = {}
  local usedModel = {}
  local usedKey = {}
  if avoidModel and avoidConfigKey then
    usedKey[avoidModel .. '/' .. avoidConfigKey] = true
  end

  -- Pass 1: distinct models, preferring models different from the player's own model
  for _, c in ipairs(pool) do
    if #chosen >= count then break end
    local k = c.model .. '/' .. c.config
    if not usedKey[k] and not usedModel[c.model] and c.model ~= avoidModel then
      usedModel[c.model] = true
      usedKey[k] = true
      chosen[#chosen + 1] = c
    end
  end
  -- Pass 2: allow player's model (different config) if we still need more
  for _, c in ipairs(pool) do
    if #chosen >= count then break end
    local k = c.model .. '/' .. c.config
    if not usedKey[k] and not usedModel[c.model] then
      usedModel[c.model] = true
      usedKey[k] = true
      chosen[#chosen + 1] = c
    end
  end
  -- Pass 3: allow second config of an already-used model if catalog is tiny
  for _, c in ipairs(pool) do
    if #chosen >= count then break end
    local k = c.model .. '/' .. c.config
    if not usedKey[k] then
      usedKey[k] = true
      chosen[#chosen + 1] = c
    end
  end
  return chosen
end

function M.pick(playerVeh, count, mode)
  count = math.max(1, math.min(M.MAX_RIVALS, math.floor(tonumber(count) or 1)))
  mode = M.MODES[mode] and mode or 'match'
  local player = M.playerPerformance(playerVeh)
  local specs = {}

  if mode ~= 'mirror' then
    local all = collectCandidates()
    if #all > 0 then
      local pool = {}
      if mode == 'match' then
        if player.pi then
          -- Try tight PI window (+/- 6), widen to +/- 12, then same class, then closest PI overall
          for _, window in ipairs({ 6, 12 }) do
            pool = {}
            for _, c in ipairs(all) do
              if math.abs(c.pi - player.pi) <= window then pool[#pool + 1] = c end
            end
            shuffle(pool)
            specs = selectDistinct(pool, count, player.model, player.configKey)
            if #specs >= count then break end
          end
          if #specs < count and player.className then
            pool = {}
            for _, c in ipairs(all) do
              if c.className == player.className then pool[#pool + 1] = c end
            end
            shuffle(pool)
            specs = selectDistinct(pool, count, player.model, player.configKey)
          end
          if #specs < count then
            table.sort(all, function(a, b)
              return math.abs(a.pi - player.pi) < math.abs(b.pi - player.pi)
            end)
            specs = selectDistinct(all, count, player.model, player.configKey)
          end
        elseif player.className then
          for _, c in ipairs(all) do
            if c.className == player.className then pool[#pool + 1] = c end
          end
          shuffle(pool)
          specs = selectDistinct(pool, count, player.model, player.configKey)
        end
      else
        -- Specific letter class ('D'..'X')
        for _, c in ipairs(all) do
          if c.className == mode then pool[#pool + 1] = c end
        end
        shuffle(pool)
        specs = selectDistinct(pool, count, player.model, player.configKey)
      end
    end
  end

  -- Pad any missing slots (or full mirror mode) with the player's own vehicle + distinct rally paints
  for i = #specs + 1, count do
    specs[i] = {
      model = player.model,
      config = player.config,
      label = count > 1 and (player.label .. ' #' .. i) or player.label,
      className = player.className,
      pi = player.pi,
      paint = makeFallbackPaint(i),
    }
  end

  -- Ensure every chosen spec has a paint fallback if paintName wasn't set
  for i, s in ipairs(specs) do
    if not s.paintName and not s.paint then
      s.paint = makeFallbackPaint(i)
    end
  end

  return {
    specs = specs,
    playerClass = player.className,
    playerPI = player.pi,
  }
end

return M
