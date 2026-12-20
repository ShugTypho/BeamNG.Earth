import assert from 'node:assert/strict'
import { readFileSync } from 'node:fs'
import vm from 'node:vm'

const source = readFileSync(new URL('../ui/modules/apps/EarthRally/app.js', import.meta.url), 'utf8')
let factory
let handler
let intervalCallback
let cleared = false
const calls = []
let available = false
let pendingPoll = null
let deferPoll = false
const snapshot = {
  stages: ['Test stage', 'Second stage'], selected: 1, state: 'ready', message: 'Waiting', elapsed: 61.25,
  countdown: 0, nextCheckpoint: 1, checkpointCount: 1, held: false, routeReady: true
}
const scope = {
  $evalAsync(fn) { fn() },
  $on(name, fn) { if (name === '$destroy') handler = fn }
}
const context = {
  angular: { module() { return { directive(_, value) { factory = value[0] } } } },
  bngApi: { engineLua(code, callback) {
    calls.push(code)
    if (code.includes('e.status()')) {
      if (deferPoll) { pendingPoll = callback; deferPoll = false } else callback(available ? snapshot : null)
    } else {
      if (code.includes('e.select(2)')) snapshot.selected = 2
      callback({ ok: true })
    }
  } },
  setInterval(fn) { intervalCallback = fn; return 42 },
  clearInterval(id) { cleared = id === 42 },
  isFinite
}
vm.runInNewContext(source, context)
factory().link(scope)
assert.match(scope.error, /not loaded/)
available = true
intervalCallback()
assert.equal(scope.error, '')
assert.equal(scope.timer, '01:01.25')
assert.equal(scope.formatDelta(-1.25), '-00:01.25')
assert.equal(scope.formatDelta(30), '+00:30.00')
assert.match(factory().template, /Personal best:/)
assert.match(factory().template, /splitDelta/)
assert.equal(scope.stages[0].name, 'Test stage')
assert.match(scope.displayMessage(), /GPS route ready/)
snapshot.stages = { 1: 'Test stage', 2: 'Second stage' }
intervalCallback()
assert.equal(scope.stages[0].name, 'Test stage')
scope.toggleStages()
assert.equal(scope.stageMenuOpen, true)
const existingStages = scope.stages
intervalCallback()
assert.equal(scope.stageMenuOpen, true)
assert.equal(scope.stages, existingStages)
deferPoll = true
intervalCallback()
scope.selectStage(2)
assert.equal(scope.stageMenuOpen, false)
assert.ok(calls.some(code => code.includes('e.select(2)')))
pendingPoll({ ...snapshot, selected: 1 })
intervalCallback()
assert.equal(scope.selected, 2)
assert.equal(scope.selectedStageName(), 'Second stage')
scope.action('start')
assert.ok(calls.some(code => code.includes('e.start()')))
scope.action('race')
assert.ok(calls.some(code => code.includes('e.race()')))
assert.equal(scope.formatGap(40), '40 m ahead')
assert.equal(scope.formatGap(-12.4), '12 m behind')
assert.equal(scope.formatGap(2), 'level with you')
assert.equal(scope.formatSpeed(25), '90 km/h')
assert.match(factory().template, /action\('race'\)/)
assert.match(factory().template, /toggleAvoidCars\(\)/)
scope.toggleAvoidCars()
assert.ok(calls.some(code => code.includes('e.setAvoidCars(false)')))
snapshot.avoidCars = false
intervalCallback()
scope.toggleAvoidCars()
assert.ok(calls.some(code => code.includes('e.setAvoidCars(true)')))
assert.match(factory().template, /toggleRacing\(\)/)
scope.toggleRacing()
assert.ok(calls.some(code => code.includes('e.setRacing(false)')))
snapshot.racing = false
intervalCallback()
scope.toggleRacing()
assert.ok(calls.some(code => code.includes('e.setRacing(true)')))
assert.match(factory().template, /toggleRubberBand\(\)/)
scope.toggleRubberBand()
assert.ok(calls.some(code => code.includes('e.setRubberBand(true)')))
snapshot.rubberBand = true
intervalCallback()
scope.toggleRubberBand()
assert.ok(calls.some(code => code.includes('e.setRubberBand(false)')))
assert.match(factory().template, /toggleGripAssist\(\)/)
scope.toggleGripAssist()
assert.ok(calls.some(code => code.includes('e.setGripAssist(true)')))
snapshot.gripAssist = true
intervalCallback()
scope.toggleGripAssist()
assert.ok(calls.some(code => code.includes('e.setGripAssist(false)')))
assert.match(factory().template, /toggleAiParams\(\)/)
scope.toggleAiParams()
assert.ok(calls.some(code => code.includes('e.setAiParams(false)')))
snapshot.aiParams = false
intervalCallback()
scope.toggleAiParams()
assert.ok(calls.some(code => code.includes('e.setAiParams(true)')))
assert.match(factory().template, /action\('watch'\)/)
scope.action('watch')
assert.ok(calls.some(code => code.includes('e.watch()')))
scope.toggleAiLab()
assert.equal(scope.showAiLab, true)
snapshot.ai = {
  turnForceCoef: 3.5, edgeDist: 0.0, awarenessForceCoef: 0.25,
  lookAheadKv: 0.6, staticFrictionCoefMult: 1.05, boostAccel: 1.0, debugDraw: 'off'
}
intervalCallback()
scope.stepParam('turnForceCoef', 0.25)
assert.ok(calls.some(code => code.includes('e.setParam("turnForceCoef", 3.75)')))
scope.stepParam('boostAccel', -0.25)
assert.ok(calls.some(code => code.includes('e.setParam("boostAccel", 0.75)')))
scope.stepParam('notARealParam', 1)
assert.ok(!calls.some(code => code.includes('notARealParam')))
scope.cycleDebugDraw()
assert.ok(calls.some(code => code.includes('e.setDebugDraw("trajectory")')))
snapshot.ai.debugDraw = 'trajectory'
intervalCallback()
assert.equal(scope.debugDrawLabel(), 'Trajectory')
scope.cycleDebugDraw()
assert.ok(calls.some(code => code.includes('e.setDebugDraw("speeds")')))
scope.applyPreset('stock')
assert.ok(calls.some(code => code.includes('e.applyPreset("stock")')))
scope.applyPreset('evil')
assert.ok(!calls.some(code => code.includes('e.applyPreset("evil")')))
assert.match(factory().template, /setRivalCount\(1\)/)
assert.match(factory().template, /cycleOpponentMode\(\)/)
scope.setRivalCount(1)
assert.ok(calls.some(code => code.includes('e.setRivalCount(2)')))
snapshot.rivalCount = 5
intervalCallback()
scope.setRivalCount(1)
assert.ok(calls.some(code => code.includes('e.setRivalCount(5)')))
assert.equal(scope.opponentModeLabel(), 'Match Class')
scope.cycleOpponentMode()
assert.ok(calls.some(code => code.includes('e.setOpponentMode("mirror")')))
snapshot.opponentMode = 'A'
intervalCallback()
assert.equal(scope.opponentModeLabel(), 'Class A')
assert.match(factory().template, /toggleRacingLine\(\)/)
scope.toggleRacingLine()
assert.ok(calls.some(code => code.includes('e.setRacingLine(true)')))
snapshot.racingLine = true
intervalCallback()
scope.toggleRacingLine()
assert.ok(calls.some(code => code.includes('e.setRacingLine(false)')))
snapshot.ai.lineMargin = 0.55
intervalCallback()
scope.stepParam('lineMargin', 0.1)
assert.ok(calls.some(code => code.includes('e.setParam("lineMargin", 0.65)')))
scope.action('start();evil')
assert.ok(!calls.some(code => code.includes('evil')))
scope.selectStage(99)
assert.ok(!calls.some(code => code.includes('e.select(99)')))
handler()
assert.equal(cleared, true)
console.log('earth rally UI: passed')
