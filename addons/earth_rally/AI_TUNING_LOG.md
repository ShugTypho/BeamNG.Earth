# Earth Rally — Rival AI Engineering & Tuning Log

> Living document tracking every change, root cause, in-game test result, and reverted experiment for the BeamNG.Earth Rally rival AI (`addons/earth_rally/lua/ge/extensions/earthRally/rival.lua` and `main.lua`).

---

## Current Active Configuration

| Setting / Constant | Current Value | Notes |
|---|---|---|
| `AGGRESSION` | `1.0` (HUD `0.3–1.5`) | Default pace/risk level |
| `AVOID_CARS` | `true` (`'on'`, HUD toggle) | Prevents collisions with player/traffic |
| `RACING` | `true` (`ai.setRacing(true)`, HUD toggle) | Enables BeamNG `raceplanAhead` |
| `RUBBER_BAND` | `false` (`'off'`, HUD toggle) | Stock `rubberBand` only *lowers* aggression when ahead |
| `GRIP_ASSIST` | `false` (HUD toggle) | Optional GE downforce (`0.002·v²`, max `4.0 m/s²`) + lateral-slip damping (`>1.5 m/s`) |
| `USE_AI_PARAMS` | `true` (HUD toggle **AI skill params**) | `edgeDist = 0.0`, `turnForceCoef = 3.5`, `staticFrictionCoefMult = 1.10`, `SPEED_PROFILE = 'ForwBack'` (Off restores stock `0 / 2 / 0.95` and clears speed profile) |
| `PEDAL_ASSIST` | `true` (HUD toggle **Pedal assist**) | Loads `earthRallyAssist.lua` vehicle extension: per-axle lockup/wheelspin/slide modulation strictly on `source == 'ai'` inputs (zero physics hacks) |
| `BOOST_ACCEL` | `1.0 m/s²` | Forward straight-line / corner-exit assist (~10–15% handicap); off when braking, sliding (`|vLat| > 2.5 m/s`), or at speed cap |
| `CHAIN_SPAN_M` / `REPLAN_BELOW_M` | `450 m` / `200 m` (or `speed * 6`) | Rolling main-road chain via `map.getPath` |
| `TAIL_GRIP` / `TAIL_SPEED_MIN..MAX` | `7.0 m/s²` / `12..65 m/s` | 3-point Menger curvature exit speed on `wp[#wp]` |
| `PACE_START_M` / `PACE_FULL_M` | `300 m` / `360 m` | Smooth speed cap (`50 m/s` → `max(8, 0.85·playerSpeed)`) |
| `HOLD_AHEAD_M` / `RESUME_AHEAD_M` | `400 m` / `380 m` | Hard stop ceiling + `EDGE_HOLD_M = 90 m` / `EDGE_RESUME_M = 120 m` `'terrain'` guard |
| `MAX_BEHIND_M` / `RESPAWN_BEHIND_M` | `350 m` / `30 m` | Also respawns immediately if rival leaves `'terrain'` (`kind == 'land'`) behind player |
| `SPAWN_AHEAD_M` | `8 m` | Spawns ahead of player at start to avoid launch rear-end collisions |
| `RESPAWN_SETTLE_S` / `RESPAWN_MAX_SPEED` | `1.0 s` / `25 m/s` | Waits for `safeTeleport(..., reset=true)` to settle before launching & steering |
| `DEBUG_LOG` | `false` | Set `true` for 1 Hz `earthRally` telemetry in `beamng.log` |

---

## Verified BeamNG.drive Stock AI & Map Facts

Checked directly against installed `lua/vehicle/ai.lua`, `lua/ge/map.lua`, and `flowgraph/nodes/gameplay/race/raceAiParameters.lua`:

