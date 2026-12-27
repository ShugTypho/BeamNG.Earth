# Earth Rally — Pathfinding, Navgraph & Streaming Architecture

This document is the technical reference for how real-world OpenStreetMap / Overture road data becomes BeamNG's live `map.nodes` road graph, how `earthRally/rival.lua` builds and maintains a continuous rolling road chain along a GPS stage, and how both systems survive coordinate rebasing, streamed map swaps, and vehicle respawns.

All constants, formulas, thresholds, and line references are verified directly against:

- `server/navgraph.py`
- `mod/beamng_earth/lua/ge/extensions/beamngEarth/navgraph.lua`
- `addons/earth_rally/lua/ge/extensions/earthRally/rival.lua` (public facade, constants, instance lifecycle)
- `addons/earth_rally/lua/ge/extensions/earthRally/rival/track.lua` (GPS track projection, curvature, pacing, side-state)
- `addons/earth_rally/lua/ge/extensions/earthRally/rival/pathfinder.lua` (terrain probes, `buildLinks`, 3-tier chain builder, prefix trimming)
- `addons/earth_rally/lua/ge/extensions/earthRally/rival/steering.lua` (replan trigger, Custom AI & Stock racing-line solve, `steer()`)
- `addons/earth_rally/lua/ge/extensions/earthRally/rival/commands.lua` (GE↔Vehicle bridge & Lua command builders)
- `addons/earth_rally/lua/ge/extensions/earthRally/rival/config.lua` (live tuning setters, presets, telemetry, status)
- `addons/earth_rally/lua/ge/extensions/earthRally/rival/recovery.lua` (hold, respawn, stuck/flip, rebase/graph/map handlers)
- `addons/earth_rally/lua/ge/extensions/earthRally/main.lua` and `addons/earth_rally/lua/ge/extensions/earthRally/main/{route,pack,session}.lua` (public extension facade, route/alignment, rival pack & standings, run lifecycle)
- `addons/earth_rally/lua/vehicle/extensions/earthRallyDriver.lua`

---

## 1. OSM → BeamNG.Earth Navgraph Pipeline

### 1.1 Server-Side Extraction (`server/navgraph.py`)

The server builds a pure, deterministic road graph around the player's current anchor-frame position `(cx, cy)` inside a square window of half-size `WINDOW_M = 1100.0 m` (`server/navgraph.py:53`, `819`). Features whose bounding box lies outside `[cx - window - 200, cx + window + 200]` are culled early (`server/navgraph.py:604-606`).

#### Road Classes, Drivability & Speed Defaults

Only road classes in `DRIVE` enter the graph, and non-road subclasses in `SKIP_SUBCLASSES` (`driveway`, `parking_aisle`, `sidewalk`, `crosswalk`, `cycle_crossing`) are excluded (`server/navgraph.py:25-39`, `647`):

| Class | Base `drivability` | Default Speed (US mph) | Notes |
| :--- | :---: | :---: | :--- |
| `motorway` | `1.0` | `65` | US state rural/urban overrides (`US_MOTORWAY_MPH`, `server/navgraph.py:81-95`) |
| `trunk` | `1.0` | `55` | `KMH_DEFAULT`: 120 / 100 / 80 / 70 km/h in km/h countries (`server/navgraph.py:43`) |
| `primary` | `1.0` | `45` | Urban caps: 35/35/30 mph or 50 km/h (`URBAN_MPH_CAP`, `URBAN_KMH_CAP`, lines 40, 47) |
| `secondary` | `1.0` | `40` | US rural statutory override: 65/55/55/45 mph (`US_RURAL_MPH`, line 106) |
| `tertiary` | `0.9` | `35` | — |
| `residential` | `0.8` | `25` | — |
| `unclassified` | `0.8` | `30` | — |
| `unknown` | `0.6` | `25` | — |
| `living_street` | `0.5` | `15` | — |
| `service` | `0.4` | `15` | Median crossovers (`L <= CROSSOVER_M = 150 m` between motorway mainlines) downgraded to `0.2` (`server/navgraph.py:74, 706-707`) |
| `busway` | `0.2` | `35` | Low drivability keeps routes off unless already on it |
| `track` | `0.2` | `15` | Below stock traffic spawn floor (`0.5`) and `rival.lua`'s paved floor (`MIN_ROAD_DRIVABILITY = 0.5`) |

Additional drivability modifiers applied after edge creation:
- **Roundabout rings** (`server/navgraph.py:806-818`): ring edges are forced to `oneWay = 1`, `drivability = 1.0`, and speed $\le \text{RING\_MS} = 30 / 3.6 \approx 8.33\text{ m/s}$ (line 59). Incident non-ring approaches are capped at `ENTRY_DRIVABILITY = 0.9` (line 63) so stock AI yields to circulating traffic.
- **Give-way / Priority junctions** (`server/navgraph.py:64-72`, `1054-1122`): German yield arms (`_give_way`) step `drivability` down by `DE_YIELD_STEP = 0.02` (up to `DE_YIELD_PASSES = 4`), and road-class priority junctions (`_priority_way`) cap minor approaches to `furniture.PRIORITY_DRIVABILITY`.

#### Node Generation, Simplification & Short IDs

Along each drivable feature of arc-length $L$ (`server/navgraph.py:653-690`):
1. **Connectors (`c<id>`)**: Overture junction connectors are placed at their fractional arc-length `start * L`. Because multiple roads share the same connector ID, junctions stay topologically connected across streamed windows. If two roads reach a shared connector at slightly different XY positions (e.g., a ramp meeting a motorway), the **widest road** (`(-w, fid)`) wins the connector's XY coordinates (`server/navgraph.py:752-758`).
2. **RDP Shape Simplification (`s<fid>_<k>`)**: Ramer-Douglas-Peucker (`_rdp()`, `server/navgraph.py:253-271`) uses distance to the *finite* chord (preventing collinear hairpin reversals from being discarded) with width-adaptive tolerance:
   $$\tau = \min\!\big(\text{SIMPLIFY\_M},\; \max(0.1,\; 0.035 \cdot w)\big), \qquad \text{SIMPLIFY\_M} = 0.6\text{ m}$$
   (`server/navgraph.py:51, 660`). Narrow streets receive ~10–20 cm precision instead of 60 cm corner cuts.
