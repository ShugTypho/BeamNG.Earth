# Deep-Dive Code Audit: Stock BeamNG.drive Vehicle AI

Scope:

- `lua/vehicle/ai.lua`, lines 1-6280
- `lua/vehicle/scriptai.lua`, lines 1-865
- `lua/vehicle/mapmgr.lua`, lines 1-413
- `lua/ge/map.lua`, lines 3739-3750
- `lua/vehicle/aiDebugDraw.lua`, lines 1-446
- `lua/vehicle/input.lua`, lines 642-650
- `lua/common/graphpath.lua`, lines 1-500
- Flowgraph, race, path, and drive-path editor sources

## 1. What `racing = true` Does

### State and exact read sites

`ai.lua:113` declares:

```lua
local opt = {
  driveInLaneFlag = false,
  racing = false,
  aggressionMode = nil,
  avoidCars = 'on',
  enableFastPhysicsforTraffic = true
}
```

`setRacing(v)` is exported as `M.setRacing` in `ai.lua:2031-2038`. It assigns:

```lua
opt.racing = (v == true)
```

Neither `resetMapAndRoute()` nor `driveUsingPath()` resets `opt.racing`.

There are two active read sites:

| Line | Behavior |
|---|---|
| `ai.lua:5371` | Used only in manual mode to select `raceplanAhead()` and the three-plan overtaking logic instead of `planAhead()` |
| `ai.lua:5681` | Prevents traversed route-prefix nodes from being pruned when racing is disabled |

In span, random, traffic, chase, follow, flee, script, and slot-traffic modes, `opt.racing` has no effect on planning.

### Racing vs. normal planning

Racing mode does **not** enable a geometric racing-line solver. Its main effects are:

- Three-plan dynamic overtaking
- A friction-circle backward speed solver
- More conservative lateral corridor margins
- Immediate local obstacle avoidance

#### Multi-plan overtaking

The logic is implemented around `raceplanAhead()` and `offsetPlan()`:

- On an empty track, or when `avoidCars == 'off'`, left and right plans are skipped.
- When an opponent is within 100 m:
  - A main plan is copied into left and right plans.
  - Each plan is offset laterally by `+/-1.2 * ego.width`.
  - The offset is clamped inside `+/- (halfWidth - 0.5 * ego.width)`.
- The left/right plans must pass six overtaking gates covering speed, plan length, traffic target speed, throttle, lateral avoidance, and friction availability.
- A winning plan sets `currentRoute.offset` to the chosen lateral offset.
- Subsequent frames apply lateral forces toward that overtaking line.

The overtaking branches use these race-specific conditions:

```lua
-- Opponent is within 100 m
mainPlan.distancesV < 10000

-- Overtaking plan is at least 2 m/s faster
kplan.targetSpeed > current_cost + 2

-- Race-time margin
time_margin = 1
```

#### Lateral corridor width

The normal planner uses:

```lua
roadWidthMargin = 0.5 * ego.width
laneWidthMargin = 0.4 * ego.width
```

The race planner uses:

```lua
roadWidthMargin = 0.8 * ego.width
laneWidthMargin = 0.8 * ego.width
```

Consequently, racing mode creates a narrower corridor. It adds `0.3 * ego.width` of margin per side compared with normal planning.

The race planner also:

- Omits intersection lane-change logic.
- Omits `forceToLaneCenter()`.
- Runs `uniformPlanErrorDistribution()` every frame.
- Moves the plan toward the ego position at a stronger smoothing rate.

### Plan horizon

Normal `planAhead()` uses a horizon of:

```text
min(550, max(40, 0.5 * ego.speed^2 / (0.2 * g)))
```

Racing mode uses:

```text
clamp(
  min(
    3 * ego.speed + 0.25 * pi * ego.speed^2 / totalAccel,
    0.5 * ego.speed^2 / (0.2 * g)
  ),
  30,
  300
)
```

The racing horizon is therefore capped at 300 m, while normal planning can reach 550 m.

### Speed planning

Normal `planAhead()` uses an analytical circular-arc pass and also calculates crest curvature, `curvatureZ`.

The race planner:

- Sets `curvatureZ = 0`
- Does not slow for crests or jumps
- Always runs the friction-circle backward solver `solver_b_acc_profile()`

The available longitudinal acceleration is:

$$
a_{x,\text{avail}}
= a_{\max}
\sqrt{
\max\left(
0,\,
1-
\left(
\frac{v^2 |\kappa|}{a_{\max}}
\right)^2
\right)
}
$$

### Obstacle avoidance

The race planner replaces the normal blue-noise repulsion forces with:

- `side_avoidance(plan)`
- `calculateTrafficTargetSpeed(plan, traffic.objects)`