- **`driveUsingPath`:** Resets the route and calls `mapmgr.requestMap()` on every call. `routeSpeedMode='limit'` and `routeSpeed` are valid direct arguments.
- **Navgraph reloads (`mapmgr.mapData`):** `ai.lua` discards `currentRoute` the moment `mapmgr.mapData` changes (which Earth triggers every ~150 m of block movement).
- **End-of-path speed (`wpSpeeds` / `manSpeed`):** Without `wpSpeeds`, the last waypoint gets target speed `0 m/s`, causing early braking on fast straights. `manSpeed` overrides both curvature braking and `limit` speed mode.
- **`ai.setParameters` stock defaults:** `awarenessForceCoef = 0.25`, `edgeDist = 0`, `lookAheadKv = 0.60`, `staticFrictionCoefMult = 0.95`, `turnForceCoef = 2.00`.
- **`turnForceCoef`:** Racing-line apex-cutting spring force (not steering wheel gain) — pulls planned apex nodes inward to flatten corners.
- **`staticFrictionCoefMult`:** Multiplies live tire/surface friction fed to the corner-speed planner (`< 0.95` = earlier braking; `> 0.95` = higher corner speeds).
- **`map.findClosestRoad(pos)`:** Measures **3D** point-to-segment distance — passing the rival's `z` for points 450 m ahead fails on mountain grades.
- **`map.getPath(start, target, cutOffDrivability, dirMult)`:** `cutOffDrivability = 0.5` penalizes unpaved/dirt tracks; `dirMult = 1e4` penalizes wrong-way travel on one-way/divided roads without hurting 2-way highways.
- **`api.groundHeight(x, y)`:** Returns `z, kind` where `kind == 'terrain'` on the collidable block and `'land'` past it (visual far-field only).

---

## Change History

### 1. Stabilize AI steering, respawn, pacing & HUD (Commit `1413ef658`)
- **Fixed immediate post-respawn steering bug:** `respawn()` previously set `driveTimer = DRIVE_INTERVAL_S`, firing `steer()` on frame 1 while `safeTeleport(..., reset=true)` was still resetting the vehicle VM. Added `RESPAWN_SETTLE_S = 1 s`, followed by `mapmgr.requestMap()`, capped rolling launch (`RESPAWN_MAX_SPEED = 25 m/s` via `applyClusterVelocityScaleAdd` + `thrusters.applyVelocity`), and steering.
- **Added 1 s non-disruptive heartbeat:** Checks `ai.mode ~= 'manual'` and `_earthRallyMap ~= md` in vehicle Lua so resets/reloads recover automatically without restarting `driveUsingPath` during normal driving.
- **Replaced hard 250 m stop with smooth lead pacing:** Uses `ai.setSpeedMode('limit')` + `ai.setSpeed(cap)` with explicit `200 m/s` ceiling when unrestricted (replacing `'off'`).
- **Fixed waypoint-behind-car snap-steer:** Added `NODE_MIN_AHEAD_M = 15 m` forward filtering and `ROAD_REACH_M = 20 m` perpendicular road-edge distance check (fixing chain truncation on long straight OSM segments).
- **Lifecycle & perf fixes:** Cached `playerHint`, released player before `rival.go()` with failure cleanup, and despawned rival / cleared start zone in `onExtensionUnloaded()`.
- **HUD:** Raised aggression cap to `1.5`; added **Avoid cars** and **Race mode** toggles; moved start spawn to `8 m` ahead.

### 2. Graph pathfinding, curvature tail speed & grip assist (Commit `1b10c6f26`)
- **Switched to `map.getPath` (`pathGraph` → `walkGraph` → sampler):** Eliminated detours into dead-end scenic turnouts/pullouts inside corners (verified 100% `src=getPath` hit rate on Angeles Crest and CA1).
- **Continuous forward prefix trimming (`lastRawIds`):** Fixed mid-corner stop-and-U-turn bug where a 5-second-old cached `lastChain` (with `wp[1]` 85 m behind the car) restarted on a `mapmgr.mapData` reload. Now trims all prefix nodes `< s + max(15, speed * 1.0)` on both replans and every heartbeat.
- **Curvature tail exit speed (`M.tailSpeed`):** Solved straight-line dead-end braking at the edge of Earth's streamed 1 km road graph (in-game logs confirmed rival held `57–58.6 m/s` / `205–211 km/h` down to `runway = 46–95 m` on CA1).
- **Selective `graphChanged()`:** Stopped wiping `planEnd` every 3 s on `onBeamNGEarthContentChanged` when `lastTail` is still present in `map.nodes`.
- **Added HUD toggles:** **Rubberband**, **Grip assist**, **AI skill params**, and live `cap XX km/h` readout.
- **In-game A/B milestone:** 4-run Angeles Crest test + full 4-minute CA1 run at `aggression = 1.0` with zero U-turns and zero crashes.

