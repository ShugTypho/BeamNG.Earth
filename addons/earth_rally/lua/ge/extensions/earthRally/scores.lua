local M = {}
local FILE = '/settings/earthRally-scores.json'

local function number(n)
  return type(n) == 'number' and n == n and n >= 0 and n < math.huge
end

local function key(stage)
  local parts = { tostring(#stage.name), ':', stage.name }
  local function point(p)
    parts[#parts + 1] = string.format('|%.17g,%.17g,%.17g', p.lat, p.lon, p.radius or 20)
  end
  point(stage.start)
  for _, p in ipairs(stage.checkpoints) do point(p) end
  return table.concat(parts)
end

local function valid(data)
  if type(data) ~= 'table' or data.version ~= 1 or type(data.records) ~= 'table' then return false end
  for k, record in pairs(data.records) do
    if type(k) ~= 'string' or type(record) ~= 'table' or not number(record.time)
        or type(record.splits) ~= 'table' or #record.splits == 0 then return false end
    for i in pairs(record.splits) do
      if type(i) ~= 'number' or i ~= math.floor(i) or i < 1 or i > #record.splits then return false end
    end
    local last = 0
    for i = 1, #record.splits do
      local split = record.splits[i]
      if not number(split) or split < last or split > record.time then return false end
      last = split
    end
    if last ~= record.time then return false end
  end
  return true
end

function M.new()
  local records, warning
  local scores = {}

  function scores.load()
    local fs, read = rawget(_G, 'FS'), rawget(_G, 'jsonReadFile')
    if not (fs and fs.fileExists and type(read) == 'function') then
      records, warning = nil, 'Personal bests unavailable: file access is unavailable.'
      return false, warning
    end
    local existsOk, exists = pcall(fs.fileExists, fs, FILE)
    if not existsOk then
      records, warning = nil, 'Personal bests unavailable: could not check the score file.'
      return false, warning
    end
    if not exists then records, warning = {}, nil; return true end
    local ok, data = pcall(read, FILE)
    if not ok or not valid(data) then
      records, warning = nil, 'Personal bests unavailable: score file could not be read or is invalid.'
      return false, warning
    end
    records, warning = data.records, nil
    return true
  end

  function scores.warning() return warning end

  function scores.best(stage)
    return records and records[key(stage)] or nil
  end

  function scores.record(stage, time, splits)
    if not records then return false, warning end
    local id = key(stage)
    local old = records[id]
    if old and time >= old.time then return true, nil, false end
    local nextRecords = {}
    for k, v in pairs(records) do nextRecords[k] = v end
    nextRecords[id] = { time = time, splits = splits }
    local data = { version = 1, records = nextRecords }
    if not valid(data) then return false, 'Personal best could not be saved: invalid result.' end
    local write = rawget(_G, 'jsonWriteFile')
    if type(write) ~= 'function' then return false, 'Personal best could not be saved: file access is unavailable.' end
    local ok, result = pcall(write, FILE, data, true)
    if not ok or result == false then return false, 'Personal best could not be saved.' end
    records, warning = nextRecords, nil
    return true, nil, true
  end

  return scores
end

return M
