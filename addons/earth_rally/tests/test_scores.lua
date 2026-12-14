local dir = arg[0]:match('^(.*)[/\\]') or '.'
package.path = dir .. '/../lua/ge/extensions/?.lua;' .. package.path
local module = require('earthRally/scores')
local passed, failed = 0, 0
local function check(ok, label)
  if ok then passed = passed + 1 else failed = failed + 1; print('FAIL: ' .. label) end
end
local disk, writeFails, readFails, writes = nil, false, false, 0
FS = { fileExists = function() return disk ~= nil end }
function jsonReadFile()
  if readFails then error('unreadable') end
  return disk
end
function jsonWriteFile(_, data)
  writes = writes + 1
  if writeFails then return false end
  disk = data
  return true
end
local stage = { name = 'Test', start = { lat = 0, lon = 0 },
  checkpoints = { { lat = 1, lon = 2, radius = 30 }, { lat = 3, lon = 4, radius = 20 } } }
local scores = module.new()
check(scores.load() and not scores.best(stage), 'empty score file starts without a best')
local ok, _, best = scores.record(stage, 10, { 4, 10 })
check(ok and best and scores.best(stage).time == 10, 'first run saves best')
local reload = module.new()
check(reload.load() and reload.best(stage).splits[1] == 4, 'best and splits survive reload')
ok, _, best = reload.record(stage, 12, { 5, 12 })
check(ok and not best and writes == 1, 'slower result does not write')
ok, _, best = reload.record(stage, 8, { 3, 8 })
check(ok and best and reload.best(stage).time == 8, 'faster result replaces best')
stage.checkpoints[1].radius = 31
check(not reload.best(stage), 'changed course has a separate record')
stage.checkpoints[1].radius = 30
writeFails = true
ok = reload.record(stage, 7, { 2, 7 })
check(not ok and reload.best(stage).time == 8, 'write failure preserves saved best')
writeFails = false
readFails = true
local broken = module.new()
check(not broken.load() and not broken.record(stage, 6, { 2, 6 }), 'unreadable file is not overwritten')
readFails = false
disk = { version = 1, records = { broken = { time = 10, splits = { 11 } } } }
check(not broken.load() and not broken.record(stage, 6, { 2, 6 }), 'invalid file is not overwritten')
disk = { version = 1, records = { broken = { time = 10, splits = { 5, 10, extra = 1 } } } }
check(not broken.load(), 'malformed split data is rejected')
print(string.format('earth rally scores: %d passed, %d failed', passed, failed))
os.exit(failed == 0 and 0 or 1)
