-- Dynamic rally co-driver scheduler & playback engine for BeamNG.Earth.
-- Indexes pacenotes by geodetic route arc-length `s` (immune to world origin rebases) and triggers
-- calls dynamically via time-to-arrival lookahead:
--   d_trigger = max(v * (t_lead + t_spoken), d_min)
-- Drives BeamNG's native Engine.Audio.intercomPlayPacenote and stock RallyVisualPacenotes UI app.

local analyzer = require('earthRally/pacenotes/analyzer')
local composer = require('earthRally/pacenotes/composer')

local M = {}

local STOP_GRACE_S = 0.25
local VISUAL_CLEAR_AFTER_M = 6.0
local STALE_SKIP_BEHIND_M = 10.0
local MAX_LOOKAHEAD_NOTES = 2
local MIN_TRIGGER_DIST_M = 25.0
local LEAD_MIN_S = 1.5
local LEAD_MAX_S = 6.0

local function defaultPlayAudio(filename)
  local eng = rawget(_G, 'Engine')
  local aud = eng and eng.Audio
  if aud and aud.intercomPlayPacenote then
    local ok, ch = pcall(aud.intercomPlayPacenote, { filename = filename })
    if ok then return ch end
  end
  return nil
end

local function defaultStopAudio(channelId)
  local eng = rawget(_G, 'Engine')
  local aud = eng and eng.Audio
  if aud and aud.intercomStopPacenote and type(channelId) == 'number' then
    pcall(aud.intercomStopPacenote, channelId)
  end
end

local function defaultTriggerGui(hook, payload)
  local gh = rawget(_G, 'guihooks')
  if gh and gh.trigger then
    pcall(gh.trigger, hook, payload)
  end
end

local function defaultSetOverlayVisible(visible)
  local containers = rawget(_G, 'ui_appContainers')
  if containers and type(containers.setAppVisibility) == 'function' then
    local ok = pcall(containers.setAppVisibility, 'topCenter', 'rally', visible and true or false)
    if ok then return end
  end
  defaultTriggerGui('setTopCenterAppVisibility', { appId = 'rally', visible = visible and true or false })
end

-- Pure: dynamic trigger distance (m) for a note of spoken duration `spokenS` at speed `speedMps`.
function M.triggerDistance(speedMps, leadS, spokenS, minDistM)
  local v = math.max(0, tonumber(speedMps) or 0)
  local lead = math.max(LEAD_MIN_S, math.min(LEAD_MAX_S, tonumber(leadS) or 3.5))
  local spk = math.max(0, tonumber(spokenS) or 0)
  local dMin = tonumber(minDistM) or MIN_TRIGGER_DIST_M
  return math.max(v * (lead + spk), dMin)
end

