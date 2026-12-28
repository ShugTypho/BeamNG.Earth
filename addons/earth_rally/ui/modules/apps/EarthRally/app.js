angular.module('beamng.apps')
.directive('earthRally', [function () {
  return {
    template:
      '<div class="bngApp" style="box-sizing:border-box;width:100%;height:100%;padding:10px;' +
      'background:rgba(10,12,16,.88);color:white;overflow:auto;">' +
        '<strong>Earth Rally</strong>' +
        '<button style="display:block;width:100%;margin:8px 0;text-align:left" ng-click="toggleStages()" ' +
          'ng-disabled="busy || active" aria-haspopup="true" aria-expanded="{{stageMenuOpen}}">' +
          '{{ selectedStageName() }} &#9662;</button>' +
        '<div ng-if="stageMenuOpen" style="max-height:120px;overflow:auto">' +
          '<button style="display:block;width:100%;text-align:left" ng-click="selectStage(0)">' +
            '{{ gpsStageLabel() }}</button>' +
          '<button style="display:block;width:100%;text-align:left" ng-repeat="s in stages track by s.index" ' +
            'ng-click="selectStage(s.index)">{{ s.name }}</button>' +
        '</div>' +
        '<div style="font-size:24px;font-variant-numeric:tabular-nums">{{ timer }}</div>' +
        '<div ng-if="data.bestTime != null">Personal best: {{ formatTime(data.bestTime) }}</div>' +
        '<div ng-if="data.parTarget" style="font-size:12px;color:#e2e8f0">' +
          '<span style="color:#facc15">Gold {{ formatTime(data.parTarget.gold) }}</span> &middot; ' +
          '<span style="color:#cbd5e1">Silver {{ formatTime(data.parTarget.silver) }}</span> &middot; ' +
          '<span style="color:#d97706">Bronze {{ formatTime(data.parTarget.bronze) }}</span>' +
          '<span style="color:#94a3b8"> ({{ data.parTarget.className || "?" }}<span ng-if="data.parTarget.pi"> PI {{ data.parTarget.pi | number:0 }}</span>, {{ data.parTarget.avgKmh | number:0 }} km/h)</span>' +
        '</div>' +
        '<div ng-if="data.parMedal" style="font-weight:bold;color:#facc15">Medal: {{ data.parMedal }}</div>' +
        '<div ng-if="data.penalty > 0">Penalties: +{{ formatTime(data.penalty) }}</div>' +
        '<div ng-if="data.splitIndex">Checkpoint {{ data.splitIndex }} vs previous best: ' +
          '{{ data.splitDelta == null ? "--" : formatDelta(data.splitDelta) }}</div>' +
        '<div ng-if="data.state === \'countdown\'">Starting in {{ data.countdown }}</div>' +
        '<div ng-if="data.state === \'running\'">Checkpoint {{ data.nextCheckpoint }} / {{ data.checkpointCount }}</div>' +
        '<div ng-if="data.watchMode" style="color:#7dd3fc">Watching AI &middot; crashes: {{ data.aiTest.crashes || 0 }}</div>' +
        '<div ng-if="data.loggingRival && !data.watchMode" style="color:#7dd3fc">Logging Rival #1 &middot; crashes: {{ data.aiTest.crashes || 0 }}</div>' +
        '<div ng-if="data.race.active && data.race.count > 1" style="font-weight:bold">' +
          'Pos {{ data.race.position }} / {{ data.race.total }}' +
          '<span ng-if="data.race.aheadGap != null"> &middot; {{ formatGap(data.race.aheadGap) }}</span>' +
          '<span ng-if="data.race.behindGap != null"> &middot; {{ formatGap(data.race.behindGap) }}</span>' +
        '</div>' +
        '<div ng-if="data.race.active && !(data.race.count > 1) && data.race.state === \'racing\'">Rival: ' +
          '{{ data.race.holding ? "waiting for you" : formatGap(data.race.gap) }}' +
          '<span ng-if="!data.race.holding && data.race.speedCap != null"> &middot; cap {{ formatSpeed(data.race.speedCap) }}</span>' +
          ' &middot; checkpoint {{ data.race.checkpoints }} / {{ data.checkpointCount }}</div>' +
        '<div ng-if="data.race.active && !(data.race.count > 1) && data.race.state === \'finished\'">Rival finished: {{ formatTime(data.race.finishTime) }}</div>' +
        '<div ng-if="data.race.active && !(data.race.count > 1) && data.race.delta != null">Checkpoint vs rival: {{ formatDelta(data.race.delta) }}</div>' +
        '<div ng-if="data.race.result" style="font-weight:bold">{{ data.race.result }}</div>' +
        '<div ng-if="data.race.standings && data.race.standings.length > 2" style="margin:4px 0;font-size:12px">' +
          '<div ng-repeat="row in data.race.standings track by $index" ng-style="row.isPlayer ? {\'font-weight\':\'bold\',\'color\':\'#7dd3fc\'} : {}">' +
            '{{ $index + 1 }}. {{ row.name }}<span ng-if="row.className"> [{{ row.className }}]</span>: ' +
            '{{ row.finished ? formatTime(row.finishTime) : (row.lost ? "DNF" : (row.gap != null ? formatGap(row.gap) : "racing")) }}' +
          '</div>' +
        '</div>' +
        '<div ng-if="data.race.note" style="color:#ffcb60">{{ data.race.note }}</div>' +
        '<div style="margin:5px 0;min-height:32px">{{ error || displayMessage() }}</div>' +
        '<div ng-if="data.markerWarning" style="color:#ffcb60">{{ data.markerWarning }}</div>' +
        '<div ng-if="data.scoreWarning" style="color:#ffcb60">{{ data.scoreWarning }}</div>' +
        '<div ng-if="data.aiTest && data.aiTest.warning" style="color:#ffcb60">{{ data.aiTest.warning }}</div>' +
        '<div style="margin:2px 0;font-size:12px;color:#cbd5e1">' +
          'Mode: {{ rivalCount() === 0 ? \'Time Trial\' : rivalCount() + (rivalCount() === 1 ? \' Rival\' : \' Rivals\') + \' (\' + opponentModeLabel() + \')\' }}' +
        '</div>' +
        '<div style="margin:4px 0">' +
          '<button ng-click="action(\'teleport\')" ng-disabled="busy || active || !canTeleport()">Teleport</button> ' +
          '<button ng-click="action(\'start\')" ng-disabled="busy || !canStart()">Start</button> ' +
          '<button ng-click="action(\'cancel\')" ng-disabled="busy || (!active && !data.held)">Cancel</button> ' +
          '<button ng-click="action(\'estimatePar\')" ng-disabled="busy || !data.routeReady">Estimate Par</button> ' +
          '<button ng-click="toggleAiMenu()">{{ showAiMenu ? \'Hide AI Menu\' : \'AI Menu\' }}</button> ' +
          '<button ng-click="toggleCodriverMenu()">{{ showCodriverMenu ? \'Hide Co-Driver\' : \'Co-Driver\' }}</button>' +
        '</div>' +
        '<div ng-if="showCodriverMenu" style="margin:6px 0;padding:6px;border:1px solid rgba(255,255,255,.2);font-size:12px">' +
          '<div>Pacenotes: <button ng-click="togglePacenotes()" ng-disabled="busy">' +
            '{{ pacenoteVal(\'enabled\', true) ? \'On\' : \'Off\' }}</button> ' +
            '<span ng-if="data.pacenotes && data.pacenotes.noteCount > 0" style="color:#94a3b8">({{ data.pacenotes.noteCount }} calls)</span></div>' +
          '<div style="margin:4px 0">Voice: <button ng-click="cycleVoice()" ng-disabled="busy">{{ voiceLabel() }}</button> ' +
            'Style: <button ng-click="toggleStyle()" ng-disabled="busy">{{ styleLabel() }}</button></div>' +
          '<div>Timing lead: <button ng-click="stepLeadTime(-0.25)" ng-disabled="busy">-</button> ' +
            '{{ pacenoteVal(\'leadTime\', 3.5) | number:2 }}s ' +
            '<button ng-click="stepLeadTime(0.25)" ng-disabled="busy">+</button></div>' +
          '<div style="margin:4px 0">Audio: <button ng-click="togglePaceAudio()" ng-disabled="busy">' +
            '{{ pacenoteVal(\'audioEnabled\', true) ? \'On\' : \'Off\' }}</button> ' +
            'Visuals: <button ng-click="togglePaceVisual()" ng-disabled="busy">' +
            '{{ pacenoteVal(\'visualEnabled\', true) ? \'On\' : \'Off\' }}</button></div>' +
        '</div>' +
        '<div ng-if="showAiMenu" style="margin:6px 0;padding:6px;border:1px solid rgba(255,255,255,.2);font-size:12px">' +
          '<div>Rivals: <button ng-click="setRivalCount(-1)" ng-disabled="busy || active">-</button> ' +
            '{{ rivalCount() === 0 ? \'0 (Time Trial)\' : rivalCount() }} ' +
            '<button ng-click="setRivalCount(1)" ng-disabled="busy || active">+</button> ' +
            '<button ng-click="cycleOpponentMode()" ng-disabled="busy || active || rivalCount() === 0">{{ opponentModeLabel() }}</button></div>' +
          '<div style="margin:4px 0"><button ng-click="action(\'watch\')" ng-disabled="busy || !canStart()">Watch AI</button> ' +
            '<button ng-click="toggleLogRival()" ng-disabled="busy || active">Log rival #1: {{ data.logRival ? \'On\' : \'Off\' }}</button></div>' +
          '<div>Rival aggression: <button ng-click="setAggression(-0.05)" ng-disabled="busy">-</button> ' +
            '{{ (data.aggression != null ? data.aggression : 1.0) | number:2 }} ' +
            '<button ng-click="setAggression(0.05)" ng-disabled="busy">+</button></div>' +
          '<div>Straight agg bonus: <button ng-click="stepParam(\'aggStraightBonus\', -0.05)" ng-disabled="busy">-</button> ' +
            '{{ aiParam(\'aggStraightBonus\', 0.35) | number:2 }} ' +
            '<button ng-click="stepParam(\'aggStraightBonus\', 0.05)" ng-disabled="busy">+</button></div>' +
          '<div>Avoid cars: <button ng-click="toggleAvoidCars()" ng-disabled="busy">' +
            '{{ data.avoidCars !== false ? \'On\' : \'Off\' }}</button></div>' +
          '<div>Pedal assist: <button ng-click="togglePedalAssist()" ng-disabled="busy">' +
            '{{ data.pedalAssist !== false ? \'On\' : \'Off\' }}</button></div>' +
          '<div>Custom AI: <button ng-click="toggleCustomDriver()" ng-disabled="busy">' +
            '{{ data.customDriver ? \'On\' : \'Off\' }}</button></div>' +
          '<div>AI skill params: <button ng-click="toggleAiParams()" ng-disabled="busy">' +
            '{{ data.aiParams !== false ? \'On\' : \'Off\' }}</button> ' +
            '<button ng-click="toggleAiLab()">{{ showAiLab ? \'Hide AI Lab\' : \'AI Lab\' }}</button></div>' +
          '<div ng-if="showAiLab" style="margin:6px 0;padding:6px;border:1px solid rgba(255,255,255,.15);font-size:12px">' +
            '<div>Debug draw: <button ng-click="cycleDebugDraw()" ng-disabled="busy">{{ debugDrawLabel() }}</button></div>' +
            '<div style="margin:4px 0">Preset: ' +
              '<button ng-click="applyPreset(\'stock\')" ng-disabled="busy">Stock</button> ' +
              '<button ng-click="applyPreset(\'rally\')" ng-disabled="busy">Rally</button></div>' +
            '<div ng-style="data.aiParams === false ? {\'opacity\':0.45} : {}">' +
            '<div>Turn force: <button ng-click="stepParam(\'turnForceCoef\', -0.25)" ng-disabled="busy">-</button> ' +
              '{{ aiParam(\'turnForceCoef\', 3.5) | number:2 }} ' +
              '<button ng-click="stepParam(\'turnForceCoef\', 0.25)" ng-disabled="busy">+</button></div>' +
            '<div>Edge dist: <button ng-click="stepParam(\'edgeDist\', -0.25)" ng-disabled="busy">-</button> ' +
              '{{ aiParam(\'edgeDist\', 0.0) | number:2 }} ' +
              '<button ng-click="stepParam(\'edgeDist\', 0.25)" ng-disabled="busy">+</button></div>' +
            '<div>Look-ahead Kv: <button ng-click="stepParam(\'lookAheadKv\', -0.05)" ng-disabled="busy">-</button> ' +
              '{{ aiParam(\'lookAheadKv\', 0.6) | number:2 }} ' +
              '<button ng-click="stepParam(\'lookAheadKv\', 0.05)" ng-disabled="busy">+</button></div>' +
            '<div>Friction mult: <button ng-click="stepParam(\'staticFrictionCoefMult\', -0.05)" ng-disabled="busy">-</button> ' +
              '{{ aiParam(\'staticFrictionCoefMult\', 1.05) | number:2 }} ' +
              '<button ng-click="stepParam(\'staticFrictionCoefMult\', 0.05)" ng-disabled="busy">+</button></div>' +
            '<div>Awareness: <button ng-click="stepParam(\'awarenessForceCoef\', -0.05)" ng-disabled="busy">-</button> ' +
              '{{ aiParam(\'awarenessForceCoef\', 0.25) | number:2 }} ' +
              '<button ng-click="stepParam(\'awarenessForceCoef\', 0.05)" ng-disabled="busy">+</button></div>' +
            '</div>' +
            '<div>Line margin (m): <button ng-click="stepParam(\'lineMargin\', -0.10)" ng-disabled="busy">-</button> ' +
              '{{ aiParam(\'lineMargin\', 0.25) | number:2 }} ' +
              '<button ng-click="stepParam(\'lineMargin\', 0.10)" ng-disabled="busy">+</button></div>' +
            '<div ng-if="data.aiTest && data.aiTest.last" style="margin-top:6px;color:#cbd5e1">' +
              'Last AI run ({{ data.aiTest.last.reason }}): ' +
              '{{ data.aiTest.last.avgKmh }} avg / {{ data.aiTest.last.maxKmh }} max km/h &middot; ' +
              '{{ data.aiTest.last.crashes }} crashes &middot; ' +
              '{{ data.aiTest.last.offRoadS }}s off-road &middot; ' +
              '{{ (data.aiTest.last.getPathRate * 100) | number:0 }}% getPath' +
            '</div>' +
          '</div>' +
        '</div>' +
      '</div>',
    replace: true,
    link: function (scope) {
      scope.data = {}
      scope.stages = []
      scope.timer = '00:00.00'
      scope.error = ''
      scope.busy = false
      scope.stageMenuOpen = false
      scope.showAiMenu = false
      scope.showAiLab = false
      scope.showCodriverMenu = false
      var polling = false
      var revision = 0
      var PARAM_BOUNDS = {
        turnForceCoef: [0, 5],
        edgeDist: [-2, 2],
        awarenessForceCoef: [0, 2],
        lookAheadKv: [0.3, 1.0],
        staticFrictionCoefMult: [0.75, 1.5],
        lineMargin: [0.0, 1.5],
        aggStraightBonus: [0.1, 0.9],
      }
      var DEBUG_MODES = ['off', 'trajectory', 'speeds']
      var PRESETS = ['stock', 'rally']
      var OPPONENT_MODES = ['match', 'mirror', 'D', 'C', 'B', 'A', 'S', 'X']
      var VOICES = [
        { id: 'ak', label: 'Alex Kihurani (US)' },
        { id: 'dirtwheel', label: 'dirtwheel (US)' },
        { id: 'rh', label: 'HighDef (UK)' },
      ]
      function time(seconds) {
        var cs = Math.floor(Math.max(0, Number(seconds) || 0) * 100)
        var minutes = Math.floor(cs / 6000)
        var secs = Math.floor(cs / 100) % 60
        var fraction = cs % 100
        function pad(n) { return n < 10 ? '0' + n : String(n) }
        return pad(minutes) + ':' + pad(secs) + '.' + pad(fraction)
      }
      scope.formatTime = time
      scope.formatDelta = function (seconds) {
        return (seconds < 0 ? '-' : '+') + time(Math.abs(seconds))
      }
      scope.formatGap = function (metres) {
        if (metres == null) return '--'
        var m = Math.round(Math.abs(metres))
        return m < 5 ? 'level with you' : m + ' m ' + (metres > 0 ? 'ahead' : 'behind')
      }
      scope.formatSpeed = function (mps) {
        if (mps == null) return '--'
        return Math.round(Number(mps) * 3.6) + ' km/h'
      }
      function poll() {
        if (polling || scope.busy) return
        polling = true
        var requestedAt = revision
        bngApi.engineLua('(function() local e = rawget(_G, "earthRally_main") ' +
          'if e then return e.status() end return nil end)()', function (data) {
          polling = false
          scope.$evalAsync(function () {
            if (requestedAt !== revision) return
            if (!data) {
              scope.error = 'Earth Rally extension is not loaded. Enable the mod and restart the game.'
              return
            }
            if (scope.error === 'Earth Rally extension is not loaded. Enable the mod and restart the game.') scope.error = ''
            scope.data = data
            var names = data.stages || []
            if (!Array.isArray(names)) {
              names = Object.keys(names).sort(function (a, b) { return Number(a) - Number(b) }).map(function (key) { return names[key] })
            }
            if (names.length !== scope.stages.length || names.some(function (name, i) { return name !== scope.stages[i].name })) {
              scope.stages = names.map(function (name, i) { return { index: i + 1, name: name } })
            }
            scope.selected = data.selected
            scope.timer = time(data.elapsed)
            scope.active = ['teleporting', 'countdown', 'running'].indexOf(data.state) !== -1
            if (scope.active) scope.stageMenuOpen = false
          })
        })
      }
      scope.displayMessage = function () {
        if (scope.data.gpsMode && !scope.data.held && (scope.data.state === 'idle' || scope.data.state === 'ready')) {
          var msg = scope.data.message || ''
          var isDefault = !msg || msg === 'Plot a route on the map, stop, then press Start.' ||
            msg === 'Waiting for the GPS route. Check the map for errors.'
          if (scope.data.state === 'ready' && scope.data.routeReady) return 'GPS route ready. Stop, then press Start.'
          if (isDefault) {
            return scope.data.routeReady
              ? 'GPS route ready. Stop, then press Start.'
              : 'Plot a route on the map, stop, then press Start.'
          }
          return msg
        }
        if (scope.data.state === 'ready' && scope.data.routeReady) return 'GPS route ready. Stop at the start, then press Start.'
        return scope.data.message || ''
      }
      scope.canTeleport = function () {
        if (scope.data.canTeleport != null) return !!scope.data.canTeleport
        return !scope.data.gpsMode && scope.stages.length > 0
      }
      scope.canStart = function () {
        if (!scope.data.routeReady || scope.data.held) return false
        if (scope.data.gpsMode) return scope.data.state === 'idle' || scope.data.state === 'ready' || scope.data.state === 'finished'
        return scope.data.state === 'ready' || scope.data.state === 'finished'
      }
      function call(method, arg) {
        scope.busy = true
        scope.error = ''
        revision += 1
        var suffix = arg === undefined ? '' : String(arg)
        bngApi.engineLua('(function() local e = rawget(_G, "earthRally_main") ' +
          'if not e then return {ok=false, why="Earth Rally is not loaded."} end ' +
          'local ok, why = e.' + method + '(' + suffix + ') return {ok=ok, why=why} end)()', function (result) {
          scope.$evalAsync(function () {
            scope.busy = false
            if (!result || !result.ok) scope.error = (result && result.why) || 'Action failed.'
            poll()
          })
        })
      }
      scope.action = function (method) {
        if (['teleport', 'start', 'watch', 'cancel', 'estimatePar'].indexOf(method) !== -1) call(method)
      }
      scope.toggleAiMenu = function () {
        scope.showAiMenu = !scope.showAiMenu
      }
      scope.toggleCodriverMenu = function () {
        scope.showCodriverMenu = !scope.showCodriverMenu
      }
      scope.pacenoteVal = function (key, fallback) {
        var pn = scope.data.pacenotes
        return pn && pn[key] != null ? pn[key] : fallback
      }
      scope.togglePacenotes = function () {
        call('setPacenotesEnabled', scope.pacenoteVal('enabled', true) ? 'false' : 'true')
      }
      scope.togglePaceAudio = function () {
        call('setPacenotesAudio', scope.pacenoteVal('audioEnabled', true) ? 'false' : 'true')
      }
      scope.togglePaceVisual = function () {
        call('setPacenotesVisual', scope.pacenoteVal('visualEnabled', true) ? 'false' : 'true')
      }
      scope.voiceLabel = function () {
        var id = scope.pacenoteVal('voice', 'ak')
        for (var i = 0; i < VOICES.length; i++) {
          if (VOICES[i].id === id) return VOICES[i].label
        }
        return VOICES[0].label
      }
      scope.cycleVoice = function () {
        var id = scope.pacenoteVal('voice', 'ak')
        var idx = 0
        for (var i = 0; i < VOICES.length; i++) {
          if (VOICES[i].id === id) { idx = i; break }
        }
        var next = VOICES[(idx + 1) % VOICES.length]
        call('setPacenotesVoice', '"' + next.id + '"')
      }
      scope.styleLabel = function () {
        return scope.pacenoteVal('style', 'enthusiast') === 'casual' ? 'Casual' : 'Enthusiast (1-6)'
      }
      scope.toggleStyle = function () {
        var next = scope.pacenoteVal('style', 'enthusiast') === 'casual' ? 'enthusiast' : 'casual'
        call('setPacenotesStyle', '"' + next + '"')
      }
      scope.stepLeadTime = function (step) {
        var cur = Number(scope.pacenoteVal('leadTime', 3.5))
        var next = Math.round((cur + step) * 100) / 100
        if (isFinite(next)) call('setPacenotesLeadTime', Math.max(1.5, Math.min(6.0, next)))
      }
      scope.rivalCount = function () {
        return scope.data.rivalCount != null ? Number(scope.data.rivalCount) : 0
      }
      scope.setRivalCount = function (step) {
        var current = scope.rivalCount()
        var next = Math.max(0, Math.min(5, Math.floor(current + step)))
        if (isFinite(next)) call('setRivalCount', next)
      }
      scope.opponentModeLabel = function () {
        var mode = scope.data.opponentMode || 'match'
        if (mode === 'match') return 'Match Class'
        if (mode === 'mirror') return 'Mirror Car'
        return 'Class ' + mode
      }
      scope.cycleOpponentMode = function () {
        var current = scope.data.opponentMode || 'match'
        var idx = OPPONENT_MODES.indexOf(current)
        var next = OPPONENT_MODES[(idx + 1) % OPPONENT_MODES.length]
        call('setOpponentMode', '"' + next + '"')
      }
      scope.setAggression = function (step) {
        var current = scope.data.aggression != null ? Number(scope.data.aggression) : 1.0
        var next = Math.round((current + step) * 100) / 100
        if (isFinite(next)) call('setAggression', Math.max(0.3, Math.min(2.0, next)))
      }
      scope.toggleAvoidCars = function () {
        call('setAvoidCars', scope.data.avoidCars === false ? 'true' : 'false')
      }
      scope.toggleAiParams = function () {
        call('setAiParams', scope.data.aiParams === false ? 'true' : 'false')
      }
      scope.togglePedalAssist = function () {
        call('setPedalAssist', scope.data.pedalAssist === false ? 'true' : 'false')
      }
      scope.toggleCustomDriver = function () {
        call('setCustomDriver', scope.data.customDriver ? 'false' : 'true')
      }
      scope.toggleLogRival = function () {
        call('setLogRival', scope.data.logRival ? 'false' : 'true')
      }
      scope.toggleAiLab = function () {
        scope.showAiLab = !scope.showAiLab
      }
      scope.aiParam = function (name, fallback) {
        var ai = scope.data.ai
        return ai && ai[name] != null ? Number(ai[name]) : fallback
      }
      scope.stepParam = function (name, step) {
        var bounds = PARAM_BOUNDS[name]
        if (!bounds) return
        var current = scope.aiParam(name, bounds[0])
        var next = Math.round((current + step) * 100) / 100
        if (isFinite(next)) {
          next = Math.max(bounds[0], Math.min(bounds[1], next))
          call('setParam', '"' + name + '", ' + next)
        }
      }
      scope.debugDrawLabel = function () {
        var mode = scope.data.ai && scope.data.ai.debugDraw || 'off'
        return mode.charAt(0).toUpperCase() + mode.slice(1)
      }
      scope.cycleDebugDraw = function () {
        var current = scope.data.ai && scope.data.ai.debugDraw || 'off'
        var idx = DEBUG_MODES.indexOf(current)
        var next = DEBUG_MODES[(idx + 1) % DEBUG_MODES.length]
        call('setDebugDraw', '"' + next + '"')
      }
      scope.applyPreset = function (name) {
        if (PRESETS.indexOf(name) !== -1) call('applyPreset', '"' + name + '"')
      }
      scope.gpsStageLabel = function () {
        return scope.data.gpsName ? ('Current GPS: ' + scope.data.gpsName) : 'Current GPS Route'
      }
      scope.selectedStageName = function () {
        if (scope.data.gpsMode || scope.selected === 0) return scope.gpsStageLabel()
        var selected = scope.stages[Number(scope.selected) - 1]
        return selected ? selected.name : 'Select a stage'
      }
      scope.toggleStages = function () {
        if (!scope.busy && !scope.active) scope.stageMenuOpen = !scope.stageMenuOpen
      }
      scope.selectStage = function (index) {
        var n = Number(index)
        if (!scope.busy && !scope.active && isFinite(n) && Math.floor(n) === n && n >= 0 && n <= scope.stages.length) {
          scope.stageMenuOpen = false
          call('select', n)
        }
      }
      var interval = setInterval(poll, 250)
      poll()
      scope.$on('$destroy', function () { clearInterval(interval) })
    }
  }
}])
