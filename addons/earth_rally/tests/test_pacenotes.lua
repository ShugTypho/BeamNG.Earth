-- Unit tests for Earth Rally dynamic pacenotes (analyzer, composer, scheduler).
local dir = (arg and arg[0] or ''):match('^(.*[/\\])') or ''
package.path = dir .. '../lua/ge/extensions/?.lua;' .. package.path

local raceline = require('earthRally/raceline')
local analyzer = require('earthRally/pacenotes/analyzer')
local composer = require('earthRally/pacenotes/composer')
local scheduler = require('earthRally/pacenotes/scheduler')

local passed, failed = 0, 0
local function check(cond, msg)
  if cond then
    passed = passed + 1
  else
    failed = failed + 1
    print('FAIL: ' .. tostring(msg))
  end
end

-- Build a planar polyline from a sequence of segments:
-- { type = 'straight', len = m } or { type = 'arc', radius = m, angleDeg = deg, dir = 1|-1 } (1 = right, -1 = left)
-- Optional zFn(s) sets elevation along the track.
local function buildPath(segments, stepM, zFn)
  stepM = stepM or 5.0
  local pts, cum = {}, {}
  local x, y, heading, s = 0, 0, 0, 0 -- heading 0 = north (+Y), clockwise positive = right
  local function push()
    pts[#pts + 1] = { x = x, y = y, z = zFn and zFn(s) or 0, r = 3.5, junc = false }
    cum[#cum + 1] = s
  end
  push()
  for _, seg in ipairs(segments) do
    if seg.type == 'straight' then
      local steps = math.max(1, math.floor(seg.len / stepM + 0.5))
      local ds = seg.len / steps
      for _ = 1, steps do
        x = x + math.sin(heading) * ds
        y = y + math.cos(heading) * ds
        s = s + ds
        push()
      end
    elseif seg.type == 'arc' then
      local arcLen = seg.radius * math.rad(seg.angleDeg)
      local steps = math.max(2, math.floor(arcLen / stepM + 0.5))
      local ds = arcLen / steps
      local dH = (seg.dir or 1) * math.rad(seg.angleDeg) / steps
      for _ = 1, steps do
        heading = heading + 0.5 * dH
        x = x + math.sin(heading) * ds
        y = y + math.cos(heading) * ds
        heading = heading + 0.5 * dH
        s = s + ds
        push()
      end
    end
  end
  return raceline.resampleCenterline(pts, cum, s, { stepM = 5.0 })
end

-- 1. Signed curvature convention & hairpin / square / 1-6 classification
do
  local res = buildPath({
    { type = 'straight', len = 60 },
    { type = 'arc', radius = 12, angleDeg = 175, dir = 1 }, -- right hairpin
    { type = 'straight', len = 80 },
    { type = 'arc', radius = 15, angleDeg = 90, dir = -1 }, -- left square
    { type = 'straight', len = 100 },
    { type = 'arc', radius = 45, angleDeg = 60, dir = 1 },  -- 3 right (D = 90 m in [65, 116))
    { type = 'straight', len = 60 },
  })
  check(res ~= nil and #res.points > 40, 'raceline.resampleCenterline resamples synthetic track')
  local notes = analyzer.analyze(res, { includeFinish = true })
  check(#notes == 4, '3 corners + 1 finish detected (got ' .. #notes .. ')')

  local hp = notes[1].structured.items['4']
  check(hp.direction == 1, 'hairpin is right (+1)')
  check(hp.descriptor == 'hairpin' or hp.descriptor == 'tightHairpin', 'hairpin descriptor detected: ' .. tostring(hp.descriptor))

  local sq = notes[2].structured.items['4']
  check(sq.direction == -1, 'square is left (-1)')
  check(sq.descriptor == 'square', 'square descriptor detected: ' .. tostring(sq.descriptor))

  local c3 = notes[3].structured.items['4']
  check(c3.direction == 1 and c3.descriptor == nil, 'medium corner uses numeric intensity')
  local comp3 = composer.compileNote(notes[3], { voice = 'ak', style = 'enthusiast' })
  check(comp3.phrases[1] == 'three right', 'R=45m (D=90m) compiles to "three right" (got ' .. tostring(comp3.phrases[1]) .. ')')
  check(comp3.visualPacenotes[1].type == 'turn3' and comp3.visualPacenotes[1].isLeft == false, 'visual payload uses turn3 right')

  check(notes[4].kind == 'finish', 'final note is finish')
end

-- 2. Tightening & opening bends
do
  local resTight = buildPath({
    { type = 'straight', len = 50 },
    { type = 'arc', radius = 85, angleDeg = 35, dir = -1 },
    { type = 'arc', radius = 32, angleDeg = 55, dir = -1 },
    { type = 'straight', len = 50 },
  })
  local notesT = analyzer.analyze(resTight, { includeFinish = false })
  check(#notesT == 1, 'decreasing-radius bend merges into single corner (got ' .. #notesT .. ')')
  check(notesT[1].structured.items['4'].shape == 'tightens', 'tightens shape detected: ' .. tostring(notesT[1].structured.items['4'].shape))
  local ct = composer.compileNote(notesT[1])
  check(ct.visualPacenotes[1].turnModifier == 'mathGreaterThan', 'tightens visual uses mathGreaterThan icon')

  local resOpen = buildPath({
    { type = 'straight', len = 50 },
    { type = 'arc', radius = 32, angleDeg = 55, dir = 1 },
    { type = 'arc', radius = 85, angleDeg = 35, dir = 1 },
    { type = 'straight', len = 50 },
  })
  local notesO = analyzer.analyze(resOpen, { includeFinish = false })
  check(#notesO == 1, 'increasing-radius bend merges into single corner')
  check(notesO[1].structured.items['4'].shape == 'opens', 'opens shape detected: ' .. tostring(notesO[1].structured.items['4'].shape))
  local co = composer.compileNote(notesO[1])
  check(co.visualPacenotes[1].turnModifier == 'mathLessThan', 'opens visual uses mathLessThan icon')
end

-- 3. S-bend "into" link vs straight distance call & caution after long straight
do
  local res = buildPath({
    { type = 'straight', len = 240 },
    { type = 'arc', radius = 12, angleDeg = 160, dir = -1 }, -- hairpin left after 240m straight -> double caution
    { type = 'straight', len = 10 },
    { type = 'arc', radius = 45, angleDeg = 50, dir = 1 },   -- into 3 right
    { type = 'straight', len = 150 },
    { type = 'arc', radius = 70, angleDeg = 45, dir = -1 },  -- 4 left
    { type = 'straight', len = 40 },
  })
  local notes = analyzer.analyze(res, { includeFinish = false })
  check(#notes == 3, 'S-bend + following corner yields 3 notes (got ' .. #notes .. ')')
  check(notes[1].structured.items['1'].type == 'caution' and notes[1].structured.items['1'].level == 3,
    'hairpin after 240m straight gets double caution')

  local c1 = composer.compileNote(notes[1])
  local c2 = composer.compileNote(notes[2])
  check(c1.phrases[#c1.phrases] == 'into', 'short gap (<20m) emits "into" connector (got ' .. tostring(c1.phrases[#c1.phrases]) .. ')')
  check(c2.visualPacenotes[1].isInto == true, 'second S-bend card gets isInto chevron')
  check(c2.visualPacenotes[#c2.visualPacenotes].distance == '150', '150m straight renders "150" distance pill (got ' .. tostring(c2.visualPacenotes[#c2.visualPacenotes].distance) .. ')')
end

-- 4. Elevation crest & dip detection
do
  -- Gaussian bump (crest) at s = 120 m, height 4 m, sigma = 18 m -> d2z/ds2 at peak = -4/324 = -0.0123 (jump/crest)
  -- Gaussian dip at s = 260 m, depth -3.5 m, sigma = 18 m -> d2z/ds2 at trough = +0.0108 (dip)
  local res = buildPath({ { type = 'straight', len = 380 } }, 5.0, function(s)
    local d1 = (s - 120) / 18.0
    local d2 = (s - 260) / 18.0
    return 4.0 * math.exp(-0.5 * d1 * d1) - 3.5 * math.exp(-0.5 * d2 * d2)
  end)
  local notes = analyzer.analyze(res, { includeFinish = false })
  check(#notes == 2, 'crest + dip detected on straight (got ' .. #notes .. ')')
  check(notes[1].structured.items['2'].type == 'jump' or notes[1].structured.items['2'].type == 'crest',
    'convex bump emits jump/crest: ' .. tostring(notes[1].structured.items['2'].type))
  check(notes[2].structured.items['2'].type == 'dip',
    'concave trough emits dip: ' .. tostring(notes[2].structured.items['2'].type))
end

-- 5. Composer distance rounding & slugs
do
  check(composer.roundDistance(35) == nil, 'dist < 40m is link only')
  check(composer.roundDistance(46) == 50, '46m rounds to 50')
  check(composer.roundDistance(140) == 150, '140m rounds to 150')
  check(composer.roundDistance(1520) == 1500, '1520m rounds to 1500')
  local spoken, vis = composer.distancePhrase(1500)
  check(spoken == '1 point 5 km' and vis == '1.5 km', '1500m spoken/visual format')
  check(composer.phraseToSlug('1 point 5 km') == 'pacenote_1_point_5_km', '1.5km slug matches stock ogg')
  check(composer.phraseToSlug('double caution') == 'pacenote_double_caution', 'double caution slug matches stock ogg')
end

-- 6. Scheduler dynamic speed-scaled timing, audio queue, visual lifecycle & stale-note skip
do
  local dSlow = scheduler.triggerDistance(40 / 3.6, 3.5, 1.0, 25)
  local dFast = scheduler.triggerDistance(160 / 3.6, 3.5, 1.0, 25)
  local dCrawl = scheduler.triggerDistance(2.0, 3.5, 1.0, 25)
  check(dFast > dSlow * 3.5, 'high speed triggers much earlier than low speed')
  check(dCrawl == 25, 'crawl speed clamps to minTriggerDist (25m)')

  local played, guiEvents = {}, {}
  local nextCh = 100
  local sched = scheduler.new({
    playAudio = function(fname)
      played[#played + 1] = fname
      nextCh = nextCh + 1
      return nextCh
    end,
    stopAudio = function() end,
    triggerGui = function(hook, payload)
      guiEvents[#guiEvents + 1] = { hook = hook, payload = payload }
    end,
  })

  local res = buildPath({
    { type = 'straight', len = 200 },
    { type = 'arc', radius = 45, angleDeg = 60, dir = 1 },
    { type = 'straight', len = 200 },
    { type = 'arc', radius = 45, angleDeg = 60, dir = -1 },
    { type = 'straight', len = 80 },
  })
  local count = sched.loadAnalyzed(analyzer.analyze(res, { includeFinish = false }), 0)
  check(count == 2, 'scheduler loaded 2 notes')

  -- Countdown triggers 3, 2, 1, go once each
  sched.onCountdown(2.9)
  sched.onCountdown(2.5)
  sched.onCountdown(1.9)
  sched.onCountdown(0.8)
  sched.onGo()
  -- Step through countdown audio
  for _ = 1, 10 do sched.update(0.8, 0, 0) end
  check(#played >= 4, 'countdown + go played 4 system clips (got ' .. #played .. ')')

  -- At s = 10m and v = 10 m/s, corner 1 (at s ~ 200m) should NOT trigger yet.
  local beforeGui = #guiEvents
  sched.update(0.1, 10, 10)
  check(#guiEvents == beforeGui, 'corner far ahead does not trigger early at slow speed')

  -- At s = 120m and v = 30 m/s (108 km/h), d_trigger > 105m -> corner 1 triggers!
  sched.update(0.1, 120, 30)
  local sawShow = false
  for i = beforeGui + 1, #guiEvents do
    if guiEvents[i].hook == 'showVisualPacenote2' then sawShow = true end
  end
  check(sawShow, 'corner 1 triggers showVisualPacenote2 inside dynamic lookahead')

  -- After passing corner 1 exit (s = 265m), visual clears via clearOneVisualPacenote.
  local beforeClear = #guiEvents
  sched.update(0.1, 265, 20)
  local sawClearOne = false
  for i = beforeClear + 1, #guiEvents do
    if guiEvents[i].hook == 'clearOneVisualPacenote' then sawClearOne = true end
  end
  check(sawClearOne, 'passing corner exit fires clearOneVisualPacenote')

  -- Voice & style setters validate input
  check(sched.setVoice('dirtwheel') == true, 'setVoice accepts dirtwheel')
  check(sched.setVoice('bogus') == false, 'setVoice rejects unknown voice')
  check(sched.setStyle('casual') == true, 'setStyle accepts casual')
  check(sched.setLeadTime(4.25) == true and sched.status().leadTime == 4.25, 'setLeadTime updates status')
end

-- 7. Regression tests for review findings
do
  -- 7a. Sparse OSM vertices (300m apart) with dense DEM elev crest in the middle
  local trackMod = require('earthRally/rival/track')
  local sparsePts = {
    { lat = 47.0000, lon = 11.0000 },
    { lat = 47.0000 + (300.0 / 111195.0), lon = 11.0000 },
  }
  local sparseTrack = trackMod.track(sparsePts)
  local denseElev = {}
  for s = 0, 300, 10 do
    local d = (s - 150) / 18.0
    denseElev[#denseElev + 1] = { s, 4.0 * math.exp(-0.5 * d * d) }
  end
  local resSparse = analyzer.resampleTrack(sparseTrack, denseElev)
  local notesSparse = analyzer.analyze(resSparse, { includeFinish = false })
  check(#notesSparse == 1 and (notesSparse[1].structured.items['2'].type == 'jump' or notesSparse[1].structured.items['2'].type == 'crest'),
    'resampleTrack preserves DEM crest between sparse OSM vertices')

  -- 7b. Tightens when tighter exit arc is LONGER than gentler entry arc
  local resTightLong = buildPath({
    { type = 'straight', len = 40 },
    { type = 'arc', radius = 90, angleDeg = 20, dir = -1 }, -- ~31m gentle entry
    { type = 'arc', radius = 28, angleDeg = 95, dir = -1 }, -- ~46m tighter exit (>50% of arc)
    { type = 'straight', len = 40 },
  })
  local notesTL = analyzer.analyze(resTightLong, { includeFinish = false })
  check(#notesTL == 1 and notesTL[1].structured.items['4'].shape == 'tightens',
    'tightens detected even when tighter exit is >50% of corner arc')

  -- 7c. Intervening crest on fast straight does NOT suppress double caution on hairpin
  local resCrestHp = buildPath({
    { type = 'straight', len = 250 },
    { type = 'arc', radius = 12, angleDeg = 160, dir = 1 },
    { type = 'straight', len = 40 },
  }, 5.0, function(s)
    local d = (s - 160) / 18.0
    return 3.5 * math.exp(-0.5 * d * d)
  end)
  local notesCH = analyzer.analyze(resCrestHp, { includeFinish = false })
  check(#notesCH == 2 and notesCH[2].structured.items['1'].level == 3,
    'crest on fast straight does not suppress double caution on following hairpin')

  -- 7d. linkGapMs applied to into/and linkwords & casual style omits links/distances/shapes
  local resS = buildPath({
    { type = 'straight', len = 40 },
    { type = 'arc', radius = 45, angleDeg = 60, dir = -1 },
    { type = 'straight', len = 8 },
    { type = 'arc', radius = 45, angleDeg = 60, dir = 1 },
    { type = 'straight', len = 40 },
  })
  local notesS = analyzer.analyze(resS, { includeFinish = false })
  local compEnth = composer.compileNote(notesS[1], { voice = 'dirtwheel', style = 'enthusiast' })
  local lastClip = compEnth.audioObjs[#compEnth.audioObjs]
  check(lastClip and lastClip.category == 'linkword' and lastClip.gapAfterMs == -80,
    'linkword clip gets voicepack linkGapMs (-80 for dirtwheel)')
  local compCas = composer.compileNote(notesS[1], { voice = 'ak', style = 'casual' })
  check(#compCas.phrases == 1 and compCas.phrases[1] == 'medium left',
    'casual style emits "medium left" without linkword/length/distance')

  -- 7e. Audio-only mode (visualEnabled = false) still throttles lookahead to 2 notes & finish() preserves active clip
  local played2, stopped2 = {}, {}
  local chId = 500
  local sched2 = scheduler.new({
    playAudio = function(f) played2[#played2 + 1] = f; chId = chId + 1; return chId end,
    stopAudio = function(c) stopped2[#stopped2 + 1] = c end,
    triggerGui = function() end,
  })
  sched2.setVisualEnabled(false)
  local resChain = buildPath({
    { type = 'straight', len = 60 },
    { type = 'arc', radius = 25, angleDeg = 60, dir = 1 },
    { type = 'straight', len = 15 },
    { type = 'arc', radius = 25, angleDeg = 60, dir = -1 },
    { type = 'straight', len = 15 },
    { type = 'arc', radius = 25, angleDeg = 60, dir = 1 },
    { type = 'straight', len = 15 },
    { type = 'arc', radius = 25, angleDeg = 60, dir = -1 },
    { type = 'straight', len = 60 },
  })
  sched2.loadAnalyzed(analyzer.analyze(resChain, { includeFinish = false }), 0)
  -- At s = 40m and v = 45 m/s (dTrig > 160m, covering all 4 corners), only 2 notes should be triggered!
  sched2.update(0.05, 40, 45)
  sched2.update(0.05, 42, 45)
  check(sched2.status().nextIndex == 3,
    'audio-only mode throttles lookahead to MAX_LOOKAHEAD_NOTES=2 (nextIndex=' .. tostring(sched2.status().nextIndex) .. ')')
  local stopsBeforeFinish = #stopped2
  sched2.finish()
  check(#stopped2 == stopsBeforeFinish, 'finish() lets currently playing clip finish without stopping channel')
end

-- 8. Pure-geometry cautions, pace calls (care, brake, brakeOverCrest, twisty) & route-step junctions
do
  -- 8a. "care" on a 3 corner after >= 180m straight
  local resCare = buildPath({
    { type = 'straight', len = 200 },
    { type = 'arc', radius = 45, angleDeg = 55, dir = 1 }, -- 3 right (D = 90m)
    { type = 'straight', len = 40 },
  })
  local notesCare = analyzer.analyze(resCare, { includeFinish = false })
  check(#notesCare == 1 and notesCare[1].structured.items['1'].level == 1,
    '3 corner after 200m straight triggers care (level=1)')
  local compCare = composer.compileNote(notesCare[1])
  check(compCare.phrases[1] == 'care', 'care compiles as first spoken phrase')

  -- 8b. "brake" on tight corner after >= 180m straight
  local resBrake = buildPath({
    { type = 'straight', len = 200 },
    { type = 'arc', radius = 22, angleDeg = 70, dir = -1 }, -- 2 left (D = 44m)
    { type = 'straight', len = 40 },
  })
  local notesBrake = analyzer.analyze(resBrake, { includeFinish = false })
  check(#notesBrake == 1 and notesBrake[1].structured.items['1'].level == 2
    and notesBrake[1].structured.items['2'].type == 'brake',
    'tight corner after 200m straight triggers caution + brake')

  -- 8c. "brakeOverCrest" on tight corner over a crest
  local resBoc = buildPath({
    { type = 'straight', len = 80 },
    { type = 'arc', radius = 22, angleDeg = 70, dir = 1 }, -- apex around s = 93m
    { type = 'straight', len = 80 },
  }, 5.0, function(s)
    local d = (s - 93) / 18.0
    return 3.5 * math.exp(-0.5 * d * d)
  end)
  local notesBoc = analyzer.analyze(resBoc, { includeFinish = false })
  check(#notesBoc == 1 and notesBoc[1].structured.items['1'].level == 2
    and notesBoc[1].structured.items['2'].type == 'brakeOverCrest',
    'tight corner over crest triggers caution + brakeOverCrest')

  -- 8d. "twisty" on 3+ alternating corners with < 30m gaps
  local resTwisty = buildPath({
    { type = 'straight', len = 50 },
    { type = 'arc', radius = 45, angleDeg = 45, dir = 1 },
    { type = 'straight', len = 15 },
    { type = 'arc', radius = 45, angleDeg = 45, dir = -1 },
    { type = 'straight', len = 15 },
    { type = 'arc', radius = 45, angleDeg = 45, dir = 1 },
    { type = 'straight', len = 50 },
  })
  local notesTwisty = analyzer.analyze(resTwisty, { includeFinish = false })
  check(#notesTwisty == 3 and notesTwisty[1].structured.items['2'].type == 'twisty'
    and notesTwisty[2].structured.items['2'].type == nil,
    '3 alternating corners tag only the first corner with twisty')

  -- 8e. "atJunction" from api.gpsRoute().steps
  local resJunc = buildPath({
    { type = 'straight', len = 60 },
    { type = 'arc', radius = 15, angleDeg = 90, dir = 1 }, -- square right around s = 60..84m
    { type = 'straight', len = 60 },
  })
  local mockSteps = {
    { type = 'depart', offset = 0 },
    { type = 'turn', modifier = 'right', offset = 72 },
    { type = 'arrive', offset = 144 },
  }
  local notesJunc = analyzer.analyze(resJunc, { includeFinish = false, steps = mockSteps })
  check(#notesJunc == 1 and notesJunc[1].structured.items['5'].type == 'atJunction',
    'route step "turn" at corner offset tags corner with atJunction')
  local compJunc = composer.compileNote(notesJunc[1])
  local hasJuncPhrase = false
  for _, p in ipairs(compJunc.phrases) do if p == 'at junction' then hasJuncPhrase = true end end
  check(hasJuncPhrase, 'atJunction compiles to "at junction" phrase')
end

print(string.format('earth rally pacenotes: %d passed, %d failed', passed, failed))
os.exit(failed == 0 and 0 or 1)
