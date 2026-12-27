# BeamNG.Earth Rally — Interfaces, Telemetry & Modeling Assumptions

This reference documents every boundary between the Earth Rally addon and BeamNG.drive / BeamNG.Earth, how UI controls map onto both AI stacks, how the zero-overhead Watch AI telemetry and offline analysis pipeline works, and the engineering assumptions and known limitations across the system.

All API calls, field names, defaults, and line numbers are verified directly against:
- `addons/earth_rally/lua/ge/extensions/earthRally/rival.lua` and `addons/earth_rally/lua/ge/extensions/earthRally/rival/{track,commands,pathfinder,steering,config,recovery}.lua`
- `addons/earth_rally/lua/ge/extensions/earthRally/main.lua` and `addons/earth_rally/lua/ge/extensions/earthRally/main/{route,pack,session}.lua`
- `addons/earth_rally/lua/ge/extensions/earthRally/aitest.lua`
- `addons/earth_rally/lua/ge/extensions/earthRally/raceline.lua`
- `addons/earth_rally/lua/ge/extensions/earthRally/roster.lua`
- `addons/earth_rally/lua/vehicle/extensions/earthRallyDriver.lua` and `addons/earth_rally/lua/vehicle/extensions/earthRallyDriver/{calibration,speedplan,navigation,overtake}.lua`
- `addons/earth_rally/lua/vehicle/extensions/earthRallyAssist.lua`
- `addons/earth_rally/ui/modules/apps/EarthRally/app.js`
- `addons/earth_rally/tests/analyze_runs.py`

---

## 1. BeamNG Read Interface

### 1.1 Game Engine (GE) Lua Reads

| API / Field | Source Citation | Return Type | Units | Frame | Purpose & Known Quirks |
|---|---|---|---|---|---|
| `map.getMap().nodes` | `rival.lua:781`, `1049`, `1948` | `table<id, {pos, radius, links}>` | `pos`: m, `radius`: m | World (BeamNG XY-up-Z) | Road navgraph nodes and single-sided `links` (`oneWay`, `inNode`, `drivability`, `inRadius`, `outRadius`). Rebuilt on rebases and tile streams; `buildLinks()` symmetrizes single-sided edges (`rival.lua:481-505`). |
| `map.getPath(startId, targetId, 0.5, 1e4)` | `rival.lua:690` | `table<int, nodeId>` or `nil` | — | Graph IDs | Built-in Dijkstra shortest path (`cutOffDrivability = 0.5`, `dirCoeff = 1e4`). Immune to dead-end pullouts, but can occasionally cross onto a wrong-way parallel carriageway; `pathGraph()` validates drivability, route distance (`<= 50 m`), monotonic progress (`>= prevS - 8`), and zig-zag dot product (`>= -0.5`) (`rival.lua:691-733`). |
| `map.findClosestRoad(vec3)` | `rival.lua:515`, `630`, `663`, `803` | `n1, n2, dist` | m | World | Nearest road edge endpoints and perpendicular distance. Returns `nil` when off-graph or outside `ROAD_REACH_M = 20 m`. |
| `map.objects[id].damage` | `rival.lua:1490-1493` | `number` | BeamNG damage units (0 = intact) | Vehicle | Polled **only** when `ext.telemetryActive` is true (Watch AI). Fallback when vehicle-side `beamstate.damage` is not being pushed (e.g., Stock AI Watch runs). |
| `obj:getPosition()` | `rival.lua:1420`, `1485` | `vec3` | m | World | Vehicle reference position (center/origin node). Converted to geo via `a.toGeo()` for track progress and checkpoint crossings. |
| `obj:getVelocity()` | `rival.lua:1203`, `1389`, `1499` | `vec3` | m/s | World | 3D linear velocity. Speed magnitude is used for stuck detection (`< 2 m/s`), horizon scaling, and obstacle velocity packing (`rival.lua:1203`). |
| `obj:getDirectionVector()` | `rival.lua:866`, `1503` | `vec3` (unit) | — | World | Vehicle forward axis. Used to construct `pinStart` tangent for `raceline.solve()` and to compute lateral velocity `vLat`. |
| `obj:getDirectionVectorUp()` | `rival.lua:1390`, `1503` | `vec3` (unit) | — | World | Vehicle up axis. `up.z < 0.35` (`FLIP_UP`) for `>= 1.5 s` (`FLIP_S`) triggers flip respawn (`rival.lua:64-65, 1394-1395`); also crossed with forward vector to get rightward unit vector for `vLat`. |
| `obj:getInitialWidth()` | `rival.lua:860-862`, `931-933` | `number` | m | Vehicle | Undeformed vehicle bounding width, clamped to `(0.5, 5.0)` with fallback `raceline.DEFAULT_CAR_WIDTH = 2.0 m`. Used to shrink the drivable corridor (`halfCorr = r - 0.5*carWidth - margin`). |
| `getPlayerVehicle(0)` / `getObjectByID(id)` | `main.lua:81, 86`, `rival.lua:464, 1194` | `BeamNGVehicle` or `nil` | — | Engine | Resolves player vehicle or rival handle by integer ID. Vehicle metadata read: `v:getID()`, `v.JBeam` / `v:getJBeamFilename()`, `v.partConfig` (`main.lua:311, 631`, `rival.lua:1434-1436`). |
| `castRayStatic(origin, dir, len)` | `main/route.lua` | `number` (hit distance) | m | World | Downward raycast during `alignVehicleToRoute()` to place the car accurately on elevated bridges/overpasses above raw terrain height. |
| `beamngEarth_api` (`toGeo`, `toGame`, `groundHeight`, `gps`, `gpsRoute`, `pose`, `inWorld`, `connected`, `ready`, `rebasing`) | `main.lua:71-78, 124-219`, `rival.lua:140, 522, 606, 614, 1473` | Various | `lat/lon`: deg; `x/y/z/groundHeight`: m; `speed`: m/s | Geo (WGS84) ↔ World | Requires API v1 with capabilities `'gpsRoute'`, `'routeGeometry'`, `'rebase'`. **Quirk:** `groundHeight(x, y)` returns `(height, kind)` where `kind == 'terrain'` means collidable streamed terrain and `kind == 'land'` means low-detail non-collidable background outside the streamed block—used to hold/respawn rivals before they drive off the terrain edge (`rival.lua:612-617, 1554, 1572-1583`). During `rebasing() == true`, world coordinates shift, so all cached paths and obstacles are invalidated (`rival.lua:1473-1481, 1922-1945`). |

