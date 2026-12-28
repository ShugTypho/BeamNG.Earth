-- Pacenote composer: translates structured pacenotes from analyzer.lua into:
--   1. BeamNG stock modular voicepack audio clip lists (`.ogg` + `audioLen` + inter-clip gaps)
--   2. BeamNG stock `RallyVisualPacenotes` (`showVisualPacenote2`) card payloads
-- Uses BeamNG's stock `voicepack.json` + `metadata.json` when available in-game, and shares the
-- exact `one_to_six` / `easy_medium_hard` / `distance` / `colors` tables so unit tests run identically
-- under plain LuaJIT with zero external dependencies.

local M = {}

local VP_ROOT = '/lua/ge/extensions/gameplay/rally/compositors/voicepacks/'

M.VOICEPACKS = {
  { id = 'ak',        dir = 'ak_2026-04-16',        label = 'Alex Kihurani (US)', linkGapMs = -40, cornerGapMs = 0,   phraseGapMs = 0,   pacenoteGapMs = 100 },
  { id = 'dirtwheel', dir = 'dirtwheel_2026-07-19', label = 'dirtwheel (US)',     linkGapMs = -80, cornerGapMs = -80, phraseGapMs = -80, pacenoteGapMs = 80  },
  { id = 'rh',        dir = 'rh_2026-06-05',        label = 'HighDef (UK)',       linkGapMs = 0,   cornerGapMs = -30, phraseGapMs = 0,   pacenoteGapMs = 200 },
}

M.STYLES = { enthusiast = true, casual = true }

-- Stock BeamNG neon palette (matches compositors/helpers/colors.lua).
local CLR = {
  offBlack = 'var(--bng-off-black)',
  offWhite = 'var(--bng-off-white)',
  neonCrimson = '#ff1744', deepCrimson = '#c4002f',
  neonOrange  = '#ff8a00', deepOrange  = '#c96500',
  neonGold    = '#ffd600', deepGold    = '#c7a500',
  neonCyan    = '#00d5ff', deepCyan    = '#008fb3',
  neonBlue    = '#33a6ff', deepBlue    = '#005ecb',
  neonGreen   = '#00e676', deepGreen   = '#00a152',
  modifierBg  = '#a855f7', modifierStroke = '#7e22ce',
  careStroke  = '#ffff00',
  cautionStroke = '#ff0000',
}

-- Stock BeamNG hand-tuned 1-6 diameter & arc-length buckets (one_to_six.lua).
local INTENSITY_1_6 = {
  { id = 'one',   text = 'one',   minD = 0,   maxD = 35,  icon = 'turn1', badge = '1', bg = CLR.neonCrimson, stroke = CLR.deepCrimson },
  { id = 'two',   text = 'two',   minD = 35,  maxD = 65,  icon = 'turn2', badge = '2', bg = CLR.neonOrange,  stroke = CLR.deepOrange  },
  { id = 'three', text = 'three', minD = 65,  maxD = 116, icon = 'turn3', badge = '3', bg = CLR.neonGold,    stroke = CLR.deepGold    },
  { id = 'four',  text = 'four',  minD = 116, maxD = 190, icon = 'turn4', badge = '4', bg = CLR.neonCyan,    stroke = CLR.deepCyan    },
  { id = 'five',  text = 'five',  minD = 190, maxD = 260, icon = 'turn5', badge = '5', bg = CLR.neonBlue,    stroke = CLR.deepBlue    },
  { id = 'six',   text = 'six',   minD = 260, maxD = nil, icon = 'turn6', badge = '6', bg = CLR.neonGreen,   stroke = CLR.deepGreen   },
}