3. **Speed-Limit Boundaries (`s<fid>_v<at*1e6>`)**: Inserted wherever `max_speed_kmh` changes mid-segment (`server/navgraph.py:669-674`).
4. **Long-Edge Subdivision (`s<fid>_<sj*10>d`)**: Any gap exceeding $\text{max\_edge} = \min(\text{MAX\_EDGE\_M},\; \max(12.0,\; 8 w))$ (`MAX_EDGE_M = 80.0 m`, `server/navgraph.py:52, 681-689`) is uniformly subdivided.
5. **Deterministic Short IDs (`short_ids()`, `server/navgraph.py:1399-1424`)**: When `SHORT_IDS = True`, every node name is hashed to `"n" + blake2b(name, digest_size=6).hexdigest()` (13 characters). Because the hash is deterministic across rebuilds, `gps.lua`, traffic, and `rival.lua` can track node identity across streamed graphs while avoiding hundreds of KB of repeated 40-char UUIDs in JSON.

#### Width, Radius, Lanes, One-Way & Elevation

- **Driving width** (`driving_width(spec)`, `server/navgraph.py:297-311`): Uses painted lane width (`roads.lane_layout(spec)[0]`) on paved `LANE_CLASSES`, full `spec.width` on two-way urban arterials, or class style / `spec.lanes * LANE_W` capped by `spec.width`.
- **Lane counts** (`_lanes()`, `server/navgraph.py:50, 314-321, 715-721`): Total lanes $n = \text{known}$ or $\max(1, \text{round}(w / 3.3))$ (`LANE_W_M = 3.3 m`). One-way roads get `(n, 0)`; two-way roads get symmetric `(max(1, n // 2), max(1, n // 2))` (or `roadlanes.directions` when painted lane tags exist) so the AI centerline stays aligned with the road centerline.
- **One-way direction** (`server/navgraph.py:708-714, 747-748`): Read from Overture's `oneway` rule (or `spec.dir` for split dual carriageways). When `direction < 0`, endpoints `a` and `b` are swapped so `inNode -> outNode` always points in the legal travel direction.
- **Half-width (`radius`)** (`server/navgraph.py:62, 760-767, 838-840, 955-1002`):
  $$r_{\text{edge}} = \frac{w}{2} - \Delta_{\text{mtn}} + \max(h_j, h_{j+1}) + \Delta_{\text{taper}}$$
  where $\Delta_{\text{mtn}} = \text{MOUNTAIN\_EDGE\_M} = 0.4\text{ m}$ on mountain passes (keeping outer wheels off parapets/verges), $h$ is hairpin widening (`roads.hairpin_extra`), and $\Delta_{\text{taper}}$ adjusts for lane-section tapers. In built tunnels, `half` is clamped to `max(1.5, min(half, spec.width/2 + TUNNEL_SHOULDER - TUNNEL_AI_WALL_M))` (`TUNNEL_AI_WALL_M = 2.5 m`, line 1392), and `portal_taper()` narrows approach edges over `PORTAL_LEAD_M = 60.0 m` (line 955). Each node's `radius` is the `max` of its incident edge half-widths (except portal nodes, which take the tube's minimum).
- **Advisory speed profile** (`_speed_profile()`, `server/navgraph.py:54-57, 274-294`): Limits bend speeds by $v^2 \le \text{CURVE\_ACCEL} \cdot R$ (`CURVE_ACCEL = 2.0 m/s^2`), propagates braking in both directions at `BRAKE_ACCEL = 2.5 m/s^2`, and caps narrow urban two-way streets ($w < 5.5\text{ m}$) at `NARROW_MS = 30 / 3.6` m/s.
- **Elevation (`z`)** (`server/navgraph.py:824-837`): Sampled in the **anchor ENU frame** (`frame.geodetic_to_enu`), accounting for Earth curvature drop (~18 m at the 15 km rebase radius). Bridge nodes take `_deck_z` from `decks`; built/open tunnel nodes take tunnel floor heights.

#### Streaming Rebuild Trigger (`Tracker`)

`Tracker.on_pose()` (`server/navgraph.py:1396, 1441-1485`) triggers a background worker build whenever `aid != self.aid` (anchor changed) or the player's Chebyshev distance from the last build center reaches `REBUILD_M = 400.0 m`:
$$\max(|x - c_x|,\; |y - c_y|) \ge 400.0\text{ m}$$
It writes `navgraph_<aid>_<serial>.json` atomically (`write()`, line 1427) and sends a `{"type": "navgraph", ...}` message to the client.

---

### 1.2 Client-Side Clipping, Injection & Swaps (`navgraph.lua`)

On the BeamNG Game Engine (GE) side, `mod/beamng_earth/lua/ge/extensions/beamngEarth/navgraph.lua` manages ingestion, terrain-box clipping, and `map.reset()` injection:

