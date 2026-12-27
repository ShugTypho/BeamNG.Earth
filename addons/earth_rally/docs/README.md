# BeamNG.Earth Rally — Custom AI Technical Reference

Complete technical documentation of the BeamNG.Earth Rally Custom AI stack, from streamed OSM road geometry down to vehicle pedal/steering outputs. Every equation, constant, sign convention, and BeamNG API call in these documents is verified directly against the current source code.

## Document Map

| # | Document | Contents |
|---|---|---|
| **01** | [Pathfinding & Streaming](01_pathfinding_and_streaming.md) | OSM/Overture → `server/navgraph.py` → `navgraph.lua` streaming & coordinate rebasing; `rival.lua` + `rival/*.lua` GPS track projection (`rival/track.lua`), 3-tier road-chain builder (`rival/pathfinder.lua`), replan/steering (`rival/steering.lua`), GE→Vehicle commands (`rival/commands.lua`), and rebase/respawn lifecycles (`rival/recovery.lua`) |
| **02** | [Online Racing-Line Optimizer](02_raceline_optimizer.md) | `raceline.lua`: chord-length $C^2$ cubic spline resampling, `pinStart` $C^1$ boundary conditions, asymmetric corridor bounds, linearized Frenet minimum-curvature + shortest-path pentadiagonal QP (banded Cholesky + active-set + PGS polish), 4-candidate QSS minimum-time selector, and output Menger curvature & `rL`/`rR` clearances |
| **03** | [Vehicle Controller & Pedal Assist](03_vehicle_controller_and_assist.md) | `earthRallyDriver.lua` + `earthRallyDriver/{calibration,speedplan,navigation}.lua` & `earthRallyAssist.lua`: verified BeamNG sign conventions (`ai.lua`, `esc.lua`, `input.lua`), switchback-safe path projection, vehicle-side friction-circle speed planner (`BASE_GRIP = 0.70`, `skill ∈ [0.60, 1.00]`), 5-term augmented Stanley steering law, longitudinal brake feedforward + safety guards, path-Frenet obstacle avoidance, and per-axle ABS/TC/slip-catch |
| **04** | [Interfaces, Telemetry & Assumptions](04_interfaces_telemetry_and_assumptions.md) | Complete BeamNG GE/Vehicle read & write API tables, GE↔Vehicle bridge serialization, UI & difficulty mapping (`customSkill` vs Stock AI), zero-overhead 2 Hz Watch AI telemetry & per-replan trace schemas (`aitest.lua`, `analyze_runs.py`), and the master table of modeling assumptions & known limitations |

---

## End-to-End Architecture

```mermaid
flowchart LR
  subgraph Server["Backend / OSM"]
    OSM["OSM / Overture Roads"] --> NGPY["server/navgraph.py"]
  end

  subgraph GE["Game Engine (GE Lua)"]
    NGLUA["beamngEarth/navgraph.lua<br/>map.nodes + rebasing"]
    MAIN["earthRally/main.lua + main/*.lua<br/>facade, route, pack, session, Watch AI"]
    RIVAL["earthRally/rival.lua + rival/*.lua<br/>facade, track, pathfinder, steering, commands, config, recovery"]
    RL["earthRally/raceline.lua<br/>C2 spline + pentadiagonal QP + QSS"]
    AIT["earthRally/aitest.lua<br/>2 Hz JSON + replansTrace"]
  end

  subgraph VEH["Vehicle VM (Vehicle Lua)"]
    DRV["earthRallyDriver.lua + earthRallyDriver/*.lua<br/>facade, calibration, speedplan, navigation"]
    AST["earthRallyAssist.lua<br/>per-axle ABS / TC / slip catch"]
    PHYS["BeamNG Physics & Input<br/>input.event(..., 'FILTER_AI', 'ai')"]
  end

  NGPY -->|streamed road tiles| NGLUA
  NGLUA -->|map.getMap / map.getPath| RIVAL
  NGLUA -->|onRebasing / rebased / graphChanged| MAIN
  MAIN --> RIVAL
  RIVAL -->|node chain + pinStart + qssProfile| RL
  RL -->|5 m stations: x,y,z,k,rL,rR| RIVAL
  RIVAL -->|queueLuaCommand: setPath / setParams / heartbeat| DRV
  DRV -->|input.event source='ai'| AST
  AST -->|modulated throttle/brake| PHYS
  DRV -.->|Watch AI only: 4 Hz queueGameEngineLua| MAIN
  MAIN -.->|Watch AI only: 2 Hz| AIT
```

---

## Replan & Control Loop Cadence

```mermaid
sequenceDiagram
  participant GE as GE Lua (rival.lua + raceline.lua)
  participant VEH as Vehicle Lua (earthRallyDriver.lua)
  participant AST as earthRallyAssist.lua
  participant SIM as BeamNG Physics

  Note over GE,VEH: Every ~0.4 s (DRIVE_INTERVAL_S)
  alt Replan needed (runway <= horizon or stalled or rebased)
    GE->>GE: pathGraph() / walkGraph() -> raceline.solve() (STEP_M = 5 m)
    GE->>VEH: queueLuaCommand: setParams + setPath(flat 6-float stride) + setActive(true)
    VEH->>VEH: rebuildSpeeds() (forward-backward friction circle)
  else Active path still has runway
    GE->>VEH: queueLuaCommand: heartbeat() (resets pathAge < 8 s)
  end

  Note over VEH,SIM: Every GFX frame (~60-120 Hz)
  SIM-->>VEH: pos, vel, dir, up, yawRate, mapmgr.objects
  VEH->>VEH: projectToPath() -> checkObstacles() -> Stanley steer + brakeFF/P pedals
  VEH->>AST: input.event(steering/throttle/brake/pbrake, 'FILTER_AI', 'ai')
  AST->>SIM: per-axle ABS / rear TC / slip-angle catch (zero physics hacks)
```

---

## Quick Reference: Execution Rates & Sign Conventions

- **GE path/replan tick:** `0.4 s` (`DRIVE_INTERVAL_S`), replans only when `runway <= max(REPLAN_BELOW_M, speed * 6)` or stalled/rebased; otherwise sends a lightweight `heartbeat()`.
- **Vehicle control loop:** Every `updateGFX(dt)` frame (`~60–120 Hz`), with `earthRallyAssist.lua` running on `updateFixedStep` / `updateGFX` on top of `'ai'` inputs.
- **Watch AI telemetry:** Strictly disabled during normal races (`telemetryEnabled = false`); when enabled in Watch AI, Vehicle Lua pushes state at `4 Hz` (`0.25 s`) and `aitest.lua` logs samples at `2 Hz` (`0.5 s`) plus per-replan OSM+raceline traces into `settings/earthRally-runs/<timestamp>_<routeId>.json`.
- **Unified Right-Positive Sign Convention:**
  - `steering > 0` → steer **RIGHT**
  - `k > 0` → curve bends **RIGHT**
  - `eY > 0` → target path is to the **RIGHT** of the front axle
  - `psiE > 0` → path tangent points **RIGHT** of vehicle heading
  - `obj:getYawAngularVelocity() > 0` → vehicle yawing **RIGHT** (clockwise from above)
  - `vLat > 0` / `betaRight > 0` → vehicle velocity points **RIGHT** of nose (tail swinging left / left-turn oversteer)