Side avoidance uses a longitudinal Gaussian weight and closing-speed gap deficit:

$$
a = \exp\left(
-\left(
\frac{d_S}{L_{\text{ego}}}
\right)^2
\right)
$$

Traffic planning uses exact 3D OBB-overlap checks, a 0.3-second race-time gap, catch-up gain, and a TTC clamp.

### Steering and throttle control

Racing mode does not directly change:

- `calculateTarget()`
- `throttleBrakeController()`
- `driveToTarget()`

Its effects enter those controllers indirectly through the generated target path and target speed.

## 2. What Aggression Does

### State variables

- `M.extAggression = 0.3`
- Internal `aggression = 1`
- `M.setAggression(v)` updates `M.extAggression` and `aggression`
- There is no upper clamp in `ai.lua`

When `aggressionMode == 'rubberBand'`, aggression is replaced by distance-based formulas.

### Rubber-band formulas

Let $d$ be the distance between the player and ego vehicle.

#### Manual mode

If the ego is ahead of the player:

$$
\text{aggression}
=
\max\left(
\min\left(
0.1 +
\max\left(\frac{150-d}{150},\,0\right),
\text{M.extAggression}
\right),
0.5
\right)
$$

Otherwise, aggression remains `M.extAggression`.

#### Flee mode

$$
\text{aggression} = \max(0.3,\,0.95-0.0015d)
$$

#### Follow mode

$$
\text{aggression} = \min(0.75,\,0.3+0.0025d)
$$

#### Chase mode

$$
\text{aggression} = \min(0.95,\,0.8+0.0015d)
$$

### Grip ceiling

The static friction ceiling is:

$$
\mu_{\text{static}}
=
\text{parameters.staticFrictionCoefMult}
\times
\text{obj:getStaticFrictionCoef()}
$$

The default multiplier is `0.95`.

For both race and normal planning:

$$
\text{totalAccel}
=
\min(\text{aggression},\,\mu_{\text{static}})
\cdot g
$$

Aggression is an acceleration ceiling, not a direct multiplier on tire friction.

On dry tarmac, where `obj:getStaticFrictionCoef()` is about `1.0`, the effective ceiling is approximately `0.95 g`. Raising aggression above `0.95` therefore does not increase cornering, braking, or longitudinal acceleration unless `staticFrictionCoefMult` is also raised.

### Cornering speed

For each road segment:

$$
\mathbf{g}_{T,i}
=
\frac{\hat{\mathbf g}\cdot\Delta\mathbf p_i}
{|\Delta\mathbf p_i|^2}
\Delta\mathbf p_i
$$

$$
g_{N,i}=|\hat{\mathbf g}-\mathbf g_{T,i}|
$$

$$
a_{\max,i}
=
\text{totalAccel}\cdot g_{N,i}
$$

The apex speed limit is:

$$
v_{\text{turn},i}
=
\sqrt{
\frac{
\min(\text{aggression},\,\mu_{\text{static}})
\cdot g
\cdot g_{N,i}
}{
|\kappa_i|
}
}
$$

When the path continues, the horizon terminal speed is:

$$
v_N=\sqrt{2\cdot550\cdot\text{totalAccel}}
$$

Backward braking integration is:

$$
v_{i-1}^2
\leq
v_i^2
+
2\ell_{i-1}
a_{x,\text{avail}}
(v^2,a_{\max},|\kappa|)
$$

### Throttle and brake control

Let $\Delta v$ be the smoothed difference between target speed and ego speed.

$$
\text{accelCoef}
=
\begin{cases}
\text{linearScale}(\Delta v,0,0.25,v_{\text{target}},0,1),
& \Delta v>0\\
0.25\Delta v,
& \Delta v\leq0
\end{cases}
$$

$$
a_{\text{target}}
=
\min(\text{aggression},\,\mu_{\text{static}})
\cdot g
\cdot \text{accelCoef}
$$

The rising target-throttle smoother uses:

$$
\text{rateTAM}
=
\text{linearScale}
(\text{aggression},0.3,1,0.8,5)
=
0.8+6(\text{aggression}-0.3)
$$

The final throttle slew rate is:

$$
\text{aggSq}
=
\left(
\text{aggression}
+
\max(0,-\hat{\mathbf d}_{\text{ego}}\cdot\hat{\mathbf g})
\right)^2
$$

$$
\text{rate}
=
\max(\text{baseRate},\,10\cdot\text{aggSq}^2)
$$

On flat ground, the rising throttle rate is approximately:

```text
max(0.2, 10 * aggression^4)
```

Examples:

| Aggression | Rising throttle rate |
|---|---:|
| `0.3` | `0.2/s` |
| `1.0` | `10/s` |
| `1.2` | `20.736/s` |