1. **Ingestion (`M.onMessage`, lines 480-490)**: Validates `msg.anchorId == currentAnchor`, decodes the JSON file, stores `graph`, and sets `dirty = true`.
2. **Terrain-Box Clipping (`M.toNodes`, lines 352-415)**:
   - Keeps only nodes inside the active collidable terrain block `b` shrunk by `M.EDGE_M = 60 m` (`navgraph.lua:16, 372`; `M.HALO_M = 0`, `M.FAST_HALO_M = 0`, lines 21, 31).
   - Records **cut nodes** (`cutList`): kept nodes that had an edge to a clipped-out node (used by the traffic guard and protected from compaction).
   - Drops any edge steeper than `M.MAX_GRADE = 0.45` (`tooSteep()`, lines 206-212: $|\Delta z| > 0.45 \cdot \max(\text{run}, 1.0)$).
   - Constructs BeamNG's edge objects (`drivability`, `oneWay`, `lanes` string of `+`/`-` per `M.lanes()`, `speedLimit`, `inNode`, `outNode`, `inPos`, `outPos`, `inRadius`, `outRadius`, `posted`, `rough`, `rumble`) and attaches each edge double-sided to `A.links[bb]` and `B.links[a]` (lines 396-403).
   - Runs `M.compactShortEdges()` (contracts aligned $\le 1\text{ m}$ seams with matching lane metadata, lines 217-276) and `M.compactJunctionApproaches()` (removes redundant degree-2 straight nodes inside a junction's road radius within 10 cm of the chord, lines 280-348), while protecting `cut` and signal nodes.
3. **Incremental Preparation & Reclipping (`M.update`, lines 1479-1510, 1624-1731)**:
   - Because the server graph spans `1100 m` while the terrain block is ~450 m, `M.update` sets `dirty = true` whenever the terrain block center moves by `M.RECLIP_M = 150 m` (`navgraph.lua:41, 1666`).
   - Normal applies are rate-limited to `M.MIN_GAP_S = 1.0 s` (line 17, 1669), prepared incrementally in a coroutine (`buildNodes()`, yielding every `M.PREP_YIELD = 256` items for at most `M.PREP_MS = 2.0 ms/frame`, lines 1475-1501), and gated by the frame governor (`M.APPLY_ROOM_MS = 4.0 ms`, max wait `M.APPLY_WAIT_FRAMES = 30` frames, lines 35-36, 1504-1510).
   - **No-op Skip (`M.SKIP_SAME = true`, lines 600-657, 1688-1691)**: `sameAsApplied()` compares the clipped `nodes`, edges, signals, and rules against the previous `snap`. If identical, `map.reset()` (~40 ms) is skipped entirely.
4. **Map Injection (`apply()`, lines 660-727)**:
   - Calls `map.reset(nodes)` with `ours = true` (so `M.onReloaded()` at line 1734 distinguishes our own reset from a foreign reset, which sets `foreign = true` to restore our graph next frame).
   - Copies the new nodes into the **persistent** `m.nodes` table (`persistent`, lines 698-704) because `gameplay_traffic` caches the original table reference.
   - Broadcasts `be:queueAllObjectLua('mapmgr.requestMap()')` (line 709) so every vehicle VM fetches the updated `mapData`.
   - Fires `api._contentChanged('graph', ...)` (lines 722-725), which invokes `onBeamNGEarthContentChanged` in add-ons.
   - Defers traffic signal setup (`pendingSignals`) to the next light frame (lines 715, 1656-1663).
5. **Coordinate Rebasing (`M.transform(xf, anchorId)`, lines 1425-1449)**:
   - When BeamNG.Earth shifts the floating origin (rebase), `M.transform` transforms every node `(x, y, z)` and tunnel line into the new anchor frame in-place, clears `applied.box`, and sets `dirty = true, urgent = true`.
   - On the very next `M.update()` (lines 1669-1680), `urgent` bypasses `MIN_GAP_S`, coroutine splitting, frame governor, and `SKIP_SAME`, applying the transformed graph synchronously in that frame so vehicles never plan in the stale coordinate frame.

---

## 2. Track & Progress Representation (`rival.lua` / `rival/track.lua`)

The rival does not navigate by raw BeamNG waypoints alone; it anchors all progress, pacing, corridor filtering, and fallback sampling to the GPS route polyline from `a.gpsRoute()`.

### 2.1 Track Polyline Construction (`M.track`, `rival.lua:67-86`)

`M.track(points)` converts `{lat, lon}` (or `{[1]=lat, [2]=lon}`) route points into `{ pts, cum, total }`:
- Consecutive points closer than `0.5 m` (`stages.distance(p, last) > 0.5`, line 79) are dropped to avoid zero-length segments.
- `cum[1] = 0`, `cum[i] = cum[i - 1] + d`, and `total = cum[#cum]`. Returns `nil` if `#pts < 2`.

### 2.2 Local Tangent-Plane Projection (`offset`, `rival.lua:4, 61-64`)

All geometric projections on the GPS track convert `(lat, lon)` into local East/North metres relative to an `origin` using `EARTH_M = 6371000`:
$$\Delta\lambda = \big((\lambda_p - \lambda_0 + 180) \bmod 360\big) - 180$$
$$x = \text{rad}(\Delta\lambda) \cdot R_\oplus \cos(\text{rad}(\phi_0)), \qquad y = \text{rad}(\phi_p - \phi_0) \cdot R_\oplus$$
Wrapping $\Delta\lambda$ prevents discontinuities across the $\pm 180^\circ$ antimeridian.

### 2.3 Windowed Progress Projection (`M.progress` & `scan`, `rival.lua:88-112`)

`scan(track, p, first, last)` projects `p` (at the local origin `(0, 0)`) onto each segment $[A_i, B_i]$ for $i \in [\text{first}, \text{last}]$, where $D = B_i - A_i$:
$$t = \text{clamp}\!\left(\frac{-(A_x D_x + A_y D_y)}{D_x^2 + D_y^2},\; 0,\; 1\right), \qquad d = \|A_i + t D\|_2, \qquad s = \text{cum}_i + t(\text{cum}_{i+1} - \text{cum}_i)$$
It returns `(bestS, bestI, bestD)`, where `bestD` is `roadDist` — the lateral distance in metres from `p` to the nearest point on the GPS polyline.

`M.progress(track, p, hint)` narrows the search when a previous segment index `hint` is supplied:
1. Scans the local window $[\max(1,\; \text{hint} - 5),\; \min(n,\; \text{hint} + 80)]$.
2. If `d < 150 m`, returns immediately.
3. Otherwise, falls back to a full global scan `[1, n]`.

> **Why it exists / what breaks without it:** A full scan across a 20+ km rally stage (thousands of segments) would run on every frame and every candidate navgraph node during path validation. Equally importantly, on switchbacks, hairpins, or figure-8 / overlapping stages, a global nearest-point scan can jump to a crossing or return leg; the `[hint - 5, hint + 80]` window locks progress onto the current leg unless the vehicle is genuinely $> 150\text{ m}$ away.

### 2.4 Arc-Length Lookup & Travel Direction (`M.pointAt`, `M.direction`)

- **`M.pointAt(track, s)`** (`rival.lua:114-125`): Clamps $s \in [0, \text{total}]$, binary-searches `track.cum`, and linearly interpolates `(lat, lon)` along segment `lo`.
- **`M.direction(a, track, s)`** (`rival.lua:127-141`): Samples `p0 = pointAt(track, s)` and `p1 = pointAt(track, s + 10)`, projects both into the current game frame via `a.toGame(lat, lon, 0)`, and normalizes `(x1 - x0, y1 - y0)` (returning `(0, 1)` if length $< 10^{-6}$).

---

## 3. 3-Tier Road-Chain Builder (`rival/pathfinder.lua`)

Whenever `steer()` needs a new road chain, it executes a 3-tier fallback cascade (`rival.lua:759-829`) to convert the GPS route ahead into a validated sequence of BeamNG `map.nodes` IDs (`rawIds` / `chain`), an un-trimmed `fullIds` list for `raceline.lua`, and the covered track distance `endS`.

```mermaid
flowchart TD
    Start["steer() needs replan"] --> T1{"Tier 1: pathGraph()<br/>BeamNG Dijkstra map.getPath()"}
    T1 -->|"Find closest road <= 20 m<br/>Select forward startId"| T1Loop["Backward target search:<br/>at = min(total, s+450) down to s+60 (step 40 m)"]
    T1Loop --> T1Check{"Target edge valid?<br/>(dist <= 20 m, paved, oneWay dot >= -0.3)"}
    T1Check -->|No| T1Next["at = max(minAt, at - 40)"]
    T1Check -->|Yes| T1Dijkstra["mp.getPath(startId, targetId, 0.5, 1e4)"]
    T1Dijkstra --> T1Val{"Path valid?<br/>(paved, corridor <= 50 m,<br/>no backtrack > 8 m, no zig-zag)"}
    T1Val -->|No| T1Next
    T1Next -->|"at >= minAt"| T1Loop
    T1Val -->|Yes| T1Post["Prepend behindId to fullIds<br/>Trim prefix < s + max(15, speed*1.0)<br/>Extend 250 m past finish if near end"]
    T1Post --> Done["Return rawIds, chain, endS, fullIds<br/>(src = 'getPath')"]

    T1Next -->|"Exhausted"| T2{"Tier 2: walkGraph()<br/>Greedy connected-edge walk"}
    T1 -->|"Off graph / no getPath"| T2
    T2 -->|"Closest road <= 20 m<br/>buildLinks() forward adj"| T2Walk["Walk up to 120 edges to s+450 m:<br/>paved, nd <= 20 m, ns > curS+0.5<br/>min nd (0.5 m tie -> max ns)"]
    T2Walk -->|">= 2 nodes after<br/>leadM trim"| Done2["Return rawIds, chain, endS, fullIds<br/>(src = 'walk')"]

    T2 -->|"Off graph / < 2 nodes"| T3["Tier 3: GPS route sampling<br/>16 samples x 25 m = 400 m"]
    T2Walk -->|"< 2 nodes"| T3
    T3 --> T3Snap["Snap each sample via findClosestRoad<br/>(roadDist <= 20 m, node <= 40 m, ahead >= 15 m)"]
    T3Snap -->|"#chain > 0"| Done3["Return rawIds, chain, endS<br/>(src = 'sample')"]
    T3Snap -->|"#chain == 0"| Empty["Empty chain handler<br/>(emptyChainCount / < 40 m stop,<br/>retry in 0.5 s)"]
```

### Shared Helper: `buildLinks(nodes)` (`rival.lua:430-452`)

After `map.reset()`, BeamNG may store an edge in only one endpoint's `links` table. `buildLinks(nodes)` scans all `nodes` and builds a directed forward adjacency list `adj[u] -> {v, ...}` keeping only edges with `drivability > 0` and respecting `oneWay` + `inNode` (adding `u -> v` unless `oneWay and inNode ~= nil and inNode ~= u`, and symmetrically for `v -> u`).

---

### 3.1 Tier 1: `pathGraph()` — BeamNG Dijkstra (`rival.lua:569-747`)

> **Why it exists / what breaks without it:** A 1-step greedy graph walker sees only immediate neighbors and can be lured into dead-end scenic turnouts, laybys, or side pullouts hugging the inside of a corner (where the turnout node sits slightly closer to the GPS chord than the main road). `map.getPath()` solves shortest-path Dijkstra globally to a far-ahead target, naturally ignoring dead-end spurs.

1. **Start Node Selection (`rival.lua:571-600`)**:
   - Calls `mp.findClosestRoad(pos)` → `(n1, n2, roadDist)`. Fails if `n1` is missing or `roadDist > M.ROAD_REACH_M` (`20 m`, line 25).
   - Evaluates `n1` and `n2` via `nodeProgress(cand, hint)`. Picks the candidate within `ROAD_REACH_M` that is ahead of the car along `(dx, dy)` by at least `M.NODE_MIN_AHEAD_M` (`15 m`, line 28) — or already at `track.total` — choosing the **smallest** `cs` (nearest forward node).
   - If neither endpoint is $\ge 15\text{ m}$ ahead (e.g., a very short edge), falls back to the candidate within `ROAD_REACH_M` with the **largest** `cs`.
   - **Paved-only flag (`rival.lua:602-603`)**:
     ```lua
     requirePaved = not (startEdge and startEdge.drivability and startEdge.drivability < M.MIN_ROAD_DRIVABILITY)
     ```
     (`M.MIN_ROAD_DRIVABILITY = 0.5`, line 26). On paved stages (`drivability >= 0.5`), this forbids detours onto dirt tracks (`0.2`) or service roads (`0.4`); on unpaved/dirt stages where the rival is already on a low-drivability edge, `requirePaved` is `false` so dirt stages remain playable.

2. **Backward Target Search (`rival.lua:605-635, 742-745`)**:
   - Iterates `at` downward from `maxAt = min(track.total, s + M.CHAIN_SPAN_M)` (`450 m`, line 8) to `minAt = min(track.total, s + 60)` in `40 m` decrements (`at = max(minAt, at - 40)`).
   - Converts `pointAt(track, at)` to game coordinates `(tx, ty, tz)` using `groundZ()`, then queries `mp.findClosestRoad`. Rejects if `tDist > ROAD_REACH_M`.
   - **Target Edge Filters (`rival.lua:614-627`)**:
     - *Paved-only*: rejects if `requirePaved` and `e.drivability < 0.5`.
     - *One-way alignment*: if `e.oneWay`, computes unit vector `(edx, edy)` from `e.inNode` to `outId` and rejects if `(edx * tdx + edy * tdy) < -0.3` against the track direction at `at - 5`. This prevents snapping to the opposite carriageway on divided highways.
   - Selects the closest endpoint (`tn1` or `tn2`, excluding `startId`) as `targetId`.

3. **Dijkstra Call & Path Validation (`rival.lua:637-686`)**:
   - Calls `mp.getPath(startId, targetId, 0.5, 1e4)` (drivability penalty weight `0.5`, cost cutoff `1e4`).
   - Rejects the entire path and steps `at` back by 40 m if any node/edge violates:
     - **Existence**: `nodes[id]` must exist.
     - **Paved-only**: if `requirePaved`, every edge `p[i-1] -> p[i]` must have `drivability >= 0.5` (lines 646-652).
     - **Corridor**: lateral distance `nd <= 50 m` from the GPS track (lines 653-657).
     - **No backtracking**: `ns >= prevS - 8` (lines 659-662). Catches U-turn detours and wrong-carriageway loops.
     - **No zig-zag / parallel-lane jumps** (lines 664-676): consecutive unit segment vectors must not reverse past $120^\circ$ ($\vec{d}_i \cdot \vec{d}_{i-1} < -0.5$) unless the local GPS track curvature `trackKappaAt(track, ns, 20) >= 0.025` ($R \le 40\text{ m}$, i.e., a genuine tight hairpin).

4. **`fullIds` Behind-Endpoint Prepending (`rival.lua:687-694`)**:
   - Before trimming `rawIds`, `fullIds` prepends `behindId` (the other endpoint of the car's current edge `(n1, n2)` if its progress `bs < startS`).
   - *Why it exists:* `raceline.lua` needs the road edge *underneath and behind* the car to anchor entry heading, road width, and spline boundary conditions, whereas BeamNG's stock AI (`chain`) must never receive a target node behind the car.

5. **Lead Trimming (`rival.lua:695-704`)**:
   - Computes dynamic lead distance:
     $$\text{leadM} = \max\!\big(\text{NODE\_MIN\_AHEAD\_M},\; v \cdot 1.0\big) = \max(15\text{ m},\; v \cdot 1.0\text{ s})$$
   - Drops prefix nodes from `rawIds` and `chain` while `#rawIds > 2` and `ns < s + leadM`.
   - *Why it exists:* `queueLuaCommand` incurs at least one frame of latency. If the car passes `wp[1]` before vehicle Lua processes the command, stock BeamNG AI will brake and execute a U-turn to hit the missed first waypoint.

6. **250 m Finish-Line Continuation (`rival.lua:706-740`)**:
   - Triggered when `at >= track.total` or `endS >= track.total - 35`.
   - Uses `buildLinks(nodes)` to greedily append up to `15` unvisited continuing road edges (up to `250 m` of extra length), always picking the neighbor with length `> 1 m` and highest forward cosine `dot > 0.3` relative to the previous segment.
   - *Why it exists:* BeamNG's AI treats the end of a `wpTargetList` as a dead end and brakes to `0 m/s` hundreds of metres early. Extending 250 m past the finish node lets the rival cross the finish line at full speed (even at 200+ km/h).

---

### 3.2 Tier 2: `walkGraph()` — Greedy Connected-Edge Fallback (`rival.lua:456-548`)

Invoked when `pathGraph()` returns `nil` (for example, when a mid-route graph discontinuity breaks Dijkstra to `minAt`, or `map.getPath` is unavailable).
- Uses the exact same start-node selection (`ROAD_REACH_M = 20 m`, `NODE_MIN_AHEAD_M = 15 m`) and `requirePaved` logic as `pathGraph()`.
- Walks up to `maxSteps = 120` forward edges in `buildLinks(nodes)` until `endS - s >= M.CHAIN_SPAN_M` (`450 m`) or `endS >= track.total`.
- Candidate neighbor filter: unvisited, passes `requirePaved` (`drivability >= 0.5`), `nd <= 20 m`, and forward progress `ns > curS + 0.5`.
- Scoring: minimizes lateral distance `nd` to the GPS route; when two candidates are within `0.5 m` of each other in `nd`, breaks ties by larger forward progress `ns`.
- Constructs `fullIds` with `behindId` and applies the same `leadM = max(15, speed * 1.0)` prefix trimming. Returns `nil` if `#rawIds < 2`.

---

### 3.3 Tier 3: GPS Route-Sampling Fallback (`rival.lua:768-829`)

Invoked when both `pathGraph()` and `walkGraph()` return `nil` (e.g., the rival spun off-road $> 20\text{ m}$ from `map.nodes`, or sits on an isolated/clipped node).
- Samples `M.CHAIN_COUNT = 16` points along the GPS track spaced by `M.CHAIN_STEP_M = 25 m` (`400 m` total span; `rival.lua:6-7, 771-772`).
- For each sample `at = min(track.total, s + k * 25)`:
  - Calls `mp.findClosestRoad(x, y, groundZ)`. Breaks if `roadDist > M.ROAD_REACH_M` (`20 m`).
  - Evaluates `n1` and `n2`, skipping behind-car nodes (`ahead < minAhead`, where `minAhead = 0` at finish else `15 m`) while `#chain == 0`.
  - Accepts the closest node within `M.NODE_REACH_M = 40 m` (`rival.lua:27, 818`), deduplicated via `seen`.
- Because sampled nodes are not guaranteed to be contiguous graph edges, `src == 'sample'` bypasses `raceline.solve()` (`rival.lua:877, 945`). In `customDriver` mode, it falls back to raw node positions with 3-point Menger curvature (`rival.lua:888-902`); in stock AI mode, `ai.driveUsingPath` routes between the sampled waypoints.

---

## 4. Replan Cadence, Heartbeat & Failure Handling

### 4.1 Update Timers & Pack Staggering (`rival.lua:19-20, 1581-1597, 1609`)

| Timer / Constant | Value | Role |
| :--- | :---: | :--- |
| `M.DRIVE_INTERVAL_S` | `1.0 s` | Full `steer()` check (replan or heartbeat) + speed/aggression/awareness/obstacles |
| `M.SPEED_INTERVAL_S` | `0.2 s` | Fast-loop updates: `applySpeed`, `applyAggression`, `applyAwareness`, `applyCustomObstacles` |
| `driveOffset` (`main.lua:341`) | $(i - 1)\frac{1.0}{N}\text{ s}$ | Staggers `steer()` across $N$ pack rivals so Dijkstra/raceline solves don't spike the same frame |

### 4.2 Replan Trigger & Dynamic Horizon (`rival.lua:9, 775-805`)

On every `DRIVE_INTERVAL_S` tick, `steer()` evaluates `needReplan`:

- **Stock AI:** uses a single speed-scaled horizon $\text{horizon} = \max(200\text{ m},\; 6v)$ and replans when `stalled`, `not activeEnd`, or `activeEnd - s <= horizon`.
- **Custom AI (`customDriver == true`):** uses a capped two-tier horizon with corner deferral so 180–250+ km/h sections never spam 1–2 s replans mid-sweeper:
  - **Eager (straight) horizon:** $\min(0.60 \cdot 450,\; \max(200,\; 4.5v)) \le 270\text{ m}$, gated by at least `80 m` of progress since `ext.lastReplanS` and **deferred** while loaded in a corner (`trackKappaAt(track, s, 20) > 0.004` or $|v_{\text{lat}}| > 1.0\text{ m/s}$).
  - **Forced (safety) horizon:** $\min(0.40 \cdot 450,\; \max(120,\; 3.0v)) \le 180\text{ m}$, which replans immediately regardless of corner state or spacing.

Let `activeEnd = (racingLine and rlCommittedEndS) or planEnd` and `stalled = (grace <= 0) and (speed < 3.0) and (not holding)`. For Stock AI, a replan runs when:
```lua
needReplan = stalled
          or not activeEnd
          or (planEnd and planEnd < track.total and activeEnd - s <= horizon)
          or (not planEnd)
```

### 4.3 `lastTail` Skip Optimization (`rival.lua:845-847`)

After building a new chain, if `not stalled` and `rawIds[#rawIds] == lastTail`, `needReplan` is forced back to `false`.

> **Why it exists / what breaks without it:** When the rival approaches the far edge of the streamed terrain block, `activeEnd - s <= horizon` becomes true on every 1 s tick even though no new road nodes have streamed in yet. Without the `lastTail` guard, `steer()` would repeatedly re-solve `raceline.lua` and re-issue `ai.driveUsingPath` / `earthRallyDriver.setPath` with the exact same endpoint every second, causing mid-corner steering glitches.

### 4.3a Custom AI Truncated-Tile Guards (`rival/steering.lua`, `rival/track.lua`)

Because BeamNG.Earth streams the navgraph around the **player**, an owned Custom AI rival that pulls ahead of the player can encounter a truncated tile boundary:
- **Regressive-replan guard (`rival/steering.lua`)**: When `customDriver` is active, not stalled, and still has `st.planEnd > s + 40 m` of runway, any replan whose `endS < st.planEnd - 15 m` is rejected (preserving the longer active path and sending a heartbeat instead of truncating an upcoming corner).
- **Scale-invariant `tailK` end-of-path cap (`track.tailCurvature(track, endS)`)**: Scans `0..100 m` beyond `endS` and computes the braking-discounted effective curvature $k_{\text{eff}} = \max_d \frac{k(\text{endS}+d)}{1 + 1.6\,d\,k(\text{endS}+d)}$ (disabled within 5 m of stage finish), passed as the second argument to `earthRallyDriver.setPath(flat, tailK)` so `speedplan.lua` caps $v_n^2 \le a_{\text{lat}} / k_{\text{eff}}$ automatically across any vehicle `mu`/`skill`.

### 4.4 Heartbeat & Non-Replan Prefix Trimming (`rival.lua:1013-1065, 1132-1152`)

When `needReplan == false` (cruising on an existing valid plan):
1. **Prefix trimming (`rival.lua:1013-1042`)**: Already-passed nodes (`ns < s + max(15, speed * 1.0)`) are stripped from `lastRawIds` and `lastChain`. That way, if a map swap forces vehicle Lua to re-bind `driveUsingPath`, `wp[1]` is still ahead of the car.
2. **Custom Driver Heartbeat (`rival.lua:1058-1059`)**: Calls `earthRallyDriver.heartbeat()`, resetting `pathAge = 0.0` (`earthRallyDriver.lua:557`). If GE stops heartbeating or crashes, `earthRallyDriver` hits `PATH_TTL_S = 8.0 s` (`earthRallyDriver.lua:31, 353`) and applies a safe 60% brake stop.
3. **Stock AI Heartbeat (`rival.lua:1132-1152`)**: Vehicle Lua verifies that every `wp[i]` exists in `mapmgr.mapData.graph`.
   - If any node is missing on an already-synced map (`_earthRallyMap == md`), vehicle Lua calls back `earthRally_main.onRivalStalePath(id)` to request a replan.
   - If all nodes exist and `ai.mode ~= 'manual'` or `_earthRallyMap ~= md` (a map swap happened), it re-issues `ai.driveUsingPath` with `wpSpeeds = {[wp[#wp]] = tailV}` (`M.tailSpeed()`, lines 166-173, preventing dead-end braking on straights).

### 4.5 Empty-Chain Failure Handling & Post-Rebase Grace (`rival.lua:830-844`)

When all 3 tiers fail (`#chain == 0`) in `customDriver` mode:
- Increments `ext.emptyChainCount`.
- Decides whether to stop:
  $$\text{shouldStop} = \big(\text{planEnd} \neq \text{nil} \;\land\; \text{planEnd} - s < 40\text{ m}\big) \;\lor\; \big(\text{planEnd} = \text{nil} \;\land\; \text{emptyChainCount} \ge 3\big)$$
- If `shouldStop`: clears `planEnd`, deactivates `earthRallyDriver`, and issues `ai.setMode('stop')`.
- Regardless of `shouldStop`, sets `driveTimer = M.DRIVE_INTERVAL_S * 0.5` so the next retry happens in **0.5 s** instead of 1.0 s.
- Any successful chain resets `ext.emptyChainCount = 0` (`rival.lua:844`).

> **Why it exists / what breaks without it:** Immediately after a coordinate rebase (when `planEnd == nil`) or a brief terrain/graph gap, `map.nodes` can miss the rival's edge for 1–2 ticks. Stopping on the first empty chain would slam the brakes mid-straight. The 3-retry grace (~1.5 s) rides out transient rebase gaps, while the `< 40 m` runway stop prevents a car with a known expiring path from driving off the end of the road.

### 4.6 Stale-Path Rate Limiting (`staleCooldown`, `rival.lua:1525, 1872-1879`)

`self.requestReplan(vehId)` (wired from `main.lua:508-511`'s `onRivalStalePath`) enforces `staleCooldown = 0.5 s`. When allowed, it clears `planEnd`, `lastChain`, `lastRawIds`, `lastTail`, `rlCommitted`, sets `rlForceStart = true`, and forces `driveTimer = M.DRIVE_INTERVAL_S` for an immediate next-frame replan. The 0.5 s cooldown prevents a transient GE/vehicle map-version mismatch from triggering an every-frame replan storm.

---

## 5. Coordinate Rebasing & Streaming Lifecycles

### 5.1 Coordinate Rebase (`onRebasing()` → `rebased()`)

BeamNG.Earth rebases the floating origin periodically (~15 km) to maintain single-precision float accuracy. Every game-frame `(x, y, z)` cached in `rival.lua` and `earthRallyDriver.lua` becomes invalid across a rebase.

| Phase | Trigger & Wiring | Exact Actions |
| :--- | :--- | :--- |
| **1. Rebase starts** | `a.rebasing() == true` in `main.lua:591-600` | `main.lua` clears `previous = nil`, calls `r.onRebasing()` on every rival, advances `elapsed` if running, and returns early (skipping `r.update`). |
| **2. Rival suspends** | `r.onRebasing()` (`rival.lua:1884-1893`; mirrored in `rival.lua:1463-1471`) | Clears `prev`, `planEnd`, `lastChain`, `lastRawIds`, `lastTail`, `rlCommitted`, `rlCommittedEndS`, `lastSpeedCap`; sets `rlForceStart = true`, `ext.emptyChainCount = 0`. On first rebase frame (`not wasRebasing`), if `customDriver`: sends `earthRallyDriver.setObstacles(nil); earthRallyDriver.setActive(false)` (which zeroes controls via `driveCar(0,0,0,0)` and clears `path`/`obstacles`, `earthRallyDriver.lua:537-549`). Sets `wasRebasing = true`. |
| **3. Graph shifts** | Core rebase → `navgraph.transform(xf, anchorId)` (`navgraph.lua:1425-1449`) | Transforms all `graph.nodes` and `graph.lines` in-place into the new anchor frame, clears `applied.box`, sets `dirty = true, urgent = true`. Next `navgraph.update()` runs synchronous `map.reset()` + `mapmgr.requestMap()` immediately (`navgraph.lua:1673-1680`). |
| **4. Rebase completes** | `main.lua:onBeamNGEarthRebased(info)` (`main.lua:488-495`) | Clears `previous = nil`, calls `r.rebased()` on every rival (cancels stage if `info.purpose == 'teleport'`). |
| **5. Rival resumes** | `r.rebased()` (`rival.lua:1895-1909`) | Clears all frame-dependent caches, resets `emptyChainCount = 0`, `wasRebasing = false`. If `customDriver`, ensures `earthRallyDriver` is inactive; if `racingLine`, sends `RL_RELEASE_CMD` (`rival.lua:325-332`) to release `_earthRallyRLHold`, delete injected `__erl*` nodes, and flush any deferred `mapmgr.setMap(serial)`. Sets `driveTimer = M.DRIVE_INTERVAL_S` so the very first post-rebase `update()` replans immediately in the new frame. |

### 5.2 Streamed Graph Swap (`graphChanged()`, `onMapUpdate()`)

During normal driving (no rebase), the server streams a new graph every `400 m` (`REBUILD_M`) and `navgraph.lua` re-clips every `150 m` (`RECLIP_M`):

1. **`navgraph.lua:apply()`** (`navgraph.lua:686-725`) calls `map.reset(nodes)` (unless `SKIP_SAME` detects an identical clip), queues `mapmgr.requestMap()` on all vehicles, and fires `api._contentChanged('graph', ...)`.
2. **`main.lua:onBeamNGEarthContentChanged(info)`** (`main.lua:497-502`) sees `info.kinds.graph` and calls `r.graphChanged()` (`rival.lua:2008-2017`):
   - **Custom AI skip**: returns immediately when `customDriver` is active, because `earthRallyDriver.setPath` stores raw world `(x, y, z)` coordinates that stay valid across non-rebase tile reloads (true rebases still clear everything in `onRebasing()`/`rebased()`).
   - **Stock AI tail-preservation check**: checks whether `lastTail` still exists in `map.getMap().nodes`. If `lastTail` is still present, `planEnd` and `lastChain` are **preserved**; only if `lastTail` was clipped out are `planEnd, lastChain, lastRawIds, lastTail` cleared.
3. **`main.lua:onVehicleMapmgrUpdate(id)`** (`main.lua:504-507`) fires when the vehicle VM finishes loading the new `mapmgr.mapData` and calls `r.onMapUpdate(id)` (`rival.lua:1953-1962`):
   - Increments `mapSwaps`; for **Stock AI only** (`not customDriver`), sets `driveTimer = M.DRIVE_INTERVAL_S` so `steer()` runs on the next frame instead of waiting up to 1 s.
   - Because BeamNG's stock AI drops `currentRoute` when `mapData` changes, the immediate heartbeat (`_earthRallyMap ~= md`) re-binds `ai.driveUsingPath` with the trimmed `lastChain` on the very next frame (or performs a full replan if `graphChanged()` cleared `planEnd`).
4. **Racing-Line Map-Hold (`_earthRallyRLHold`, `rival.lua:1096-1102`)**: When stock AI + `racingLine` is active, vehicle Lua wraps `mapmgr.setMap` so incoming graph swaps are deferred into `_earthRallyDeferredSerial` while synthetic `__erl*` racing-line nodes are live. `RL_RELEASE_CMD` flushes the deferred serial on rebase, respawn, toggle-off, or despawn.

### 5.3 Terrain-Edge Hold & Stuck/Flip `respawn()` Lifecycle

Because only the terrain block around the player is collidable:

- **Ahead-Hold (`rival.lua:14-17, 1564-1577`)**: An owned rival ahead of the player (`gap > 0`) calls `hold(obj)` (`ai.setMode('stop')` and deactivates `earthRallyDriver`) if `terrainAt(a, s + M.EDGE_HOLD_M)` (`90 m`) returns `false` (`'land'`) or `gap > M.HOLD_AHEAD_M` (`400 m`). It resumes once `terrainAt(a, s + M.EDGE_RESUME_M)` (`120 m`) is no longer `false` and `gap <= M.RESUME_AHEAD_M` (`380 m`), resetting `grace = M.GRACE_S` (`6 s`) and `driveTimer = M.DRIVE_INTERVAL_S`.
- **Stuck / Flip / Off-Behind Detection (`rival.lua:18, 55-59, 1324-1333, 1543-1561`)**:
  - Skipped while `holding` or `grace > 0` (`M.GRACE_S = 6 s`).
  - `stuckOrFlipped()` triggers when `speed < M.STUCK_SPEED` (`2 m/s`) for `M.STUCK_S = 4 s`, OR `up.z < M.FLIP_UP` (`0.35`) for `M.FLIP_S = 1.5 s`.
  - `offBehind` triggers for an owned rival when `gap < 0` and either `onTerrain(pos) == false` or `gap < -M.MAX_BEHIND_M` (`-350 m`).
- **Respawn Target Selection (`rival.lua:1547-1559`)**:
  - Unowned (Watch AI): `max(0, s - 15)` at `0 m/s`.
  - Owned, crashed (not `offBehind`), and `gap >= 20 m`: respawns in-place at `s` (`0 m/s`), falling back to `playerS - M.RESPAWN_BEHIND_M` (`30 m`) at `playerPose.speed`.
  - Otherwise: `max(0, playerS - M.RESPAWN_BEHIND_M)` at `playerPose.speed` (capped at `M.RESPAWN_MAX_SPEED = 25 m/s`, line 21).
- **Respawn Execution & Settle (`respawn()`, `rival.lua:1291-1322, 1526-1538`)**:
  1. Verifies `a.groundHeight(x, y)` is finite and `kind == 'terrain'`.
  2. Teleports upright to `vec3(x, y, ground + 1)` aligned with `direction(a, track, s)` via `spawn.safeTeleport`.
  3. Clears all path/replan/stuck/flip state, deactivates `earthRallyDriver`, sets `respawnWait = M.RESPAWN_SETTLE_S` (`1 s`) and `grace = M.GRACE_S` (`6 s`), and marks skipped checkpoints as passed (for owned rivals).
  4. Once `respawnWait` expires, sends `RL_RELEASE_CMD` (or `mapmgr.requestMap()`), applies the rolling launch `kick` via `applyClusterVelocityScaleAdd` + `thrusters.applyVelocity`, and sets `driveTimer = M.DRIVE_INTERVAL_S` to replan immediately.

---

## 6. Key Assumptions & Edge Cases

1. **OSM Width Estimation & Narrowing Heuristics**: When OSM lacks explicit `width` or `lanes` tags, `driving_width()` (`server/navgraph.py:297-311`) falls back to road-class defaults; mountain passes subtract `MOUNTAIN_EDGE_M = 0.4 m` (`server/navgraph.py:62, 761`) and tunnel approaches taper over `60 m` (`portal_taper()`, line 955). Both stock AI lane placement and `raceline.lua`'s lateral corridor (`rL`/`rR`) directly trust `node.radius` / `edge.inRadius`, so mis-tagged OSM widths translate into overly timid or overly wide corridors.
2. **Tunnels & Graph Gaps**: `AI_TUNNELS` defaults to `"off"` (`server/navgraph.py:1391`). Closed mapped tunnels are emitted only into `lines` (for the minimap) and omitted from `nodes`/`edges` (`server/navgraph.py:743-746`). Because no graph edges span the tunnel, `pathGraph()` cannot route through it; the rival falls back to `walkGraph()` (truncating at the portal) or Tier 3 sampling, which may yield `#chain == 0` inside long tunnels and trigger the `emptyChainCount >= 3` / `< 40 m` stop.
3. **Scenic Turnouts & Pullouts**: On rural highways with pullouts closely paralleling the main road, Tier 1 (`map.getPath`) avoids dead ends because Dijkstra optimizes to a target `60–450 m` ahead. If a graph break forces a fallback to Tier 2 (`walkGraph()`), the 1-step greedy heuristic can still be drawn into a turnout whose entry node sits slightly closer to the GPS polyline than the main road.
4. **Multi-Carriageway / Divided Highways**: `pathGraph()` rejects wrong-way target edges via `(edx * tdx + edy * tdy) < -0.3` (`rival.lua:624`) and rejects wrong-carriageway loops via `ns < prevS - 8` (`rival.lua:660`). However, if `findClosestRoad(pos)` at the *start* of `pathGraph()` snaps across a narrow median ($< 20\text{ m}$) onto the opposite carriageway, one-way constraints can cause Tier 1 and Tier 2 to fail and drop to Tier 3 sampling.
5. **Tight Hairpins & Switchbacks**: `pathGraph()` rejects consecutive edges turning $> 120^\circ$ (`dot < -0.5`) unless `trackKappaAt(track, ns, 20) >= 0.025` ($R \le 40\text{ m}$, `rival.lua:668-672`). If a hairpin's GPS polyline is sparsely sampled, `trackKappaAt` (evaluated over $\pm 20\text{ m}$) can underestimate curvature and falsely reject a valid hairpin path. Similarly, `M.progress()` relies on the `[hint - 5, hint + 80]` window (`< 150 m`) to keep switchback legs separated; a sudden $> 150\text{ m}$ teleport or off-road cut triggers a global scan that can lock onto an adjacent leg.
6. **Rebase Frame Invalidation Window**: All `x, y, z` coordinates stored in `rlCommitted`, `earthRallyDriver.path`, and `earthRallyDriver.obstacles` are valid only in the current anchor frame. `onRebasing()` and `rebased()` must always clear them before the next vehicle-Lua tick; meanwhile `navgraph.transform()` provides an immediate transformed copy of the *old* anchor's graph until the server's fresh graph for the new anchor arrives asynchronously.
7. **Clipped Terrain Boundary vs. Graph Window**: The server builds `WINDOW_M = 1100 m`, but `navgraph.lua` clips nodes to `EDGE_M = 60 m` inside the collidable terrain block (~450 m radius). Fast rivals approaching the front edge of the player's block can outrun the clipped graph before `RECLIP_M = 150 m` triggers; `EDGE_HOLD_M = 90 m`, `HOLD_AHEAD_M = 400 m`, and `M.paceSpeed()` (`PACE_START_M = 300 m` → `PACE_FULL_M = 360 m`, `rival.lua:10-13, 146-153`) keep owned rivals inside the collidable ground box.
