# Online Minimum-Curvature & Minimum-Time Racing Line Optimizer

> **Scope**: Technical reference for the online 1D Frenet racing-line solver implemented in [raceline.lua](file:///c:/Users/marce/Desktop/temp/Beamngearth/BeamNG.Earth/addons/earth_rally/lua/ge/extensions/earthRally/raceline.lua) and its receding-horizon integration in [rival.lua](file:///c:/Users/marce/Desktop/temp/Beamngearth/BeamNG.Earth/addons/earth_rally/lua/ge/extensions/earthRally/rival.lua).

The BeamNG.Earth Rally add-on streams real-world OpenStreetMap (OSM) road geometry continuously in a ~450 m rolling navigation window ahead of each AI rival. Raw OSM centerlines are piecewise-linear polylines with uneven vertex spacing, sudden micro-segments, and no knowledge of racing geometry. [raceline.lua](file:///c:/Users/marce/Desktop/temp/Beamngearth/BeamNG.Earth/addons/earth_rally/lua/ge/extensions/earthRally/raceline.lua) converts each streamed road node chain into a smooth, corridor-safe, minimum-time trajectory in real time using a chord-length $C^2$ cubic spline, a box-constrained pentadiagonal quadratic program (QP), and a quasi-steady-state (QSS) friction-circle travel-time selector.

---

## End-to-End Solve Pipeline

```mermaid
flowchart TD
    A["Raw Navgraph Node IDs (rawIds, nodes)"] --> B["extractCenterline: 3D polyline, min edge half-widths, junction flags"]
    B --> C["resample: Chord-length C2 natural cubic spline (STEP_M = 5.0 m, MAX_STATIONS = 140)"]
    C --> D["Anchor Trim: Slice stations before pinStart or carPos"]
    D --> E["Frenet Frame & Bounds: Unit normals n_i, Menger k0_i, asymmetric loBound / hiBound"]
    E --> F["Boundary Pinning: Lock alpha_1 (and alpha_2 if pinStart has tangent); alpha_n free"]
    F --> G{"opts.centerlineOnly?"}
    G -- "Yes (Racing line: Off)" --> H["Set alpha_i = 0 (keep C2 spline centerline)"]
    G -- "No" --> I["Candidate 1: Assemble & solveBoxQP (spW = 0, Pure Min-Curvature)"]
    I --> J{"opts.minTime ~= false and n >= 6?"}
    J -- "No" --> N["Selected alpha*"]
    J -- "Yes" --> K["Candidate 2: shiftAlpha (+6.0 m late apex on MC)"]
    K --> L["Candidate 3 & 4: solveBoxQP (spW = 0.12 Shortest-Path Blend) + shiftAlpha (+6.0 m)"]
    L --> M["qssTime Selector: Pick fastest candidate with 0.05 s hysteresis"]
    M --> N
    H --> N
    N --> O["Output Geometry: P_i, groundZ elevation, symmetric r, asymmetric rL/rR, exact Menger k_i"]
```

---

## 1. Problem Formulation & Frenet Geometry

### 1.1 1D Lateral-Offset Parameterization

Given a smooth reference centerline sampled at $n$ stations $S_i = (x_i, y_i) \in \mathbb{R}^2$ ($i = 1, \dots, n$) with uniform arc-length parameter spacing $h$, each racing-line waypoint is parameterized by a single scalar lateral offset $\alpha_i$ along the station's unit normal $\mathbf{n}_i$:

$$P_i(\alpha_i) = S_i + \alpha_i \mathbf{n}_i, \qquad i = 1, \dots, n$$

| Symbol | Meaning | Units | Source |
|---|---|---|---|
| $S_i = (x_i, y_i)$ | Resampled $C^2$ spline reference station | $\text{m}$ | [raceline.lua](file:///c:/Users/marce/Desktop/temp/Beamngearth/BeamNG.Earth/addons/earth_rally/lua/ge/extensions/earthRally/raceline.lua#L173-L181) |
| $\mathbf{n}_i = (n_{x,i}, n_{y,i})$ | Rightward unit normal at station $i$ | dimensionless | [raceline.lua](file:///c:/Users/marce/Desktop/temp/Beamngearth/BeamNG.Earth/addons/earth_rally/lua/ge/extensions/earthRally/raceline.lua#L459-L468) |
| $\alpha_i$ | Signed lateral offset along $\mathbf{n}_i$ ($\alpha_i > 0$ right, $\alpha_i < 0$ left) | $\text{m}$ | [raceline.lua](file:///c:/Users/marce/Desktop/temp/Beamngearth/BeamNG.Earth/addons/earth_rally/lua/ge/extensions/earthRally/raceline.lua#L502-L507) |
| $P_i(\alpha_i)$ | Solved 2D racing-line waypoint | $\text{m}$ | [raceline.lua](file:///c:/Users/marce/Desktop/temp/Beamngearth/BeamNG.Earth/addons/earth_rally/lua/ge/extensions/earthRally/raceline.lua#L589-L590) |

**Why it exists / what breaks without it:** Optimizing free 2D coordinates $(x_i, y_i)$ introduces $2n$ coupled variables, nonlinear arc-length constraints, and tangential point-bunching instabilities. Reducing the search space to 1D normal offsets $\alpha_i$ cuts the state dimension in half, keeps station spacing well-conditioned, and turns road-edge containment into simple scalar box bounds $\text{lo}_i \le \alpha_i \le \text{hi}_i$.

### 1.2 Coordinate Frame & Sign Conventions

BeamNG's world-space horizontal plane uses right-handed coordinates with $+X$ East and $+Y$ North. At station $i$, the solver computes the central-difference chord $\Delta \mathbf{p}_i = S_{\min(n, i+1)} - S_{\max(1, i-1)} = (\Delta x_i, \Delta y_i)$ with length $L_i = \sqrt{\Delta x_i^2 + \Delta y_i^2}$, and defines the **rightward unit normal** ([raceline.lua](file:///c:/Users/marce/Desktop/temp/Beamngearth/BeamNG.Earth/addons/earth_rally/lua/ge/extensions/earthRally/raceline.lua#L459-L468)):

$$\mathbf{n}_i = \begin{cases} \left(\dfrac{\Delta y_i}{L_i},\ -\dfrac{\Delta x_i}{L_i}\right) & L_i > 10^{-6} \\[6pt] (1,\ 0) & \text{otherwise} \end{cases}$$

Reference signed curvature $k_{0,i}$ at interior stations $i \in \{2, \dots, n-1\}$ is computed via the 3-point **Menger curvature** of consecutive spline points ([raceline.lua](file:///c:/Users/marce/Desktop/temp/Beamngearth/BeamNG.Earth/addons/earth_rally/lua/ge/extensions/earthRally/raceline.lua#L470-L479)):

$$\mathbf{a}_i = S_i - S_{i-1}, \qquad \mathbf{b}_i = S_{i+1} - S_i, \qquad \mathbf{c}_i = S_{i+1} - S_{i-1}$$

$$k_{0,i} = \frac{-2\,(a_{x,i} b_{y,i} - a_{y,i} b_{x,i})}{|\mathbf{a}_i|\,|\mathbf{b}_i|\,|\mathbf{c}_i|}, \qquad k_{0,1} = k_{0,n} = 0$$

| Convention | Positive ($> 0$) | Negative ($< 0$) |
|---|---|---|
| Normal $\mathbf{n}_i$ | Points to the **right** of travel direction | (opposite) Points to the **left** |
| Offset $\alpha_i$ | Shifted **right** of spline centerline | Shifted **left** of spline centerline |
| Curvature $k_{0,i}, k_i$ | **Right turn** (clockwise in $+X$ East, $+Y$ North) | **Left turn** (counter-clockwise) |

Because a right turn in a right-handed $(+X, +Y)$ plane yields a negative 2D cross product $a_x b_y - a_y b_x < 0$, negating the numerator ensures $k_{0,i} > 0$ for right turns. This aligns the signs of $k_0$ and $\alpha$: moving toward the inside of a turn always satisfies $k_{0,i}\,\alpha_i > 0$, so the local Frenet arc-length factor is consistently $1 - k_0 \alpha$.

---

## 2. Chord-Length $C^2$ Natural Cubic Spline Resampling

### 2.1 Raw Polyline Extraction (`extractCenterline`)

Before resampling, `extractCenterline` ([raceline.lua](file:///c:/Users/marce/Desktop/temp/Beamngearth/BeamNG.Earth/addons/earth_rally/lua/ge/extensions/earthRally/raceline.lua#L59-L94)) converts the navgraph node IDs `rawIds` into a clean 3D polyline:

- **Conservative half-widths:** `edgeHalfWidth` ([raceline.lua](file:///c:/Users/marce/Desktop/temp/Beamngearth/BeamNG.Earth/addons/earth_rally/lua/ge/extensions/earthRally/raceline.lua#L41-L56)) resolves directional `inRadius` / `outRadius` from `nodes[idA].links[idB]` (falling back to `node.radius or 3.5` m) and takes the minimum across adjacent edges at each vertex so the corridor never bulges wider than the narrowest connected segment.
- **Micro-segment filtering:** Consecutive vertices separated by $\le 0.05\text{ m}$ horizontally are collapsed ([raceline.lua](file:///c:/Users/marce/Desktop/temp/Beamngearth/BeamNG.Earth/addons/earth_rally/lua/ge/extensions/earthRally/raceline.lua#L80-L89)). If a collapsed vertex is a junction (`nodeDegree(n) >= 3`, [raceline.lua](file:///c:/Users/marce/Desktop/temp/Beamngearth/BeamNG.Earth/addons/earth_rally/lua/ge/extensions/earthRally/raceline.lua#L34-L39)), its junction flag and tighter radius are preserved on the preceding point.
- **Minimum span guard:** Returns `nil` if fewer than 2 points remain or total chord length $< 12\text{ m}$ ([raceline.lua](file:///c:/Users/marce/Desktop/temp/Beamngearth/BeamNG.Earth/addons/earth_rally/lua/ge/extensions/earthRally/raceline.lua#L91)).

### 2.2 Why Raw OSM Chords Cannot Be Differentiated Directly

OSM road nodes are placed irregularly—often 30–80 m apart on straights and 1–4 m apart around intersections or curves. Computing finite-difference curvature directly on raw chords produces Dirac-like curvature spikes at vertices separated by zero-curvature flats, causing the QP to oscillate violently or mistake a 2 m micro-chord for a hairpin. Even Catmull-Rom interpolation suffers curvature blowups when a short segment sits next to a long segment. Fitting a **chord-length parameterized $C^2$ natural cubic spline** guarantees continuous first and second derivatives everywhere along the reference curve.

### 2.3 Tridiagonal Thomas Solve (`naturalCubicSpline1d`, `evalCubicSpline`)

Given $m$ raw polyline vertices with cumulative chord-length parameters $t_1 < t_2 < \dots < t_m$ (`cum`) and coordinate values $y_1, \dots, y_m$ (solved independently for $x(t)$ and $y(t)$), `naturalCubicSpline1d` ([raceline.lua](file:///c:/Users/marce/Desktop/temp/Beamngearth/BeamNG.Earth/addons/earth_rally/lua/ge/extensions/earthRally/raceline.lua#L98-L124)) solves for the knot second derivatives $M_i = y''(t_i)$:

$$M_1 = 0, \qquad M_m = 0$$

$$h_0 M_{i-1} + 2(h_0 + h_1) M_i + h_1 M_{i+1} = 6 \left(\frac{y_{i+1} - y_i}{h_1} - \frac{y_i - y_{i-1}}{h_0}\right), \qquad i = 2, \dots, m-1$$

where $h_0 = t_i - t_{i-1}$ and $h_1 = t_{i+1} - t_i$. Because $2(h_0 + h_1) > h_0 + h_1$ for all $h_0, h_1 > 0$, the tridiagonal system is **strictly diagonally dominant** and the Thomas algorithm (forward elimination + back substitution, $O(m)$) is unconditionally stable without pivoting.

On segment $[t_k, t_{k+1}]$ of length $h = t_{k+1} - t_k$, `evalCubicSpline` ([raceline.lua](file:///c:/Users/marce/Desktop/temp/Beamngearth/BeamNG.Earth/addons/earth_rally/lua/ge/extensions/earthRally/raceline.lua#L126-L135)) evaluates the spline at parameter $s$ with $\Delta t_1 = t_{k+1} - s$ and $\Delta t_0 = s - t_k$:

$$S(s) = \frac{M_k\,\Delta t_1^3 + M_{k+1}\,\Delta t_0^3}{6h} + \left(y_k - \frac{h^2}{6}M_k\right)\frac{\Delta t_1}{h} + \left(y_{k+1} - \frac{h^2}{6}M_{k+1}\right)\frac{\Delta t_0}{h}$$

| Symbol | Meaning | Units | Source |
|---|---|---|---|
| $t_i$ | Cumulative chord length at raw vertex $i$ | $\text{m}$ | [raceline.lua](file:///c:/Users/marce/Desktop/temp/Beamngearth/BeamNG.Earth/addons/earth_rally/lua/ge/extensions/earthRally/raceline.lua#L78-L85) |
| $M_i$ | Spline second derivative $x''(t_i)$ or $y''(t_i)$ (`Mx`, `My`) | $\text{m}^{-1}$ | [raceline.lua](file:///c:/Users/marce/Desktop/temp/Beamngearth/BeamNG.Earth/addons/earth_rally/lua/ge/extensions/earthRally/raceline.lua#L151-L152) |
| $h_0, h_1$ | Adjacent raw chord lengths around knot $i$ | $\text{m}$ | [raceline.lua](file:///c:/Users/marce/Desktop/temp/Beamngearth/BeamNG.Earth/addons/earth_rally/lua/ge/extensions/earthRally/raceline.lua#L106-L107) |
| $\Delta t_0, \Delta t_1$ | Forward/backward distances from $s$ to segment endpoints | $\text{m}$ | [raceline.lua](file:///c:/Users/marce/Desktop/temp/Beamngearth/BeamNG.Earth/addons/earth_rally/lua/ge/extensions/earthRally/raceline.lua#L129-L130) |

### 2.4 Uniform Station Spacing, Anchor Trimming & Junction Tagging

`resample` ([raceline.lua](file:///c:/Users/marce/Desktop/temp/Beamngearth/BeamNG.Earth/addons/earth_rally/lua/ge/extensions/earthRally/raceline.lua#L139-L185)) chooses the station count and uniform step $h$:

$$n = \min\!\left(\text{MAX\_STATIONS},\ \left\lfloor \frac{\text{total}}{\text{STEP\_M}} + 0.5 \right\rfloor + 1\right), \qquad h = \frac{\text{total}}{n - 1}$$

with defaults `M.STEP_M = 5.0` m and `M.MAX_STATIONS = 140` ([raceline.lua](file:///c:/Users/marce/Desktop/temp/Beamngearth/BeamNG.Earth/addons/earth_rally/lua/ge/extensions/earthRally/raceline.lua#L10-L11))—covering up to ~695 m at 5 m spacing before $h$ stretches above 5 m. If $n < 5$, resampling aborts.

Each station $k$ records both its spline point $(x_k, y_k)$ and its linear OSM chord point $(\text{linX}_k, \text{linY}_k)$, linearly interpolated $z_k$ and road half-width $r_k$, and a boolean junction tag:

$$\text{nearJunc}_k = \exists j : |s_k - s_{\text{junc}, j}| \le \text{JUNCTION\_DIST\_M} \quad (12.0\text{ m})$$

([raceline.lua](file:///c:/Users/marce/Desktop/temp/Beamngearth/BeamNG.Earth/addons/earth_rally/lua/ge/extensions/earthRally/raceline.lua#L26), [L165-L171](file:///c:/Users/marce/Desktop/temp/Beamngearth/BeamNG.Earth/addons/earth_rally/lua/ge/extensions/earthRally/raceline.lua#L165-L171)).

**Anchor trimming** ([raceline.lua](file:///c:/Users/marce/Desktop/temp/Beamngearth/BeamNG.Earth/addons/earth_rally/lua/ge/extensions/earthRally/raceline.lua#L427-L455)): Because `rival.lua` passes `fullIds` including one node behind the car so the spline tangent at the car is well-conditioned, `solve` trims all resampled stations prior to the closest station `bestI` to `opts.pinStart` (or `carPos` on a fresh solve) and re-zeros $s$ at `st[bestI]`.
- On a fresh solve, the search is restricted to the first $\approx 80\text{ m}$ (`math.min(n - 4, math.max(1, math.floor(80 / h)))`) so a looping route cannot accidentally snap to a later pass.
- When extending a committed line (`pinStart ~= nil`), the search spans all $n$ stations; if `bestI > n - 4` (fewer than 5 stations remain ahead of the committed tail), `solve` aborts and returns `nil` rather than clamping `bestI` backward and creating a reverse dogleg seam.

---

## 3. Asymmetric Drivable Corridor Bounds & Boundary Pinning

### 3.1 Physical Corridor, Junction Tightening & Normal-Crossing Cap

At each station $i$, the solver computes the drivable half-corridor, normal-crossing safety cap, and chord-to-spline offset ([raceline.lua](file:///c:/Users/marce/Desktop/temp/Beamngearth/BeamNG.Earth/addons/earth_rally/lua/ge/extensions/earthRally/raceline.lua#L482-L498)):

$$\text{halfCorr}_i = \max\!\left(0,\ r_i - \frac{1}{2} w_{\text{car}} - m_{\text{safe}}\right) \cdot \begin{cases} \text{JUNCTION\_SCALE} & \text{if } \text{nearJunc}_i \\ 1 & \text{otherwise} \end{cases}$$

$$\text{curvCap}_i = \frac{0.7}{\max(|k_{0,i}|,\ 10^{-4})}$$

$$\text{baseOff}_i = (S_i - L_i) \cdot \mathbf{n}_i = (x_i - \text{linX}_i)\,n_{x,i} + (y_i - \text{linY}_i)\,n_{y,i}$$

$$\text{lo}_i = \max\!\big(-\text{curvCap}_i,\ -\text{halfCorr}_i - \text{baseOff}_i\big), \qquad \text{hi}_i = \min\!\big(\text{curvCap}_i,\ \text{halfCorr}_i - \text{baseOff}_i\big)$$

If $\text{lo}_i > \text{hi}_i$ (for example, when spline overshoot exceeds $\text{halfCorr}_i + \text{curvCap}_i$), both bounds collapse to their midpoint $\frac{1}{2}(\text{lo}_i + \text{hi}_i)$ ([raceline.lua](file:///c:/Users/marce/Desktop/temp/Beamngearth/BeamNG.Earth/addons/earth_rally/lua/ge/extensions/earthRally/raceline.lua#L492-L496)).

| Symbol | Meaning | Default / Range | Units | Source |
|---|---|---|---|---|
| $r_i$ | Road half-width at station $i$ | fallback `3.5` | $\text{m}$ | [raceline.lua](file:///c:/Users/marce/Desktop/temp/Beamngearth/BeamNG.Earth/addons/earth_rally/lua/ge/extensions/earthRally/raceline.lua#L44-L45) |
| $w_{\text{car}}$ | Vehicle width (`obj:getInitialWidth()` or default) | `2.0` (`DEFAULT_CAR_WIDTH`) | $\text{m}$ | [raceline.lua](file:///c:/Users/marce/Desktop/temp/Beamngearth/BeamNG.Earth/addons/earth_rally/lua/ge/extensions/earthRally/raceline.lua#L12), [rival.lua](file:///c:/Users/marce/Desktop/temp/Beamngearth/BeamNG.Earth/addons/earth_rally/lua/ge/extensions/earthRally/rival.lua#L860-L864) |
| $m_{\text{safe}}$ | Lateral safety margin (`lineMargin`) | `0.25` in `[0.00, 1.50]` | $\text{m}$ | [raceline.lua](file:///c:/Users/marce/Desktop/temp/Beamngearth/BeamNG.Earth/addons/earth_rally/lua/ge/extensions/earthRally/raceline.lua#L13-L15) |
| `JUNCTION_SCALE` | Corridor scale factor within `12.0` m of a $\ge 3$-way node | `0.5` | dimensionless | [raceline.lua](file:///c:/Users/marce/Desktop/temp/Beamngearth/BeamNG.Earth/addons/earth_rally/lua/ge/extensions/earthRally/raceline.lua#L25-L26) |
| $\text{curvCap}_i$ | Maximum safe lateral offset before normals intersect | $0.7 / \max(\|k_{0,i}\|, 10^{-4})$ | $\text{m}$ | [raceline.lua](file:///c:/Users/marce/Desktop/temp/Beamngearth/BeamNG.Earth/addons/earth_rally/lua/ge/extensions/earthRally/raceline.lua#L487) |
| $\text{baseOff}_i$ | Signed rightward offset of spline $S_i$ from raw OSM chord $L_i$ | unbounded | $\text{m}$ | [raceline.lua](file:///c:/Users/marce/Desktop/temp/Beamngearth/BeamNG.Earth/addons/earth_rally/lua/ge/extensions/earthRally/raceline.lua#L488) |
| $[\text{lo}_i, \text{hi}_i]$ | Box constraints on $\alpha_i$ relative to spline $S_i$ | $\text{lo}_i \le \text{hi}_i$ | $\text{m}$ | [raceline.lua](file:///c:/Users/marce/Desktop/temp/Beamngearth/BeamNG.Earth/addons/earth_rally/lua/ge/extensions/earthRally/raceline.lua#L489-L497) |

**Why it exists / what breaks without it:**
- **Asymmetric `baseOff` subtraction:** A $C^2$ cubic spline naturally bows slightly away from a piecewise-linear OSM chord on sharp corners. If bounds were symmetric around the spline ($[-\text{halfCorr}, +\text{halfCorr}]$), the solver could drift off the physical asphalt on the bowed side while wasting usable road width on the other. Subtracting $\text{baseOff}_i$ centers the box around the *true physical OSM road* while keeping the optimization variables referenced to the smooth spline.
- **Junction tightening (`JUNCTION_SCALE = 0.5`):** At intersections, OSM node radii can merge awkwardly or clip curbs/islands; halving the drivable corridor keeps the rival centered through junctions.
- **Normal-crossing cap (`0.7 / |k0|`):** In Frenet coordinates, the Jacobian $1 - k_0 \alpha$ vanishes at $\alpha = 1/k_0$ (the center of curvature). Beyond that point, adjacent normal rays cross and the shifted polyline folds backward into a self-intersecting loop. Capping $|\alpha_i| \le 0.7 / |k_{0,i}|$ enforces $1 - k_{0,i}\alpha_i \ge 0.3 > 0$ everywhere.

### 3.2 Start Pinning ($C^1$ Continuity) & Free Far End

The start boundary is pinned according to how `solve` is invoked ([raceline.lua](file:///c:/Users/marce/Desktop/temp/Beamngearth/BeamNG.Earth/addons/earth_rally/lua/ge/extensions/earthRally/raceline.lua#L509-L533)):

1. **`opts.pinStart` provided** (within $2h$ of $S_1$):
   - Locks $\alpha_1 = \text{clamp}\big((\mathbf{p}_{\text{pin}} - S_1) \cdot \mathbf{n}_1,\ \text{lo}_1,\ \text{hi}_1\big)$ (position continuity, $C^0$).
   - If `pin.prevX, pin.prevY` are also provided, extrapolates one step $h$ along the unit incoming tangent $\mathbf{t} = (\mathbf{p}_{\text{pin}} - \mathbf{p}_{\text{prev}}) / \|\mathbf{p}_{\text{pin}} - \mathbf{p}_{\text{prev}}\|$ to $\mathbf{e} = \mathbf{p}_{\text{pin}} + h\mathbf{t}$, locks $\alpha_2 = \text{clamp}\big((\mathbf{e} - S_2) \cdot \mathbf{n}_2,\ \text{lo}_2,\ \text{hi}_2\big)$, and sets `firstFree = 3` (tangent continuity, $C^1$).
2. **Fresh solve with `carPos`** (within $1.5h$ of $S_1$):
   - Locks $\alpha_1$ to the car's projected lateral offset and sets `firstFree = 2`.
3. **Far end $\alpha_n$ is always free:**
   - The streamed navgraph ends at ~450 m, *not* the physical road. Pinning $\alpha_n = 0$ would force an artificial return to the centerline at the horizon edge, distorting the line through corners near the end of the window. Leaving $\alpha_n$ free lets the optimizer exit the window at whatever offset and heading minimizes curvature.

---

## 4. Linearized Minimum-Curvature + Shortest-Path QP

### 4.1 Linearized Curvature Residual

For small lateral offsets ($|k_0 \alpha| \ll 1$, $|\alpha'| \ll 1$), the first-order Frenet curvature of the offset curve $P(s) = S(s) + \alpha(s)\mathbf{n}(s)$ is:

$$k(s) \approx k_0(s) + k_0(s)^2 \alpha(s) + \alpha''(s)$$

Discretizing $\alpha''(s_j) \approx (\alpha_{j-1} - 2\alpha_j + \alpha_{j+1}) / h^2$ and multiplying through by $h^2$ yields the dimensionless interior residual at station $j \in \{2, \dots, n-1\}$ ([raceline.lua](file:///c:/Users/marce/Desktop/temp/Beamngearth/BeamNG.Earth/addons/earth_rally/lua/ge/extensions/earthRally/raceline.lua#L187-L195), [L506](file:///c:/Users/marce/Desktop/temp/Beamngearth/BeamNG.Earth/addons/earth_rally/lua/ge/extensions/earthRally/raceline.lua#L506)):

$$r_j(\alpha) = h^2 k_{0,j} + \alpha_{j-1} + c_j \alpha_j + \alpha_{j+1}, \qquad c_j = h^2 k_{0,j}^2 - 2$$

| Symbol | Meaning | Units | Source |
|---|---|---|---|
| $h$ | Uniform station arc-length step | $\text{m}$ | [raceline.lua](file:///c:/Users/marce/Desktop/temp/Beamngearth/BeamNG.Earth/addons/earth_rally/lua/ge/extensions/earthRally/raceline.lua#L143) |
| $k_{0,j}$ | Signed reference curvature at station $j$ | $\text{m}^{-1}$ | [raceline.lua](file:///c:/Users/marce/Desktop/temp/Beamngearth/BeamNG.Earth/addons/earth_rally/lua/ge/extensions/earthRally/raceline.lua#L477) |
| $c_j$ | Center stencil coefficient $h^2 k_{0,j}^2 - 2$ | dimensionless | [raceline.lua](file:///c:/Users/marce/Desktop/temp/Beamngearth/BeamNG.Earth/addons/earth_rally/lua/ge/extensions/earthRally/raceline.lua#L506) |
| $r_j(\alpha)$ | Scaled linearized curvature $h^2 k_j(\alpha)$ | $\text{m}$ | [raceline.lua](file:///c:/Users/marce/Desktop/temp/Beamngearth/BeamNG.Earth/addons/earth_rally/lua/ge/extensions/earthRally/raceline.lua#L189) |

### 4.2 Quadratic Objective with Tikhonov Ridge & Shortest-Path Regularizer

`assemble` ([raceline.lua](file:///c:/Users/marce/Desktop/temp/Beamngearth/BeamNG.Earth/addons/earth_rally/lua/ge/extensions/earthRally/raceline.lua#L190-L219)) constructs the normal equations $A\alpha = b$ of the strictly convex quadratic program:

$$\min_{\text{lo} \le \alpha \le \text{hi}} J(\alpha) = \frac{1}{2}\sum_{j=2}^{n-1} r_j(\alpha)^2 + \frac{1}{2}\lambda_{\text{ridge}} \sum_{i=1}^{n} \alpha_i^2 + w_{\text{sp}} \left[ \frac{1}{2}\sum_{j=1}^{n-1} (\alpha_{j+1} - \alpha_j)^2 - h^2 \sum_{j=2}^{n-1} k_{0,j}\,\alpha_j \right]$$

| Term | Weight / Constant | Purpose |
|---|---|---|
| Curvature energy $\frac{1}{2}\sum r_j^2$ | $1$ | Produces classic Out–In–Out apexing and optimal S-bend compromises |
| Tikhonov ridge $\frac{1}{2}\lambda_{\text{ridge}}\|\alpha\|_2^2$ | `M.RIDGE = 1e-4` ([L18](file:///c:/Users/marce/Desktop/temp/Beamngearth/BeamNG.Earth/addons/earth_rally/lua/ge/extensions/earthRally/raceline.lua#L18)) | Eliminates the zero-eigenvalue heading null-space caused by the free far end $\alpha_n$, guaranteeing $A \succ 0$ for Cholesky |
| Shortest-path regularizer | `0` (MC) or `M.SHORTEST_PATH_W = 0.12` ([L19](file:///c:/Users/marce/Desktop/temp/Beamngearth/BeamNG.Earth/addons/earth_rally/lua/ge/extensions/earthRally/raceline.lua#L19)) | Approximates $\int ds(\alpha) = \int \sqrt{(1 - k_0\alpha)^2 + (\alpha')^2}\,ds_0 \approx \int \left(1 - k_0\alpha + \frac{1}{2}(\alpha')^2\right) ds_0$. Rewards hugging the inside of tight hairpins ($k_0 \alpha > 0$) while penalizing lateral slope |

### 4.3 Pentadiagonal Normal Equations & $O(n)$ Banded Cholesky (`bandSolve`)

Writing $J(\alpha) = \frac{1}{2}\alpha^\top A\alpha - b^\top \alpha + \text{const}$, each curvature residual $r_j$ couples only $(\alpha_{j-1}, \alpha_j, \alpha_{j+1})$, so $A = R^\top R + \lambda_{\text{ridge}} I + w_{\text{sp}} L_{\text{1D}}$ is **symmetric positive-definite and pentadiagonal** (half-bandwidth 2), stored compactly in three arrays: main diagonal `d0`, 1st super-diagonal `d1`, and 2nd super-diagonal `d2` ([raceline.lua](file:///c:/Users/marce/Desktop/temp/Beamngearth/BeamNG.Earth/addons/earth_rally/lua/ge/extensions/earthRally/raceline.lua#L191-L218)):

- For each interior residual $j \in \{2, \dots, n-1\}$ with $k_j = h^2 k_{0,j}$:
  $$d_{0,j-1} \mathrel{+}= 1, \quad d_{0,j} \mathrel{+}= c_j^2, \quad d_{0,j+1} \mathrel{+}= 1$$
  $$d_{1,j-1} \mathrel{+}= c_j, \quad d_{1,j} \mathrel{+}= c_j, \qquad d_{2,j-1} \mathrel{+}= 1$$
  $$b_{j-1} \mathrel{-}= k_j, \quad b_j \mathrel{-}= c_j k_j, \quad b_{j+1} \mathrel{-}= k_j$$
- When $w_{\text{sp}} > 0$:
  $$d_{0,j} \mathrel{+}= w_{\text{sp}}, \quad d_{0,j+1} \mathrel{+}= w_{\text{sp}}, \quad d_{1,j} \mathrel{-}= w_{\text{sp}} \quad (j=1,\dots,n-1)$$
  $$b_j \mathrel{+}= w_{\text{sp}} h^2 k_{0,j} \quad (j=2,\dots,n-1)$$

`bandSolve` ([raceline.lua](file:///c:/Users/marce/Desktop/temp/Beamngearth/BeamNG.Earth/addons/earth_rally/lua/ge/extensions/earthRally/raceline.lua#L308-L354)) eliminates any fixed stations (`fixed[i] == true`) by moving their off-diagonal contributions to the RHS and replacing their rows/columns with identity entries, then computes the exact lower-banded Cholesky factorization $A = L L^\top$ (`L0, L1, L2`) and solves $Ly = r$, $L^\top x = y$ in $O(n)$ time ($\approx 140$ stations takes sub-millisecond in LuaJIT).

### 4.4 Primal Active-Set Box Solver & PGS Polish (`solveBoxQP`)

`solveBoxQP` ([raceline.lua](file:///c:/Users/marce/Desktop/temp/Beamngearth/BeamNG.Earth/addons/earth_rally/lua/ge/extensions/earthRally/raceline.lua#L358-L405)) enforces the box constraints $\text{lo}_i \le \alpha_i \le \text{hi}_i$ via a primal active-set loop over `bandSolve`:

1. **Initialize:** Fix pinned start stations ($i < \text{firstFree}$) to their boundary values; all stations $i \ge \text{firstFree}$ start free.
2. **Active-set pass** (up to `M.ITERATIONS = 40`, typically converges in 3–8 passes):
   - Solve the reduced unconstrained system with `bandSolve`.
   - Clamp any free station violating $y_i > \text{hi}_i + 10^{-6}$ or $y_i < \text{lo}_i - 10^{-6}$ onto its bound and add it to `fixed`.
   - When no new violations occur, check the **KKT stationarity condition** on every bound-active station ($i \ge \text{firstFree}$, $\text{hi}_i - \text{lo}_i > 10^{-9}$) using the gradient $g_i = (A\alpha - b)_i$:
     - Release if at upper bound ($\alpha_i \ge \text{hi}_i$) and $g_i > 10^{-9}$ (gradient points inward toward lower $\alpha_i$).
     - Release if at lower bound ($\alpha_i \le \text{lo}_i$) and $g_i < -10^{-9}$ (gradient points inward toward higher $\alpha_i$).
   - If no station is released, the KKT conditions are satisfied (`solved = true`) and the loop terminates.
3. **Projected Gauss-Seidel (PGS) polish** ([raceline.lua](file:///c:/Users/marce/Desktop/temp/Beamngearth/BeamNG.Earth/addons/earth_rally/lua/ge/extensions/earthRally/raceline.lua#L394-L400)):
   $$\alpha_i \leftarrow \text{clamp}\!\left(\alpha_i - \frac{(A\alpha - b)_i}{d_{0,i}},\ \text{lo}_i,\ \text{hi}_i\right), \qquad i = \text{firstFree}, \dots, n$$
   Runs `M.POLISH_SWEEPS = 20` sweeps after a converged active-set solve to clean up floating-point KKT residuals, or `math.max(polish, 400)` sweeps as a graceful fallback if the active-set loop ever hits `maxPasses` or encounters a non-positive Cholesky pivot.

**Why pure SOR failed on long sweepers** ([raceline.lua](file:///c:/Users/marce/Desktop/temp/Beamngearth/BeamNG.Earth/addons/earth_rally/lua/ge/extensions/earthRally/raceline.lua#L6-L7)): The curvature normal matrix $A \approx D_2^\top D_2$ is a discrete 4th-order biharmonic operator whose condition number scales as $\kappa(A) = O(n^4)$. Iterative relaxation (SOR / Gauss-Seidel) starting from $\alpha = 0$ damps high-frequency kinks quickly but requires $O(n^4)$ sweeps to propagate low-frequency modes—so even 200 SOR sweeps left fast sweepers glued to the centerline. Direct $O(n)$ banded Cholesky solves all wavelengths exactly in a single pass.

---

## 5. Minimum-Time QSS Candidate Selector

Pure minimum-curvature is near-optimal on medium-to-fast sweepers, but on tight 180° hairpins it swings wide to maximize radius at the cost of extra travel distance—and on corners followed by long straights, a slightly later apex sacrifices entry speed for earlier full-throttle exit. `raceline.lua` resolves this by generating up to four feasible candidate trajectories and picking the fastest under a quasi-steady-state (QSS) friction-circle speed planner.

### 5.1 Forward–Backward Friction-Circle Travel-Time Model (`qssTime`)

Given candidate offsets $\alpha$, `M.qssTime` ([raceline.lua](file:///c:/Users/marce/Desktop/temp/Beamngearth/BeamNG.Earth/addons/earth_rally/lua/ge/extensions/earthRally/raceline.lua#L223-L278)) evaluates the 2D points $P_i = S_i + \alpha_i \mathbf{n}_i$, chord lengths $ds_i = \|P_{i+1} - P_i\|_2$, and unsigned Menger curvatures $\kappa_i = |k_i|$ ($\kappa_1 = \kappa_n = 0$), then solves for the squared speed profile $v_i^2$:

1. **Lateral grip ceiling:**
   $$v_i^2 = \begin{cases} \min\!\left(v_{\text{top}}^2,\ \dfrac{a_{\text{lat}}}{\kappa_i}\right) & \kappa_i > 10^{-6} \\[6pt] v_{\text{top}}^2 & \text{otherwise} \end{cases}, \qquad v_1^2 \leftarrow \min(v_1^2,\ v_{\text{entry}}^2) \text{ if } v_{\text{entry}} > 1$$

2. **Friction-circle longitudinal grip reserve:**
   $$g(i, w^2) = \sqrt{\max\!\left(0,\ 1 - \left(\frac{w^2 \kappa_i}{a_{\text{lat}}}\right)^2\right)}$$

3. **Three-pass integration** (Forward $\to$ Backward $\to$ Forward) using segment **midpoint curvature** $k_{\text{mid},i} = \tfrac{1}{2}(\kappa_i + \kappa_{i+1})$ in $g_{\text{mid}}(i, w^2) = \sqrt{\max(0, 1 - (w^2 k_{\text{mid},i} / a_{\text{lat}})^2)}$ (matches `earthRallyDriver.lua` and eliminates the zero-grip plateau on segments flanking sharp hairpin apexes):
   - **Forward pass 1** ($i = 1 \to n-1$):
     $$a_i = a_{\text{acc}} \cdot \max\!\left(0,\ 1 - \frac{v_i^2}{v_{\text{top}}^2}\right) \cdot g_{\text{mid}}(i, v_i^2), \qquad v_{i+1}^2 \leftarrow \min\!\left(v_{i+1}^2,\ v_i^2 + 2\,ds_i\,a_i\right)$$
   - **Backward braking pass** ($i = n-1 \to 1$):
     $$b_i = a_{\text{brk}} \cdot g_{\text{mid}}(i, v_{i+1}^2), \qquad v_i^2 \leftarrow \min\!\left(v_i^2,\ v_{i+1}^2 + 2\,ds_i\,b_i\right)$$
   - **Forward pass 2** ($i = 1 \to n-1$): Repeats the forward pass so any station lowered by the braking pass re-accelerates consistently with its reduced entry speed and freed lateral grip.

4. **Trapezoidal travel time:**
   $$T(\alpha) = \sum_{i=1}^{n-1} \frac{ds_i}{\max\!\left(0.5,\ \tfrac{1}{2}\big(\sqrt{v_i^2} + \sqrt{v_{i+1}^2}\big)\right)}$$

| Parameter | Default (`raceline.lua`) | Custom AI (`rival.lua`) | Units |
|---|---|---|---|
| $a_{\text{lat}}$ (`lat`) | `11.0` (`QSS_LAT`) | $9.81 \times 0.95 \times \text{skill}$ | $\text{m/s}^2$ |
| $a_{\text{brk}}$ (`brk`) | `10.5` (`QSS_BRK`) | $0.90 \, a_{\text{lat}}$ | $\text{m/s}^2$ |
| $a_{\text{acc}}$ (`acc`) | `5.5` (`QSS_ACC`) | $\min(0.65\,a_{\text{lat}},\ 7.5) \cdot t_{\text{cap}}$ | $\text{m/s}^2$ |
| $v_{\text{top}}$ (`top`) | `55.0` (`QSS_TOP`) | `cap or 55.0` | $\text{m/s}$ |

In Custom AI mode ([rival.lua](file:///c:/Users/marce/Desktop/temp/Beamngearth/BeamNG.Earth/addons/earth_rally/lua/ge/extensions/earthRally/rival.lua#L878-L886)), $\text{skill} \in [0.60, 1.00]$ is `customSkill()` and $t_{\text{cap}} = 0.75 + 0.25\,(\text{skill} - 0.60)/0.40$, so the line selector evaluates lap time using the exact same grip and throttle envelope as the vehicle controller.

### 5.2 Candidate Lines, Late-Apex Shift & Hysteresis

When `opts.minTime ~= false` and $n \ge 6$ ([raceline.lua](file:///c:/Users/marce/Desktop/temp/Beamngearth/BeamNG.Earth/addons/earth_rally/lua/ge/extensions/earthRally/raceline.lua#L549-L575)), four candidates are compared:

1. **Pure Minimum-Curvature ($\alpha_{\text{MC}}$):** `solveBoxQP` with $w_{\text{sp}} = 0$ (baseline).
2. **Late-Apex Min-Curvature ($\alpha_{\text{MC}+6}$):** `shiftAlpha` shifting $\alpha_{\text{MC}}$ forward by `M.LATE_APEX_M = 6.0` m.
3. **Shortest-Path Blend ($\alpha_{\text{SP}}$):** `solveBoxQP` with $w_{\text{sp}} = \text{M.SHORTEST\_PATH\_W} = 0.12$.
4. **Late-Apex Shortest-Path Blend ($\alpha_{\text{SP}+6}$):** `shiftAlpha` shifting $\alpha_{\text{SP}}$ forward by `+6.0` m.

`shiftAlpha` ([raceline.lua](file:///c:/Users/marce/Desktop/temp/Beamngearth/BeamNG.Earth/addons/earth_rally/lua/ge/extensions/earthRally/raceline.lua#L281-L296)) leaves pinned stations $i < \text{firstFree}$ untouched and shifts downstream offsets forward by $\Delta_{\text{idx}} = \text{shiftM} / h$ with a 3-station linear ease-in ramp:

$$\text{idx}(i) = \text{clamp}\!\left(i - \frac{\text{shiftM}}{h}\cdot\min\!\left(1,\ \frac{i - \text{firstFree} + 1}{3}\right),\ 1,\ n\right)$$

evaluating $\alpha$ by linear interpolation at $\text{idx}(i)$ and re-clamping to $[\text{lo}_i, \text{hi}_i]$. Sampling at $i - \Delta_{\text{idx}}$ moves each offset feature $\text{shiftM}$ meters further down the road, delaying turn-in and apex while preserving $C^1$ start continuity.

**Hysteresis (`switchMargin = 0.05` s):** A candidate replaces the current best only if $T_{\text{cand}} < T_{\text{best}} - 0.05\text{ s}$ ([raceline.lua](file:///c:/Users/marce/Desktop/temp/Beamngearth/BeamNG.Earth/addons/earth_rally/lua/ge/extensions/earthRally/raceline.lua#L555-L572)). Without this deadband, minor horizon changes on fast sweepers where two candidates differ by a few milliseconds would cause the solver to flip-flop between replans.

### 5.3 `centerlineOnly` Mode (`Racing line: Off`)

When `opts.centerlineOnly == true` ([raceline.lua](file:///c:/Users/marce/Desktop/temp/Beamngearth/BeamNG.Earth/addons/earth_rally/lua/ge/extensions/earthRally/raceline.lua#L537-L578)), the QP and QSS selector are skipped and $\alpha_i = 0$ for all $i$. Custom AI still calls `raceline.solve` in this mode ([rival.lua](file:///c:/Users/marce/Desktop/temp/Beamngearth/BeamNG.Earth/addons/earth_rally/lua/ge/extensions/earthRally/rival.lua#L887)) so that disabling the racing line isolates the lateral optimization effect while retaining the uniform $C^2$ spline, smooth Menger curvature, and accurate road clearances.

---

## 6. Output Geometry, Asymmetric Clearances & Receding-Horizon Integration

### 6.1 Output Waypoints, Clearances & Exact Curvature

For each station $i = 1, \dots, n$ ([raceline.lua](file:///c:/Users/marce/Desktop/temp/Beamngearth/BeamNG.Earth/addons/earth_rally/lua/ge/extensions/earthRally/raceline.lua#L581-L608)):

$$\text{signedOff}_i = \alpha_i + \text{baseOff}_i, \qquad \text{trueOff}_i = |\text{signedOff}_i|$$

$$x_i = S_{x,i} + \alpha_i n_{x,i}, \qquad y_i = S_{y,i} + \alpha_i n_{y,i}, \qquad z_i = \text{groundZ}(x_i, y_i, S_{z,i})$$

$$r_{\text{rem},i} = \min\!\big(r_i,\ \max(0.5\,w_{\text{car}},\ r_i - \text{trueOff}_i)\big)$$

$$r_{L,i} = \max(0,\ r_i + \text{signedOff}_i), \qquad r_{R,i} = \max(0,\ r_i - \text{signedOff}_i)$$

- **Elevation projection (`groundZ`):** Because lateral shifting moves a waypoint off the navgraph centerline onto banked or crowned terrain, `rival.lua` supplies `groundZ` backed by `a.groundHeight(x, y)` ([rival.lua](file:///c:/Users/marce/Desktop/temp/Beamngearth/BeamNG.Earth/addons/earth_rally/lua/ge/extensions/earthRally/rival.lua#L670-L674), [L888](file:///c:/Users/marce/Desktop/temp/Beamngearth/BeamNG.Earth/addons/earth_rally/lua/ge/extensions/earthRally/rival.lua#L888)) to snap $z_i$ onto the true collidable surface.
- **Why asymmetric clearances (`rL`, `rR`) are required:** When the racing line hugs a right-hand apex ($\text{signedOff}_i > 0$), the symmetric clearance $r_{\text{rem},i}$ shrinks to $r_i - \text{trueOff}_i$ (nearly half a car width), even though almost the entire road width ($r_i + \text{signedOff}_i$) is wide-open asphalt to the left. Passing `rL` and `rR` separately to Custom AI (`earthRallyDriver.setPath`, [rival.lua](file:///c:/Users/marce/Desktop/temp/Beamngearth/BeamNG.Earth/addons/earth_rally/lua/ge/extensions/earthRally/rival.lua#L912-L926)) lets obstacle avoidance overtake around the outside of an apex without thinking it is trapped against both road edges.
- **Exact output curvature:** Signed Menger curvature $k_i = -2(\mathbf{a}_i \times \mathbf{b}_i) / (|\mathbf{a}_i||\mathbf{b}_i||\mathbf{c}_i|)$ is recomputed on the final solved $(x_i, y_i)$ coordinates for $i = 2, \dots, n-1$, with $k_1 = k_2$ and $k_n = k_{n-1}$ ([raceline.lua](file:///c:/Users/marce/Desktop/temp/Beamngearth/BeamNG.Earth/addons/earth_rally/lua/ge/extensions/earthRally/raceline.lua#L598-L606)).

### 6.2 How `rival.lua` Calls `raceline.solve`

| Aspect | Custom AI (`customDriver == true`) | Stock AI (`customDriver == false`, `racingLine == true`) |
|---|---|---|
| Call site | [rival.lua](file:///c:/Users/marce/Desktop/temp/Beamngearth/BeamNG.Earth/addons/earth_rally/lua/ge/extensions/earthRally/rival.lua#L859-L890) | [rival.lua](file:///c:/Users/marce/Desktop/temp/Beamngearth/BeamNG.Earth/addons/earth_rally/lua/ge/extensions/earthRally/rival.lua#L956-L1038) |
| `pinStart` | Car's live pose `(pos.x, pos.y)` + backward tangent `pos - 5 * dirVec` | On extension: last two committed stations `(tail, prevTail)`; on fresh solve: `nil` (`carPos` pins $\alpha_1$) |
| `qssProfile` | Skill-matched `{lat, brk, acc, top}` | Omitted (uses `raceline.lua` defaults) |
| `centerlineOnly` | `not racingLine` | `false` (only called when `racingLine == true`) |
| Horizon commit | Entire solved path sent to `earthRallyDriver.setPath` | Receding-horizon buffer `rlCommitted` holding back `M.RL_RESERVE_M = 100` m ([L41](file:///c:/Users/marce/Desktop/temp/Beamngearth/BeamNG.Earth/addons/earth_rally/lua/ge/extensions/earthRally/rival.lua#L41)) |
| Margin control | `lineMargin` (`M.LINE_MARGIN = 0.25` m, live-tunable in `[0.00, 1.50]` m) | Same `lineMargin`; live edits set `rlForceStart = true` ([L1751-L1758](file:///c:/Users/marce/Desktop/temp/Beamngearth/BeamNG.Earth/addons/earth_rally/lua/ge/extensions/earthRally/rival.lua#L1751-L1758)) |

> [!NOTE]
> Stock AI uses a fixed-distance lookahead reserve `M.RL_RESERVE_M = 100` m ([rival.lua](file:///c:/Users/marce/Desktop/temp/Beamngearth/BeamNG.Earth/addons/earth_rally/lua/ge/extensions/earthRally/rival.lua#L41), [L984-L989](file:///c:/Users/marce/Desktop/temp/Beamngearth/BeamNG.Earth/addons/earth_rally/lua/ge/extensions/earthRally/rival.lua#L984-L989), [L1023-L1024](file:///c:/Users/marce/Desktop/temp/Beamngearth/BeamNG.Earth/addons/earth_rally/lua/ge/extensions/earthRally/rival.lua#L1023-L1024)) rather than a fractional commit constant (`RL_COMMIT_FRAC` is not used). Holding back the last 100 m ensures the free far boundary only influences the near line and is re-solved once more road streams in; near the finish (`endS >= track.total - 20`), the full `rl.totalLen` is committed, and if remaining runway drops below `max(180, speed * 5)` m, the reserve shrinks to `35` m so the rival never runs out of path.

---

## 7. Assumptions & Limitations

1. **Small-offset linearization ($k \approx k_0 + k_0^2 \alpha + \alpha''$):** The exact Frenet curvature contains nonlinear $(1 - k_0 \alpha)^{-1}$ and $(\alpha')^2$ denominators. On wide roads with very tight hairpins where $|k_0 \alpha|$ approaches the `0.7` normal-crossing cap, the linearized residual underestimates the true curvature gain of cutting the inside. Recomputing exact Menger curvature on the output points protects downstream speed planners, and the QSS selector (`qssTime`) always scores candidates using exact nonlinear curvature and arc length.
2. **2D planar curvature (ignores banking, camber, and grade):** Both the QP and `qssTime` operate in the horizontal $(X, Y)$ plane. Superelevated (banked) corners, off-camber crests, and steep downhill braking zones do not alter `lat`, `brk`, or `acc` during line selection; elevation is projected onto the terrain only *after* $\alpha^*$ is chosen.
3. **Linearly interpolated corridor half-widths:** `resample` linearly interpolates `r` between raw navgraph nodes and assumes symmetric road widths around the OSM chord. Asymmetric shoulders, localized curb cutouts, or mid-edge lane widenings not represented in OSM node radii are invisible to the corridor bounds.
4. **Finite-horizon truncation (~450 m):** Because `alpha[n]` is free at the end of the streamed window, a tight corner lying just beyond the 450 m horizon cannot influence the exit positioning of a corner near the horizon edge. The `RL_RESERVE_M = 100` m reserve mitigates this for Stock AI, and frequent ~1 Hz replans with `pinStart` continuously re-optimize the upcoming span as new road geometry streams in.
