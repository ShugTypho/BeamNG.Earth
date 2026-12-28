-- Online minimum-curvature racing-line solver over the ~450 m rolling navgraph window.
-- Resamples the navgraph centerline + road half-widths to uniform stations, solves the
-- 1D Frenet minimum-curvature problem (Out-In-Out + S-bend compromise) exactly, as a box-constrained
-- pentadiagonal QP (banded Cholesky + active set), strictly inside each station's drivable road corridor,
-- and outputs 3D waypoints. The far end of the window is free (streamed data ends there, the road doesn't).
-- Iterative SOR from the centerline was dropped: on this 4th-order system it needs O(n^4) sweeps to move
-- long-wavelength (fast-corner) modes, so 200 sweeps left sweepers glued to the centerline.
local M = {}

M.STEP_M = 5.0
M.MAX_STATIONS = 140
M.DEFAULT_CAR_WIDTH = 2.0
M.DEFAULT_MARGIN = 0.25
M.MARGIN_MIN = 0.00
M.MARGIN_MAX = 1.50
M.ITERATIONS = 40      -- max active-set passes (typically converges in 3-8)
M.POLISH_SWEEPS = 20   -- projected Gauss-Seidel sweeps after the exact solve (KKT clean-up)
M.RIDGE = 1e-4         -- tiny Tikhonov term: fixes the heading null-space of a free far end
M.SHORTEST_PATH_W = 0.12 -- shortest-path blend weight for medium hairpin minimum-time candidate
M.HAIRPIN_SP_W = 0.5     -- modest shortest-path blend on medium hairpins (0.045 < |k0| <= 0.09); tighter switchbacks stay outside-in V-line
M.HAIRPIN_K_MIN = 0.045  -- curvature threshold (1/m, R < 22 m) to enable the hairpin shortest-path blend
M.HAIRPIN_K_MAX = 0.09   -- upper curvature cap (1/m, R >= 11 m): tighter switchbacks enter on safe outside instead of hugging inside wall
M.LATE_APEX_M = 6.0      -- late-apex forward shift (m) tested by the QSS lap-time selector
M.QSS_LAT = 11.0         -- quasi-steady-state lateral grip (m/s^2)
M.QSS_BRK = 10.5         -- braking deceleration (m/s^2)
M.QSS_ACC = 5.5          -- exit acceleration (m/s^2)
M.QSS_TOP = 55.0         -- top speed cap (m/s)
M.JUNCTION_SCALE = 0.5
M.JUNCTION_DIST_M = 12.0

local function clamp(x, lo, hi)
  if x < lo then return lo end
  if x > hi then return hi end
  return x
end

local function nodeDegree(node)
  if not (node and node.links) then return 0 end
  local d = 0
  for _ in pairs(node.links) do d = d + 1 end
  return d
end

local function edgeHalfWidth(nodes, idA, idB)
  local a, b = nodes[idA], nodes[idB]
  local e = a and a.links and a.links[idB]
  local rA = a and a.radius or 3.5
  local rB = b and b.radius or 3.5
  if e then
    if e.inNode == idA then
      rA = e.inRadius or rA
      rB = e.outRadius or rB
    else
      rA = e.outRadius or rA
      rB = e.inRadius or rB
    end
  end
  return rA, rB
end

-- Extract raw 3D polyline + half-widths + junction flags from navgraph node IDs.
local function extractCenterline(rawIds, nodes)
  local pts = {}
  local cum = {}
  local total = 0
  for i = 1, #rawIds do
    local id = rawIds[i]
    local n = nodes[id]
    if not (n and n.pos) then return nil end
    local r = n.radius or 3.5
    if i > 1 then
      local rPrev, rCur = edgeHalfWidth(nodes, rawIds[i - 1], id)
      r = math.min(r, rCur)
      if #pts > 0 then pts[#pts].r = math.min(pts[#pts].r, rPrev) end
    end
    local x, y, z = n.pos.x, n.pos.y, n.pos.z or 0
    local junc = nodeDegree(n) >= 3
    if #pts == 0 then
      pts[1] = { x = x, y = y, z = z, r = r, junc = junc }
      cum[1] = 0
    else
      local prev = pts[#pts]
      local seg = math.sqrt((x - prev.x) ^ 2 + (y - prev.y) ^ 2)
      if seg > 0.05 then
        total = total + seg
        pts[#pts + 1] = { x = x, y = y, z = z, r = r, junc = junc }
        cum[#cum + 1] = total
      elseif junc then
        prev.junc = true
        prev.r = math.min(prev.r, r)
      end
    end
  end
  if #pts < 2 or total < 12 then return nil end
  return pts, cum, total
end

-- Natural C2 cubic spline (chord-length parameterized) via unconditionally stable Thomas solve.
-- Eliminates both piecewise-linear chord spikes and Catmull-Rom micro-segment curvature blowups.
local function naturalCubicSpline1d(t, y)
  local m = #t
  local M2 = {}
  for i = 1, m do M2[i] = 0 end
  if m <= 2 then return M2 end
  local a, b, c, d = {}, {}, {}, {}
  b[1], c[1], d[1] = 1, 0, 0
  a[m], b[m], d[m] = 0, 1, 0
  for i = 2, m - 1 do
    local h0 = t[i] - t[i - 1]
    local h1 = t[i + 1] - t[i]
    a[i] = h0
    b[i] = 2 * (h0 + h1)
    c[i] = h1
    d[i] = 6 * ((y[i + 1] - y[i]) / h1 - (y[i] - y[i - 1]) / h0)
  end
  for i = 2, m do
    local w = a[i] / b[i - 1]
    b[i] = b[i] - w * c[i - 1]
    d[i] = d[i] - w * d[i - 1]
  end
  M2[m] = d[m] / b[m]
  for i = m - 1, 1, -1 do
    M2[i] = (d[i] - c[i] * M2[i + 1]) / b[i]
  end
  return M2
end

local function evalCubicSpline(t, y, M2, seg, s)
  local h = t[seg + 1] - t[seg]
  if h < 1e-6 then return y[seg] end
  local dt1 = t[seg + 1] - s
  local dt0 = s - t[seg]
  local h2_6 = (h * h) / 6
  return (M2[seg] * dt1 * dt1 * dt1 + M2[seg + 1] * dt0 * dt0 * dt0) / (6 * h)
    + (y[seg] - M2[seg] * h2_6) * (dt1 / h)
    + (y[seg + 1] - M2[seg + 1] * h2_6) * (dt0 / h)
end

-- Resample polyline to uniform arc-length stations using a chord-length C2 natural cubic spline
-- so uneven OSM chords and short micro-segments never inject artificial curvature peaks.
local function resample(pts, cum, total, stepM, maxStations)
  local n = math.floor(total / stepM + 0.5) + 1
  if n > maxStations then n = maxStations end
  if n < 5 then return nil end
  local h = total / (n - 1)

  local juncS, xs, ys = {}, {}, {}
  for i = 1, #pts do
    xs[i] = pts[i].x
    ys[i] = pts[i].y
    if pts[i].junc then juncS[#juncS + 1] = cum[i] end
  end
  local Mx = naturalCubicSpline1d(cum, xs)
  local My = naturalCubicSpline1d(cum, ys)

  local st = {}
  local seg = 1
  for k = 1, n do
    local s = (k == n) and total or (k - 1) * h
    while seg < #cum - 1 and cum[seg + 1] < s do seg = seg + 1 end
    local span = cum[seg + 1] - cum[seg]
    local t = span > 1e-6 and clamp((s - cum[seg]) / span, 0, 1) or 0
    local a, b = pts[seg], pts[seg + 1]
    local linX = a.x + t * (b.x - a.x)
    local linY = a.y + t * (b.y - a.y)
    local sx = evalCubicSpline(cum, xs, Mx, seg, s)
    local sy = evalCubicSpline(cum, ys, My, seg, s)
    local nearJunc = false
    for j = 1, #juncS do
      if math.abs(s - juncS[j]) <= M.JUNCTION_DIST_M then
        nearJunc = true
        break
      end
    end
    st[k] = {
      s = s,
      x = sx,
      y = sy,
      linX = linX,
      linY = linY,
      z = a.z + t * (b.z - a.z),
      r = a.r + t * (b.r - a.r),
      nearJunc = nearJunc,
    }
  end
  return st, h
end

-- Normal equations A*alpha = b (A symmetric pentadiagonal: diag d0, 1st/2nd super-diagonals d1/d2) of
-- min sum_{j=2..n-1} r_j^2 + ridge*|alpha|^2 + sum w_j * shortestPath_j(alpha),
-- r_j = h^2*k0_j + alpha_{j-1} + c_j*alpha_j + alpha_{j+1}. alpha_n only enters r_{n-1}: free far end.
-- `hpW` adds a local shortest-path weight ONLY on tight hairpin stations (|k0[j]| > hpK) so hairpins
-- hug the inside apex while sweepers and 90-deg corners in the same 450 m window stay pure min-curvature.
local function assemble(k0, c, h2, n, ridge, spW, hpW, hpK)
  local d0, d1, d2, b = {}, {}, {}, {}
  for i = 1, n do d0[i], d1[i], d2[i], b[i] = ridge, 0, 0, 0 end
  for j = 2, n - 1 do
    local cj, kj = c[j], h2 * k0[j]
    -- row coefficients (1, cj, 1) on (j-1, j, j+1), constant kj
    d0[j - 1] = d0[j - 1] + 1
    d0[j] = d0[j] + cj * cj
    d0[j + 1] = d0[j + 1] + 1
    d1[j - 1] = d1[j - 1] + cj
    d1[j] = d1[j] + cj
    d2[j - 1] = d2[j - 1] + 1
    b[j - 1] = b[j - 1] - kj
    b[j] = b[j] - cj * kj
    b[j + 1] = b[j + 1] - kj
  end
  local baseW = spW or 0
  local extraW = hpW or 0
  local kMin = hpK or M.HAIRPIN_K_MIN
  if baseW > 0 or extraW > 0 then
    local w = {}
    for j = 1, n do
      local ak = math.abs(k0[j])
      w[j] = baseW + ((extraW > 0 and ak > kMin and ak <= M.HAIRPIN_K_MAX) and extraW or 0)
    end
    for j = 1, n - 1 do
      local wj = 0.5 * (w[j] + w[j + 1])
      if wj > 0 then
        d0[j] = d0[j] + wj
        d0[j + 1] = d0[j + 1] + wj
        d1[j] = d1[j] - wj
      end
    end
    for j = 2, n - 1 do
      if w[j] > 0 then
        b[j] = b[j] + w[j] * h2 * k0[j]
      end
    end
  end
  return d0, d1, d2, b
end

-- Forward-backward friction-circle travel-time estimator (seconds) for candidate offset vector `alpha`.
-- Matches BeamNG's ForwBack speed planner: v_max = sqrt(lat / |k|), friction-circle accel & braking.
function M.qssTime(st, nx, ny, alpha, entrySpeed, prof)
  local n = #st
  if n < 3 then return math.huge end
  local lat = (prof and prof.lat) or M.QSS_LAT
  local brk = (prof and prof.brk) or M.QSS_BRK
  local acc = (prof and prof.acc) or M.QSS_ACC
  local top = (prof and prof.top) or M.QSS_TOP
  local top2 = top * top

  local px, py, ds, kap, v2 = {}, {}, {}, {}, {}
  for i = 1, n do
    local a = alpha[i] or 0
    px[i] = st[i].x + a * nx[i]
    py[i] = st[i].y + a * ny[i]
  end
  for i = 1, n - 1 do
    local dx, dy = px[i + 1] - px[i], py[i + 1] - py[i]
    ds[i] = math.sqrt(dx * dx + dy * dy)
  end
  kap[1], kap[n] = 0, 0
  v2[1], v2[n] = top2, top2
  for i = 2, n - 1 do
    local ax, ay = px[i] - px[i - 1], py[i] - py[i - 1]
    local bx, by = px[i + 1] - px[i], py[i + 1] - py[i]
    local cx, cy = px[i + 1] - px[i - 1], py[i + 1] - py[i - 1]
    local den = math.sqrt((ax * ax + ay * ay) * (bx * bx + by * by) * (cx * cx + cy * cy))
    local k = den > 1e-9 and math.abs(2.0 * (ax * by - ay * bx) / den) or 0
    kap[i] = k
    v2[i] = k > 1e-6 and math.min(top2, lat / k) or top2
  end
  if entrySpeed and entrySpeed > 1 then
    v2[1] = math.min(v2[1], entrySpeed * entrySpeed)
  end
  -- Segment midpoint curvature matches earthRallyDriver.lua and avoids a zero-grip plateau around sharp apexes.
  local function gripLeftMid(i, w2)
    local kMid = 0.5 * (kap[i] + kap[i + 1])
    local u = w2 * kMid / lat
    return math.sqrt(math.max(0, 1 - u * u))
  end
  for i = 1, n - 1 do
    local a = acc * math.max(0, 1 - v2[i] / top2) * gripLeftMid(i, v2[i])
    v2[i + 1] = math.min(v2[i + 1], v2[i] + 2 * ds[i] * a)
  end
  for i = n - 1, 1, -1 do
    local b = brk * gripLeftMid(i, v2[i + 1])
    v2[i] = math.min(v2[i], v2[i + 1] + 2 * ds[i] * b)
  end
  for i = 1, n - 1 do
    local a = acc * math.max(0, 1 - v2[i] / top2) * gripLeftMid(i, v2[i])
    v2[i + 1] = math.min(v2[i + 1], v2[i] + 2 * ds[i] * a)
  end
  local t = 0
  for i = 1, n - 1 do
    local vAvg = 0.5 * (math.sqrt(v2[i]) + math.sqrt(v2[i + 1]))
    t = t + ds[i] / math.max(0.5, vAvg)
  end
  return t
end

-- Shift lateral offset profile forward by `shiftM` (late apex) while preserving C1 pinned start stations.
local function shiftAlpha(alpha, h, shiftM, lo, hi, firstFree)
  local n = #alpha
  local out = {}
  for i = 1, firstFree - 1 do out[i] = alpha[i] end
  local sh = shiftM / h
  for i = firstFree, n do
    local ease = math.min(1, (i - firstFree + 1) / 3)
    local idx = clamp(i - sh * ease, 1, n)
    local ia = math.floor(idx)
    local ib = math.min(n, ia + 1)
    local frac = idx - ia
    local v = alpha[ia] + frac * (alpha[ib] - alpha[ia])
    out[i] = clamp(v, lo[i], hi[i])
  end
  return out
end

local function bandMul(d0, d1, d2, x, i, n)
  local v = d0[i] * x[i]
  if i > 1 then v = v + d1[i - 1] * x[i - 1] end
  if i > 2 then v = v + d2[i - 2] * x[i - 2] end
  if i < n then v = v + d1[i] * x[i + 1] end
  if i < n - 1 then v = v + d2[i] * x[i + 2] end
  return v
end

-- Solve A*x = b with x[i] = val[i] for fixed[i], via banded (bandwidth 2) Cholesky. O(n).
local function bandSolve(d0, d1, d2, b, fixed, val, n)
  local a0, a1, a2, r = {}, {}, {}, {}
  for i = 1, n do
    if fixed[i] then
      a0[i], a1[i], a2[i], r[i] = 1, 0, 0, val[i]
    else
      local ri = b[i]
      if i > 1 and fixed[i - 1] then ri = ri - d1[i - 1] * val[i - 1] end
      if i > 2 and fixed[i - 2] then ri = ri - d2[i - 2] * val[i - 2] end
      if i < n and fixed[i + 1] then ri = ri - d1[i] * val[i + 1] end
      if i < n - 1 and fixed[i + 2] then ri = ri - d2[i] * val[i + 2] end
      a0[i] = d0[i]
      a1[i] = (i < n and not fixed[i + 1]) and d1[i] or 0
      a2[i] = (i < n - 1 and not fixed[i + 2]) and d2[i] or 0
      r[i] = ri
    end
  end
  local L0, L1, L2 = {}, {}, {}
  for i = 1, n do
    local l2 = (i > 2) and a2[i - 2] / L0[i - 2] or 0
    local l1 = 0
    if i > 1 then
      local t = a1[i - 1]
      if i > 2 then t = t - l2 * L1[i - 1] end
      l1 = t / L0[i - 1]
    end
    local dd = a0[i] - l1 * l1 - l2 * l2
    if not (dd > 1e-12) then return nil end
    L0[i], L1[i], L2[i] = math.sqrt(dd), l1, l2
  end
  local y = {}
  for i = 1, n do
    local t = r[i]
    if i > 1 then t = t - L1[i] * y[i - 1] end
    if i > 2 then t = t - L2[i] * y[i - 2] end
    y[i] = t / L0[i]
  end
  local x = {}
  for i = n, 1, -1 do
    local t = y[i]
    if i < n then t = t - L1[i + 1] * x[i + 1] end
    if i < n - 1 then t = t - L2[i + 2] * x[i + 2] end
    x[i] = t / L0[i]
  end
  return x
end

-- Box-constrained QP min 1/2 x'Ax - b'x, lo <= x <= hi, x[i] fixed for i < firstFree.
-- Primal active set on top of the exact banded solve, then a few projected Gauss-Seidel sweeps.
local function solveBoxQP(d0, d1, d2, b, lo, hi, x, firstFree, n, maxPasses, polish)
  local fixed, val = {}, {}
  for i = 1, n do
    fixed[i] = i < firstFree
    val[i] = x[i]
  end
  local solved = false
  for _ = 1, maxPasses do
    local y = bandSolve(d0, d1, d2, b, fixed, val, n)
    if not y then break end
    local changed = false
    for i = firstFree, n do
      if not fixed[i] then
        if y[i] > hi[i] + 1e-6 then
          fixed[i], val[i], changed = true, hi[i], true
        elseif y[i] < lo[i] - 1e-6 then
          fixed[i], val[i], changed = true, lo[i], true
        end
      end
    end
    for i = 1, n do x[i] = clamp(y[i], lo[i], hi[i]) end
    if not changed then
      -- KKT check on bound-active stations: release those whose gradient points into the box.
      for i = firstFree, n do
        if fixed[i] and hi[i] - lo[i] > 1e-9 then
          local g = bandMul(d0, d1, d2, x, i, n) - b[i]
          if (val[i] >= hi[i] and g > 1e-9) or (val[i] <= lo[i] and g < -1e-9) then
            fixed[i], changed = false, true
          end
        end
      end
      if not changed then
        solved = true
        break
      end
    end
  end
  local sweeps = solved and polish or math.max(polish, 400)
  for _ = 1, sweeps do
    for i = firstFree, n do
      local g = bandMul(d0, d1, d2, x, i, n) - b[i]
      x[i] = clamp(x[i] - g / d0[i], lo[i], hi[i])
    end
  end
  for i = firstFree, n do
    if x[i] ~= x[i] then return false end
  end
  return true
end

-- Solve a smooth Out-In-Out minimum-curvature racing line along `rawIds`.
-- Returns { points = { {x, y, z, r, alpha, s}, ... }, totalLen, maxOffset } or nil.
function M.solve(rawIds, nodes, carPos, opts)
  if not (rawIds and nodes and #rawIds >= 2) then return nil end
  opts = opts or {}
  local stepM = opts.stepM or M.STEP_M
  local carWidth = opts.carWidth or M.DEFAULT_CAR_WIDTH
  local margin = clamp(opts.safetyMargin or M.DEFAULT_MARGIN, M.MARGIN_MIN, M.MARGIN_MAX)
  local iterations = opts.iterations or M.ITERATIONS
  local juncScale = opts.junctionScale or M.JUNCTION_SCALE
  local groundZ = opts.groundZ

  local pts, cum, total = extractCenterline(rawIds, nodes)
  if not pts then return nil end
  local st, h = resample(pts, cum, total, stepM, opts.maxStations or M.MAX_STATIONS)
  if not st then return nil end

  local n = #st
  -- Trim stations before the anchor point (opts.pinStart when extending a committed racing line,
  -- or carPos on a fresh solve) so st[1] sits right at the start of the active/appended span.
  local pin = opts.pinStart
  local anchorX = (pin and pin.x) or (carPos and carPos.x)
  local anchorY = (pin and pin.y) or (carPos and carPos.y)
  if anchorX and anchorY then
    local bestI, bestD2 = 1, math.huge
    local searchLim = pin and n or math.min(n - 4, math.max(1, math.floor(80 / h)))
    for i = 1, searchLim do
      local dx, dy = st[i].x - anchorX, st[i].y - anchorY
      local d2 = dx * dx + dy * dy
      if d2 < bestD2 then bestD2, bestI = d2, i end
    end
    -- When extending from a committed tail, abort if fewer than 5 stations remain ahead of the tail
    -- (prevents clamping bestI behind the tail and creating a backward dogleg).
    if pin and bestI > n - 4 then return nil end
    if bestI > 1 then
      local trimmed = {}
      local s0 = st[bestI].s
      for i = bestI, n do
        local row = st[i]
        row.s = row.s - s0
        trimmed[#trimmed + 1] = row
      end
      st = trimmed
      n = #st
      if n < 5 then return nil end
    end
  end

  local nx, ny, k0, loBound, hiBound, baseOffArr = {}, {}, {}, {}, {}, {}
  for i = 1, n do
    local p0 = st[math.max(1, i - 1)]
    local p1 = st[math.min(n, i + 1)]
    local dx, dy = p1.x - p0.x, p1.y - p0.y
    local len = math.sqrt(dx * dx + dy * dy)
    if len > 1e-6 then
      -- Rightward unit normal (X = east, Y = north)
      nx[i], ny[i] = dy / len, -dx / len
    else
      nx[i], ny[i] = 1, 0
    end

    if i > 1 and i < n then
      local ax, ay = st[i].x - st[i - 1].x, st[i].y - st[i - 1].y
      local bx, by = st[i + 1].x - st[i].x, st[i + 1].y - st[i].y
      local cx, cy = st[i + 1].x - st[i - 1].x, st[i + 1].y - st[i - 1].y
      local cross = ax * by - ay * bx
      local den = math.sqrt((ax * ax + ay * ay) * (bx * bx + by * by) * (cx * cx + cy * cy))
      -- Positive curvature = right turn (matches rightward normal)
      k0[i] = den > 1e-6 and (-2.0 * cross / den) or 0
    else
      k0[i] = 0
    end

    -- Asymmetric corridor bounds relative to the true OSM polyline chord: keeps the final point
    -- within +/- halfCorr of the physical road centerline without wasting outside/inside room.
    local halfCorr = math.max(0, st[i].r - 0.5 * carWidth - margin)
    if st[i].nearJunc then halfCorr = halfCorr * juncScale end
    -- On tight turns, the rear inner wheel off-tracks inward by ~L^2*|k0|/2 (~0.34 m at R=10 m)
    -- and tight hairpins often have apex barriers; shrink ONLY the inside bound on sharp curves
    -- (0 extra on sweepers and gentle bends with R > 25 m).
    local absK = math.abs(k0[i])
    local offTrack = math.min(0.8, 3.38 * absK)
    local hairpinPad = absK > 0.04 and math.min(0.8, (absK - 0.04) * 10.0) or 0.0
    local inHalfCorr = math.max(0, halfCorr - offTrack - hairpinPad)
    -- On ultra-tight switchbacks (R < 16.7 m), OSM width often extends into the outer stone wall/shoulder:
    -- pad and cap the outside bound too so the V-line enters on the safe outside without hitting outer barriers.
    local outPad = absK > 0.06 and math.min(1.0, (absK - 0.06) * 12.0) or 0.0
    local outHalfCorr = math.max(0, math.min(halfCorr - outPad, absK > 0.08 and 1.8 or halfCorr))
    local leftCorr = k0[i] < 0 and inHalfCorr or outHalfCorr
    local rightCorr = k0[i] > 0 and inHalfCorr or outHalfCorr
    -- Cap offset below 0.7 / |k0| so adjacent shifted normals can never cross on sharp kinks.
    local curvCap = 0.7 / math.max(absK, 1e-4)
    local baseOff = (st[i].x - st[i].linX) * nx[i] + (st[i].y - st[i].linY) * ny[i]
    local lo = math.max(-curvCap, -leftCorr - baseOff)
    local hi = math.min(curvCap, rightCorr - baseOff)
    if lo > hi then
      local mid = 0.5 * (lo + hi)
      lo, hi = mid, mid
    end
    loBound[i], hiBound[i], baseOffArr[i] = lo, hi, baseOff
  end

  local alpha = {}
  local c = {}
  local h2 = h * h
  for i = 1, n do
    alpha[i] = clamp(0, loBound[i], hiBound[i])
    c[i] = h2 * k0[i] * k0[i] - 2.0
  end

  -- Pin start boundary: when extending a committed racing line (opts.pinStart), lock both alpha[1]
  -- (position) and alpha[2] (tangent) for C1 seam continuity; otherwise pin alpha[1] to carPos.
  local firstFree = 2
  if pin and pin.x and pin.y then
    local dStart = math.sqrt((pin.x - st[1].x) ^ 2 + (pin.y - st[1].y) ^ 2)
    if dStart <= h * 2.0 then
      local lat1 = (pin.x - st[1].x) * nx[1] + (pin.y - st[1].y) * ny[1]
      alpha[1] = clamp(lat1, loBound[1], hiBound[1])
      if pin.prevX and pin.prevY then
        local tx, ty = pin.x - pin.prevX, pin.y - pin.prevY
        local tl = math.sqrt(tx * tx + ty * ty)
        if tl > 1e-4 then
          local ex, ey = pin.x + (tx / tl) * h, pin.y + (ty / tl) * h
          local lat2 = (ex - st[2].x) * nx[2] + (ey - st[2].y) * ny[2]
          alpha[2] = clamp(lat2, loBound[2], hiBound[2])
          firstFree = 3
        end
      end
    end
  elseif carPos and carPos.x and carPos.y then
    local dStart = math.sqrt((carPos.x - st[1].x) ^ 2 + (carPos.y - st[1].y) ^ 2)
    if dStart <= h * 1.5 then
      local lat = (carPos.x - st[1].x) * nx[1] + (carPos.y - st[1].y) * ny[1]
      alpha[1] = clamp(lat, loBound[1], hiBound[1])
    end
  end

  -- Exact box-constrained minimum-curvature solve of
  -- min sum (k0[j] + k0[j]^2 * alpha[j] + (alpha[j-1] - 2*alpha[j] + alpha[j+1]) / h^2)^2, far end free.
  -- When opts.centerlineOnly is true, skip lateral shifting (keeps smooth C2 centerline for Custom AI A/B).
  if not opts.centerlineOnly then
    local ridge = opts.ridge or M.RIDGE
    local polish = opts.polishSweeps or M.POLISH_SWEEPS
    local initPin = {}
    for i = 1, n do initPin[i] = alpha[i] end

    local d0, d1, d2, bvec = assemble(k0, c, h2, n, ridge, 0, M.HAIRPIN_SP_W, M.HAIRPIN_K_MIN)
    if not solveBoxQP(d0, d1, d2, bvec, loBound, hiBound, alpha, firstFree, n, iterations, polish) then
      return nil
    end

    -- Minimum-time selector: compare min-curvature (+ local tight-hairpin inside-apex) against
    -- shortest-path blend and late-apex forward shifts via QSS friction-circle time.
    -- Require a 0.05 s margin to switch away from the base line so sweepers never jump between replans.
    if opts.minTime ~= false and n >= 6 then
      local entryV = opts.entrySpeed
      local prof = opts.qssProfile
      local bestAlpha = alpha
      local bestT = M.qssTime(st, nx, ny, alpha, entryV, prof)
      local switchMargin = 0.05
      local mcLate = shiftAlpha(alpha, h, M.LATE_APEX_M, loBound, hiBound, firstFree)
      local tLate = M.qssTime(st, nx, ny, mcLate, entryV, prof)
      if tLate < bestT - switchMargin then
        bestT, bestAlpha = tLate, mcLate
      end
      local alphaSP = {}
      for i = 1, n do alphaSP[i] = initPin[i] end
      local s0, s1, s2, sb = assemble(k0, c, h2, n, ridge, M.SHORTEST_PATH_W, M.HAIRPIN_SP_W, M.HAIRPIN_K_MIN)
      if solveBoxQP(s0, s1, s2, sb, loBound, hiBound, alphaSP, firstFree, n, iterations, polish) then
        local tSP = M.qssTime(st, nx, ny, alphaSP, entryV, prof)
        if tSP < bestT - switchMargin then
          bestT, bestAlpha = tSP, alphaSP
        end
        local spLate = shiftAlpha(alphaSP, h, M.LATE_APEX_M, loBound, hiBound, firstFree)
        local tSPLate = M.qssTime(st, nx, ny, spLate, entryV, prof)
        if tSPLate < bestT - switchMargin then
          bestT, bestAlpha = tSPLate, spLate
        end
      end
      alpha = bestAlpha
    end
  else
    for i = 1, n do alpha[i] = 0 end
  end

  local out = {}
  local maxOff = 0
  local halfCar = 0.5 * carWidth
  for i = 1, n do
    local a = alpha[i]
    local signedOff = a + baseOffArr[i] -- rightward offset from raw OSM centerline
    local trueOff = math.abs(signedOff)
    if trueOff > maxOff then maxOff = trueOff end
    local x = st[i].x + a * nx[i]
    local y = st[i].y + a * ny[i]
    local z = groundZ and groundZ(x, y, st[i].z) or st[i].z
    -- Remaining symmetric road margin around the shifted point (for stock mapData) + asymmetric rL/rR
    -- (for Custom AI obstacle avoidance so apexing never hides the open asphalt on the outside).
    local rem = math.min(st[i].r, math.max(halfCar, st[i].r - trueOff))
    local rL = math.max(0, st[i].r + signedOff)
    local rR = math.max(0, st[i].r - signedOff)
    out[i] = { x = x, y = y, z = z, r = rem, rL = rL, rR = rR, alpha = a, s = st[i].s, k = 0 }
  end
  -- Compute exact signed Menger curvature (positive = right turn) on the solved output points.
  for i = 2, n - 1 do
    local ax, ay = out[i].x - out[i - 1].x, out[i].y - out[i - 1].y
    local bx, by = out[i + 1].x - out[i].x, out[i + 1].y - out[i].y
    local cx, cy = out[i + 1].x - out[i - 1].x, out[i + 1].y - out[i - 1].y
    local den = math.sqrt((ax * ax + ay * ay) * (bx * bx + by * by) * (cx * cx + cy * cy))
    out[i].k = den > 1e-6 and (-2.0 * (ax * by - ay * bx) / den) or 0
  end
  if n >= 3 then
    out[1].k = out[2].k
    out[n].k = out[n - 1].k
  end

  return { points = out, totalLen = st[n].s, maxOffset = maxOff, stepM = h }
end

-- Resample any 3D centerline polyline (`pts[i] = { x, y, z, r?, junc?, drv? }`, cumulative arc length `cum`,
-- total length `total`) onto uniform C2 natural-cubic-spline stations with signed Menger curvature `k`
-- (positive = right turn, negative = left turn). Shared by pacenotes so road-geometry calls use the exact
-- same spline and curvature math as the racing-line solver without running the QP lateral shift.
function M.resampleCenterline(pts, cum, total, opts)
  if not (pts and cum and #pts >= 2 and total and total >= 12) then return nil end
  opts = opts or {}
  local stepM = opts.stepM or M.STEP_M
  local maxStations = opts.maxStations or math.max(M.MAX_STATIONS, math.floor(total / stepM + 0.5) + 1)
  local st, h = resample(pts, cum, total, stepM, maxStations)
  if not st then return nil end
  local n = #st
  for i = 1, n do st[i].k = 0 end
  for i = 2, n - 1 do
    local ax, ay = st[i].x - st[i - 1].x, st[i].y - st[i - 1].y
    local bx, by = st[i + 1].x - st[i].x, st[i + 1].y - st[i].y
    local cx, cy = st[i + 1].x - st[i - 1].x, st[i + 1].y - st[i - 1].y
    local den = math.sqrt((ax * ax + ay * ay) * (bx * bx + by * by) * (cx * cx + cy * cy))
    st[i].k = den > 1e-6 and (-2.0 * (ax * by - ay * bx) / den) or 0
  end
  if n >= 3 then
    st[1].k = st[2].k
    st[n].k = st[n - 1].k
  end
  return { points = st, totalLen = total, stepM = h }
end

return M