local INTENSITY_CASUAL = {
  { id = 'hard',   text = 'hard',   minD = 0,   maxD = 65,  icon = 'turn2', badge = 'H', bg = CLR.neonCrimson, stroke = CLR.deepCrimson },
  { id = 'medium', text = 'medium', minD = 65,  maxD = 190, icon = 'turn3', badge = 'M', bg = CLR.neonGold,    stroke = CLR.deepGold    },
  { id = 'easy',   text = 'easy',   minD = 190, maxD = nil, icon = 'turn5', badge = 'E', bg = CLR.neonGreen,   stroke = CLR.deepGreen   },
}

local LENGTHS_BY_INTENSITY = {
  one   = { { 0, 6, 'short' },  { 6, 35, nil },  { 35, 47, 'half long' },  { 47, 60, 'long' },  { 60, nil, 'extra long' } },
  two   = { { 0, 6, 'short' },  { 6, 55, nil },  { 55, 65, 'half long' },  { 65, 75, 'long' },  { 75, nil, 'extra long' } },
  three = { { 0, 28, 'short' }, { 28, 60, nil }, { 60, 77, 'half long' },  { 77, 95, 'long' },  { 95, nil, 'extra long' } },
  four  = { { 0, 37, 'short' }, { 37, 85, nil }, { 85, 107, 'half long' }, { 107, 130, 'long' }, { 130, nil, 'extra long' } },
  five  = { { 0, 42, 'short' }, { 42, 100, nil }, { 100, 125, 'half long' }, { 125, 150, 'long' }, { 150, nil, 'extra long' } },
  six   = { { 0, 50, 'short' }, { 50, 100, nil }, { 100, 140, 'half long' }, { 140, 180, 'long' }, { 180, nil, 'extra long' } },
}

local DESCRIPTORS = {
  flat         = { text = 'flat',         icon = 'turn6',  badge = 'FL', bg = CLR.neonGreen,   stroke = CLR.deepGreen   },
  square       = { text = 'square',       icon = 'turnSq', badge = 'SQ', bg = CLR.neonOrange,  stroke = CLR.deepOrange  },
  hairpin      = { text = 'hairpin',      icon = 'turnHp', badge = 'HP', bg = CLR.neonCrimson, stroke = CLR.deepCrimson },
  openHairpin  = { text = 'open hairpin', icon = 'turnHp', badge = 'HP', bg = CLR.neonCrimson, stroke = CLR.deepCrimson },
  tightHairpin = { text = 'tight hairpin', icon = 'turnHp', badge = 'HP', bg = CLR.neonCrimson, stroke = CLR.deepCrimson },
}

local SHAPES = {
  opens             = { text = 'opens',               icon = 'mathLessThan' },
  tightens          = { text = 'tightens',            icon = 'mathGreaterThan' },
  overCrest         = { text = 'over crest',          icon = 'crest' },
  tightensOverCrest = { text = 'tightens over crest', icon = 'crest' },
  opensOverCrest    = { text = 'opens over crest',    icon = 'crest' },
}

local MODIFIERS = {
  crest          = { text = 'crest',            icon = 'crest',        casual = true },
  overCrest      = { text = 'over crest',       icon = 'crest',        casual = true },
  jump           = { text = 'jump',             icon = 'jumpOverBump', casual = true },
  overJump       = { text = 'over jump',        icon = 'jumpOverBump', casual = true },
  dip            = { text = 'dip',              icon = 'pothole',      casual = false },
  narrows        = { text = 'narrows',          icon = 'narrows',      casual = false },
  brake          = { text = 'brake',            icon = nil,            casual = false },
  brakeOverCrest = { text = 'brake over crest', icon = nil,            casual = false },
  twisty         = { text = 'twisty',           icon = nil,            casual = false },
  ontoGravel     = { text = 'onto gravel',      icon = nil,            casual = true },
  ontoTarmac     = { text = 'onto tarmac',      icon = nil,            casual = true },
  atJunction     = { text = 'at junction',      icon = nil,            casual = false },
  finish         = { text = 'over finish',      icon = 'finish',       casual = true, bg = CLR.offBlack, stroke = CLR.offWhite, fg = CLR.offWhite },
}

