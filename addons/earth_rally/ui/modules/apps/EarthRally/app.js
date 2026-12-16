angular.module('beamng.apps')
.directive('earthRally', [function () {
  return {
    template:
      '<div class="bngApp" style="box-sizing:border-box;width:100%;height:100%;padding:10px;' +
      'background:rgba(10,12,16,.88);color:white;overflow:auto;">' +
        '<strong>Earth Rally</strong>' +
        '<button style="display:block;width:100%;margin:8px 0;text-align:left" ng-click="toggleStages()" ' +
          'ng-disabled="busy || active || !stages.length" aria-haspopup="true" aria-expanded="{{stageMenuOpen}}">' +
          '{{ selectedStageName() }} &#9662;</button>' +
        '<div ng-if="stageMenuOpen" style="max-height:100px;overflow:auto">' +
          '<button style="display:block;width:100%;text-align:left" ng-repeat="s in stages track by s.index" ' +
            'ng-click="selectStage(s.index)">{{ s.name }}</button>' +
        '</div>' +
        '<div style="font-size:24px;font-variant-numeric:tabular-nums">{{ timer }}</div>' +
        '<div ng-if="data.bestTime != null">Personal best: {{ formatTime(data.bestTime) }}</div>' +
        '<div ng-if="data.penalty > 0">Penalties: +{{ formatTime(data.penalty) }}</div>' +
        '<div ng-if="data.splitIndex">Checkpoint {{ data.splitIndex }} vs previous best: ' +
          '{{ data.splitDelta == null ? "--" : formatDelta(data.splitDelta) }}</div>' +
        '<div ng-if="data.state === \'countdown\'">Starting in {{ data.countdown }}</div>' +
        '<div ng-if="data.state === \'running\'">Checkpoint {{ data.nextCheckpoint }} / {{ data.checkpointCount }}</div>' +
        '<div ng-if="data.race.active && data.race.state === \'racing\'">Rival: ' +
          '{{ data.race.holding ? "waiting for you" : formatGap(data.race.gap) }}' +
          '<span ng-if="!data.race.holding && data.race.speedCap != null"> &middot; cap {{ formatSpeed(data.race.speedCap) }}</span>' +
          ' &middot; checkpoint {{ data.race.checkpoints }} / {{ data.checkpointCount }}</div>' +
        '<div ng-if="data.race.active && data.race.state === \'finished\'">Rival finished: {{ formatTime(data.race.finishTime) }}</div>' +
        '<div ng-if="data.race.active && data.race.delta != null">Checkpoint vs rival: {{ formatDelta(data.race.delta) }}</div>' +
        '<div ng-if="data.race.result" style="font-weight:bold">{{ data.race.result }}</div>' +
        '<div ng-if="data.race.note" style="color:#ffcb60">{{ data.race.note }}</div>' +
        '<div style="margin:5px 0;min-height:32px">{{ error || displayMessage() }}</div>' +
        '<div ng-if="data.markerWarning" style="color:#ffcb60">{{ data.markerWarning }}</div>' +
        '<div ng-if="data.scoreWarning" style="color:#ffcb60">{{ data.scoreWarning }}</div>' +
        '<div>Rival aggression: <button ng-click="setAggression(-0.1)" ng-disabled="busy">-</button> ' +
          '{{ (data.aggression != null ? data.aggression : 1.0) | number:1 }} ' +
          '<button ng-click="setAggression(0.1)" ng-disabled="busy">+</button></div>' +
        '<div>Avoid cars: <button ng-click="toggleAvoidCars()" ng-disabled="busy">' +
          '{{ data.avoidCars !== false ? \'On\' : \'Off\' }}</button></div>' +
        '<div>Race mode: <button ng-click="toggleRacing()" ng-disabled="busy">' +
          '{{ data.racing !== false ? \'On\' : \'Off\' }}</button></div>' +
        '<div>Rubberband: <button ng-click="toggleRubberBand()" ng-disabled="busy">' +
          '{{ data.rubberBand ? \'On\' : \'Off\' }}</button></div>' +
        '<div>Grip assist: <button ng-click="toggleGripAssist()" ng-disabled="busy">' +
          '{{ data.gripAssist ? \'On\' : \'Off\' }}</button></div>' +
        '<div>AI skill params: <button ng-click="toggleAiParams()" ng-disabled="busy">' +
          '{{ data.aiParams !== false ? \'On\' : \'Off\' }}</button></div>' +
        '<button ng-click="action(\'teleport\')" ng-disabled="busy || active || !stages.length">Teleport</button> ' +
        '<button ng-click="action(\'start\')" ng-disabled="busy || !data.routeReady || ' +
          '(data.state !== \'ready\' && data.state !== \'finished\')">Start</button> ' +
        '<button ng-click="action(\'race\')" ng-disabled="busy || !data.routeReady || ' +
          '(data.state !== \'ready\' && data.state !== \'finished\')">Race</button> ' +
        '<button ng-click="action(\'cancel\')" ng-disabled="busy || (!active && !data.held)">Cancel</button> ' +
        '<button ng-click="action(\'reload\')" ng-disabled="busy || active || data.held">Reload stages</button>' +
      '</div>',
    replace: true,
    link: function (scope) {
      scope.data = {}
      scope.stages = []
      scope.timer = '00:00.00'
      scope.error = ''
      scope.busy = false
      scope.stageMenuOpen = false
      var polling = false
      var revision = 0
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
        if (scope.data.state === 'ready' && scope.data.routeReady) return 'GPS route ready. Stop at the start, then press Start.'
        return scope.data.message || ''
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
        if (['teleport', 'start', 'race', 'cancel', 'reload'].indexOf(method) !== -1) call(method)
      }
      scope.setAggression = function (step) {
        var current = scope.data.aggression != null ? Number(scope.data.aggression) : 1.0
        var next = Math.round((current + step) * 10) / 10
        if (isFinite(next)) call('setAggression', Math.max(0.3, Math.min(1.5, next)))
      }
      scope.toggleAvoidCars = function () {
        call('setAvoidCars', scope.data.avoidCars === false ? 'true' : 'false')
      }
      scope.toggleRacing = function () {
        call('setRacing', scope.data.racing === false ? 'true' : 'false')
      }
      scope.toggleRubberBand = function () {
        call('setRubberBand', scope.data.rubberBand ? 'false' : 'true')
      }
      scope.toggleGripAssist = function () {
        call('setGripAssist', scope.data.gripAssist ? 'false' : 'true')
      }
      scope.toggleAiParams = function () {
        call('setAiParams', scope.data.aiParams === false ? 'true' : 'false')
      }
      scope.selectedStageName = function () {
        var selected = scope.stages[Number(scope.selected) - 1]
        return selected ? selected.name : 'Select a stage'
      }
      scope.toggleStages = function () {
        if (!scope.busy && !scope.active && scope.stages.length) scope.stageMenuOpen = !scope.stageMenuOpen
      }
      scope.selectStage = function (index) {
        var n = Number(index)
        if (!scope.busy && !scope.active && isFinite(n) && Math.floor(n) === n && n > 0 && n <= scope.stages.length) {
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