function M.new(hooks)
  hooks = hooks or {}
  local playAudio = hooks.playAudio or defaultPlayAudio
  local stopAudio = hooks.stopAudio or defaultStopAudio
  local triggerGui = hooks.triggerGui or defaultTriggerGui
  local setOverlayVisible = hooks.setOverlayVisible or defaultSetOverlayVisible

  local cfg = {
    enabled = true,
    audioEnabled = true,
    visualEnabled = true,
    voice = 'ak',
    style = 'enthusiast',
    leadTime = 3.5,
  }

  local now = 0
  local notes = {}
  local rawNotes = nil
  local nextIdx = 1
  local serialCounter = 0
  local activeNotes = {}      -- { { endS, serialNo? }, ... } (tracks lookahead regardless of visualEnabled)
  local audioQueue = {}
  local queueHead = 1
  local currAudio = nil
  local activeChannels = {}   -- channelId -> expiresAt
  local lastCountdown = nil
  local overlayShown = false

  local self = {}

  local function syncOverlay(want)
    want = want and true or false
    if overlayShown ~= want then
      overlayShown = want
      setOverlayVisible(want)
    end
  end

  local function stopAllChannels()
    for ch, _ in pairs(activeChannels) do
      stopAudio(ch)
    end
    activeChannels = {}
  end

  local function stopExpiredChannels()
    for ch, exp in pairs(activeChannels) do
      if exp and now >= exp then
        stopAudio(ch)
        activeChannels[ch] = nil
      end
    end
  end

  local function clearAudioQueue()
    audioQueue = {}
    queueHead = 1
    currAudio = nil
    stopAllChannels()
  end

  local function enqueueClip(clip, endS)
    if not (cfg.audioEnabled and clip and clip.filename) then return end
    audioQueue[#audioQueue + 1] = {
      filename = clip.filename,
      audioLen = clip.audioLen,
      gapAfterMs = clip.gapAfterMs,
      endS = endS,
    }
  end

  local function stepAudio(curS)
    stopExpiredChannels()
    if currAudio and now < currAudio.timeout then return end
    currAudio = nil
    while queueHead <= #audioQueue do
      local clip = audioQueue[queueHead]
      queueHead = queueHead + 1
      if clip and clip.filename then
        if not (curS and clip.endS and clip.endS < curS - STALE_SKIP_BEHIND_M) then
          local effLen = math.max(0.05, (clip.audioLen or 0.65) + ((clip.gapAfterMs or 0) / 1000.0))
          currAudio = { filename = clip.filename, timeout = now + effLen }
          local ch = playAudio(clip.filename)
          if type(ch) == 'number' then
            activeChannels[ch] = now + (clip.audioLen or 0.65) + STOP_GRACE_S
          end
          return
        end
      end
    end
    if queueHead > 1 then audioQueue, queueHead = {}, 1 end
  end

  local function compileAll()
    notes = {}
    if not rawNotes then return end
    for i, rn in ipairs(rawNotes) do
      local compiled = composer.compileNote(rn, { voice = cfg.voice, style = cfg.style })
      notes[i] = {
        id = rn.id,
        kind = rn.kind,
        startS = rn.startS,
        endS = rn.endS,
        distBefore = rn.distBefore,
        distAfter = rn.distAfter,
        phrases = compiled.phrases,
        audioObjs = compiled.audioObjs,
        spokenDuration = compiled.spokenDuration,
        visualPacenotes = compiled.visualPacenotes,
      }
    end
  end

  function self.stop()
    clearAudioQueue()
    activeNotes = {}
    notes = {}
    rawNotes = nil
    nextIdx = 1
    lastCountdown = nil
    triggerGui('clearAllVisualPacenotes')
    syncOverlay(false)
  end

  -- Graceful stage-finish teardown: stop future calls and clear visuals while letting any active
  -- "over finish" audio clip finish playing naturally.
  function self.finish()
    audioQueue, queueHead = {}, 1
    activeNotes = {}
    notes = {}
    rawNotes = nil
    nextIdx = 1
    lastCountdown = nil
    triggerGui('clearAllVisualPacenotes')
    syncOverlay(false)
  end

  function self.loadAnalyzed(analyzedNotes, startS)
    self.stop()
    rawNotes = analyzedNotes or {}
    compileAll()
    local s0 = tonumber(startS) or 0
    while nextIdx <= #notes and notes[nextIdx].startS < s0 - STALE_SKIP_BEHIND_M do
      nextIdx = nextIdx + 1
    end
    syncOverlay(cfg.enabled and cfg.visualEnabled and #notes > 0)
    return #notes
  end

  function self.loadRoute(track, elev, startS, steps)
    local resampled = analyzer.resampleTrack(track, elev)
    if not resampled then
      self.stop()
      return 0
    end
    local analyzed = analyzer.analyze(resampled, { includeFinish = true, steps = steps })
    return self.loadAnalyzed(analyzed, startS)
  end

  function self.onCountdown(secondsLeft)
    if not (cfg.enabled and cfg.audioEnabled) then return end
    local n = math.ceil(math.max(0, secondsLeft or 0))
    if n >= 1 and n <= 5 and n ~= lastCountdown then
      lastCountdown = n
      enqueueClip(composer.compileSystemCall('countdown' .. tostring(n), { voice = cfg.voice }))
    end
  end

  function self.onGo()
    lastCountdown = nil
    if not (cfg.enabled and cfg.audioEnabled) then return end
    enqueueClip(composer.compileSystemCall('countdowngo', { voice = cfg.voice }))
  end

  function self.update(dtReal, s, speedMps)
    now = now + math.max(0, tonumber(dtReal) or 0)
    if not cfg.enabled then return end
    stepAudio(s)
    if #notes == 0 or not s then return end

    -- Clear active notes (and visuals) whose corner exit we have passed.
    while #activeNotes > 0 and s > activeNotes[1].endS + VISUAL_CLEAR_AFTER_M do
      local done = table.remove(activeNotes, 1)
      if done.serialNo then
        triggerGui('clearOneVisualPacenote', done.serialNo)
      end
    end

    -- Skip stale notes we already drove past (e.g., if queue fell behind or player jumped ahead).
    while nextIdx <= #notes and notes[nextIdx].startS < s - STALE_SKIP_BEHIND_M do
      nextIdx = nextIdx + 1
    end

    -- Trigger upcoming notes within the dynamic speed-scaled lookahead window.
    local queuedThisTick = 0
    while nextIdx <= #notes and #activeNotes < MAX_LOOKAHEAD_NOTES and queuedThisTick < 2 do
      local note = notes[nextIdx]
      local dTrig = M.triggerDistance(speedMps, cfg.leadTime, note.spokenDuration, MIN_TRIGGER_DIST_M)
      if (note.startS - s) > dTrig then break end

      nextIdx = nextIdx + 1
      queuedThisTick = queuedThisTick + 1

      if cfg.audioEnabled and note.audioObjs then
        for _, clip in ipairs(note.audioObjs) do enqueueClip(clip, note.endS) end
      end
      local serialNo = nil
      if cfg.visualEnabled and note.visualPacenotes and #note.visualPacenotes > 0 then
        serialCounter = serialCounter + 1
        serialNo = serialCounter
        triggerGui('showVisualPacenote2', {
          serialNo = serialCounter,
          visualPacenotes = note.visualPacenotes,
        })
      end
      activeNotes[#activeNotes + 1] = { endS = note.endS, serialNo = serialNo }
    end

    stepAudio(s)
  end

  function self.setEnabled(v)
    cfg.enabled = v and true or false
    if not cfg.enabled then
      clearAudioQueue()
      activeNotes = {}
      triggerGui('clearAllVisualPacenotes')
      syncOverlay(false)
    else
      syncOverlay(cfg.visualEnabled and #notes > 0)
    end
    return true
  end

  function self.setAudioEnabled(v)
    cfg.audioEnabled = v and true or false
    if not cfg.audioEnabled then clearAudioQueue() end
    return true
  end

  function self.setVisualEnabled(v)
    cfg.visualEnabled = v and true or false
    if not cfg.visualEnabled then
      for _, entry in ipairs(activeNotes) do entry.serialNo = nil end
      triggerGui('clearAllVisualPacenotes')
      syncOverlay(false)
    else
      syncOverlay(cfg.enabled and #notes > 0)
    end
    return true
  end

  function self.setVoice(id)
    local found = false
    for _, vp in ipairs(composer.VOICEPACKS) do
      if vp.id == id then found = true break end
    end
    if not found then return false, 'Unknown co-driver voice.' end
    cfg.voice = id
    if rawNotes then compileAll() end
    return true
  end

  function self.setStyle(style)
    if not composer.STYLES[style] then return false, 'Unknown pacenote style.' end
    cfg.style = style
    if rawNotes then compileAll() end
    return true
  end

  function self.setLeadTime(sec)
    sec = tonumber(sec)
    if not sec then return false, 'Invalid co-driver timing.' end
    cfg.leadTime = math.max(LEAD_MIN_S, math.min(LEAD_MAX_S, sec))
    return true
  end

  function self.status()
    return {
      enabled = cfg.enabled,
      audioEnabled = cfg.audioEnabled,
      visualEnabled = cfg.visualEnabled,
      voice = cfg.voice,
      style = cfg.style,
      leadTime = cfg.leadTime,
      noteCount = #notes,
      nextIndex = nextIdx,
    }
  end

  return self
end

return M