### 1.2 Vehicle Lua Reads

| API / Field | Source Citation | Return Type | Units | Frame | Purpose & Known Quirks |
|---|---|---|---|---|---|
| `obj:getFrontPosition()` / `obj:getPosition()` | `earthRallyDriver.lua:382` | `vec3` | m | World | Front-axle reference point for the Stanley cross-track error (`eY`). Falls back to `obj:getPosition()` if `getFrontPosition` is absent. |
| `obj:getVelocity()` | `earthRallyDriver.lua:370, 383`; `earthRallyAssist.lua:167` | `vec3` | m/s | World | Projected onto heading `(fx, fy)` and right `(rx, ry)` to compute `vFwd`, `vLat`, and body slip angle `beta = atan2(vLat, vFwd)`. |
| `obj:getDirectionVector()` | `earthRallyDriver.lua:79, 384`; `earthRallyAssist.lua:97, 168` | `vec3` (unit) | — | World | Forward heading in XY (normalized after projecting out Z in `earthRallyDriver.lua:395-397`). Also used to project wheel node positions along the car's longitudinal axis. |
| `obj:getDirectionVectorUp()` | `earthRallyDriver.lua:385`; `earthRallyAssist.lua:169` | `vec3` (unit) | — | World | Upside-down guard (`up.z < 0.35` releases all pedals/steering so GE flip respawn can act, `earthRallyDriver.lua:390-393`). In `earthRallyAssist.lua:180`, `dir:cross(up)` gives the 3D right vector. |
| `obj:getYawAngularVelocity()` | `earthRallyDriver.lua:424` | `number` | rad/s | Vehicle | **Sign quirk:** BeamNG's `getYawAngularVelocity()` is **already positive for right (clockwise) turns**, matching `earthRallyDriver`'s positive-right curvature (`kRef`) and steering convention directly without negation. |
| `obj:getStaticFrictionCoef()` | `earthRallyDriver.lua:101` | `number` | dimensionless (μ) | Vehicle / Tire | **Calibration quirk:** Returns BeamNG's raw contact-patch static friction coefficient (~`1.56` on sport tires, not whole-car cornering g). Clamped to `[0.08, 2.5]` (fallback `1.0`) and multiplied by `BASE_GRIP = 0.70` (`aLat = mu * 9.81 * 0.70 * skill`, yielding ~`1.05 g` whole-car lateral grip on sport tires at `skill = 1.0`, `earthRallyDriver.lua:12, 101-110`). |
| `obj:getNodePosition(wd.node1)` | `earthRallyDriver.lua:84`; `earthRallyAssist.lua:104` | `vec3` | m | Vehicle-relative | Wheel hub node position. Projected onto `dir` to auto-measure `wheelBase = maxD - minD` (accepted if `1.2 < span < 6.0 m`, else `2.6 m`, `earthRallyDriver.lua:74-95`) and to split wheels into front/rear axles around the mean (`earthRallyAssist.lua:90-121`). |
| `obj:getId()` | `earthRallyDriver.lua:234, 344` | `integer` | — | Engine | Own vehicle ID used to filter self out of `mapmgr.objects` and tag `onDriverTelemetry` messages. |
| `wheels.wheels` | `earthRallyDriver.lua:76, 82`; `earthRallyAssist.lua:94, 102, 144-152` | `table<idx, wheelData>` | `lastSlip`: m/s | Wheel | Reads `wd.node1` for wheelbase/axle geometry, and `wd.lastSlip` + `wd.isBroken` per axle for ABS lockup and TCS wheelspin detection in `earthRallyAssist`. |
| `wheels.wheelRotators` & `wheels.wheelRotatorCount` | `earthRallyAssist.lua:124-137` | 0-indexed array of rotators | Material ID (`int`) | Wheel contact | Polled every `0.25 s` (`SURFACE_INTERVAL`) to detect loose surfaces: reads `contactMaterialID1` (falling back to `contactMaterialID2` when ID is `4`, tire rubber). If `>= 50%` of grounded wheels report ID in `[14..22]`, switches pedal assist from `ASPHALT` to `LOOSE` slip/beta thresholds. |
| `mapmgr.objects` | `earthRallyDriver.lua:236-247` | `table<id, {pos, vel}>` | `pos`: m, `vel`: m/s | World | Live, zero-latency vehicle-side snapshot of all other vehicles (traffic, player, finished rivals). Primary obstacle source for Path-Frenet avoidance; falls back to GE-pushed `obstacles` only if empty (`earthRallyDriver.lua:249-251`). |
| `mapmgr.mapData` | `rival.lua:1022, 1065` (injected) | `{graph, positions, radius}` | m | World | Vehicle-side navgraph copy inspected by Stock AI snippets to detect map swaps (`_earthRallyMap ~= md`) or missing waypoints (`not md.graph[wp[i]]`). |
| `beamstate.damage` | `earthRallyDriver.lua:345` | `number` | BeamNG damage units | Vehicle | Live structural damage read during `pushTelemetry()` (Watch AI only). |
| `electrics.values` | `earthRallyDriver.lua:532`; `rival.lua:1453` | `table` | various | Vehicle | Reads `gearboxMode` before forcing `'arcade'` so the user's mode is restored on deactivation; reads `engineRunning` and `ignitionLevel` during launch-rev check. |
| `ai.mode` | `earthRallyAssist.lua:156`; `rival.lua:1025, 1070` | `string` | — | Vehicle AI | Checked by `earthRallyAssist` to stay dormant when both Stock AI and Custom AI are off, and by Stock AI snippets to detect when BeamNG dropped `manual` mode. |