### 3. Post-review P0 fixes & competitive tuning (`a9099f442`)
- **3D target `z` (`groundZ`):** `pathGraph` and fallback sampler now pass `groundHeight(tx, ty)` to `map.findClosestRoad` instead of the rival's `pos.z` (fixes mountain-grade distance rejections).
- **Same-frame map-swap recovery:** Hooked `onVehicleMapmgrUpdate(id)` in `main.lua` so the rival re-sends its forward-trimmed path on the next frame after a `mapmgr.mapData` swap instead of waiting up to 1 s.
- **Throttled stale-path replan (`onRivalStalePath`):** Fires only when `_earthRallyMap == md` (already synced) and rate-limited to `0.5 s` in GE so it never loops during a 1-frame map sync.
- **`map.getPath` hardening:** Re-enabled `cutOffDrivability = 0.5, dirMult = 1e4` with an every-node `<= 50 m` GPS corridor check (wider than 35 m so tight OSM bends aren't falsely rejected).
- **Past-finish path extension:** Extends ~250 m (up to 15 forward edges; bumped from 100 m / 5 edges after Angeles Crest 193 km/h telemetry showed braking ~100 m before finish) past the Finish node so the AI crosses the finish line flat-out.
- **Respawn safety:** Skips respawn when `groundHeight` is `nil` or not `'terrain'` (prevents dropping underground on high-altitude stages).
- **Hold / terrain-edge fixes:** Set default lead pacing to `300–360 m` (hold at `400 m` / resume `380 m`), added `'terrain'`/`'land'` safety guard at `EDGE_HOLD_M = 90 m` / `EDGE_RESUME_M = 120 m` (before the `60 m` clipped navgraph edge), added `grace = M.GRACE_S` on resume from hold, and respawned trailing rivals immediately if they leave `'terrain'`.
- **No-grip-hack default + boost:** Set `GRIP_ASSIST = false`, `USE_AI_PARAMS = true` with racing-line tuning (`edgeDist = 0.0`, `turnForceCoef = 3.5`, `staticFrictionCoefMult = 1.05`; Off restores stock `0 / 2 / 0.95`), and added `BOOST_ACCEL = 1.0 m/s²` straight/exit acceleration boost.

### 4. Watch AI Mode, Live AI Lab & Telemetry Recorder (`895e9d421`)
- **Watch AI mode (`rival.attach` + `main.watch`):** Attaches `rival.lua`'s streaming navgraph driver directly to the player's own vehicle (`owned = false`). Because the player vehicle drives BeamNG.Earth's terrain/navgraph streaming, lead-pacing and ahead-holds are bypassed, and the AI drives full-pace along the entire stage while you observe from any camera.
  - On cancel, finish, or unload, `rival.despawn()` never deletes an unowned vehicle — it sends `ai.setMode('disabled')` and turns off debug drawing so manual control is cleanly restored.
  - Watch AI runs skip the 30 s jump penalty (so crash recoveries don't penalize) and never pollute personal bests in `scores.lua`.
- **Live AI Lab (`app.js` + `rival.setParam` / `setDebugDraw` / `applyPreset`):** Collapsible HUD panel exposing live steppers for all 5 `ai.setParameters` keys (`turnForceCoef`, `edgeDist`, `lookAheadKv`, `staticFrictionCoefMult`, `awarenessForceCoef`), `boostAccel`, `aggression` (raised cap to `2.0` to match `editor/aiTests.lua`), in-world `ai.setVehicleDebugMode` (`Off` / `Trajectory` / `Speeds`), and one-click presets (`Stock`, `Rally`, `Grip`).
- **Automatic run telemetry (`aitest.lua`):** Records every Watch AI run (config, stage, vehicle, finish/cancel reason, avg/max km/h, crashes, off-road seconds, `getPath` hit rate, and 1 Hz time-series) to `/settings/earthRally-ai-runs.json` (last 20 runs) and displays the last-run summary in the AI Lab panel.

### 5. Multi-Rival Races & PI Class Balancing (`84900d765`)
- **Opponent picker (`roster.lua`):** Uses BeamNG's `gameplay_vehiclePerformance` (Performance Index + classes `D/C/B/A/S/X`) and `core_vehicles` to pick up to 5 distinct car models matching the player's PI (`±6`, widening to `±12` / same class), excluding trucks/buses/police/drag/drift/derby/crawler configs and low-braking (`brakingG < 0.85`) builds, with random factory paints and a `Mirror Car` / manual class selector in the HUD.
- **Multi-rival fleet (`rival.lua` + `main.lua`):** Supports `1–5` rivals spawned single-file along the route centerline at `8 m` intervals, staggered `driveTimer` offsets so `map.getPath` ticks spread across frames, subtle per-rival aggression spread (`-0.06` to `+0.06`) for natural pack racing, `vehId`-scoped `onRivalStalePath` / `onVehicleMapmgrUpdate`, live `Pos X / N` + ahead/behind gaps, and a finish standings table.
- **Telemetry spike clamp (`aitest.lua`):** Ignores >150 m/s 1-frame teleport/crash velocity spikes when tracking `maxSpeed` / `avgSpeed`.

### 6. Online ~450 m Minimum-Curvature Racing Line & Curvature-Scheduled Aggression (Current working copy)
- **Solver (`raceline.lua`):** Resamples the ~450 m navgraph chain (`map.getPath` / `walkGraph`) to uniform `10 m` stations via a **chord-length parameterized $C^2$ natural cubic spline** (Thomas tridiagonal solve) using each node/edge's true drivable half-width (`radius` / `inRadius` / `outRadius`) and junction flags. Solves the box-constrained pentadiagonal QP **exactly** via banded Cholesky (`O(n)`) + primal active set (`free` far end with `RIDGE = 1e-4` + `20` KKT polish sweeps) using **asymmetric corridor bounds** (`±(r - 0.5*W - margin) - baseOff`), then runs a **quasi-steady-state friction-circle minimum-time selector (`M.qssTime`)** comparing pure min-curvature, shortest-path blend (`SHORTEST_PATH_W = 0.12`, saving ~0.6 s on tight hairpins where pure min-curvature swings wide), and `+6 m` late-apex shifts so each window uses whichever line is strictly fastest.
- **Non-teleporting `mapmgr.mapData` injection (`rival.lua`):** Injects the solved 3D racing-line stations as virtual nodes (`__erl<seq>_<k>`) into each rival's private `mapmgr.mapData` via `setPointPositionRadius` + `uniEdge`, extends seamlessly with $C^1$-pinned `ai.setPath(suf)` keeping a fixed **`RL_RESERVE_M = 100 m`** lookahead buffer (avoiding `RL_COMMIT_FRAC = 0.5` runway starvation and excess seams), and defers routine `150 m` non-rebase `mapmgr.setMap` reclips while `Racing line = On` (`mapSwaps`: `18 → 0`).
- **Curvature-scheduled `aggression` (`rival.lua`):** Every `0.2 s`, scans upcoming GPS track Menger curvature `15–180 m` ahead (`M.curvatureAhead`) and scales `ai.setAggression` around the user's base setting (`+0.35` on straights / fast sweepers `R >= 125 m`, tapering smoothly down to `+0.00` — base `1.0` — before tight corners `R <= 45 m`, paired with `FRICTION_MULT = 1.10`). Works identically with `Racing line: On` or `Off` (disabled when `Rubber-band: On`).
- **UI toggle (`app.js`):** Added **Racing line: On/Off**, **Pedal assist: On/Off**, and **Custom AI: On/Off** in `showAiMenu`, plus **Line margin (m)** (`0.00–1.50 m`) in AI Lab.
- **Custom vehicle-Lua controller prototype (`earthRallyDriver.lua`):** Optional full-takeover controller (`Custom AI: On/Off`, default `Off`) that bypasses stock `ai.lua` and `mapmgr.mapData` virtual nodes completely. Streams `raceline.lua`'s 3D points + signed curvature directly to the vehicle, runs an augmented high-speed Stanley steering law (Stanley + curvature feedforward + understeer gradient + yaw-rate & slip-angle damping) and a live vehicle-side forward–backward friction-circle speed planner scaled by `obj:getStaticFrictionCoef()`, while composing cleanly with `earthRallyAssist.lua` (`source == 'ai'`) and restoring `electrics.values.gearboxMode` on disable/unload.

### 7. RaceStudio-Inspired AI Upgrades (Current working copy)
- **Forward-backward speed profile (`rival.lua`):** Added `M.SPEED_PROFILE = 'ForwBack'` and emitted `ai.setSpeedProfileMode('ForwBack')` in both `driveUsingPath` branches whenever `aiParams` is enabled, resetting `ai.setSpeedProfileMode(nil)` in `applyPreset('stock')`, `setAiParams(false)`, and `despawn()`.
- **Per-axle AI pedal assist (`lua/vehicle/extensions/earthRallyAssist.lua`, `rival.lua`, `main.lua`, `app.js`):** New vehicle extension (~195 lines, zero physics hacks) that wraps `input.event` strictly when `source == 'ai'` (preserving the wrapper chain on unload), auto-detects front vs. rear axle wheels via `obj:getNodePosition(wd.node1):dot(dir)` vs. mean, samples wheel `contactMaterialID1/2` every `0.25 s` (ground models `14..22` = loose) to switch between asphalt (`SLIP_OK = 1.5 + 0.06*v`, `BETA_ON = 4°`, `BETA_RATE = 8°/s`, `THROTTLE_MIN = 0.2`) and loose (`SLIP_OK = 3.0 + 0.15*v`, `BETA_ON = 25°`, `BETA_RATE = 30°/s`, `THROTTLE_MIN = 0.45`), and ramps brake/throttle multipliers (`kb`/`kt`) on wheel lockup, rear wheelspin, or growing slide. Wired through `rival.setPedalAssist`, `main.setPedalAssist` / `status()`, `aitest.lua` run config, and a **Pedal assist: On/Off** toggle in the AI Menu.
- **Speed-scaled `awarenessForceCoef` & multi-car room (`rival.lua`, `main.lua`):** Added `M.dynamicAwareness(baseAware, speed, sideState)` — relaxes awareness on fast straights (`> 40 m/s` by `(40/v)^2`, floor `0.05`) and raises it when another car (`player` or sibling active rival) is alongside (`>= 0.35`) or on the inside of an upcoming `20–80 m` bend (`>= 0.60`), applied on the `0.2 s` `speedTimer` tick when changed by `>= 0.02`.
- **Grid launch revs (`rival.lua`, `main.lua`):** Added `rival.revForLaunch()` (ensures ignition level `3` and applies `0.55 ± 0.10` throttle while frozen during the final `1.0 s` of countdown), clearing manual throttle (`input.event('throttle', 0, 1)`) in `go()` and `despawn()`.
- **Distinct rival paints (`roster.lua`):** Reads `playerVeh.color` as the initial `usedColors` entry, shuffles factory paints and picks colors with RGB Euclidean distance `>= 0.12` from all `usedColors`, and falls back to an HSV-spaced metallic `paint` table when factory paints are exhausted.

---

## Reverted Experiments (and Why)

| Experiment | Why it was reverted |
|---|---|
| **`ai.setPath(ext)` combined with `wpSpeeds`** | `ai.setPath` does not clear `manSpeed` (`wpSpeeds`) on the old tail node, leaving a 65–100 m/s override baked into the middle of the stage and causing mid-corner overshoots. |
| **Static `wpSpeeds = 100` on every rolling chain** | Forced 360 km/h into mid-stage curves whenever the tail node landed on a bend. Replaced with curvature-based `M.tailSpeed`. |
| **Tight `NODE_REACH_M = 18 m` endpoint snap** | Truncated chains on every >36 m straight OSM segment. Replaced with `ROAD_REACH_M = 20 m` perpendicular distance from `findClosestRoad`. |
| **Smoothed `playerSpeed` (3.5 s EMA) + `150/190 m` pacing** | Made the rival slow/halt too strictly when the player stopped. |
| **Replacing distance caps with `'terrain'`-only pacing** | On 2 km (`1024²`) blocks, `'terrain'` extends 500–800 m ahead, letting the rival run 500 m away before hitting the edge at full speed. Fixed by combining `300–360 m` distance pacing with `'land'` as an additive safety guard. |
| **Early `paceProbe` clamp at `s + 160 m` / `s + 120 m`** | On 1 km blocks near a recenter (~300 m terrain ahead), clamped the rival to `0.85 × playerSpeed` at only +120–160 m ahead, killing CA1 pace. |
| **Unthrottled `onRivalStalePath` on any `not ok`** | Could loop frame-by-frame during the 1–2 frames after `map.reset()` while `mapmgr.mapData` synced. Replaced with `_earthRallyMap == md` gate + `0.5 s` cooldown. |
| **Strict `nd <= 35 m` every-node check** | Risked rejecting valid 450 m CA1 paths where OSRM's simplified polyline cut across a curve. Widened to `50 m`. |
| **Post-teleport auto-align & freeze in `main.lua`** | Road snapping didn't place the car reliably at every stage start; reverted to manual start positioning. |
| **Initial `AI skill params` (`edgeDist=0.75, turnForce=4, friction=0.90`)** | Narrowed usable road width and told the planner to assume *less* grip than stock (`0.95`), making the rival slower and twitchier. Replaced with `0.0 / 3.5 / 1.05`. |

---

## Potential Next Steps
- **Dynamic curvature-based `aggression`:** Push `aggression` higher (`1.2–1.4`) on straights and lower (`0.75–0.85`) before tight hairpins using upcoming Menger curvature.
- **Wheel-spin launch on respawn:** Reuse BeamNG.Earth's `beamngEarth_spawnMotion` (if loaded) alongside `thrusters.applyVelocity` so wheels spin at launch speed.
- **Fair finish comparison:** Surface `assisted` / boost status in the finish result and/or compensate for the `8 m` ahead start.
- **Run Lua unit tests under `luajit`:** Verify `test_rival.lua`, `test_rally.lua`, `test_scores.lua`, `test_startzone.lua` where LuaJIT is installed.
