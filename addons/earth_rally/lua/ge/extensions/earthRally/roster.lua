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

M.MIN_COLOR_DIST = 0.12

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

local function parseColor(c)
  if type(c) == 'string' then
    local r, g, b = c:match('^%s*([%d%.eE%-]+)%s+([%d%.eE%-]+)%s+([%d%.eE%-]+)')
    r, g, b = tonumber(r), tonumber(g), tonumber(b)
    if r and g and b then return { r, g, b } end
  elseif type(c) == 'table' or type(c) == 'userdata' then
    local ok, r, g, b = pcall(function()
      if type(c.x) == 'number' and type(c.y) == 'number' and type(c.z) == 'number' then
        return c.x, c.y, c.z
      elseif type(c[1]) == 'number' and type(c[2]) == 'number' and type(c[3]) == 'number' then
        return c[1], c[2], c[3]
      end
    end)
    if ok and r and g and b then return { r, g, b } end
  end
  return nil
end

local function colorDist(a, b)
  local dr, dg, db = a[1] - b[1], a[2] - b[2], a[3] - b[3]
  return math.sqrt(dr * dr + dg * dg + db * db)
end

local function isDistinctColor(rgb, usedColors)
  if not rgb then return true end
  for _, u in ipairs(usedColors) do
    if colorDist(rgb, u) < M.MIN_COLOR_DIST then return false end
  end
  return true
end

local function hsvToRgb(h, s, v)
  h = (h % 1) * 6
  local i = math.floor(h)
  local f = h - i
  local p = v * (1 - s)
  local q = v * (1 - f * s)
  local t = v * (1 - (1 - f) * s)
  if i == 0 then return v, t, p
  elseif i == 1 then return q, v, p
  elseif i == 2 then return p, v, t
  elseif i == 3 then return p, q, v
  elseif i == 4 then return t, p, v
  else return v, p, q end
end

local function makeMetallicPaint(rgb)
  local paintFn = rawget(_G, 'createVehiclePaint')
  if paintFn then
    local ok, val = pcall(paintFn, { x = rgb[1], y = rgb[2], z = rgb[3], w = 1 }, { 0.4, 0.35, 0.85, 0.05 })
    if ok and val then return val end
  end
  return {
    baseColor = { rgb[1], rgb[2], rgb[3], 1 },
    metallic = 0.4,
    roughness = 0.35,
    clearcoat = 0.85,
    clearcoatRoughness = 0.05,
  }
end