---

## 2. BeamNG Write & Control Interface

### 2.1 GE Lua → Vehicle Lua (via `obj:queueLuaCommand`)

All GE→Vehicle commands are sent asynchronously via `pcall(obj.queueLuaCommand, obj, text)` (`rival.lua:475-477`).

| Command / Mechanism | Source Citation | Payload Format / Arguments | Purpose & Behavior |
|---|---|---|---|
| `extensions.load('earthRallyDriver')` / `extensions.unload('earthRallyDriver')` | `rival.lua:454-459, 901, 1621, 1711-1713, 1957, 1966` | Extension name string | Loads/unloads the Custom AI vehicle controller. On unload, calls `earthRallyDriver.setActive(false)` first to release inputs and restore gearbox mode. |
| `extensions.load('earthRallyAssist')` / `extensions.unload('earthRallyAssist')` | `rival.lua:447-452, 1620, 1699, 1957, 1967` | Extension name string | Loads/unloads per-axle ABS/TCS pedal assist (`earthRallyAssist.lua`). Wraps `input.event` only for `source == 'ai'`. |
| `earthRallyDriver.setPath({...}, tailK)` | `rival/commands.lua` → `earthRallyDriver.lua` | **6-float-stride flat array** `{x, y, z, k, rL, rR, ...}` + optional `tailK` (1/m) | Transfers the solved 3D trajectory, signed curvature `k` (1/m, positive = right), left/right road half-widths `rL, rR` (m), and braking-discounted tail curvature `tailK` beyond truncated tile boundaries. Resets `curIdx = 1`, `needFullSearch = true`, `pathAge = 0`, re-anchors active quintic overtakes, and triggers `rebuildSpeeds()`. |
| `earthRallyDriver.setObstacles({...})` | `rival.lua:1190-1215` → `earthRallyDriver.lua:513-523` | **4-float-stride flat array:** `{x, y, vx, vy, ...}` (`%.2f,%.2f,%.2f,%.2f`) or `nil` | Fallback obstacle list pushed at `SPEED_INTERVAL_S = 0.2 s` (expires after `OBSTACLE_TTL_S = 1.5 s` in `earthRallyDriver.lua:366-368`). Used only when `mapmgr.objects` is empty/unavailable. |
| `earthRallyDriver.setParams({...})` | `rival.lua:903, 1164, 1178, 1661, 1779` → `earthRallyDriver.lua:498-510` | `{aggression, speedCap, avoidCars, debugDraw}` | Updates Custom AI parameters live. Re-runs `rebuildSpeeds()` only if `|Δaggression| >= 0.01` or `|ΔspeedCap| >= 0.5`. |
| `earthRallyDriver.setActive(bool)` | `rival.lua:457, 840, 905, 1222, 1376, 1476, 1927, 1940` → `earthRallyDriver.lua:525-555` | `boolean` | Activates/deactivates Custom AI. On `true`: disables stock `ai.setMode('disabled')`, saves `gearboxMode`, switches to `'arcade'`. On `false`: zeroes inputs, restores `gearboxMode`, clears path/obstacles/telemetry. |
| `earthRallyDriver.setTelemetry(bool)` | `rival.lua:904, 1836` → `earthRallyDriver.lua:557-560` | `boolean` | Enables/disables 4 Hz vehicle→GE telemetry push (strictly `true` only during Watch AI). |
| `earthRallyDriver.heartbeat()` | `rival.lua:1084` → `earthRallyDriver.lua:562-564` | none | Resets `pathAge = 0` on non-replan ticks so the `PATH_TTL_S = 8.0 s` stale-path failsafe does not trip while cruising a long valid window. |
| `ai.setMode('stop' \| 'disabled')` | `rival.lua:840, 1222, 1224, 1961` | Mode string | Stops rival on hold/finish/empty-chain or disables AI on Watch AI despawn. |
| `ai.driveUsingPath{...}` / `ai.setPath(suf)` | `rival.lua:1037, 1047, 1071` | Stock AI table (`wpTargetList` + `wpSpeeds`, or synthetic `path=ids`) | Stock AI path execution. In Stock + Racing Line mode, GE injects synthetic nodes `__erl<seq>_<k>` into vehicle `mapmgr.mapData` via `md:setPointPositionRadius` & `md:uniEdge`, monkey-patching `mapmgr.setMap` to defer navgraph swaps (`_earthRallyRLHold`) until `RL_RELEASE_CMD` / `RL_RESTORE_CMD` (`rival.lua:341-355, 1015-1056`). |
| `ai.setSpeedMode('limit')`, `ai.setSpeed(cap)`, `ai.setAggression(v)`, `ai.setAggressionMode(m)`, `ai.setAvoidCars(m)`, `ai.setRacing(b)`, `ai.setParameters({...})`, `ai.setSpeedProfileMode('ForwBack')`, `ai.setVehicleDebugMode({debugMode=m})` | `rival.lua:323, 336, 424-444, 1047-1076, 1166, 1180, 1189, 1647, 1664, 1675, 1686, 1696-1701, 1781` | Stock AI scalars/tables | Live tuning and pacing for Stock AI. |
| `electrics.setIgnitionLevel(3)` & `input.event('throttle', thr, 1)` | `rival.lua:1452-1455, 1619` | Ignition level / throttle `[0.45..0.65]` | Launch rev 1.0 s before countdown end (`revForLaunch()`), cleared to `0` on `go()`. |
| `thrusters.applyVelocity(d * speed)` | `rival.lua:1545-1548` | `vec3` (m/s) | Post-respawn rolling launch fallback alongside GE `obj:applyClusterVelocityScaleAdd` (`rival.lua:1544`). |
| **Direct GE Engine Calls** (`core_vehicleBridge.executeAction(obj, 'setFreeze', bool)`, `core_vehicles.spawnNewVehicle`, `spawn.safeTeleport`, `obj:delete()`) | `main.lua`, `main/{route,session}.lua`; `rival.lua` | Engine objects / transforms | Freeze during countdown/settle, spawn rivals on grid, teleport/respawn on stage start or crash, and delete owned rival vehicles on despawn. |