local CAUTION_LEVELS = {
  [1] = { text = 'care',           icon = 'caution',       stroke = CLR.careStroke },
  [2] = { text = 'caution',        icon = 'caution',       stroke = CLR.cautionStroke },
  [3] = { text = 'double caution', icon = 'doubleCaution', stroke = CLR.cautionStroke },
}

-- Distance rounding matching BeamNG's styles/english/distance.lua.
function M.roundDistance(meters)
  meters = tonumber(meters) or 0
  if meters < 40 then return nil end
  local capped = math.min(2000, meters)
  if capped < 100 then
    return math.floor((capped + 5) / 10) * 10
  elseif capped < 1000 then
    return math.floor((capped + 25) / 50) * 50
  else
    return math.floor((capped + 125) / 250) * 250
  end
end

function M.distancePhrase(meters)
  local r = M.roundDistance(meters)
  if not r then return nil, nil end
  if r < 1000 then
    return tostring(r), tostring(r)
  elseif r == 1000 then
    return '1 km', '1 km'
  elseif r == 1250 then
    return '1 point 2 5 km', '1.25 km'
  elseif r == 1500 then
    return '1 point 5 km', '1.5 km'
  elseif r == 1750 then
    return '1 point 7 5 km', '1.75 km'
  else
    return '2 km', '2 km'
  end
end

function M.linkWord(distMeters)
  distMeters = tonumber(distMeters)
  if not distMeters or distMeters < 0 or distMeters >= 40 then return nil end
  if distMeters < 20 then return 'into' end
  return 'and'
end

-- Convert a spoken phrase into its stock BeamNG `pacenote_<slug>.ogg` stem.
function M.phraseToSlug(phrase)
  if not phrase or phrase == '' then return nil end
  local s = string.lower(phrase):gsub("'", ''):gsub('[^a-z0-9]+', '_'):gsub('^_+', ''):gsub('_+$', '')
  return s ~= '' and ('pacenote_' .. s) or nil
end

