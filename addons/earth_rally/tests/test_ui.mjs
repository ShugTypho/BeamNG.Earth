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
assert.equal(scope.formatGap(40), '40 m ahead')
assert.equal(scope.formatGap(-12.4), '12 m behind')
assert.equal(scope.formatGap(2), 'level with you')
assert.equal(scope.formatSpeed(25), '90 km/h')
assert.ok(!/action\('race'\)/.test(factory().template))
assert.ok(!/action\('reload'\)/.test(factory().template))
assert.ok(!/toggleRacing\(\)/.test(factory().template))
assert.ok(!/toggleRubberBand\(\)/.test(factory().template))
assert.match(factory().template, /toggleAiMenu\(\)/)
assert.equal(scope.showAiMenu, false)
scope.toggleAiMenu()
assert.equal(scope.showAiMenu, true)
assert.match(factory().template, /toggleAvoidCars\(\)/)
scope.toggleAvoidCars()
assert.ok(calls.some(code => code.includes('e.setAvoidCars(false)')))
snapshot.avoidCars = false
intervalCallback()
scope.toggleAvoidCars()
assert.ok(calls.some(code => code.includes('e.setAvoidCars(true)')))
assert.ok(!/toggleGripAssist\(\)/.test(factory().template))
assert.ok(!/boostAccel/.test(factory().template))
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
  lookAheadKv: 0.6, staticFrictionCoefMult: 1.05, debugDraw: 'off'
}
intervalCallback()
scope.stepParam('turnForceCoef', 0.25)
assert.ok(calls.some(code => code.includes('e.setParam("turnForceCoef", 3.75)')))
scope.stepParam('boostAccel', -0.25)
assert.ok(!calls.some(code => code.includes('boostAccel')))
scope.stepParam('notARealParam', 1)
assert.ok(!calls.some(code => code.includes('notARealParam')))
scope.cycleDebugDraw()
assert.ok(calls.some(code => code.includes('e.setDebugDraw("trajectory")')))
snapshot.ai.debugDraw = 'trajectory'
intervalCallback()
assert.equal(scope.debugDrawLabel(), 'Trajectory')
scope.cycleDebugDraw()
assert.ok(calls.some(code => code.includes('e.setDebugDraw("speeds")')))
assert.doesNotMatch(factory().template, /applyPreset\(/)
assert.match(factory().template, /setRivalCount\(1\)/)
assert.match(factory().template, /cycleOpponentMode\(\)/)
assert.equal(scope.rivalCount(), 0)
scope.setRivalCount(-1)
assert.ok(calls.some(code => code.includes('e.setRivalCount(0)')))
scope.setRivalCount(1)
assert.ok(calls.some(code => code.includes('e.setRivalCount(1)')))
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
assert.doesNotMatch(factory().template, /toggleRacingLine\(\)/)
assert.match(factory().template, /togglePedalAssist\(\)/)
scope.togglePedalAssist()
assert.ok(calls.some(code => code.includes('e.setPedalAssist(false)')))
snapshot.pedalAssist = false
intervalCallback()
scope.togglePedalAssist()
assert.ok(calls.some(code => code.includes('e.setPedalAssist(true)')))
assert.match(factory().template, /toggleCustomDriver\(\)/)
scope.toggleCustomDriver()
assert.ok(calls.some(code => code.includes('e.setCustomDriver(false)')))
snapshot.customDriver = false
intervalCallback()
scope.toggleCustomDriver()
assert.ok(calls.some(code => code.includes('e.setCustomDriver(true)')))
snapshot.ai.lineMargin = 0.55
intervalCallback()
scope.stepParam('lineMargin', 0.1)
assert.ok(calls.some(code => code.includes('e.setParam("lineMargin", 0.65)')))
snapshot.ai.aggStraightBonus = 0.35
intervalCallback()
scope.stepParam('aggStraightBonus', 0.05)
assert.ok(calls.some(code => code.includes('e.setParam("aggStraightBonus", 0.4)')))
snapshot.ai.aggStraightBonus = 0.1
intervalCallback()
scope.stepParam('aggStraightBonus', -0.05)
assert.ok(calls.some(code => code.includes('e.setParam("aggStraightBonus", 0.1)')))
snapshot.ai.aggStraightBonus = 0.9
intervalCallback()
scope.stepParam('aggStraightBonus', 0.05)
assert.ok(calls.some(code => code.includes('e.setParam("aggStraightBonus", 0.9)')))
scope.action('start();evil')
assert.ok(!calls.some(code => code.includes('evil')))
scope.selectStage(0)
assert.ok(calls.some(code => code.includes('e.select(0)')))
snapshot.selected = 0
snapshot.gpsMode = true
snapshot.gpsName = 'Mount Wilson'
snapshot.state = 'idle'
snapshot.message = 'Plot a route on the map, stop, then press Start.'
snapshot.routeReady = true
snapshot.canTeleport = false
intervalCallback()
assert.equal(scope.selectedStageName(), 'Current GPS: Mount Wilson')
assert.equal(scope.canStart(), true)
assert.equal(scope.canTeleport(), false)
assert.match(scope.displayMessage(), /GPS route ready/)
snapshot.message = 'Stage cancelled: vehicle destroyed.'
intervalCallback()
assert.equal(scope.displayMessage(), 'Stage cancelled: vehicle destroyed.')
snapshot.held = true
intervalCallback()
assert.equal(scope.canStart(), false)
snapshot.held = false
snapshot.state = 'running'
intervalCallback()
assert.equal(scope.canStart(), false)
snapshot.state = 'finished'
snapshot.canTeleport = true
intervalCallback()
assert.equal(scope.canTeleport(), true)
scope.selectStage(99)
assert.ok(!calls.some(code => code.includes('e.select(99)')))
// Minimize toggle & status/progress helpers
assert.match(factory().template, /toggleMinimize\(\)/)
assert.equal(scope.minimized, false)
scope.stageMenuOpen = true
scope.toggleMinimize()
assert.equal(scope.minimized, true)
assert.equal(scope.stageMenuOpen, false)
scope.toggleMinimize()
assert.equal(scope.minimized, false)
// Mutually exclusive drawers
scope.showAiMenu = true
scope.toggleCodriverMenu()
assert.equal(scope.showCodriverMenu, true)
assert.equal(scope.showAiMenu, false)
scope.toggleAiMenu()
assert.equal(scope.showAiMenu, true)
assert.equal(scope.showCodriverMenu, false)
// Status badge & progress bar
snapshot.state = 'running'
snapshot.nextCheckpoint = 3
snapshot.checkpointCount = 4
intervalCallback()
assert.equal(scope.statusBadgeText(), 'LIVE')
assert.equal(scope.statusBadgeClass(), 'live')
assert.equal(scope.progressPct(), 50)
snapshot.state = 'countdown'
snapshot.countdown = 2
intervalCallback()
assert.equal(scope.statusBadgeText(), 'T-2')
assert.equal(scope.statusBadgeClass(), 'cd')
snapshot.state = 'finished'
snapshot.parMedal = 'Gold'
intervalCallback()
assert.equal(scope.statusBadgeText(), 'GOLD')
assert.equal(scope.statusBadgeClass(), 'gold')
assert.equal(scope.progressPct(), 100)
// +50m Fwd button & removal of markerWarning
assert.doesNotMatch(factory().template, /markerWarning/)
assert.match(factory().template, /action\('teleportForward'\)/)
snapshot.routeReady = true
snapshot.held = false
snapshot.state = 'running'
intervalCallback()
assert.equal(scope.canTeleportForward(), true)
scope.action('teleportForward')
assert.ok(calls.some(code => code.includes('e.teleportForward()')))
snapshot.state = 'countdown'
intervalCallback()
assert.equal(scope.canTeleportForward(), false)
snapshot.state = 'teleporting'
intervalCallback()
assert.equal(scope.canTeleportForward(), false)
// Verify every ng-click button in the template reaches its scope handler & real main.lua export
const mainLua = readFileSync(new URL('../lua/ge/extensions/earthRally/main.lua', import.meta.url), 'utf8')
const luaExports = new Set([...mainLua.matchAll(/^function M\.(\w+)\s*\(/gm)].map(m => m[1]))
const clickExprs = [...factory().template.matchAll(/ng-click="([^"]+)"/g)].map(m => m[1])
assert.ok(clickExprs.length >= 40, 'expected all UI buttons to have ng-click handlers')
const callsBeforeAudit = calls.length
snapshot.state = 'ready'
snapshot.held = false
snapshot.pacenotes = { enabled: true, audioEnabled: true, visualEnabled: true, voice: 'ak', style: 'enthusiast', leadTime: 3.5 }
intervalCallback()
const localOnly = new Set(['toggleMinimize', 'toggleStages', 'toggleCodriverMenu', 'toggleAiMenu', 'toggleAiLab'])
for (const expr of clickExprs) {
  const fnMatch = expr.match(/^(\w+)\((.*)\)$/)
  assert.ok(fnMatch, `unexpected ng-click expression: ${expr}`)
  const [, fnName] = fnMatch
  assert.equal(typeof scope[fnName], 'function', `missing scope.${fnName} for ng-click="${expr}"`)
  const before = calls.length
  const evalExpr = expr.replace(/\bs\.index\b/g, '2')
  vm.runInNewContext(`scope.${evalExpr}`, { scope })
  if (!localOnly.has(fnName)) {
    const emitted = calls.slice(before).filter(c => !c.includes('e.status()'))
    assert.ok(emitted.length > 0, `ng-click="${expr}" did not trigger any Lua call`)
    for (const code of emitted) {
      const m = code.match(/\be\.(\w+)\(/)
      assert.ok(m && luaExports.has(m[1]), `Lua call e.${m && m[1]} from ng-click="${expr}" not found in main.lua`)
    }
  }
}
assert.ok(calls.length > callsBeforeAudit)
handler()
assert.equal(cleared, true)
console.log(`earth rally UI: passed (${clickExprs.length} buttons verified against main.lua)`)
