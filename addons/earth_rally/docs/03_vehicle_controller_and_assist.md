# Vehicle Controller & Pedal Assist Reference

This document is the complete technical reference for the vehicle-side Custom AI racing controller (`earthRallyDriver.lua`) and the composable per-axle pedal assist (`earthRallyAssist.lua`) in **BeamNG.Earth Rally**.

Every sign convention, constant, control equation, and filter behavior below is verified directly against the extension source files and BeamNG.drive's stock vehicle Lua implementation (`ai.lua`, `esc.lua`, `input.lua`).

---

## Architecture & Control-Loop Overview

When Custom AI is enabled on a vehicle (`earthRallyDriver.setActive(true)`), stock `ai.lua` is disabled (`ai.setMode('disabled')`) and `earthRallyDriver.lua` tracks the 3D racing trajectory pushed from Game Engine (`rival.lua` / `raceline.lua`) directly in vehicle Lua at graphics-frame rate (`updateGFX(dt)`). All actuator commands are emitted through `input.event(..., 'FILTER_AI', ..., 'ai')`, allowing `earthRallyAssist.lua` to intercept and modulate AI throttle and brake commands cleanly on top of **both** Stock AI and Custom AI with zero physics hacks.

```mermaid
flowchart LR
  subgraph GE["Game Engine (rival.lua / raceline.lua)"]
    Path["setPath(flat)\n6 floats/station: x,y,z,k,rL,rR"]
    Params["setParams(aggression,\nspeedCap, avoidCars)"]
    ObsGE["setObstacles(flat)\nfallback snapshot"]
    HB["heartbeat()"]
  end

  subgraph Driver["earthRallyDriver.lua (Vehicle Lua)"]
    Planner["rebuildSpeeds()\nFriction-Circle Forward-Backward\nusing obj:getStaticFrictionCoef()"]
    Proj["projectToPath()\nFront Axle + Switchback Penalty"]
    Avoid["checkObstacles()\nPath-Frenet via mapmgr.objects"]
    Lat["Augmented Stanley Steering\n6-Term Control Law + Rate Limit"]
    Lon["Longitudinal Controller\nBrake FF + P-Control + Guards"]
  end

  subgraph Assist["earthRallyAssist.lua (input.event Hook)"]
    Surf["updateSurface()\nASPHALT vs LOOSE (IDs 14..22)"]
    Feet["Per-Axle Slip & Beta-Rate\nThreshold Braking (kb) & TC (kt)"]
    Hook["input.event wrapper\nsource == 'ai' only"]
  end

  subgraph Stock["BeamNG Input & Physics"]
    Filter["input.lua ('FILTER_AI')\nRate-capped steering,\npass-through pedals"]
    Sim["BeamNG Vehicle Physics\nTires, Drivetrain, Chassis"]
  end

  Path --> Planner
  Params --> Planner
  Planner --> Lon
  HB --> Driver
  ObsGE --> Avoid

  Proj --> Avoid
  Proj --> Lat
  Avoid -- "avoidShift (m)" --> Lat
  Avoid -- "avoidCap (m/s)" --> Lon
  Lat -- "steering (-1..1)" --> Hook
  Lon -- "throttle, brake, pbrake" --> Hook

  Surf --> Feet
  Feet -- "kt, kb multipliers" --> Hook
  Hook --> Filter
  Filter --> Sim
  Sim -- "pos, vel, dir, up, yawRate, lastSlip" --> Proj
  Sim --> Feet
```

---

## 1. Vehicle Coordinate System & Verified Sign Conventions

BeamNG.drive uses a right-handed 3D world frame with $+z$ pointing vertically up. `earthRallyDriver.lua` projects the vehicle heading onto the horizontal $XY$ plane and defines a **right-positive** lateral/steering convention so that every term in the steering control law shares the same sign: **positive = right / clockwise (CW) viewed from above**.

### Coordinate & Signal Sign Table

| Quantity / API | Formula / Source | Positive (`+`) Meaning | Negative (`-`) Meaning | Source Citation |
| :--- | :--- | :--- | :--- | :--- |
| Horizontal forward unit vector `(fx, fy)` | `(dir.x, dir.y) / sqrt(dir.x^2 + dir.y^2)` | Vehicle nose direction in $XY$ | Rear of vehicle | `earthRallyDriver.lua:347-349` |
| Horizontal right unit vector `(rx, ry)` | `(fy, -fx)` (equals $\hat{f} \times \hat{z}$) | Vehicle's **right** side | Vehicle's **left** side | `earthRallyDriver.lua:350` |
| Forward speed `vFwd` | `vel.x * fx + vel.y * fy` | Moving forward | Reversing | `earthRallyDriver.lua:352` |
| Lateral velocity `vLat` | `vel.x * rx + vel.y * ry` | Velocity component to the **right** | Velocity component to the **left** | `earthRallyDriver.lua:353` |
| Path unit tangent `(tx, ty)` | `(b.x - a.x, b.y - a.y) / segLen` | Forward along path ($+s$) | Backward along path | `earthRallyDriver.lua:226-228` |
| Path rightward normal `(nx, ny)` | `(ty, -tx)` | **Right** of path centerline | **Left** of path centerline | `earthRallyDriver.lua:365` |
| Vehicle path offset `carLat` | `(pos.x - cx)*nx + (pos.y - cy)*ny` | Car is **right** of path | Car is **left** of path | `earthRallyDriver.lua:368` |
| Cross-track error `eY` | `-carLat + avoidShift` | Target (path + shift) is **right** of front axle | Target is **left** of front axle | `earthRallyDriver.lua:372` |
| Heading error `psiE` | `atan2(tx*rx + ty*ry, tx*fx + ty*fy)` | Path tangent points **right** of car nose | Path tangent points **left** of car nose | `earthRallyDriver.lua:375` |
| Reference curvature `kRef` | Sampled from `path[i].k` at `sAt + curvLead` | **Right-hand (CW)** bend | **Left-hand (CCW)** bend | `earthRallyDriver.lua:378-379, 382, 396-397` |
| Yaw angular velocity `obj:getYawAngularVelocity()` | BeamNG native vehicle API | Turning **right / CW** (viewed from above) | Turning **left / CCW** | `earthRallyDriver.lua:381`; verified in `esc.lua:288, 314-317` |
| Body slip angle `betaRight` | `atan2(vLat, speed)` (for `speed > 5.0`) | Velocity vector points **right** of nose (tail out right / left-turn oversteer) | Velocity vector points **left** of nose (tail out left / right-turn oversteer) | `earthRallyDriver.lua:385` |
| Steering input `input.event('steering', val, ...)` | Normalized `[-1, 1]` with `'FILTER_AI'` | Steer **right** | Steer **left** | `earthRallyDriver.lua:71, 394-403`; verified in `ai.lua:437, 489-490, 821` |