local function lookupIntensity(list, diameter)
  local d = tonumber(diameter) or 0
  for _, e in ipairs(list) do
    if d >= e.minD and (not e.maxD or d < e.maxD) then return e end
  end
  return list[#list]
end

local function lookupLength(intensityId, arcMeters)
  local buckets = LENGTHS_BY_INTENSITY[intensityId]
  if not (buckets and arcMeters) then return nil end
  for _, b in ipairs(buckets) do
    if arcMeters >= b[1] and (not b[2] or arcMeters < b[2]) then return b[3] end
  end
  return nil
end

function M.findVoicepack(id)
  for _, vp in ipairs(M.VOICEPACKS) do
    if vp.id == id then return vp end
  end
  return M.VOICEPACKS[1]
end

local metadataCache = {}
local function loadVoicepackMetadata(vpDir)
  if metadataCache[vpDir] ~= nil then return metadataCache[vpDir] end
  local readJson = rawget(_G, 'jsonReadFile')
  if type(readJson) ~= 'function' then
    metadataCache[vpDir] = false
    return false
  end
  local ok, data = pcall(readJson, VP_ROOT .. vpDir .. '/metadata.json')
  if not (ok and type(data) == 'table') then
    metadataCache[vpDir] = false
    return false
  end
  -- Index stems -> list of { basename, audioLen } to support multi-take variants (_1, _2, ...).
  local byStem = {}
  for basename, entry in pairs(data) do
    if type(basename) == 'string' and type(entry) == 'table' and basename:match('%.ogg$') then
      local stem = basename:gsub('%.ogg$', '')
      local base = stem:match('^(.*)_%d+$') or stem
      byStem[stem] = byStem[stem] or {}
      byStem[stem][#byStem[stem] + 1] = { basename = basename, audioLen = tonumber(entry.audioLen) or 0.65 }
      if base ~= stem then
        byStem[base] = byStem[base] or {}
        byStem[base][#byStem[base] + 1] = { basename = basename, audioLen = tonumber(entry.audioLen) or 0.65 }
      end
    end
  end
  metadataCache[vpDir] = byStem
  return byStem
end

local function resolveAudioClip(vp, stem, category, gapAfterMs)
  if not stem then return nil end
  local meta = loadVoicepackMetadata(vp.dir)
  local baseDir = VP_ROOT .. vp.dir .. '/audio/'
  if meta then
    local list = meta[stem]
    if not (list and #list > 0) then return nil end
    local pick = list[#list > 1 and math.random(#list) or 1]
    return {
      filename = baseDir .. pick.basename,
      audioLen = pick.audioLen,
      category = category,
      gapAfterMs = gapAfterMs or 0,
    }
  end
  -- Headless/fallback path when metadata.json is not mounted (e.g. unit tests).
  return {
    filename = baseDir .. stem .. '.ogg',
    audioLen = 0.65,
    category = category,
    gapAfterMs = gapAfterMs or 0,
  }
end

local function orderedSlots(structured)
  local out = {}
  local items = structured and structured.items
  if type(items) ~= 'table' then return out end
  for i = 1, 6 do
    local it = items[tostring(i)]
    if type(it) == 'table' and type(it.type) == 'string' then
      out[#out + 1] = it
    end
  end
  return out
end

-- Compile a single analyzed note into `{ phrases, audioObjs, spokenDuration, visualPacenotes }`.
function M.compileNote(note, opts)
  opts = opts or {}
  local vp = M.findVoicepack(opts.voice or 'ak')
  local style = M.STYLES[opts.style] and opts.style or 'enthusiast'
  local isCasual = (style == 'casual')

  local phrases = {}
  local visuals = {}

  local function addPhrase(text, category)
    if text and text ~= '' then
      phrases[#phrases + 1] = { text = text, category = category }
    end
  end

  local items = orderedSlots(note.structured)
  for _, item in ipairs(items) do
    if item.type == 'caution' then
      local c = CAUTION_LEVELS[item.level or 2] or CAUTION_LEVELS[2]
      addPhrase(c.text, 'caution')
      visuals[#visuals + 1] = {
        type = c.icon,
        colorNoteIcon = c.stroke,
        colorNoteText = c.stroke,
        background = { color = CLR.offBlack, strokeColor = c.stroke, opacity = 1 },
        size = 2,
      }
    elseif item.type == 'corner' then
      local dir = item.direction
      local dirStr = dir == -1 and 'left' or (dir == 1 and 'right' or nil)
      if dirStr then
        local descKey = item.descriptor
        if isCasual and (descKey == 'openHairpin' or descKey == 'tightHairpin') then descKey = 'hairpin' end
        local desc = descKey and DESCRIPTORS[descKey] or nil
        if desc then
          addPhrase(desc.text .. ' ' .. dirStr, 'corner')
          local shapeInfo = (not isCasual) and item.shape and SHAPES[item.shape] or nil
          if shapeInfo then addPhrase(shapeInfo.text, 'modifier') end
          visuals[#visuals + 1] = {
            type = desc.icon,
            isLeft = (dir == -1),
            turnTypeValue = desc.badge,
            turnModifier = shapeInfo and shapeInfo.icon or nil,
            colorNoteIcon = CLR.offBlack,
            colorNoteText = CLR.offBlack,
            background = { color = desc.bg, strokeColor = desc.stroke, opacity = 1 },
            size = 2,
          }
        else
          local list = isCasual and INTENSITY_CASUAL or INTENSITY_1_6
          local ent = lookupIntensity(list, item.intensity)
          addPhrase(ent.text .. ' ' .. dirStr, 'corner')
          if not isCasual then
            local lenText = lookupLength(ent.id, item.arcMeters)
            if lenText then addPhrase(lenText, 'modifier') end
          end
          local shapeInfo = (not isCasual) and item.shape and SHAPES[item.shape] or nil
          if shapeInfo then addPhrase(shapeInfo.text, 'modifier') end
          visuals[#visuals + 1] = {
            type = ent.icon,
            isLeft = (dir == -1),
            turnTypeValue = ent.badge,
            turnModifier = shapeInfo and shapeInfo.icon or nil,
            colorNoteIcon = CLR.offBlack,
            colorNoteText = CLR.offBlack,
            background = { color = ent.bg, strokeColor = ent.stroke, opacity = 1 },
            size = 2,
          }
        end
      end
    else
      local mod = MODIFIERS[item.type]
      if mod and (not isCasual or mod.casual) then
        addPhrase(mod.text, 'modifier')
        if mod.icon then
          visuals[#visuals + 1] = {
            type = mod.icon,
            colorNoteIcon = mod.fg or CLR.offBlack,
            colorNoteText = mod.fg or CLR.offBlack,
            background = { color = mod.bg or CLR.modifierBg, strokeColor = mod.stroke or CLR.modifierStroke, opacity = 1 },
            size = 2,
          }
        end
      end
    end
  end

  -- Link word or distance call after this note (enthusiast style only, matching BeamNG).
  local distDisplay = nil
  local isInto = false
  if not isCasual then
    local link = M.linkWord(note.distAfter)
    if link then
      addPhrase(link, 'linkword')
    else
      local spokenDist, visualDist = M.distancePhrase(note.distAfter)
      if spokenDist then
        addPhrase(spokenDist, 'distance')
        distDisplay = visualDist
      end
    end
    isInto = (note.distBefore ~= nil and note.distBefore >= 0 and note.distBefore < 20)
  end

  -- Assign IDs, `isInto` chevron on first tile, and distance pill on last tile.
  local pnId = tostring(note.id or 0)
  for i, vpCard in ipairs(visuals) do
    vpCard.id = string.format('er_%s_%d', pnId, i)
    vpCard.pnId = pnId
    if i == 1 then
      vpCard.isInto = isInto
      vpCard.intoColor = isInto and vpCard.background and vpCard.background.strokeColor or nil
    end
    if i == #visuals and distDisplay then
      vpCard.distance = distDisplay
      vpCard.colorDistance = CLR.offWhite
    end
  end

  -- Build audio objects and compute exact spoken duration.
  local audioObjs = {}
  local spokenDuration = 0
  for i, p in ipairs(phrases) do
    local isLast = (i == #phrases)
    local nextCat = (not isLast) and phrases[i + 1].category or nil
    local gapMs = 0
    if p.category == 'linkword' then
      gapMs = vp.linkGapMs
    elseif isLast then
      gapMs = vp.pacenoteGapMs
    elseif p.category == 'corner' and nextCat == 'corner' then
      gapMs = vp.cornerGapMs
    else
      gapMs = vp.phraseGapMs
    end
    local clip = resolveAudioClip(vp, M.phraseToSlug(p.text), p.category, gapMs)
    if clip then
      audioObjs[#audioObjs + 1] = clip
      local eff = math.max(0.05, clip.audioLen + (isLast and 0 or (gapMs / 1000.0)))
      spokenDuration = spokenDuration + eff
    end
  end

  local phraseTexts = {}
  for i, p in ipairs(phrases) do phraseTexts[i] = p.text end

  return {
    phrases = phraseTexts,
    audioObjs = audioObjs,
    spokenDuration = spokenDuration,
    visualPacenotes = visuals,
  }
end

-- Compile a BeamNG stock system call (e.g. 'countdown3', 'countdowngo', 'falseStart').
function M.compileSystemCall(name, opts)
  opts = opts or {}
  local vp = M.findVoicepack(opts.voice or 'ak')
  local stem = 'pacenote_system_' .. tostring(name)
  return resolveAudioClip(vp, stem, 'system', 0)
end

return M
