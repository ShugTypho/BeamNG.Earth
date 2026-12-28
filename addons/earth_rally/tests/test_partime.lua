-- Unit tests for Earth Rally centerline par-time estimator (parTime.lua).
local dir = (arg and arg[0] or ''):match('^(.*[/\\])') or ''
package.path = dir .. '../lua/ge/extensions/?.lua;' .. package.path

local parTime = require('earthRally/parTime')
local trackMod = require('earthRally/rival/track')
local raceline = require('earthRally/raceline')

local passed, failed = 0, 0
local function check(cond, msg)
  if cond then
    passed = passed + 1
  else
    failed = failed + 1
    print('FAIL: ' .. tostring(msg))
  end
end

-- Helper: straight geodetic track of length `lenM` heading north
local function straightTrack(lenM)
  local pts = {
    { lat = 47.0000, lon = 11.0000 },
    { lat = 47.0000 + (lenM / 111195.0), lon = 11.0000 },
  }
  return trackMod.track(pts)
end

-- 1. PI / class ladder ordering: D slower than B slower than S slower than X
do
  local pD = parTime.profileForVehicle('D', 30)
  local pB = parTime.profileForVehicle('B', 60)
  local pS = parTime.profileForVehicle('S', 92)
  local pX = parTime.profileForVehicle('X', 110)
  check(pD.lat < pB.lat and pB.lat < pS.lat and pS.lat < pX.lat, 'lateral grip increases with class D < B < S < X')
  check(pD.acc < pB.acc and pB.acc < pS.acc and pS.acc < pX.acc, 'accel increases with class D < B < S < X')
  check(pD.top < pB.top and pB.top < pS.top and pS.top < pX.top, 'top speed increases with class D < B < S < X')
  local pMid = parTime.profileForVehicle(nil, 68)
  check(pMid.className == 'A' and pMid.lat > pB.lat and pMid.lat < pS.lat, 'numeric PI interpolates smoothly between anchors')
end

-- 2. Flat 1000 m straight: standing start, higher class faster, Gold < Silver < Bronze
do
  local tr = straightTrack(1000)
  local eD = parTime.estimate(tr, nil, { className = 'D', pi = 30 })
  local eB = parTime.estimate(tr, nil, { className = 'B', pi = 60 })
  local eS = parTime.estimate(tr, nil, { className = 'S', pi = 92 })
  check(eD and eB and eS, 'estimates produced for D, B, S on 1 km straight')
  check(eS.gold < eB.gold and eB.gold < eD.gold, 'faster car class produces faster gold time')
  check(eB.rawTime < eB.gold and eB.gold < eB.silver and eB.silver < eB.bronze, 'raw < gold < silver < bronze')
  check(eB.gold > 20 and eB.gold < 40, '1 km standing-start B-class gold time is realistic (got ' .. string.format('%.1f', eB.gold) .. 's)')
end

-- 3. Uphill vs flat vs downhill grade effect from DEM elev
do
  local tr = straightTrack(1000)
  local elevFlat = { { 0, 500 }, { 1000, 500 } }
  local elevUp = { { 0, 500 }, { 1000, 620 } }   -- +12% climb
  local elevDown = { { 0, 620 }, { 1000, 500 } } -- -12% descent
  local eFlat = parTime.estimate(tr, elevFlat, { className = 'C', pi = 45 })
  local eUp = parTime.estimate(tr, elevUp, { className = 'C', pi = 45 })
  local eDown = parTime.estimate(tr, elevDown, { className = 'C', pi = 45 })
  check(eUp.gold > eFlat.gold, 'uphill climb is slower than flat (' .. string.format('%.1f vs %.1f', eUp.gold, eFlat.gold) .. 's)')
  check(eDown.gold < eFlat.gold, 'downhill straight is faster than flat (' .. string.format('%.1f vs %.1f', eDown.gold, eFlat.gold) .. 's)')
end

-- 4. Curvature slows cornering vs straight of same length
do
  local pts, cum = {}, {}
  local x, y, hdg, s = 0, 0, 0, 0
  local function push() pts[#pts + 1] = { x = x, y = y, z = 0, r = 3.5 }; cum[#cum + 1] = s end
  push()
  for _ = 1, 40 do x = x + math.sin(hdg) * 5; y = y + math.cos(hdg) * 5; s = s + 5; push() end
  -- Tight 180 deg hairpin R = 15 m
  local arcLen = 15 * math.pi
  local steps = math.floor(arcLen / 5 + 0.5)
  local ds = arcLen / steps
  local dH = math.pi / steps
  for _ = 1, steps do hdg = hdg + 0.5 * dH; x = x + math.sin(hdg) * ds; y = y + math.cos(hdg) * ds; hdg = hdg + 0.5 * dH; s = s + ds; push() end
  for _ = 1, 40 do x = x + math.sin(hdg) * 5; y = y + math.cos(hdg) * 5; s = s + 5; push() end

  local resCurve = raceline.resampleCenterline(pts, cum, s, { stepM = 5.0 })
  local resStraight = raceline.resampleCenterline(
    { { x = 0, y = 0, z = 0, r = 3.5 }, { x = 0, y = s, z = 0, r = 3.5 } },
    { 0, s }, s, { stepM = 5.0 }
  )
  local prof = parTime.profileForVehicle('B', 60)
  local tCurve = parTime.integrate(resCurve, prof, { entrySpeed = 0 })
  local tStraight = parTime.integrate(resStraight, prof, { entrySpeed = 0 })
  check(tCurve.gold > tStraight.gold + 3.0, 'hairpin route is significantly slower than equal-length straight')
end

-- 5. Checkpoint gold splits & medal classification
do
  local tr = straightTrack(1000)
  local cps = {
    trackMod.pointAt(tr, 500),
    trackMod.pointAt(tr, 1000),
  }
  local est = parTime.estimate(tr, nil, { className = 'B', pi = 60, checkpoints = cps })
  check(est.goldSplits and #est.goldSplits == 2, 'computed 2 gold checkpoint splits')
  check(est.goldSplits[1] > 0 and est.goldSplits[1] < est.goldSplits[2], 'split 1 < split 2')
  check(math.abs(est.goldSplits[2] - est.gold) < 0.05, 'final split matches total gold time')

  check(parTime.medalForTime(est, est.gold - 0.1) == 'Gold', 'under gold earns Gold')
  check(parTime.medalForTime(est, est.silver - 0.1) == 'Silver', 'under silver earns Silver')
  check(parTime.medalForTime(est, est.bronze - 0.1) == 'Bronze', 'under bronze earns Bronze')
  check(parTime.medalForTime(est, est.bronze + 5.0) == nil, 'over bronze earns nil')
end

print(string.format('earth rally parTime: %d passed, %d failed', passed, failed))
os.exit(failed == 0 and 0 or 1)