### 2.2 Vehicle Lua → GE Lua (via `obj:queueGameEngineLua` & Engine Hooks)

| Callback / Hook | Direction & Source Citation | Payload | Rate / Gating |
|---|---|---|---|
| `earthRally_main.onDriverTelemetry(vid, st)` | Vehicle → GE via `obj:queueGameEngineLua` (`earthRallyDriver.lua:347-353` → `main.lua:504-506` → `rival.lua:1841-1846`) | `{thr, brk, str, pbrk, psiE, eY, k, vTgt, pathS, pathLen, rL, rR, avoidCap, avoidShift, dmg, mu}` | **4 Hz (`0.25 s`)**, gated strictly by `telemetryEnabled` (Vehicle) and `watchMode` / `ext.telemetryActive` (GE). Zero calls in normal races or time trials. |
| `earthRally_main.onRivalStalePath(id)` | Vehicle → GE via `obj:queueGameEngineLua` (`rival.lua:1068` injected snippet → `main.lua:500-503` → `rival.lua:1906-1915`) | `vehId` | Event-driven (Stock AI only): fires when vehicle `mapmgr.mapData.graph` is synced but missing a cached waypoint ID. Rate-limited in GE by `staleCooldown = 0.5 s`. |
| `earthRally_main.onVehicleMapmgrUpdate(id)` | BeamNG GE engine hook (`main.lua:496-499` → `rival.lua:1897-1902` `rival.onMapUpdate(id)`) | `vehId` | Fires whenever a vehicle VM receives a new `mapmgr.mapData`. Increments `mapSwaps` and forces `driveTimer = DRIVE_INTERVAL_S` so the path is re-sent on the next frame instead of waiting up to 1 s. *(Note: the GE handler is named `onVehicleMapmgrUpdate`, forwarding to `rival.onMapUpdate`.)* |

### 2.3 Vehicle Lua → Vehicle Physics & Visuals

| API Call | Source Citation | Arguments | Purpose & Composition |
|---|---|---|---|
| `input.event(itype, val, 'FILTER_DIRECT', nil, nil, nil, 'ai')` | `earthRallyDriver.lua:101-107` | `itype ∈ {'steering', 'throttle', 'brake', 'parkingbrake'}`, `val ∈ [-1,1]` or `[0,1]` | Drives the vehicle directly with zero BeamNG smoother dead time while keeping `source = 'ai'` so `earthRallyAssist.lua:68` intercepts and scales `throttle * kt` and `brake * kb` transparently. |
| `controller.mainController.setGearboxMode('arcade')` | `earthRallyDriver.lua:535, 544, 583` | `'arcade'` on activate/reset; `savedGearboxMode` on deactivate | Ensures automatic shifting while Custom AI drives (even if the player uses Realistic/Manual gearbox in Watch AI), then restores the player's prior `gearboxMode` when deactivated. |
| `obj.debugDrawProxy:drawLine(a, b, col)` | `earthRallyDriver.lua:313-336` | `vec3` endpoints lifted `+0.35 m` in Z, RGBA `color` | Draws the active Custom AI lookahead (`curIdx - 1` to `curIdx + 35`) when `debugDraw ~= 'off'`: **red** (`b.v < a.v - 0.8`, braking), **yellow** (`|k| > 0.012`, cornering), **green** (straight/accel). |

---

## 3. UI Controls & Difficulty Mapping (`app.js` → `main.lua` → `rival.lua` → `earthRallyDriver.lua`)

The AngularJS UI (`app.js`) polls `earthRally_main.status()` every **250 ms** (`app.js:325`) and dispatches mutations via `bngApi.engineLua('earthRally_main.<method>(...)')` (`app.js:230-241`). `main.lua` fans all AI settings out across every active rival via `packMod.applyToRivals()` (`main/pack.lua`).

### 3.1 Complete UI Control Table