### Stock BeamNG Verification Notes

- **`input.event('steering', ...)` (`+ = right`)**: In stock `ai.lua:489-490`, the lateral target projection is computed as `egoRightTarget = ego.rightVec:dot(targetVec)` and `dirAngle = asin(egoRightTarget)` (positive when the target is to the vehicle's right). That value is passed directly to `driveCar(dirAngle, throttle, brake, pbrake)` (`ai.lua:821`), which calls `input.event("steering", steering, "FILTER_AI", nil, nil, nil, "ai")` (`ai.lua:437`).
- **`obj:getYawAngularVelocity()` (`+ = right / CW`)**: Stock `esc.lua:288` explicitly negates the raw API value:
  ```lua
  yawRate = yawSmooth:get(-obj:getYawAngularVelocity())
  ```
  and then uses `if yawRate > 0 then --turning left ... elseif yawRate < 0 then --turning right` (`esc.lua:314-317`). Similarly, `esc.lua:262, 272` multiplies wheel angle by `sign(-steeringInput)` to match its left-positive `yawRate`. Because `earthRallyDriver.lua` uses a right-positive frame throughout, `obj:getYawAngularVelocity()` is used **without** negation.

> **Why this matters / what breaks without it:** A single sign inversion in `yawRight` turns yaw-rate damping into positive feedback (instant violent tank-slapper on the first steering input). Similarly, inverting `betaRight` steers *into* the spin instead of countersteering, turning minor oversteer into an unrecoverable snap-spin.

---

## 2. Path Projection & Sampling (`projectPoint`, `projectToPath`, `sampleAtS`)

Reference implementation: `earthRallyDriver.lua:77-99` (`measureWheelBase`), `162-173` (`sampleAtS`), `177-240` (`projectPoint`, `projectToPath`), and `336` (front-axle position).

### Front-Axle Reference Point & Wheelbase Measurement

- **Front-axle position (`earthRallyDriver.lua:336`)**: The controller tracks `obj:getFrontPosition()` (falling back to `obj:getPosition()` if unavailable) rather than the vehicle's center of mass.
  - *Why it exists / what breaks without it:* The Stanley steering law is derived kinematically at the center of the steered front axle. Measuring cross-track error at the center of mass or rear axle introduces geometric phase lag proportional to $L/2$, causing high-speed lateral weaving and delayed turn-in on tight hairpins.
- **Dynamic wheelbase measurement (`measureWheelBase`, `earthRallyDriver.lua:77-99`)**: Executed lazily once per activation or vehicle reset (`wheelBaseMeasured`). It iterates all entries in `wheels.wheels`, projects each wheel's `wd.node1` position onto `obj:getDirectionVector()`, and computes the longitudinal span:
  $$L = \max_j (\mathbf{p}_j \cdot \hat{\mathbf{d}}) - \min_j (\mathbf{p}_j \cdot \hat{\mathbf{d}})$$
  If $1.2\text{ m} < L < 6.0\text{ m}$, `wheelBase` is set to $L$; otherwise it retains the fallback default `2.6 m` (`earthRallyDriver.lua:40, 95-97`).

### Segment Projection & Switchback Penalty (`projectPoint`)

Given query point $(p_x, p_y)$, a segment hint `hintIdx`, and an optional unit heading $(f_x, f_y)$, `projectPoint` (`earthRallyDriver.lua:177-233`) projects $(p_x, p_y)$ onto piecewise-linear path segments $[\mathbf{a}_i, \mathbf{b}_i]$:

$$t_i = \operatorname{clamp}\!\left(\frac{(\mathbf{p} - \mathbf{a}_i)\cdot(\mathbf{b}_i - \mathbf{a}_i)}{\|\mathbf{b}_i - \mathbf{a}_i\|^2},\; 0,\; 1\right), \qquad \mathbf{c}_i = \mathbf{a}_i + t_i(\mathbf{b}_i - \mathbf{a}_i), \qquad d_i^2 = \|\mathbf{p} - \mathbf{c}_i\|^2$$

When `(fx, fy)` is supplied (vehicle self-projection via `projectToPath`), a heading-alignment penalty is added to the selection score (while keeping the true Euclidean $d_i^2$ separate):

$$\text{dot}_i = \hat{\mathbf{t}}_i \cdot \hat{\mathbf{f}}, \qquad \text{score}_i = \begin{cases} d_i^2 + 400 + (0.2 - \text{dot}_i)\cdot 400 & \text{if } \text{dot}_i < 0.2 \\ d_i^2 & \text{otherwise} \end{cases}$$

| Symbol | Meaning | Units | Code Reference |
| :--- | :--- | :--- | :--- |
| $t_i$ | Clamped normalized projection parameter along segment $i$ | dimensionless $[0, 1]$ | `earthRallyDriver.lua:190` |
| $\mathbf{c}_i$ | Closest point on segment $i$ | $\text{m}$ | `earthRallyDriver.lua:191` |
| $d_i^2$ | Squared Euclidean distance from query point to $\mathbf{c}_i$ | $\text{m}^2$ | `earthRallyDriver.lua:193` |
| $\text{dot}_i$ | Cosine of angle between segment tangent $\hat{\mathbf{t}}_i$ and car heading $\hat{\mathbf{f}}$ | dimensionless $[-1, 1]$ | `earthRallyDriver.lua:197` |
| $\text{score}_i$ | Penalized projection objective | $\text{m}^2$ | `earthRallyDriver.lua:194-200` |

- **Local window vs. full-path search (`earthRallyDriver.lua:180-182, 208-215`)**:
  - Normally searches the local window `max(1, curIdx - 3)` through `min(n - 1, curIdx + 16)` (up to 20 segments) in $O(1)$ time per frame.
  - Falls back to a full-path search (`1 .. n - 1`) whenever `forceFull == true` (`needFullSearch` is set on `setPath`, `setActive`, and `onReset`) **or** when the local window's closest Euclidean match exceeds `bestD2 > 225` (i.e. $> 15\text{ m}$ away).
- **Why the switchback penalty exists / what breaks without it:** On tight alpine switchbacks or overlapping figure-8/hairpin stages, the return leg can lie within $6\text{–}12\text{ m}$ laterally of the entry leg. Without the $\text{dot}_i < 0.2$ penalty ($\theta > 78.5^\circ$, adding $400\text{–}880\text{ m}^2$, equivalent to $20\text{–}29.7\text{ m}$ of virtual distance), projection can snap onto the opposite-direction leg mid-corner and command an instant full-lock U-turn.

### Arc-Length Sampling (`sampleAtS`)

`sampleAtS(startIdx, targetS)` (`earthRallyDriver.lua:162-173`) walks `i` forward or backward from `startIdx` until `path[i].s <= targetS <= path[i + 1].s` (clamped to `[1, n - 1]`) and linearly interpolates both signed curvature $k$ and planned target speed $v$ using $t = \operatorname{clamp}((s_{\text{target}} - s_i) / (s_{i+1} - s_i), 0, 1)$.

---

## 3. Vehicle-Side Forward–Backward Friction-Circle Speed Planner (`rebuildSpeeds`)

Reference implementation: `earthRallyDriver.lua:11-15, 102-159`. Called automatically whenever a new path arrives (`setPath`) or when `aggression` ($\Delta \ge 0.01$) or `speedCap` ($\Delta \ge 0.5$) changes (`setParams`).

### Live Tire Grip & Calibrated Difficulty Law

1. **Reading & clamping static friction (`earthRallyDriver.lua:105-110`)**:
   Reads `obj:getStaticFrictionCoef()`. If non-numeric, `NaN`, or $\le 0$, defaults to `1.0`; otherwise clamps to $\mu \in [0.08, 2.5]$.
   - *Important BeamNG quirk:* `obj:getStaticFrictionCoef()` reports the **raw contact-patch static friction coefficient** ($\mu \approx 1.56$ on sport tires), not the achievable whole-car sustained lateral $g$ (which is reduced by load transfer, suspension compliance, and slip-angle roll-off).
2. **Single calibrated grip & difficulty law (`earthRallyDriver.lua:111-124`)**:
   $$\text{skill} = \operatorname{clamp}(\text{aggression},\; 0.60,\; 1.00)$$
   $$a_{\text{lat}} = \mu \cdot g \cdot \text{BASE\_GRIP} \cdot \text{skill}$$
   $$a_{\text{brk}} = 0.90 \, a_{\text{lat}}, \qquad \text{currentABrk} = \max(0.8,\; a_{\text{brk}})$$
   $$\text{throttleCap} = 0.75 + (1.00 - 0.75)\,\frac{\text{skill} - 0.60}{1.00 - 0.60}$$
   $$a_{\text{acc}} = \min(0.65 \, a_{\text{lat}},\; 7.5) \cdot \text{throttleCap}$$
   $$v_{\text{top}} = \max\!\left(5.0,\; \min(\text{speedCap},\; 80.0)\right)$$

| Constant / Symbol | Value / Range | Units | Role | Citation |
| :--- | :--- | :--- | :--- | :--- |
| $g$ (`G`) | `9.81` | $\text{m/s}^2$ | Standard gravity | `earthRallyDriver.lua:11` |
| `BASE_GRIP` | `0.70` | dimensionless | Converts raw patch static $\mu$ to whole-car cornering envelope ($\mu \approx 1.56 \implies 1.09\,g$ at `skill = 1.0`) | `earthRallyDriver.lua:12` |
| `SKILL_MIN` / `SKILL_MAX` | `0.60` / `1.00` | dimensionless | Easy-to-Pro difficulty multiplier bounds | `earthRallyDriver.lua:13-14` |
| `THROTTLE_CAP_MIN` | `0.75` | dimensionless | Linear pedal ceiling at `SKILL_MIN` (reaches `1.00` at `SKILL_MAX`) | `earthRallyDriver.lua:15, 119-120` |
| $a_{\text{lat}}$ | $\mu g \cdot 0.70 \cdot \text{skill}$ | $\text{m/s}^2$ | Lateral acceleration budget | `earthRallyDriver.lua:113` |
| $a_{\text{brk}}$ | $0.90 \, a_{\text{lat}}$ | $\text{m/s}^2$ | Peak straight-line braking budget | `earthRallyDriver.lua:117` |
| $a_{\text{acc}}$ | $\min(0.65 a_{\text{lat}}, 7.5)\cdot\text{throttleCap}$ | $\text{m/s}^2$ | Peak longitudinal acceleration budget | `earthRallyDriver.lua:121` |
| $v_{\text{top}}$ | $[5.0, 80.0]$ | $\text{m/s}$ | Hard planner top speed ($80\text{ m/s} = 288\text{ km/h}$) | `earthRallyDriver.lua:122` |

### Friction-Circle Three-Pass Profile

1. **Corner-speed ceiling (`earthRallyDriver.lua:126-130`)**:
   $$v_i^2 = \begin{cases} \min\!\left(v_{\text{top}}^2,\; \dfrac{a_{\text{lat}}}{|k_i|}\right) & |k_i| > 10^{-5} \\ v_{\text{top}}^2 & \text{otherwise} \end{cases}$$
2. **Combined-slip friction circle (`gripLeft`, `earthRallyDriver.lua:132-135`)**:
   At station $i$ with squared speed $w^2$, the lateral acceleration fraction is $u = \dfrac{w^2 |k_i|}{\max(a_{\text{lat}}, 1.0)}$, leaving longitudinal grip fraction:
   $$\text{gripLeft}(i, w^2) = \sqrt{\max\!\left(0,\; 1 - u^2\right)}$$
3. **Backward braking pass (`earthRallyDriver.lua:138-142`)**:
   Iterates $i = n - 1$ down to $1$ with $\Delta s_i = \max(0.1, s_{i+1} - s_i)$. The far end $v_n$ is left **free** at its corner-limited speed (never forced to $0$, so rolling path windows do not cause phantom braking near the horizon):
   $$b_i = a_{\text{brk}} \cdot \text{gripLeft}(i + 1,\; v_{i+1}^2), \qquad v_i^2 \leftarrow \min\!\left(v_i^2,\; v_{i+1}^2 + 2\,\Delta s_i\, b_i\right)$$
4. **Forward acceleration pass (`earthRallyDriver.lua:145-149`)**:
   Iterates $i = 1$ up to $n - 1$, applying a linear aero/power falloff factor $\max(0.05, 1 - v_i^2 / v_{\text{top}}^2)$ inside the friction circle:
   $$a_i = a_{\text{acc}} \cdot \max\!\left(0.05,\; 1 - \frac{v_i^2}{v_{\text{top}}^2}\right) \cdot \text{gripLeft}(i,\; v_i^2), \qquad v_{i+1}^2 \leftarrow \min\!\left(v_{i+1}^2,\; v_i^2 + 2\,\Delta s_i\, a_i\right)$$
5. Finally, $v_i = \sqrt{\max(0, v_i^2)}$ is stored on each station (`earthRallyDriver.lua:151-153`).

> **Why it exists / what breaks without it:** Planning in vehicle Lua using live `obj:getStaticFrictionCoef()` adapts automatically to slicks, sport tires, gravel tires, or wet/dirt cars without hardcoding per-vehicle tables in GE. Without the friction-circle `gripLeft` term, the planner would demand full braking while already at peak lateral $g$ on corner entry, washing out the front tires or locking the inside wheels.

---

## 4. Augmented High-Speed Stanley Steering Controller (`updateGFX`)

Reference implementation: `earthRallyDriver.lua:16-24, 372-404`.

### Full 6-Term Control Law

The desired front-wheel steer angle $\delta$ (in radians, positive = steer right) is computed each frame as:

$$\delta = \underbrace{\psi_e}_{\text{1. Heading}} + \underbrace{\arctan\!\left(\frac{k_{\text{cte}}\, e_y}{v + v_{\text{soft}}}\right)}_{\text{2. Cross-track}} + \underbrace{\arctan(L\,\kappa_{\text{ref}})}_{\text{3. Ackermann FF}} + \underbrace{k_{\text{us}}\, v^2 \kappa_{\text{ref}}}_{\text{4. Understeer FF}} + \underbrace{k_{\text{yaw}}(\dot\psi_{\text{path}} - \dot\psi_{\text{right}})}_{\text{5. Yaw-rate damping}} + \underbrace{k_\beta\, \beta_{\text{excess}}}_{\text{6. Slip-angle catch}}$$

with supporting terms:

$$d_{\text{curv}} = \operatorname{clamp}(v \cdot t_{\text{curv}},\; 2.0,\; 10.0), \qquad \kappa_{\text{ref}} = k(s_{\text{at}} + d_{\text{curv}}), \qquad \dot\psi_{\text{path}} = v \cdot \kappa_{\text{ref}}$$

$$\beta_{\text{right}} = \begin{cases} \operatorname{atan2}(v_{\text{lat}}, v) & v > 5.0\text{ m/s} \\ 0 & \text{otherwise} \end{cases}, \qquad \beta_{\text{excess}} = \begin{cases} \beta_{\text{right}} - \beta_{\text{dz}} & \beta_{\text{right}} > \beta_{\text{dz}} \\ \beta_{\text{right}} + \beta_{\text{dz}} & \beta_{\text{right}} < -\beta_{\text{dz}} \\ 0 & |\beta_{\text{right}}| \le \beta_{\text{dz}} \end{cases}$$

Output normalization and rate limiting (`earthRallyDriver.lua:401-404`):

$$u_{\text{raw}} = \operatorname{clamp}\!\left(\frac{\delta}{\delta_{\max}},\; -1.0,\; 1.0\right), \qquad u_{\text{steer}} = \operatorname{clamp}\!\left(u_{\text{raw}},\; u_{\text{prev}} - r_{\max}\Delta t,\; u_{\text{prev}} + r_{\max}\Delta t\right)$$

### Complete Parameter & Symbol Table

| Symbol / Constant | Value | Units | Term / Purpose | Citation |
| :--- | :--- | :--- | :--- | :--- |
| $v$ (`speed`) | $\max(0, v_{\text{fwd}})$ | $\text{m/s}$ | Non-negative forward speed | `earthRallyDriver.lua:354` |
| $L$ (`wheelBase`) | measured (`2.6` fallback) | $\text{m}$ | Vehicle wheelbase for kinematic Ackermann angle | `earthRallyDriver.lua:40, 77-99` |
| `K_CTE` ($k_{\text{cte}}$) | `2.4` | $\text{s}^{-1}$ | Stanley cross-track feedback gain | `earthRallyDriver.lua:18` |
| `V_SOFT` ($v_{\text{soft}}$) | `6.0` | $\text{m/s}$ | Low-speed denominator softening (prevents violent steering at crawl speeds) | `earthRallyDriver.lua:19` |
| `LOOK_CURV_T` ($t_{\text{curv}}$) | `0.18` | $\text{s}$ | Curvature preview time (clamped to $2\text{–}10\text{ m}$ lead); compensates steering actuator & tire relaxation lag | `earthRallyDriver.lua:24, 378` |
| `K_US` ($k_{\text{us}}$) | `0.0012` | $\text{rad}/(\text{m/s}^2)$ | Dynamic understeer-gradient feedforward ($v^2 \kappa_{\text{ref}} = a_{\text{lat,ref}}$) | `earthRallyDriver.lua:20, 397` |
| `K_YAW` ($k_{\text{yaw}}$) | `0.14` | $\text{rad}/(\text{rad/s})$ | Yaw-rate tracking / damping gain against $\dot\psi_{\text{path}} - \dot\psi_{\text{right}}$ | `earthRallyDriver.lua:21, 398` |
| `K_BETA` ($k_\beta$) | `0.30` | $\text{rad/rad}$ | Excess body slip-angle countersteer gain | `earthRallyDriver.lua:22, 399` |
| `BETA_DEADZONE` ($\beta_{\text{dz}}$) | `math.rad(2.5)` (`0.04363`) | $\text{rad}$ | Slip deadzone ($2.5^\circ$); avoids fighting normal high-grip cornering slip while catching oversteer early | `earthRallyDriver.lua:23, 386-391` |
| `MAX_STEER_RAD` ($\delta_{\max}$) | `0.56` ($\approx 32.1^\circ$) | $\text{rad}$ | Approximate front-wheel lock angle for normalizing $\delta \to [-1, 1]$ | `earthRallyDriver.lua:16, 401` |
| `STEER_RATE_LIMIT` ($r_{\max}$) | `4.5` | $\text{norm/s}$ | Max slew rate on normalized steering (prevents high-speed chatter/oscillation) | `earthRallyDriver.lua:17, 402-403` |

### Why Each Augmentation Exists (What Breaks Without It)

- **Terms 1–2 (Classic Stanley)**: Geometrically stable at low speeds, but at $30\text{–}60\text{ m/s}$ a pure Stanley controller must accumulate a large cross-track error $e_y$ just to generate steady-state cornering steer, causing wide apex misses.
- **Term 3 (Ackermann FF) + `LOOK_CURV_T`**: Supplies the exact kinematic turn-in angle $0.18\text{ s}$ early so the tire slip angle builds right as the corner begins.
- **Term 4 (Understeer Gradient FF)**: Real pneumatic tires require additional front slip angle proportional to lateral acceleration $v^2 \kappa_{\text{ref}}$; without $k_{\text{us}} v^2 \kappa_{\text{ref}}$, fast sweepers systematically drift wide of the racing line.
- **Term 5 (Yaw-Rate Damping)**: Penalizes yaw overshoot/undershoot relative to the path's target yaw rate $v \kappa_{\text{ref}}$, damping high-speed chassis oscillation on bumpy asphalt and gravel.
- **Term 6 (Deadzoned Slip-Angle Catch)**: Ignores normal $\le 2.5^\circ$ cornering slip so it doesn't fight turn-in, then smoothly adds proportional countersteer as soon as the rear steps out past $2.5^\circ$.

### Why `'FILTER_AI'` Is Used Instead of `FILTER_DIRECT`

Verified directly in BeamNG's stock `input.lua:591-656`:

- **`FILTER_DIRECT` (`input.lua:591-614`)**: Applies steering-wheel angle-matching (`lockType`, `vehicleSteeringWheelLock`) and runs `inputStabilization(ival, dt, filter)`, which injects player-facing oversteer/understeer assists and speed-sensitive filtering meant for human wheel/gamepad users.
- **`'FILTER_AI'` (`input.lua:639-646`)**: Bypasses angle-matching and `inputStabilization` completely. For steering, it applies only a clean rate-capped smoother (`e.smootherPAD:getWithRateCapped(ival, dt, 4 * rateMult)`) and writes `electrics.values.steeringUnassisted = ival`; for throttle, brake, and parking brake, it passes the raw value straight through (`ival = e.val or 0`). It also avoids polluting player input-method telemetry (`input.lua:652-656`).

---

## 5. Longitudinal Pedal Controller & Safety Guards

Reference implementation: `earthRallyDriver.lua:25-27, 31, 323-364, 406-435, 513-516`.

### Speed Preview & Planned-Deceleration Feedforward

Each frame, the longitudinal controller looks ahead along the planned speed profile by:

$$d_{\text{lead}} = \max(4.0,\; v \cdot t_{\text{spd}}), \qquad t_{\text{spd}} = \text{LOOK\_SPEED\_T} = 0.25\text{ s}$$

It samples $v_{\text{here}} = v(s_{\text{at}})$ and $v_{\text{target}} = \min\!\big(v(s_{\text{at}} + d_{\text{lead}}),\; v_{\text{avoidCap}},\; v_{\text{speedCap}}\big)$, then computes the required kinematic deceleration and brake feedforward (`earthRallyDriver.lua:407-416`):

$$a_{\text{plan}} = \frac{v_{\text{target}}^2 - v_{\text{here}}^2}{2\, d_{\text{lead}}}, \qquad \text{brakeFF} = \begin{cases} \operatorname{clamp}\!\left(\dfrac{-a_{\text{plan}}}{14.0},\; 0.0,\; 0.65\right) & a_{\text{plan}} < -1.0\text{ m/s}^2 \\ 0.0 & \text{otherwise} \end{cases}$$

| Symbol / Constant | Value | Units | Meaning | Citation |
| :--- | :--- | :--- | :--- | :--- |
| `LOOK_SPEED_T` ($t_{\text{spd}}$) | `0.25` | $\text{s}$ | Speed-profile braking preview time (min lead `4.0 m`) | `earthRallyDriver.lua:25, 407` |
| `KP_THROTTLE` | `0.45` | $(\text{m/s})^{-1}$ | Proportional throttle gain on $dv = v_{\text{target}} - v_{\text{fwd}}$ | `earthRallyDriver.lua:26, 429` |
| `KP_BRAKE` | `0.32` | $(\text{m/s})^{-1}$ | Proportional brake gain on overspeed $-dv$ | `earthRallyDriver.lua:27, 427, 431` |
| Full-pedal brake scale | `14.0` | $\text{m/s}^2$ | Approximate peak deceleration mapped to `brake = 1.0` | `earthRallyDriver.lua:416` |
| Feedforward ceiling | `0.65` | dimensionless | Caps `brakeFF` so the car trail-brakes smoothly instead of slamming 100% brake on turn-in | `earthRallyDriver.lua:416` |

### Pedal Arbitration Logic (`earthRallyDriver.lua:418-432`)

Let $dv = v_{\text{target}} - v_{\text{fwd}}$. Branches are evaluated in strict priority order:

1. **Stationary hold** (`vTarget < 0.3` and `vFwd < 0.5`): `brake = 0.6`, `pbrake = 1.0`.
2. **Spun-out guard** (`|psiE| > 1.25` rad [$\approx 71.6^\circ$] and `speed > 2.0`): `throttle = 0`, `brake = 0.45`.
   - *Why it exists:* Prevents the AI from flooring the throttle straight into a ditch or embankment while sideways or backwards.
3. **Planned braking zone** (`brakeFF > 0.05` and `dv < 0.1`):
   $$\text{brake} = \operatorname{clamp}\!\left(\text{brakeFF} + \max(0, -dv) \cdot 0.32,\; 0,\; 1\right)$$
4. **Cruise / acceleration** (`dv >= -0.3`):
   $$\text{throttle} = \operatorname{clamp}\!\left(0.15 + dv \cdot 0.45,\; 0,\; \text{currentThrottleCap}\right)$$
   (The `0.15` feed-forward floor overcomes rolling resistance and aero drag at steady speed.)
5. **Overspeed braking** (`dv < -0.3` outside a strong planned brake zone):
   $$\text{brake} = \operatorname{clamp}\!\left(0.5\,\text{brakeFF} + (-dv - 0.2) \cdot 0.32,\; 0,\; 1\right)$$

### Vehicle-Level Safety Guards

| Guard | Condition | Action | Why It Exists | Citation |
| :--- | :--- | :--- | :--- | :--- |
| **Stale-path watchdog** | `not path` or `#path < 2` or `pathAge > PATH_TTL_S` (`8.0 s`) | `driveCar(0, 0, 0.6, spd < 2.0 and 1 or 0)` | Brings the car to a safe stop if Game Engine stops updating or heartbeating (`M.heartbeat()` resets `pathAge = 0.0`). | `earthRallyDriver.lua:31, 329-335, 513-515` |
| **Upside-down guard** | `up.z < 0.35` ($\text{roll/pitch} \gtrsim 69.5^\circ$) | `driveCar(0, 0, 0, 0)` and return | Releases all controls when rolled/inverted so GE `rival.lua`'s flip respawn handles recovery without spinning wheels in the air. | `earthRallyDriver.lua:342-345` |
| **End-of-path stop** | `sAt >= path[#path].s - 1.0` | `driveCar(0, 0, 0.6, speed < 2.0 and 1 or 0)` | Stops cleanly at the finish/horizon; engages `pbrake = 1` **only below `2.0 m/s`** so it never triggers a high-speed handbrake spin. | `earthRallyDriver.lua:357-363` |

---

## 6. Path-Frenet Obstacle Avoidance (`checkObstacles`)

Reference implementation: `earthRallyDriver.lua:28-30, 32, 244-305, 325-328`.

### Live Obstacle Sources & TTL

1. **Primary source — `mapmgr.objects` (`earthRallyDriver.lua:247-259`)**: Reads every other vehicle (`oid ~= selfId`) directly from BeamNG's vehicle-side `mapmgr.objects` table (`o.pos`, `o.vel`). This covers traffic vehicles, active rivals, and finished/parked rivals with zero GE-to-vehicle round-trip latency.
2. **Fallback source — GE `obstacles` (`earthRallyDriver.lua:260-262, 325-328, 469-480`)**: If `mapmgr.objects` yields no entries, falls back to the flat `{x, y, vx, vy, ...}` array pushed via `M.setObstacles(flat)`. Snapshots expire after `OBSTACLE_TTL_S = 1.5 s` so ghost cars never linger after GE stops pushing.

### Path-Frenet Projection & Dynamic Check Horizon

Each obstacle $(x_o, y_o, v_{ox}, v_{oy})$ is projected onto the active racing path using `projectPoint(o.x, o.y, curIdx, false)` (`earthRallyDriver.lua:273`). Doing avoidance in the **curved path Frenet frame** $(s, n)$ rather than straight-line Euclidean coordinates means the AI accurately detects stopped cars hidden around blind corners.

Obstacles are filtered to:
- Corridor distance: $d_o^2 < 100\text{ m}^2$ (within $10\text{ m}$ of the path centerline).
- Longitudinal window: $\text{along} = s_o - s_{\text{car}} \in (-4.0,\; 120.0)\text{ m}$ (`AVOID_DIST_MAX = 120.0`).

For each candidate, `checkObstacles` computes:

$$o_{\text{lat}} = (\mathbf{p}_o - \mathbf{c}_o)\cdot \hat{\mathbf{n}}_o, \qquad \text{rightRel} = o_{\text{lat}} - \text{carLat}, \qquad v_o = \max(0,\; \mathbf{v}_o \cdot \hat{\mathbf{t}}_o)$$

$$d_{\text{stop}} = \frac{\max(0,\; v_{\text{fwd}}^2 - v_o^2)}{2 \cdot (0.75\, a_{\text{brk}})} + d_{\text{gap}} + 6.0, \qquad d_{\text{check}} = \min\!\big(120.0,\; \max(20.0,\; d_{\text{stop}})\big)$$

where $d_{\text{gap}} = \text{AVOID\_STOP\_GAP} = 7.5\text{ m}$ and the $0.75$ factor provides a 25% braking safety margin. An obstacle is active when $\text{along} < d_{\text{check}}$ and $|\text{rightRel}| < \text{AVOID\_LAT\_MAX}$ (`2.6 m`).

### Room-Based Side Selection & Current-Separation Braking

1. **Corridor-clamped lateral shift (`earthRallyDriver.lua:268-270, 286-296`)**:
   Using `halfCar = 1.05 m`, the drivable shift bounds relative to the racing line are:
   $$\text{maxLeftShift} = -\max(0,\; r_L - 1.05), \qquad \text{maxRightShift} = \max(0,\; r_R - 1.05)$$
   For the closest overlapping obstacle (smallest $|\text{along}|$):
   $$\text{roomRight} = \text{maxRightShift} - o_{\text{lat}}, \qquad \text{roomLeft} = o_{\text{lat}} - \text{maxLeftShift}$$
   The car defaults to passing on the side it is already biased toward (`wantRight = rightRel < 0`), but flips to the opposite side if the preferred side has `< 2.1 m` of room and the opposite side has strictly more room. The requested shift is `clamp(oLat ± 2.6, maxLeftShift, maxRightShift)`.
2. **Current-separation clearance & physics `safeV` (`earthRallyDriver.lua:297-302`)**:
   $$\text{cleared} \iff |\text{rightRel}| \ge 2.3\text{ m}$$
   If $\text{along} > 0$ and $(\neg\text{cleared} \lor \text{along} < d_{\text{gap}} + 2.0)$:
   $$d_{\text{rem}} = \max(0,\; \text{along} - 7.5), \qquad v_{\text{safe}} = \sqrt{\max\!\left(0,\; v_o^2 + 2 \cdot (0.75\, a_{\text{brk}}) \cdot d_{\text{rem}}\right)}$$
   The minimum `safeV` across all blocking obstacles is returned as `avoidCap`, which can reach **$0\text{ m/s}$** when approaching a parked/crashed car ($v_o = 0$, $\text{along} \le 7.5\text{ m}$).

> **Why `cleared` uses `rightRel` (not `latShift`) / what breaks without it:** Judging clearance on the *requested* lateral shift would cause the AI to think it is already clear the instant it starts steering around a stopped car, releasing the brakes too early and clipping the obstacle's rear bumper. Judging on **current** `|rightRel| >= 2.3` guarantees braking starts immediately when blocked and only releases once the car has physically moved clear.

---

## 7. Pedal Assist Composition (`earthRallyAssist.lua`)

Reference implementation: `earthRallyAssist.lua:1-233` ("Driver's Feet").

### Hook Architecture & Dual-AI Composition

- **Wrapper hook (`installWrapper`, `earthRallyAssist.lua:59-79`)**: Wraps `input.event` on `onExtensionLoaded()` and restores `origEvent` cleanly on `onExtensionUnloaded()`.
- **Strict AI-only filtering (`earthRallyAssist.lua:68-75`)**: Intercepts **only** calls where `active == true`, `source == 'ai'`, and `type(value) == 'number'`:
  - `throttle`: records `cmdThrottle = value`, emits `value * kt`.
  - `brake`: records `cmdBrake = value`, emits `value * kb`.
  - Steering, parking brake, and all player inputs (`source ~= 'ai'`) pass through untouched.
- **Composes on top of both Stock AI and Custom AI (`earthRallyAssist.lua:156`)**:
  ```lua
  if ai and ai.mode == 'disabled' and not (earthRallyDriver and earthRallyDriver.isActive and earthRallyDriver.isActive()) then
    kt, kb, prevBeta, betaRate = 1.0, 1.0, 0.0, 0.0
    return
  end
  ```
  Because `earthRallyDriver.lua` sends its commands with `source = 'ai'` (`earthRallyDriver.lua:71-74`) and exposes `isActive()`, `earthRallyAssist.lua` seamlessly provides per-axle threshold braking, rear-wheelspin traction control, and slide catch for **both** Stock AI and Custom AI.

### Axle Detection & Loose-Surface Classification

- **Axle split (`detectAxles`, `earthRallyAssist.lua:89-121`)**: Projects each wheel's `wd.node1` onto `obj:getDirectionVector()`, computes the mean longitudinal coordinate $\bar{d}$, and partitions wheels into `frontWheels` ($d \ge \bar{d}$) and `rearWheels` ($d < \bar{d}$).
- **Loose-surface detection (`updateSurface`, `earthRallyAssist.lua:123-140`)**: Runs every `SURFACE_INTERVAL = 0.25 s`. Iterates `wheels.wheelRotators[0 .. wheelRotatorCount - 1]`, reads `m = wd.contactMaterialID1` (falling back to `wd.contactMaterialID2` when `m == 4`), and counts grounded wheels (`m >= 0`) and loose-surface wheels (`14 <= m <= 22`, `LOOSE_ID_MIN = 14`, `LOOSE_ID_MAX = 22`). Sets `isLoose = (loose * 2 >= grounded)` (at least half of grounded wheels on loose terrain).

### Surface Profiles & Exact Trigger Equations

| Parameter | `ASPHALT` | `LOOSE` | Units | Meaning | Citation |
| :--- | :--- | :--- | :--- | :--- | :--- |
| `slipBase` | `1.5` | `3.0` | $\text{m/s}$ | Base allowable wheel slip speed | `earthRallyAssist.lua:15, 23` |
| `slipV` | `0.06` | `0.15` | dimensionless | Speed-proportional slip allowance | `earthRallyAssist.lua:16, 24` |
| `betaOn` ($\beta_{\text{on}}$) | `math.rad(4)` ($4^\circ$) | `math.rad(25)` ($25^\circ$) | $\text{rad}$ | Body slip-angle threshold for slide catch | `earthRallyAssist.lua:17, 25` |
| `betaRate` ($\dot\beta_{\text{on}}$) | `math.rad(8)` ($8^\circ/\text{s}$) | `math.rad(30)` ($30^\circ/\text{s}$) | $\text{rad/s}$ | Slip-angle growth-rate threshold | `earthRallyAssist.lua:18, 26` |
| `throttleMin` | `0.2` | `0.45` | dimensionless | Minimum throttle multiplier $k_t$ | `earthRallyAssist.lua:19, 27` |
| `BRAKE_MIN` | `0.2` | `0.2` | dimensionless | Minimum brake multiplier $k_b$ | `earthRallyAssist.lua:8` |
| `RELEASE` / `REAPPLY` | `10.0` / `3.0` | `10.0` / `3.0` | $\text{s}^{-1}$ | Fast release / smooth reapply slew rates for $k_t, k_b$ | `earthRallyAssist.lua:9-10` |

For $v_{\text{fwd}} < 2.0\text{ m/s}$, both $k_t$ and $k_b$ ramp back toward `1.0` at `REAPPLY = 3.0 /s` and slip-rate state resets (`earthRallyAssist.lua:188-195`). For $v_{\text{fwd}} \ge 2.0\text{ m/s}$ (`earthRallyAssist.lua:197-227`):

1. **Slip angle & EMA slip rate**:
   $$\beta = \left|\operatorname{atan2}(v_{\text{lat}}, v_{\text{fwd}})\right|, \qquad \dot\beta \leftarrow 0.5\,\dot\beta + 0.5\,\frac{\beta - \beta_{\text{prev}}}{\Delta t}$$
2. **Allowable wheel slip & per-axle peak slip** (using BeamNG's `wd.lastSlip` in $\text{m/s}$, skipping `wd.isBroken` wheels):
   $$s_{\text{ok}} = \text{slipBase} + \text{slipV} \cdot v_{\text{fwd}}, \qquad s_{\text{front}} = \max_{w \in \text{front}} w.\text{lastSlip}, \qquad s_{\text{rear}} = \max_{w \in \text{rear}} w.\text{lastSlip}$$
3. **Growing-slide detector (`sliding`)**:
   $$\text{sliding} \iff (v_{\text{fwd}} > 5.0) \land (\beta > \beta_{\text{on}}) \land (\dot\beta > \dot\beta_{\text{on}})$$
   (Requires **both** large $\beta$ and positive growth rate $\dot\beta$, so a steady controlled gravel drift is allowed while an accelerating spin is caught immediately.)
4. **Per-axle threshold braking (`lockup`)**:
   $$\text{lockup} \iff (v_{\text{fwd}} > 5.0) \land (\text{cmdBrake} > 0.05) \land \big(\max(s_{\text{front}}, s_{\text{rear}}) > s_{\text{ok}}\big)$$
   $$k_b \leftarrow \begin{cases} \max(0.2,\; k_b - 10.0\,\Delta t) & \text{if } \text{lockup} \lor (\text{sliding} \land \text{cmdBrake} > 0.05) \\ \min(1.0,\; k_b + 3.0\,\Delta t) & \text{otherwise} \end{cases}$$
5. **Rear-wheelspin traction control (`wheelspin`)**:
   $$\text{wheelspin} \iff (v_{\text{fwd}} > 5.0) \land (\text{cmdThrottle} > 0.1) \land (\text{cmdBrake} \le 0.05) \land (s_{\text{rear}} > s_{\text{ok}}) \land (s_{\text{rear}} > s_{\text{front}} + 1.5)$$
   *(Note: the rear-over-front differential margin uses `ASPHALT.slipBase = 1.5 m/s` on all surfaces so loose-surface 4WD/RWD launches aren't falsely flagged when all four tires slip together.)*
   $$k_t \leftarrow \begin{cases} \max(\text{throttleMin},\; k_t - 10.0\,\Delta t) & \text{if } \text{wheelspin} \lor (\text{sliding} \land \text{cmdThrottle} > 0.1) \\ \min(1.0,\; k_t + 3.0\,\Delta t) & \text{otherwise} \end{cases}$$

### Why Zero Physics Hacks

`earthRallyAssist.lua` never modifies tire friction, downforce, angular velocity, or chassis forces—it only scales the same normalized `[0, 1]` throttle and brake pedals that a human driver operates with their feet. As a result, AI rivals obey 100% authentic BeamNG tire thermodynamics, weight transfer, drivetrain differentials, and suspension physics, making them fair opponents against human players and automatically compatible with every stock or modded vehicle without per-car tuning.
