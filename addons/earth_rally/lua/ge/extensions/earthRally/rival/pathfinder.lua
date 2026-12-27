local M = {}

function M.groundZ(a, x, y, fallback)
  local g = a.groundHeight and a.groundHeight(x, y)
  if type(g) == 'number' and g == g and math.abs(g) < math.huge then return g end
  return fallback
end

-- Returns true if (x, y) is on the collidable terrain block, false if past it ('land'), or nil if unknown/mock.
function M.onTerrain(a, x, y)
  if not (a.groundHeight and x and y) then return nil end
  local _, kind = a.groundHeight(x, y)
  if kind == 'terrain' then return true end
  if kind == 'land' then return false end
  return nil
end

function M.terrainAt(trackMod, track, a, distS)
  local pt = trackMod.pointAt(track, distS)
  local x, y = a.toGame(pt.lat, pt.lon, 0)
  return M.onTerrain(a, x, y)
end

-- Build an undirected adjacency table from BeamNG's single-sided map.nodes.links, keeping drivable
-- forward edges (respecting oneWay / inNode).
local function buildLinks(nodes)
  local adj = {}
  for id, n in pairs(nodes) do
    if n and n.links then
      for other, e in pairs(n.links) do
        if nodes[other] then
          local oneWay = type(e) == 'table' and e.oneWay
          local inNode = type(e) == 'table' and e.inNode or nil
          local driv = type(e) == 'table' and e.drivability or 1
          if driv > 0 then
            if not (oneWay and inNode ~= nil and inNode ~= id) then
              adj[id] = adj[id] or {}
              adj[id][#adj[id] + 1] = other
            end
            if not (oneWay and inNode ~= nil and inNode ~= other) then
              adj[other] = adj[other] or {}
              adj[other][#adj[other] + 1] = id
            end
          end
        end
      end
    end
  end
  return adj
end
M.buildLinks = buildLinks

-- Walk connected, drivable road-graph edges along the GPS route starting from the rival's current edge.
-- Returns rawIds, chain, endS, fullIds (or nil if the rival is off the graph / links are unavailable).
function M.walkGraph(cfg, trackMod, st, a, nodes, mp, s, pos, dx, dy, speed)
  local track, hint = st.track, st.hint
  local n1, n2, roadDist = mp.findClosestRoad(vec3(pos.x, pos.y, pos.z))
  if not (n1 and nodes[n1]) or (roadDist and roadDist > cfg.ROAD_REACH_M) then return nil end
  local adj = buildLinks(nodes)
  if not (adj[n1] or (n2 and adj[n2])) then return nil end

  local function nodeProgress(id, h)
    local n = nodes[id]
    if not n then return nil end
    local lat, lon = a.toGeo(n.pos.x, n.pos.y, n.pos.z or 0)
    if not lat then return nil end
    return trackMod.progress(track, { lat = lat, lon = lon }, h)
  end

  -- Pick the forward endpoint of the current edge so chain[1] is never behind the car.
  local cur, curS, walkHint
  for _, cand in ipairs({ n1, n2 or false }) do
    if cand and nodes[cand] then
      local cs, ci, cd = nodeProgress(cand, hint)
      local n = nodes[cand]
      local ahead = (not dx) or ((n.pos.x - pos.x) * dx + (n.pos.y - pos.y) * dy)
      if cs and cd <= cfg.ROAD_REACH_M and (not dx or ahead >= cfg.NODE_MIN_AHEAD_M or cs >= track.total) then
        if not cur or cs < curS then
          cur, curS, walkHint = cand, cs, ci
        end
      end
    end
  end
  if not cur then
    -- Both endpoints are behind NODE_MIN_AHEAD_M (e.g. very short edge): start from the further-along one.
    for _, cand in ipairs({ n1, n2 or false }) do
      if cand and nodes[cand] then
        local cs, ci, cd = nodeProgress(cand, hint)
        if cs and cd <= cfg.ROAD_REACH_M and (not cur or cs > curS) then
          cur, curS, walkHint = cand, cs, ci
        end
      end
    end
  end
  if not cur then return nil end

  local startEdge = n2 and nodes[n1].links and nodes[n1].links[n2]
  local requirePaved = not (startEdge and startEdge.drivability and startEdge.drivability < cfg.MIN_ROAD_DRIVABILITY)
  local rawIds, chain, seen = { cur }, { string.format('%q', tostring(cur)) }, { [cur] = true }
  local endS = curS
  local maxSteps = 120
  for _ = 1, maxSteps do
    if endS - s >= cfg.CHAIN_SPAN_M or endS >= track.total then break end
    local nbrs = adj[cur]
    if not nbrs then break end
    local bestId, bestS, bestIdx, bestScore
    for _, nxt in ipairs(nbrs) do
      if not seen[nxt] then
        local e = nodes[cur] and nodes[cur].links and nodes[cur].links[nxt]
        local drivOk = (not requirePaved) or (not (e and e.drivability and e.drivability < cfg.MIN_ROAD_DRIVABILITY))
        if drivOk then
          local ns, ni, nd = nodeProgress(nxt, walkHint)
          if ns and nd <= cfg.ROAD_REACH_M and ns > curS + 0.5 then
            -- Prefer staying dead-center on the GPS route; break ties by forward progress.
            local score = nd
            if not bestScore or score < bestScore - 0.5 or (math.abs(score - bestScore) <= 0.5 and ns > bestS) then
              bestId, bestS, bestIdx, bestScore = nxt, ns, ni, score
            end
          end
        end
      end
    end
    if not bestId then break end
    seen[bestId] = true
    rawIds[#rawIds + 1] = bestId
    chain[#chain + 1] = string.format('%q', tostring(bestId))
    cur, curS, walkHint, endS = bestId, bestS, bestIdx, bestS
  end

  local fullIds = {}
  local behindId = (n2 and n1 == cur) and n2 or (n1 ~= cur and n1 or nil)
  if behindId and nodes[behindId] and behindId ~= rawIds[1] then
    local bs = nodeProgress(behindId, hint)
    if bs and bs < curS then fullIds[1] = behindId end
  end
  for i = 1, #rawIds do fullIds[#fullIds + 1] = rawIds[i] end

  -- Drop any prefix nodes too close to (or behind) the car so it can never pass wp[1] before
  -- queueLuaCommand executes and trigger a U-turn.
  local leadM = math.max(cfg.NODE_MIN_AHEAD_M, (speed or 0) * 1.0)
  while #rawIds > 2 do
    local ns = nodeProgress(rawIds[1], hint)
    if ns and ns < s + leadM then
      table.remove(rawIds, 1)
      table.remove(chain, 1)
    else
      break
    end
  end
  if #rawIds < 2 then return nil end
  return rawIds, chain, endS, fullIds
end

-- Ask BeamNG's built-in Dijkstra (map.getPath) for the main-road path from the rival's current forward
-- node to the farthest reachable node along the GPS route (up to CHAIN_SPAN_M). Unlike 1-step greedy
-- walking, Dijkstra never detours into dead-end scenic turnouts or pullouts inside corners.
function M.pathGraph(cfg, trackMod, st, a, nodes, mp, s, pos, dx, dy, speed)
  if not mp.getPath then return nil end
  local track, hint = st.track, st.hint
  local n1, n2, roadDist = mp.findClosestRoad(vec3(pos.x, pos.y, pos.z))
  if not (n1 and nodes[n1]) or (roadDist and roadDist > cfg.ROAD_REACH_M) then return nil end

  local function nodeProgress(id, h)
    local n = nodes[id]
    if not n then return nil end
    local lat, lon = a.toGeo(n.pos.x, n.pos.y, n.pos.z or 0)
    if not lat then return nil end
    return trackMod.progress(track, { lat = lat, lon = lon }, h)
  end

  local startId, startS
  for _, cand in ipairs({ n1, n2 or false }) do
    if cand and nodes[cand] then
      local cs, _, cd = nodeProgress(cand, hint)
      local n = nodes[cand]
      local ahead = (not dx) or ((n.pos.x - pos.x) * dx + (n.pos.y - pos.y) * dy)
      if cs and cd <= cfg.ROAD_REACH_M and (not dx or ahead >= cfg.NODE_MIN_AHEAD_M or cs >= track.total) then
        if not startId or cs < startS then startId, startS = cand, cs end
      end
    end
  end
  if not startId then
    for _, cand in ipairs({ n1, n2 or false }) do
      if cand and nodes[cand] then
        local cs, _, cd = nodeProgress(cand, hint)
        if cs and cd <= cfg.ROAD_REACH_M and (not startId or cs > startS) then startId, startS = cand, cs end
      end
    end
  end
  if not startId then return nil end

  local startEdge = n2 and nodes[n1].links and nodes[n1].links[n2]
  local requirePaved = not (startEdge and startEdge.drivability and startEdge.drivability < cfg.MIN_ROAD_DRIVABILITY)

  local maxAt = math.min(track.total, s + cfg.CHAIN_SPAN_M)
  local minAt = math.min(track.total, s + 60)
  local at = maxAt
  while at >= minAt do
    local target = trackMod.pointAt(track, at)
    local tx, ty = a.toGame(target.lat, target.lon, 0)
    if tx then
      local tz = M.groundZ(a, tx, ty, pos.z)
      local tn1, tn2, tDist = mp.findClosestRoad(vec3(tx, ty, tz))
      if tn1 and (not tDist or tDist <= cfg.ROAD_REACH_M) then
        local wrongWay = false
        local tdx, tdy = trackMod.direction(a, track, math.max(0, at - 5))
        if tn2 and nodes[tn1] and nodes[tn2] then
          local e = nodes[tn1].links and nodes[tn1].links[tn2]
          if e and requirePaved and e.drivability and e.drivability < cfg.MIN_ROAD_DRIVABILITY then
            wrongWay = true
          elseif tdx and e and e.oneWay and e.inNode and nodes[e.inNode] then
            local outId = (e.inNode == tn1) and tn2 or tn1
            local inN, outN = nodes[e.inNode], nodes[outId]
            if inN and outN then
              local edx, edy = trackMod.normalize(outN.pos.x - inN.pos.x, outN.pos.y - inN.pos.y)
              if edx and (edx * tdx + edy * tdy) < -0.3 then wrongWay = true end
            end
          end
        end
        local targetId, bestD
        if not wrongWay then
          for _, cand in ipairs({ tn1, tn2 or false }) do
            local n = cand and nodes[cand]
            if n and cand ~= startId then
              local d = math.sqrt((n.pos.x - tx) ^ 2 + (n.pos.y - ty) ^ 2)
              if not bestD or d < bestD then targetId, bestD = cand, d end
            end
          end
        end
        if targetId then
          local ok, p = pcall(mp.getPath, startId, targetId, 0.5, 1e4)
          if ok and type(p) == 'table' and #p >= 2 then
            local rawIds, chain, valid = {}, {}, true
            local checkHint, prevS, prevDx, prevDy = hint, nil, nil, nil
            for i = 1, #p do
              local id = p[i]
              if not ((type(id) == 'string' or type(id) == 'number') and nodes[id]) then
                valid = false
                break
              end
              if i > 1 and requirePaved then
                local pe = nodes[p[i - 1]].links and nodes[p[i - 1]].links[id]
                if pe and pe.drivability and pe.drivability < cfg.MIN_ROAD_DRIVABILITY then
                  valid = false
                  break
                end
              end
              local ns, ni, nd = nodeProgress(id, checkHint)
              if nd and nd > 50 then
                valid = false
                break
              end
              -- Reject paths that backtrack along the route (wrong carriageway / U-turn detour).
              if prevS and ns and ns < prevS - 8 then
                valid = false
                break
              end
              -- Reject sharp >120 deg zig-zag reversals on straight/gentle stretches (parallel-lane jumps).
              if i > 1 then
                local pA, pB = nodes[p[i - 1]].pos, nodes[id].pos
                local sdx, sdy = trackMod.normalize(pB.x - pA.x, pB.y - pA.y)
                if sdx and prevDx and (sdx * prevDx + sdy * prevDy) < -0.5 then
                  local kAt = ns and trackMod.trackKappaAt(track, ns, 20) or 0
                  if kAt < 0.025 then
                    valid = false
                    break
                  end
                end
                if sdx then prevDx, prevDy = sdx, sdy end
              end
              if ns then prevS = ns end
              if ni then checkHint = ni end
              rawIds[#rawIds + 1] = id
              chain[#chain + 1] = string.format('%q', tostring(id))
            end
            if valid and #rawIds >= 2 then
              local fullIds = {}
              local behindId = (n2 and n1 == startId) and n2 or (n1 ~= startId and n1 or nil)
              if behindId and nodes[behindId] and behindId ~= rawIds[1] then
                local bs = nodeProgress(behindId, hint)
                if bs and startS and bs < startS then fullIds[1] = behindId end
              end
              for i = 1, #rawIds do fullIds[#fullIds + 1] = rawIds[i] end
              local leadM = math.max(cfg.NODE_MIN_AHEAD_M, (speed or 0) * 1.0)
              while #rawIds > 2 do
                local ns = nodeProgress(rawIds[1], hint)
                if ns and ns < s + leadM then
                  table.remove(rawIds, 1)
                  table.remove(chain, 1)
                else
                  break
                end
              end
              local endS = nodeProgress(rawIds[#rawIds], hint) or at
              -- Near the finish, extend ~250 m past the finish node along continuing road edges
              -- so BeamNG's AI blasts straight through the finish line even at 200 km/h instead of braking early.
              if at >= track.total or endS >= track.total - 35 then
                local adj = buildLinks(nodes)
                local seen = {}
                for i = 1, #rawIds do seen[rawIds[i]] = true end
                local cur = rawIds[#rawIds]
                local prevN = nodes[rawIds[#rawIds - 1]]
                local curN = nodes[cur]
                local fdx, fdy = trackMod.normalize(curN.pos.x - prevN.pos.x, curN.pos.y - prevN.pos.y)
                local extra = 0
                for _ = 1, 15 do
                  if extra >= 250 then break end
                  local nbrs = adj[cur]
                  if not nbrs then break end
                  local bestNext, bestDot, bestLen
                  for _, nxt in ipairs(nbrs) do
                    if not seen[nxt] and nodes[nxt] then
                      local nx, ny = nodes[nxt].pos.x - curN.pos.x, nodes[nxt].pos.y - curN.pos.y
                      local len = math.sqrt(nx * nx + ny * ny)
                      if len > 1 then
                        local dot = (nx / len) * fdx + (ny / len) * fdy
                        if dot > 0.3 and (not bestDot or dot > bestDot) then
                          bestNext, bestDot, bestLen = nxt, dot, len
                        end
                      end
                    end
                  end
                  if not bestNext then break end
                  seen[bestNext] = true
                  rawIds[#rawIds + 1] = bestNext
                  fullIds[#fullIds + 1] = bestNext
                  chain[#chain + 1] = string.format('%q', tostring(bestNext))
                  local nxtN = nodes[bestNext]
                  fdx, fdy = trackMod.normalize(nxtN.pos.x - curN.pos.x, nxtN.pos.y - curN.pos.y)
                  cur, curN, extra = bestNext, nxtN, extra + bestLen
                end
                endS = math.max(endS, track.total)
              end
              return rawIds, chain, endS, fullIds
            end
          end
        end
      end
    end
    if at == minAt then break end
    at = math.max(minAt, at - 40)
  end
  return nil
end

function M.sampleGraph(cfg, trackMod, a, nodes, mp, track, s, pos, dx, dy)
  local chain, rawIds, endS = {}, {}, nil
  local seen = {}
  for k = 1, cfg.CHAIN_COUNT do
    local at = math.min(track.total, s + k * cfg.CHAIN_STEP_M)
    local target = trackMod.pointAt(track, at)
    local x, y = a.toGame(target.lat, target.lon, 0)
    if not x then break end
    local n1, n2, roadDist = mp.findClosestRoad(vec3(x, y, M.groundZ(a, x, y, pos.z)))
    if roadDist and roadDist > cfg.ROAD_REACH_M then break end
    local best, bestD, sawBehind = nil, nil, false
    local minAhead = at >= track.total and 0 or cfg.NODE_MIN_AHEAD_M
    for _, name in ipairs({ n1 or false, n2 or false }) do
      local node = name and nodes[name]
      if node then
        local d = math.sqrt((node.pos.x - x) ^ 2 + (node.pos.y - y) ^ 2)
        local ahead = (not dx) or ((node.pos.x - pos.x) * dx + (node.pos.y - pos.y) * dy)
        if #chain == 0 and dx and ahead < minAhead then
          if roadDist or d <= cfg.NODE_REACH_M then sawBehind = true end
        elseif not bestD or d < bestD then
          best, bestD = name, d
        end
      end
    end
    if best and (roadDist or bestD <= cfg.NODE_REACH_M) then
      if not seen[best] then
        seen[best] = true
        rawIds[#rawIds + 1] = best
        chain[#chain + 1] = string.format('%q', tostring(best))
      end
      endS = at
    elseif not sawBehind then
      break
    end
    if at >= track.total then break end
  end
  return rawIds, chain, endS
end

-- Trim passed prefix nodes before sending the heartbeat, so if a mapmgr.mapData reload
-- (_earthRallyMap ~= md) restarts driveUsingPath, wp[1] is never behind the car.
function M.trimChainPrefix(cfg, trackMod, st, a, nodes, s, speed)
  if not (st.lastRawIds and #st.lastRawIds > 2 and nodes) then return end
  local leadM = math.max(cfg.NODE_MIN_AHEAD_M, (speed or 0) * 1.0)
  local trimmed = false
  while #st.lastRawIds > 2 do
    local n = nodes[st.lastRawIds[1]]
    if not n then break end
    local lat, lon = a.toGeo(n.pos.x, n.pos.y, n.pos.z or 0)
    if not lat then break end
    local ns = trackMod.progress(st.track, { lat = lat, lon = lon }, st.hint)
    if ns and ns < s + leadM then
      table.remove(st.lastRawIds, 1)
      trimmed = true
    else
      break
    end
  end
  if trimmed then
    local rebuilt = {}
    for i = 1, #st.lastRawIds do rebuilt[i] = string.format('%q', tostring(st.lastRawIds[i])) end
    st.lastChain = table.concat(rebuilt, ',')
  end
end

return M