| UI Label (`app.js`) | `main.lua` / `rival.lua` Method | Default | Step & Range | Affects | Notes & Code Discrepancies |
|---|---|---|---|---|---|
| **Stage Dropdown** (`app.js:8-16`) | `select(index)` | `1` (first JSON stage; `0` = Current GPS) | `0 .. #stages` | Both | Locked while `teleporting`, `countdown`, or `running`. |
| **Teleport** (`app.js:52`) | `teleport()` | — | — | Both | Teleports player to stage start via `a.teleport()` and aligns to route once GPS loads. |
| **Start** (`app.js:53`) | `start()` → `begin(rivalCount > 0, false)` | — | — | Both | Time Trial if `rivalCount == 0`, else spawns `rivalCount` rivals. |
| **Cancel** (`app.js:54`) | `cancel()` | — | — | Both | Despawns rivals, releases freeze, finalizes Watch AI telemetry as `'cancelled'`. |
| **Rivals `- / +`** (`app.js:58-60`) | `setRivalCount(n)` (`main.lua:410-414`) | `0` (Time Trial) | step `1`, `[0..5]` (`roster.MAX_RIVALS`) | Both | Locked during active stage. |
| **Opponent Mode** (`app.js:61`) | `cycleOpponentMode` → `setOpponentMode(m)` (`main.lua:416-420`) | `'match'` | Cycles `match`, `mirror`, `D`, `C`, `B`, `A`, `S`, `X` | Both | Disabled when `rivalCount == 0` or active. |
| **Watch AI** (`app.js:52`) | `watch()` → `begin(rivalCount > 0, true)` | — | — | Both | Attaches AI directly to player's car (`owned = false`), enables `aitest` telemetry, and also spawns `rivalCount` pack rivals when `rivalCount > 0`. |
| **Log rival #1** (`app.js:53`) | `setLogRival(b)` (`main.lua`) | `false` (`Off`) | boolean (locked during active run) | **Both** | When On during a race, logs Rival #1 (`ctx.rival`) in the identical Watch-AI JSON schema with zero overhead when Off. |
| **Rival aggression** (`app.js:54-56`) | `setAggression(v)` (`rival/config.lua`) | `1.00` | step `0.05`, `[0.30..2.00]` | **Both** | **Stock AI:** base aggression before `aggOffset` & curvature scheduling. **Custom AI:** clamped to `[0.60, 1.00]` as `skill`, scaling lateral grip (`aLat`) and throttle cap (`[0.75..1.00]`). |
| **Straight agg bonus** (`app.js:66-68`) | `setParam('aggStraightBonus', v)` (`rival.lua:45, 1742-1751`) | `0.35` | step `0.05`, `[0.10..0.90]` | **Stock AI only** | Added to Stock AI aggression on straights/fast sweepers (`kappa <= 0.008`); ignored when `customDriver` or `rubberBand` is active (`rival.lua:1746`). |
| **Avoid cars** (`app.js:69-70`) | `setAvoidCars(b)` (`rival.lua:37, 1654-1668`) | `true` (`On`) | boolean | **Both** | **Stock AI:** `ai.setAvoidCars('on'/'off')` + dynamic `awarenessForceCoef`. **Custom AI:** enables Path-Frenet obstacle shift & braking cap (`earthRallyDriver.lua:233`). |
| **Racing line** (`app.js:71-72`) | `setRacingLine(b)` (`rival.lua:40, 1719-1732`) | `false` (`Off`) | boolean | **Both** | **Stock AI:** injects synthetic minimum-curvature nodes into `mapmgr.mapData` and zeroes `turnForceCoef`. **Custom AI:** switches `raceline.solve()` between full Out-In-Out QP (`centerlineOnly = false`) and smooth C2 centerline (`centerlineOnly = true`, `rival.lua:884`). |
| **Pedal assist** (`app.js:73-74`) | `setPedalAssist(b)` (`rival.lua:54, 1694-1702`) | `true` (`On`) | boolean | **Both** | Loads/unloads `earthRallyAssist.lua` (per-axle ABS/TCS on `source == 'ai'`). Composes cleanly with both Stock AI and Custom AI. |
| **Custom AI** (`app.js:75-76`) | `setCustomDriver(b)` (`rival.lua:55, 1705-1716`) | `false` (`Off`) | boolean | **Mode switch** | Switches vehicle control between Stock `ai.lua` and `earthRallyDriver.lua`. |
| **AI skill params** (`app.js:77-79`) | `setAiParams(b)` (`rival.lua:52, 1679-1691`) | `true` (`On`) | boolean | **Stock AI only** | Toggles custom `ai.setParameters(...)` + `ForwBack` speed profile. Explicitly no-op in Custom AI (`rival.lua:1685`). |
| **Debug draw** (`app.js:81`) | `setDebugDraw(m)` (`rival.lua:51, 1773-1784`) | `'off'` | Cycles `'off'`, `'trajectory'`, `'speeds'` | **Both** | **Stock AI:** `ai.setVehicleDebugMode`. **Custom AI:** any non-`'off'` mode draws green/yellow/red `debugDrawProxy` lines (`earthRallyDriver.lua:314`). |
| **Preset: Stock / Rally** (`app.js:82-84`) | `applyPreset(name)` (`rival.lua:1787-1804`) | — | `'stock'` / `'rally'` | **Stock AI** (and resets `customDriver` on `'stock'`) | `'stock'` sets `turnForce=2.0, edgeDist=0, awareness=0.25, lookAheadKv=0.60, fric=0.95`, `aiParams=false`, `pedalAssist=false`, `customDriver=false`. `'rally'` sets `turnForce=2.2, fric=1.10`, `aiParams=true`, `pedalAssist=true` (leaves `customDriver` unchanged). |
| **Turn force** (`app.js:86-88`) | `setParam('turnForceCoef', v)` (`rival.lua:56, 330`) | `2.2` *(UI fallback `3.5`)* | step `0.25`, `[0.00..5.00]` | **Stock AI (RL Off)** | Forced to `0` when Stock AI + Racing Line is on (`rival.lua:427, 1762`). Ignored by Custom AI. |
| **Edge dist** (`app.js:89-91`) | `setParam('edgeDist', v)` (`rival.lua:57, 331`) | `0.0` | step `0.25`, `[-2.00..2.00]` | **Stock AI only** | Road-edge offset passed to `ai.setParameters`. Ignored by Custom AI. |
| **Look-ahead Kv** (`app.js:92-94`) | `setParam('lookAheadKv', v)` (`rival.lua:59, 333`) | `0.60` | step `0.05`, `[0.30..1.00]` | **Stock AI only** | Velocity lookahead gain for Stock AI. Ignored by Custom AI. |
| **Friction mult** (`app.js:95-97`) | `setParam('staticFrictionCoefMult', v)` (`rival.lua:60, 334`) | `1.10` *(UI fallback `1.05`)* | step `0.05`, `[0.75..1.50]` | **Stock AI only** | Stock AI friction multiplier. Ignored by Custom AI (which uses `BASE_GRIP * skill`). |
| **Awareness** (`app.js:98-100`) | `setParam('awarenessForceCoef', v)` (`rival.lua:58, 332`) | `0.25` | step `0.05`, `[0.00..2.00]` | **Stock AI only** | Base avoidance force before `dynamicAwareness()` speed/side scaling (`rival.lua:215-228`). Ignored by Custom AI. |
| **Line margin (m)** (`app.js:102-104`) | `setParam('lineMargin', v)` (`rival.lua:41, 335, 1753-1759`) | `0.25` (`raceline.DEFAULT_MARGIN`) | step `0.10`, `[0.00..1.50]` | **Both (when RL On or Custom AI)** | Safety buffer subtracted from each side of the road corridor in `raceline.solve()`. Triggers immediate replan when changed. |

*(Note: `setRacing` and `setRubberBand` exist in `main.lua:400-401` and `rival.lua:1665-1677` with defaults `RACING = true` and `RUBBER_BAND = false`, but are not currently exposed as buttons in `app.js`.)*

### 3.2 Multi-Rival Difficulty Spread: Custom AI vs. Stock AI