### Traffic speed

Traffic following uses:

$$
v_{\text{traffic}}
=
\sqrt{
\max
\left(
0,\,
|v_{\text{proj}}|v_{\text{proj}}
+
2g
\min(\text{aggression},\mu_{\text{static}})
d_{\text{gap}}
\text{gain}
\right)
}
$$

Side-avoidance taper distance is:

$$
d_{\text{target}}
=
\frac{v^2}{2g\cdot\text{aggression}}
+
\max(30,\,3v)
$$

Aggression also appears in chase and traffic braking distances, and in three-point-turn/reverse speed calculations.

### Values unaffected by aggression

Aggression does **not** affect:

- Steering angle
- Steering rate
- Lookahead distance
- Lateral trajectory geometry
- Spring forces

## 3. Is There a Racing Line?

No complete racing-line solver exists. BeamNG AI does not perform minimum-curvature, shortest-path, or lap-time optimization over the full track corridor.

Instead, it builds a rolling 30-300 m centerline and applies one Euler relaxation step per GFX frame using a local three-point bending stencil.

### 3.1. Lateral trajectory pipeline

#### Node geometry

`buildNextRoute()` derives:

- `posOrig`: midpoint or intersection of adjacent navgraph edges
- `radiusOrig`: interpolated navgraph road half-width
- `biNormal`: downward surface normal
- `inEdgeNormal` and `outEdgeNormal`: rightward edge normals
- `normal`: miter-bisector normal

The miter calculation is:

$$
\text{tmp}
=
|\hat{\mathbf n}_{\text{in}}+\hat{\mathbf n}_{\text{out}}|
=
2\cos(\Delta\theta/2)
$$

$$
\text{chordLength}
=
\min(
\frac{2}{\text{tmp}},
(1-0.5(\hat{\mathbf n}_{\text{in}}\cdot\hat{\mathbf n}_{\text{out}}))\text{tmp}
)
$$

$$
\text{halfWidth}
=
\text{radiusOrig}\cdot\text{chordLength}
$$

#### Lane bounds

With `driveInLaneFlag == true`, the AI parses lane configuration, chooses one lane, and restricts lateral movement to that lane.

With `driveInLaneFlag == false`, it allows the full road corridor:

```lua
laneLimLeft = -halfWidth
laneLimRight = +halfWidth
```

New horizon nodes begin at lateral offset `0`, meaning the exact road centerline.

#### Segment subdivision

`densifyPlan()` splits at most one segment per frame. It adds nodes based on path distance, speed, arc length, and arc-chord error.

#### Spring-force relaxation

For each interior vertex:

$$
\hat{\mathbf u}_{\text{turn},i}
=
\frac{
\mathbf v_1-\mathbf v_2
}{
|\mathbf v_1-\mathbf v_2|
}
$$

$$
c_i
=
(1-\text{twt.state})
\max(1-\mathbf v_1\cdot\mathbf v_2,0)
\cdot
\text{turnForceCoef}
$$

The force stencil is `[-1, +2, -1]`:

$$
\mathbf F_{i-1}-=c_i\hat{\mathbf u}_{\text{turn},i}
$$

$$
\mathbf F_i+=2c_i\hat{\mathbf u}_{\text{turn},i}
$$

$$
\mathbf F_{i+1}-=c_i\hat{\mathbf u}_{\text{turn},i}
$$

The per-frame lateral displacement is:

$$
d_i
=
\text{clamp}
(
\hat{\mathbf n}_i\cdot\mathbf F_i,
-0.1,
+0.1
)
$$

A sign change resets the displacement for one frame. The result is then clamped to the configured corridor.

### 3.2. Why the car stays near the road middle

Six mechanisms contribute to this behavior:

1. **`edgeDist` is effectively unused.**

   `parameters.edgeDist` and `parameters.applyWidthMarginOffset` are initialized but never read by `ai.lua`.

2. **Racing mode adds large edge margins.**

   For a 2 m wide vehicle:

   - Racing margin: `1.6 m` per side
   - 7 m road: maximum offset is about `+/-1.9 m`
   - 5 m road: maximum offset is about `+/-0.9 m`

   Normal racing mode may allow more lateral excursion than racing mode.

3. **The stencil cancels itself in curved sections.**

   For a constant-curvature corner:

   $$
   c_i \approx
   \frac{1}{2}\text{turnForceCoef}(\kappa\ell)^2
   $$

   The interior force approximately scales as:

   $$
   \frac{1}{2}\text{turnForceCoef}(\kappa\ell)^4
   $$

   The three stencil terms nearly cancel, and segment densification makes the force coefficient decrease further.