local function makeDistinctFallbackPaint(usedColors, slotIndex)
  local baseHue = ((slotIndex or 1) - 1) * 0.61803398875
  local bestRgb, bestMinDist = nil, -1
  for k = 0, 11 do
    local r, g, b = hsvToRgb((baseHue + k / 12) % 1, 0.78, 0.88)
    local rgb = { r, g, b }
    if isDistinctColor(rgb, usedColors) then
      usedColors[#usedColors + 1] = rgb
      return makeMetallicPaint(rgb)
    end
    local minD = math.huge
    for _, u in ipairs(usedColors) do
      local d = colorDist(rgb, u)
      if d < minD then minD = d end
    end
    if minD > bestMinDist then bestMinDist, bestRgb = minD, rgb end
  end
  usedColors[#usedColors + 1] = bestRgb
  return makeMetallicPaint(bestRgb)
end

local function shuffle(t)
  for i = #t, 2, -1 do
    local j = math.random(i)
    t[i], t[j] = t[j], t[i]
  end
end

-- Pick a factory paint name with RGB distance >= MIN_COLOR_DIST from all usedColors,
-- or fall back to an HSV-spaced metallic paint table when factory colors are exhausted.
function M.pickDistinctPaint(paints, usedColors, slotIndex)
  usedColors = usedColors or {}
  if type(paints) == 'table' then
    local keys = {}
    for k in pairs(paints) do keys[#keys + 1] = k end
    shuffle(keys)
    for _, k in ipairs(keys) do
      local def = paints[k]
      local rgb = parseColor(type(def) == 'table' and def.baseColor or nil)
      if isDistinctColor(rgb, usedColors) then
        if rgb then usedColors[#usedColors + 1] = rgb end
        return k, nil
      end
    end
  end
  return nil, makeDistinctFallbackPaint(usedColors, slotIndex)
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

local function getPerf()
  local perf = rawget(_G, 'gameplay_vehiclePerformance')
  if perf then return perf end
  local ext = rawget(_G, 'extensions')
  if ext and ext.load then
    pcall(ext.load, 'gameplay_vehiclePerformance')
    perf = rawget(_G, 'gameplay_vehiclePerformance')
  end
  return perf
end

local function classFromPI(pi)
  if pi < 38 then return 'D'
  elseif pi < 52 then return 'C'
  elseif pi < 68 then return 'B'
  elseif pi < 85 then return 'A'
  elseif pi < 102 then return 'S'
  else return 'X' end
end

-- Fallback PI & class estimate from core_vehicles config metadata when gameplay_vehiclePerformance
-- is unavailable or cannot classify a config (e.g. freeroam without the extension loaded, or custom/mod configs).
local function estimateFromConfig(cfg)
  if type(cfg) ~= 'table' then return nil, nil end
  local power = tonumber(cfg.Power)
  local weight = tonumber(cfg.Weight)
  local pi = nil
  if isFiniteNum(power) and isFiniteNum(weight) and power > 10 and weight > 200 then
    local pwr = power / weight
    pi = math.max(15, math.min(130, 15 + 165 * pwr))
  else
    local pc = tonumber(cfg['Performance Class'])
    if isFiniteNum(pc) and pc >= 1 then
      pi = math.max(15, math.min(115, 15 + (pc - 1) * 11))
    end
  end
  if not pi then return nil, nil end
  return classFromPI(pi), pi
end

local function findConfigInModel(md, configKey)
  if not (md and type(md.configs) == 'table' and configKey) then return nil end
  if type(md.configs[configKey]) == 'table' then return md.configs[configKey] end
  for _, cfg in pairs(md.configs) do
    if type(cfg) == 'table' and cfg.key == configKey then return cfg end
  end
  return nil
end

function M.playerPerformance(veh)
  local model = vehicleModel(veh)
  local configPath = veh and veh.partConfig or nil
  local configKey = configKeyFromPath(configPath)
  local cv = rawget(_G, 'core_vehicles')
  if cv and cv.getCurrentVehicleDetails and (not configKey or configKey:find('{', 1, true)) then
    local okD, det = pcall(cv.getCurrentVehicleDetails)
    if okD and type(det) == 'table' and type(det.current) == 'table' then
      configKey = det.current.config_key or det.current.key or configKey
    end
  end
  local info = {
    model = model,
    config = configPath,
    configKey = configKey,
    className = nil,
    pi = nil,
    label = model or 'Player',
  }
  local perf = getPerf()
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
  if cv and model and cv.getModel then
    local ok, md = pcall(cv.getModel, model)
    if ok and md then
      if md.model and md.model.Name then info.label = md.model.Name end
      if not info.pi then
        local cfg = findConfigInModel(md, configKey)
        local estClass, estPi = estimateFromConfig(cfg)
        if estPi then
          info.className = info.className or estClass
          info.pi = estPi
        elseif type(md.configs) == 'table' then
          -- Custom/modified build not matching a stock config key: use the model's average stock PI.
          local sum, cnt = 0, 0
          for _, c in pairs(md.configs) do
            local _, cpi = estimateFromConfig(c)
            if cpi then sum, cnt = sum + cpi, cnt + 1 end
          end
          if cnt > 0 then
            info.pi = sum / cnt
            info.className = info.className or classFromPI(info.pi)
          end
        end
      end
    end
  end
  return info
end

local function collectCandidates()
  local cv = rawget(_G, 'core_vehicles')
  if not (cv and cv.getModelList and cv.getModel) then
    return {}
  end
  local perf = getPerf()
  local hasPerf = perf and perf.getClassFromConfig ~= nil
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
            local className, pi = nil, nil
            if hasPerf then
              local okC, classData = pcall(perf.getClassFromConfig, key, cfgKey)
              if okC and type(classData) == 'table' and classData.class and classData.class.name
                  and isFiniteNum(classData.performanceIndex) then
                className = classData.class.name
                pi = classData.performanceIndex
              end
            end
            if not pi then
              className, pi = estimateFromConfig(cfg)
            end
            if className and isFiniteNum(pi) then
              local cfgName = cfg.Configuration or cfgKey
              out[#out + 1] = {
                model = key,
                config = cfgKey,
                label = modelName .. ' ' .. cfgName,
                className = className,
                pi = pi,
                paints = md.model and md.model.paints or nil,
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

  -- Pad any missing slots (or full mirror mode) with the player's own vehicle + distinct paints
  for i = #specs + 1, count do
    specs[i] = {
      model = player.model,
      config = player.config,
      label = count > 1 and (player.label .. ' #' .. i) or player.label,
      className = player.className,
      pi = player.pi,
    }
  end

  -- Assign distinct paints to every rival, starting from the player's current color
  local usedColors = {}
  local playerColor = parseColor(playerVeh and playerVeh.color or nil)
  if playerColor then usedColors[1] = playerColor end
  for i, s in ipairs(specs) do
    local paintName, paint = M.pickDistinctPaint(s.paints, usedColors, i)
    s.paintName = paintName
    s.paint = paint
    s.paints = nil
  end

  return {
    specs = specs,
    playerClass = player.className,
    playerPI = player.pi,
  }
end

return M