When racing against $N > 1$ rivals (`main.lua:334-350`), each rival is assigned `slot` $i \in \{1, \dots, N\}$ and staggered replan timing `driveOffset = (i - 1) * (DRIVE_INTERVAL_S / N)`, but difficulty spreads differently between the two AI stacks:

- **Custom AI (`customSkill()` in `rival.lua:414-421`):**
  $$\text{base} = \operatorname{clamp}(\text{aggression},\; 0.60,\; 1.00), \qquad \text{spread}(i) = -\frac{i - 1}{N - 1} \cdot 0.12 \in [-0.12,\; 0]$$
  $$\text{skill}(i) = \operatorname{clamp}(\text{base} + \text{spread}(i),\; 0.60,\; 1.00)$$
  Spreading **downward** from the selected difficulty guarantees that when the player chooses `aggression >= 1.0`, rivals #2..#N still separate cleanly (`1.00, 0.97, 0.94, 0.91, 0.88` for $N=5$) instead of all clipping against the `1.00` ceiling. In `earthRallyDriver.lua:109-116`, `skill` scales both cornering/braking grip (`aLat = mu * G * 0.70 * skill`, `aBrk = 0.90 * aLat`) and pedal throttle ceiling (`currentThrottleCap` linearly from `0.75` at `skill = 0.60` to `1.00` at `skill = 1.00`).

- **Stock AI (`aggOffset()` in `main/pack.lua` & `effectiveAggression()` in `rival.lua`):**
  $$\text{aggOffset}(i) = -0.06 + \frac{i - 1}{N - 1} \cdot 0.12 \in [-0.06,\; +0.06]$$
  Spread is **symmetric** around `aggression`, clamped to `[0.3, 2.0]`, and then dynamically boosted on straights/fast sweepers by `scheduledAggression()` (`+aggStraightBonus` when $\kappa \le 0.008$, tapering to `+0` at $\kappa \ge 0.022$, `rival.lua:206-211`).

---

## 4. Watch AI Telemetry & Offline Analysis Pipeline (`aitest.lua`, `analyze_runs.py`)

### 4.1 Zero-Overhead Gating