4. **Only one relaxation step is performed per frame.**

   New nodes enter the horizon at the centerline and receive only one update before the next planning step.

5. **Race planning pulls the trajectory back toward the ego position.**

   `uniformPlanErrorDistribution()` shifts upcoming nodes laterally toward the ego's current offset at every frame.

6. **Navgraph widths can be conservative.**

   `halfWidth` comes from navgraph radii, which may omit shoulders and curbs.

### Concrete example

For a 60 m radius corner with 8 m segment lengths:

- `Delta theta = 0.133 rad`
- `turnForceCoef = 3.5`
- `c = 3.5 * 0.00888 = 0.031 m/frame`
- Net interior force = about `0.00055 m/frame`
- Approximate displacement over 350 frames = `0.19 m`

## 4. Feeding a Custom 3D Racing Line

Stock `ai.lua` and `scriptai.lua` expose four primary mechanisms.

### Method A: `driveUsingPath({ script = ... })`

This method builds a custom graph and is convenient for replay, but it **teleports the vehicle** to the first racing-line point.

```lua
ai.driveUsingPath({
  script = {
    {
      x = x,
      y = y,
      z = z,
      r = halfWidth_m,
      v = forcedSpeed_mps,
      vl = speedLimit_mps,
      dir = vec3_opt,
      up = vec3_opt
    }
  },
  noOfLaps = 3,
  routeSpeedMode = 'legal',
  aggression = 1.0,
  avoidCars = 'on',
  turnForceCoef = 0,
  springForceIntegratorDispLim = 0,
  staticFrictionCoefMult = 1.05,
  lookAheadKv = 0.5
})
```

How it behaves:

- Builds dummy graph nodes `wp_1` through `wp_N`.
- Sets each node position and radius.
- Stores `script[i].v` as a forced target speed.
- Stores `script[i].vl` as a road speed limit.
- With `v`, the AI hard-overrides the curvature/braking solver at that node.
- With `vl` and no forced `v`, the normal speed solver applies the legal limit.
- Calling `driveUsingPath()` resets and teleports the vehicle to `script[1]`.

### Method B: Inject a custom subgraph

This method is recommended for normal racing because it avoids teleportation.

Do not call `mapmgr.setCustomMap(customGraph)` immediately before `driveUsingPath()` if `mapBuildSerial` will be overwritten by `ge/map.lua:3740`.

Once the normal map is loaded, inject nodes directly into `mapmgr.mapData`:

```lua
for k = 1, N do
  mapmgr.mapData:setPointPositionRadius(
    'rl_' .. k,
    vec3(x[k], y[k], z[k]),
    r[k]
  )
end

for k = 1, N - 1 do
  mapmgr.mapData:uniEdge(
    'rl_' .. k,
    'rl_' .. (k + 1),
    distance3D[k],
    1,
    vl[k],
    nil,
    true
  )
end

ai.driveUsingPath({
  path = racingLineNodeNames,
  wpSpeeds = racingLineSpeeds,
  noOfLaps = 3,
  aggression = 1.0,
  avoidCars = 'on',
  turnForceCoef = 0,
  springForceIntegratorDispLim = 0,
  staticFrictionCoefMult = 1.05
})
```

Important details:

- `arg.path` bypasses route lookup in `newManualPath()`.
- It feeds node names directly into `createNewRoute()`.
- It supports forced speeds, road speed limits, smoothing, TCS, and ABS.
- Setting `turnForceCoef = 0` prevents spring relaxation from moving away from the custom line.
- Setting each radius to `0.8 * ego.width` or less keeps the lateral offset locked to the racing line.
- When overtaking is enabled, racing margins should be included explicitly in corridor radius calculations.

### Method C: `startFollowing(...)`

This method uses `scriptai.lua` to replay a time-parameterized path:

```lua
{
  path = {
    { x = x1, y = y1, z = z1, t = 0.0 },
    { x = x2, y = y2, z = z2, t = 1.0 }
  }
}
```

Do not include `v` on `script[1]`; otherwise `ai.lua` redirects this call to Method A.

The replay:

- Fits constant-acceleration segments from timestamps.
- Uses time difference as the tracking error.
- Uses pure-pursuit steering.
- Applies no obstacle avoidance.
- Supports optional external thruster forces.
- Is less suitable for interactive multi-car racing.

### Method D: `setSlotTrafficTarget()`

For real-time streaming control in `slotTraffic` mode:

```lua
ai.setSlotTrafficTarget(x, y, z, targetSpeed)
```

The target:

- Requires updates faster than 2 Hz.
- Expires after `0.5 s`.
- Bypasses navgraph planning and both plan functions.
- Sends position and target speed directly to `targetFollowControl()`.
- Retains steering, TCS, and ABS behavior.
