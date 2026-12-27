local M = {}

function M.despawnRivals(ctx)
  local st = ctx.st
  local seen = {}
  for _, r in ipairs(st.rivals) do
    seen[r] = true
    r.despawn()
  end
  if not seen[ctx.rival] then ctx.rival.despawn() end
  st.rivals = {}
end

function M.applyToRivals(ctx, fn)
  local ok, why = fn(ctx.rival)
  if not ok then return false, why end
  for i = 2, #ctx.st.rivals do fn(ctx.st.rivals[i]) end
  return true
end

function M.ordinal(n)
  if n == 1 then return '1st'
  elseif n == 2 then return '2nd'
  elseif n == 3 then return '3rd'
  else return tostring(n) .. 'th' end
end

function M.aggOffset(slot, total)
  if total <= 1 then return 0 end
  return -0.06 + (slot - 1) * (0.12 / (total - 1))
end

function M.spawnPack(ctx, a, v, stage, track, p, withWatch)
  local st = ctx.st
  if not track then
    return false, 'The route geometry is not ready yet. Wait for the GPS route and try again.'
  end
  if withWatch then
    local readyOk, why = ctx.rival.attach(a, v, stage, track)
    if not readyOk then return false, why end
    st.rivals = { ctx.rival }
    if st.rivalCount <= 0 then return true end
    -- Also spawn `st.rivalCount` owned AI rivals alongside the watched car for AI-vs-AI testing.
    local picked = ctx.roster.pick(v, st.rivalCount, st.opponentMode)
    st.raceClass, st.racePlayerPI = picked.playerClass, picked.playerPI
    local n = #picked.specs
    for i = 1, n do
      local inst = ctx.rivalLib.new()
      inst.copySettingsFrom(ctx.rival)
      local spec = picked.specs[i]
      spec.slot = i
      spec.packSize = n
      spec.aggressionOffset = M.aggOffset(i, n)
      spec.driveOffset = i * (ctx.rivalLib.DRIVE_INTERVAL_S / (n + 1))
      local okS, whyS = inst.spawn(a, v, stage, track, p, spec)
      if not okS then
        M.despawnRivals(ctx)
        return false, whyS
      end
      st.rivals[#st.rivals + 1] = inst
    end
    return true
  end
  local count = st.rivalCount > 0 and st.rivalCount or 1
  local picked = ctx.roster.pick(v, count, st.opponentMode)
  st.raceClass, st.racePlayerPI = picked.playerClass, picked.playerPI
  local n = #picked.specs
  for i = 1, n do
    local inst = (i == 1) and ctx.rival or ctx.rivalLib.new()
    if i > 1 then inst.copySettingsFrom(ctx.rival) end
    local spec = picked.specs[i]
    spec.slot = i
    spec.packSize = n
    spec.aggressionOffset = M.aggOffset(i, n)
    spec.driveOffset = (i - 1) * (ctx.rivalLib.DRIVE_INTERVAL_S / n)
    local okS, whyS = inst.spawn(a, v, stage, track, p, spec)
    if not okS then
      M.despawnRivals(ctx)
      return false, whyS
    end
    st.rivals[#st.rivals + 1] = inst
  end
  return true
end

function M.collectNearby(ctx, p)
  local st = ctx.st
  if not st.raceMode then return nil end
  local nearby = {}
  if p and p.lat and p.lon then
    nearby[#nearby + 1] = { id = st.runVehicle, lat = p.lat, lon = p.lon }
  end
  for _, r in ipairs(st.rivals) do
    local rs = r.status()
    if rs.id ~= st.runVehicle and (rs.state == 'racing' or rs.state == 'finished') and rs.geo then
      nearby[#nearby + 1] = { id = rs.id, lat = rs.geo.lat, lon = rs.geo.lon }
    end
  end
  return nearby
end

function M.buildStandings(ctx, playerTime)
  local st = ctx.st
  local listOut = {}
  listOut[#listOut + 1] = {
    name = 'You',
    isPlayer = true,
    finished = playerTime ~= nil,
    finishTime = playerTime,
    gap = 0,
    className = st.raceClass,
    pi = st.racePlayerPI and math.floor(st.racePlayerPI + 0.5) or nil,
  }
  for i, r in ipairs(st.rivals) do
    if not (st.watchMode and r == ctx.rival) then
      local rs = r.status()
      local isLost = rs.state == 'lost'
      listOut[#listOut + 1] = {
        name = rs.label or ('Rival #' .. i),
        isPlayer = false,
        finished = rs.finishTime ~= nil,
        lost = isLost,
        finishTime = rs.finishTime,
        gap = isLost and nil or rs.gap,
        className = rs.className,
        pi = rs.pi and math.floor(rs.pi + 0.5) or nil,
      }
    end
  end
  table.sort(listOut, function(a, b)
    if a.finished ~= b.finished then return a.finished end
    if a.finished and b.finished then return a.finishTime < b.finishTime end
    if a.lost ~= b.lost then return not a.lost end
    return (a.gap or -math.huge) > (b.gap or -math.huge)
  end)
  return listOut
end

function M.raceStatus(ctx)
  local st = ctx.st
  if not st.raceMode and not st.raceResult then return nil end
  local r = ctx.rival.status()
  local activeCount = #st.rivals
  local pos, aheadGap, behindGap = 1, nil, nil
  if st.raceMode and activeCount > 0 then
    for _, inst in ipairs(st.rivals) do
      local rs = inst.status()
      if rs.state ~= 'lost' then
        if rs.finishTime ~= nil or (rs.gap and rs.gap > 0) then
          pos = pos + 1
        end
        if rs.finishTime == nil and rs.gap then
          if rs.gap > 0 then
            if not aheadGap or rs.gap < aheadGap then aheadGap = rs.gap end
          elseif rs.gap < 0 then
            if not behindGap or rs.gap > behindGap then behindGap = rs.gap end
          end
        end
      end
    end
  end
  return { active = st.raceMode, state = r.state, checkpoints = r.checkpoints, gap = r.gap, holding = r.holding,
    speedCap = r.speedCap, finishTime = r.finishTime, delta = st.rivalDelta, result = st.raceResult, note = st.rivalNote,
    count = activeCount, position = pos, total = activeCount + 1, aheadGap = aheadGap, behindGap = behindGap,
    standings = st.standings }
end

function M.formatRaceResult(ctx, splitTime)
  local st = ctx.st
  st.standings = M.buildStandings(ctx, splitTime)
  if #st.rivals <= 1 then
    local rs = ctx.rival.status()
    if rs.finishTime then
      local diff = splitTime - rs.finishTime
      return diff < 0 and string.format('You beat the rival by %.2f s.', -diff)
        or string.format('The rival won by %.2f s.', diff)
    else
      return 'You won: the rival had not finished.'
    end
  else
    local myPos = 1
    for i, row in ipairs(st.standings) do
      if row.isPlayer then myPos = i break end
    end
    if myPos == 1 then
      return string.format('Finished 1st / %d!', #st.standings)
    else
      local leader = st.standings[1]
      local diff = leader and leader.finishTime and (splitTime - leader.finishTime) or nil
      return diff
        and string.format('Finished %s / %d (+%.2f s behind %s).', M.ordinal(myPos), #st.standings, diff, leader.name)
        or string.format('Finished %s / %d.', M.ordinal(myPos), #st.standings)
    end
  end
end

return M