Telemetry collection is strictly gated so normal Time Trials and multi-rival Races (with **Log rival #1** Off) incur **zero** serialization, `queueGameEngineLua`, or `toGeo` overhead:

1. **GE activation (`main/session.lua`):** `st.loggingRival = st.watchMode or (st.raceMode and st.logRival)` is latched at countdown zero; `rival.setTelemetry(true)` and `aitest.start(...)` run only when `st.loggingRival` is true (reading Rival #1's own `getObjectByID(id)` model/config in race mode), and tear down on rival finish, rival lost, player finish (`'player_finished'`), or cancel.
2. **GE receive gate (`main.lua`, `rival/config.lua`):** `onDriverTelemetry` ignores callbacks unless `st.loggingRival` and `ext.telemetryActive` are true.
3. **GE poll & trace gate (`rival.lua:908, 1490`):** `map.objects[id].damage` polling and `ext.lastTrace` (`toGeo` conversion of every OSM node and raceline station) execute **only** when `ext.telemetryActive == true`.
4. **Vehicle push gate (`earthRallyDriver.lua:338-339`):** `pushTelemetry()` begins with `if not telemetryEnabled then return end`, bypassing timer updates, `beamstate.damage` reads, `string.format`, and `obj:queueGameEngineLua` completely outside Watch AI.

### 4.2 Per-Run File Layout & Deterministic `routeMeta` Hashing

On run finish or cancel (`aitest.lua:158-216`), `aitest.finish()` writes one JSON file per run to:
```
%LOCALAPPDATA%\BeamNG\BeamNG.drive\current\settings\earthRally-runs\<timestamp>_<routeId>.json
```
*(In BeamNG VFS: `/settings/earthRally-runs/<safeTs>_<safeRoute>.json`, `aitest.lua:2, 193-195`.)*

- **Top-level record (`version = 2`):** `timestamp` (UTC ISO-8601), `stage`, `routeId`, `startGeo`, `endGeo`, `vehicle` (`{model, config}`), `reason` (`'finished'` or `'cancelled'`), `finishTime`, `reachedM`, `totalM`, `avgSpeed`, `maxSpeed`, `crashes`, `maxDamage`, `offRoadS` (seconds with `roadDist > 12 m`), `replans`, `rlAppends`, `rlRestarts`, `mapSwaps`, `getPathRate`, `splits`, `config` (full `rival.aiConfig()` snapshot), `samples` (capped at `MAX_SAMPLES = 3600` = 30 min), and `replansTrace` (capped at `MAX_TRACES = 120`).
- **Deterministic `routeMeta` hashing (`aitest.lua:15-48`):** Computes a 24-bit DJB2-style hash `h = (h * 33 + byte) % 16777216` (`%06x`) from ~24 evenly spaced track points (`%.4f,%.4f;`) plus final point and `totalM` (or `stageName:totalM` if `track.points` is absent). Formats `routeId` as `gps_<lat>_<lon>_<m>m_<hash6>` for custom GPS routes, or `<slug>_<m>m_<hash6>` for named stages.

### 4.3 2 Hz (`0.5 s`) Sample Field Schema (`aitest.lua:127-155`)

| Field | Type | Units | Source | Description |
|---|---|---|---|---|
| `t` | float (2 dp) | s | GE (`main.lua`) | Simulation run time (`elapsed`). |
| `s` | float (1 dp) | m | GE (`rival.lua`) | Progress distance along GPS route. |
| `spd` | float (2 dp) | m/s | GE (`rival.lua`) | 3D vehicle speed magnitude. |
| `vLat` | float (2 dp) | m/s | GE (`rival.lua`) | Signed lateral velocity in vehicle right axis. |
| `roadD` | float (1 dp) | m | GE (`rival.lua`) | Distance from GPS route polyline (`M.progress`). |
| `lat`, `lon`, `z` | float (5/5/1 dp) | deg, deg, m | GE (`rival.lua`) | Geo coordinates (`a.toGeo`) and world Z altitude. |
| `dmg` | float (1 dp) | damage | Vehicle / GE | Vehicle `beamstate.damage` (Custom AI) or `map.objects[id].damage`. |
| `thr`, `brk`, `str`, `pbrk` | float (3 dp) / int | `[0..1]`, `[-1..1]` | Vehicle (`earthRallyDriver`) | Commanded throttle, brake, steering (`+` = right), parking brake (`0`/`1`). *(Custom AI only.)* |
| `psiE` | float (3 dp) | rad | Vehicle (`earthRallyDriver`) | Heading error (`+` = path points right of car). |
| `eY` | float (2 dp) | m | Vehicle (`earthRallyDriver`) | Stanley cross-track error including `avoidShift` (`+` = target right of front axle). |
| `k` | float (4 dp) | 1/m | Vehicle (`earthRallyDriver`) | Lookahead reference curvature (`kRef` at `sAt + curvLead`, `+` = right). |
| `vTgt` | float (2 dp) | m/s | Vehicle (`earthRallyDriver`) | Final target speed after speed-profile lookahead, `avoidCap`, and `speedCap`. |
| `pathS`, `pathLen` | float (1 dp) | m | Vehicle (`earthRallyDriver`) | Current arc-length along active path and total active path length. |
| `rL`, `rR` | float (2 dp) | m | Vehicle (`earthRallyDriver`) | Left and right road corridor half-widths at `sAt`. |
| `avoidCap` | float (2 dp) or `nil` | m/s | Vehicle (`earthRallyDriver`) | Active obstacle braking speed cap (omitted when `nil`). |
| `avoidShift` | float (2 dp) or `nil` | m | Vehicle (`earthRallyDriver`) | Active obstacle lateral shift (omitted when `0`). |
| `mu` | float (3 dp) | μ | Vehicle (`earthRallyDriver`) | Raw `obj:getStaticFrictionCoef()` captured at last `rebuildSpeeds()`. |
| `runway` | float (0 dp) | m | GE (`rival.lua`) | Remaining planned distance ahead of car (`planEnd - s`). |
| `tailV` | float (1 dp) | m/s | GE (`rival.lua`) | Safe exit speed at tail of planned window (`M.tailSpeed`). |
| `src` | string | — | GE (`rival.lua`) | Path source: `'getPath'`, `'walk'`, `'sample'`, or `'keep'`. |

### 4.4 `replansTrace` Snapshot Schema (`rival.lua:908-931`, `aitest.lua:113-123`)

Captured once per Custom AI replan (up to `MAX_TRACES = 120` per run) so offline tools can overlay the raw OSM navgraph against the solved racing line in WGS84:
```json
{
  "seq": 1,
  "t": 0.50,
  "s": 12.3,
  "src": "getPath",
  "nodes": [ { "lat": 37.12345, "lon": -122.12345, "z": 45.2, "r": 3.50 } ],
  "line":  [ { "lat": 37.12345, "lon": -122.12345, "z": 45.2, "k": 0.0042, "rL": 3.20, "rR": 3.80 } ]
}
```

### 4.5 Using `analyze_runs.py`

Run from the repository root (reads `%LOCALAPPDATA%\BeamNG\BeamNG.drive\current\settings\earthRally-runs\*.json` by default):

| Flag | Default | Behavior |
|---|---|---|
| *(no args)* | `--last 2` | Summarizes the last 2 runs, prints a 500 m sector-by-sector diff of the last 2 runs, compares the latest finished run against the **best finished Stock AI run** on the same `routeId`/`stage`, and prints up to 20 flagged incidents for the last 2 runs. |
| `--last N` | `2` | Summarizes the most recent `N` runs (1-based indices `#1..#M`). |
| `--all` | `false` | Lists every loaded run and suppresses automatic pairwise comparison. |
| `--compare A B` | — | Sector-by-sector time comparison (`Cum dT` and `Sec dT`) between 1-based run indices `A` and `B`. |
| `--step M` | `500` | Sector spacing in meters for `--compare` tables (`analyze_runs.py:163`). |
| `--incidents [I ...]` | last 2 | Prints detailed telemetry for samples after `t = 4.0 s` triggering any incident rule: `RESPAWN` (`Δs < -3 m`), `roadD > 5.0 m`, `|vLat| > 3.5 m/s`, `SLOW<12` (dropping below `12 m/s`), `dV < -8.0 m/s` per 0.5 s, `+dmg > 50`, or active `avoidCap` (`analyze_runs.py:76-99`). |
| `--include-legacy` | `false` | Also prepends older runs from the legacy single-file `settings/earthRally-ai-runs.json`. |
| `--file PATH` | `None` | Loads a specific `.json` run file or directory instead of the default `earthRally-runs/` folder. |

---

## 5. Master Table of Modeling Assumptions, Approximations & Known Limitations

| # | Status | Assumption / Approximation | Why It Was Chosen | Where It Lives (`file:line`) | Current State / When It Breaks |
|---|---|---|---|---|---|
| 1 | **Partly Fixed** | **3D grade & crest modeling** (road banking/camber still unmodeled; `raceline.qssTime` still 2D) | OSM/DEM elevation has meter-scale noise, so raw differentiation causes spurious braking; 3-point median + `[0.25, 0.5, 0.25]` smoothing enables safe 3D grade/crest handling in `earthRallyDriver.lua`. | `earthRallyDriver.lua:263–360, 689–692`; `raceline.lua:236–290` | **Fixed in vehicle planner:** longitudinal grade (`±g sin θ`), downhill pitch brake FF, gentle crest unloading (`kVert`, capped at 15% grip loss), and midpoint friction-circle `gripLeftMid`. **Still open:** road banking/camber is ignored, extreme rally crests ($R_z \approx 80\text{ m}$) unload more than 15%, and `raceline.lua:M.qssTime` remains 2D. |
| 2 | **Fixed** | **Vehicle steering lock (`maxSteerRad`) & front-axle slip feedforward (`alphaFrontFF`)** | BeamNG does not expose a unified steering ratio or tire cornering stiffness $C_f$ across arbitrary JBeam mods; online lock calibration + weight/$\mu$-scaled front-axle slip prior replaces hardcoded `MAX_STEER_RAD = 0.56` and `K_US = 0.0012`. | `earthRallyDriver.lua:20–21, 174–214, 651–661` | **Fixed:** `maxSteerRad` calibrates online via `nodeVecPlanarCosRightForward`; double-counted Ackermann `atan(L*k)` removed and replaced with `K_FRONT_SLIP = 0.0082 rad/(m/s²)` scaled by $w_F/0.50$ and `1/mu`; `K_BETA` high-passed (zero steady-state bias). **Residual:** `K_FRONT_SLIP` is a prior (not online-identified $C_f$), so stiff race tires can pull ~0.4–0.6 m inside on 180+ km/h sweepers. |
| 3 | **Partly Fixed** | **Static `BASE_GRIP = 0.70` (Vehicle) & `CUSTOM_BASE_GRIP = 0.95` (GE QSS)** | Maps BeamNG's raw contact-patch `obj:getStaticFrictionCoef()` (~1.56 on sport tires) to whole-car cornering g without full online tire-model ID. | `earthRallyDriver.lua:12, 152–173, 216–242, 577–589`; `rival.lua:361, 881` | **Fixed:** tall-vehicle rollover capped by Static Stability Factor (`SSF * 0.80`), aero downforce learned online via `calcTotalAeroForces()`, and live $\mu$ shifts (`>= 10%`) trigger `rebuildSpeeds()` within `0.25 s`. **Still open:** single `0.70` scalar across tire compounds, GE QSS doesn't read vehicle `rawMu`, and tarmac $\to$ gravel transitions are reactive (after crossing) rather than proactive ahead of the transition. |
| 4 | **Open (Mitigated)** | **Single-shot linearized Frenet curvature** ($\kappa(\alpha) \approx \kappa_0 + \kappa_0^2 \alpha + \alpha''$) in the racing-line QP | Linearizing around the C2 centerline yields a strictly convex, banded pentadiagonal QP solvable in $O(n)$ via banded Cholesky + active set (`~1 ms` in Lua), avoiding slow nonlinear NLP solvers. | `raceline.lua:193–233, 506, 518, 557` | On standard 2-lane hairpins, `offTrack + hairpinPad` keeps $\|\kappa_0 \alpha\| \le 0.23$ and `HAIRPIN_SP_W = 3.0` + exact Menger `qssTime` already picks the faster inside line; on wider medium 90° corners ($R \approx 20\text{ m}, r \ge 4.5\text{ m}$), 2–4 SQP passes can save ~0.2 s. |
| 5 | **Open** | **OSM navgraph road-width (`radius`) & elevation (`z`) accuracy** | BeamNG.Earth generates the navgraph from OpenStreetMap tags and DEM terrain; no higher-resolution lane/curb scan exists at runtime. | `raceline.lua:45–87`; `rival.lua:605–610` | Unmarked narrowings, guardrails/trees inside the nominal OSM `radius`, unmodeled road shoulders, or DEM/bridge Z mismatches where `groundZ` snaps to terrain under an overpass. |
| 6 | **Open (By Design)** | **No integral steering trim** in the Stanley control law | An integrator winds up during cornering saturation, spins, or brief off-road excursions, causing dangerous snap-back when grip returns. | `earthRallyDriver.lua:656–661` | Damaged/bent suspension, blown tires, or sustained road crown/cross-camber: the car will carry a persistent steady-state cross-track offset `eY` rather than trimming it out. |
| 7 | **Open (By Design)** | **No reverse or 3-point-turn recovery** | Adding autonomous reversing/path-backing inside narrow OSM roads risks infinite wall-bouncing; GE-side teleport respawn is simpler and deterministic. | `earthRallyDriver.lua:604–607, 697–699`; `rival.lua:62–65, 1388–1396, 1554–1570` | If the car noses into a barrier or spins backward (`|psiE| > 1.25`), Custom AI only brakes to a stop and waits `STUCK_S = 4 s` (or `FLIP_S = 1.5 s` if inverted) for GE to teleport-respawn it. |
| 8 | **Open (By Design)** | **GE replan & obstacle push latency** (`DRIVE_INTERVAL_S = 1.0 s`, `SPEED_INTERVAL_S = 0.2 s`, `OBSTACLE_TTL_S = 1.5 s`) | Keeps GE Lua CPU overhead negligible even with 5 simultaneous rivals; vehicle-side `mapmgr.objects` (`earthRallyDriver.lua:455–467`) eliminates GE→Vehicle latency for obstacle avoidance whenever populated. | `rival.lua:22–23, 1589–1600`; `earthRallyDriver.lua:34–35, 455–471` | If `mapmgr.objects` is unavailable and avoidance falls back to GE `obstacles`, fast closing speeds (`>40 m/s`) see up to `0.2–0.4 s` position lag. Likewise, sudden rebase/graph swaps wait up to one GE tick before a fresh path arrives (`earthRallyDriver` brakes cleanly if `sAt` reaches `pathLen - 1 m` or `pathAge > 8 s`). |
| 9 | **Fixed** | **LuaJIT 60-upvalue-per-closure limit** | LuaJIT enforces a hard compiler limit of 60 upvalues per function closure; previously `rival.new()` held dozens of standalone per-instance locals. | `rival.lua`, `rival/{commands,config,pathfinder,recovery,steering,track}.lua` | **Fixed:** `rival.new()` now stores all per-instance state in a single structured `st` table shared across `< 500`-line submodules, eliminating closure upvalue pressure. |
| 10 | **Fixed** | **`aitest.routeMeta` field-name mismatch (`track.points` vs `track.pts`)** | `rival.track()` returns `{ pts = ..., cum = ..., total = ... }`. | `aitest.lua:16` vs `rival.lua:94` | **Fixed:** `aitest.lua:16` now reads `track.pts or track.points`, hashing actual track geometry (`gps_<lat>_<lon>_<m>m_<hash6>`). |
