local M = {}
local EARTH_M = 6371000

local function finite(n)
  return type(n) == 'number' and n == n and n ~= math.huge and n ~= -math.huge
end

local function point(p)
  return type(p) == 'table' and finite(p.lat) and math.abs(p.lat) <= 90
    and finite(p.lon) and math.abs(p.lon) <= 180
end

function M.validate(data)
  if type(data) ~= 'table' or type(data.stages) ~= 'table' or #data.stages == 0 then
    return nil, 'Stage file must contain a non-empty stages array.'
  end
  for i, stage in ipairs(data.stages) do
    if type(stage) ~= 'table' or type(stage.name) ~= 'string' or stage.name:match('^%s*$') then
      return nil, 'Stage ' .. i .. ' needs a name.'
    end
    if not point(stage.start) then return nil, stage.name .. ': invalid start coordinates.' end
    if type(stage.checkpoints) ~= 'table' or #stage.checkpoints < 1 or #stage.checkpoints > 11 then
      return nil, stage.name .. ': provide 1 to 11 checkpoints, including the finish.'
    end
    for j, p in ipairs(stage.checkpoints) do
      if not point(p) then return nil, stage.name .. ': invalid checkpoint ' .. j .. '.' end
      if p.name ~= nil and type(p.name) ~= 'string' then
        return nil, stage.name .. ': checkpoint ' .. j .. ' name must be text.'
      end
      if p.radius ~= nil and (not finite(p.radius) or p.radius < 5 or p.radius > 200) then
        return nil, stage.name .. ': checkpoint ' .. j .. ' radius must be 5 to 200 metres.'
      end
    end
  end
  return data.stages
end

-- Local metres around the checkpoint, including a longitude wrap at the antimeridian.
local function offset(p, checkpoint)
  local dlon = (p.lon - checkpoint.lon + 180) % 360 - 180
  local x = math.rad(dlon) * EARTH_M * math.cos(math.rad(checkpoint.lat))
  local y = math.rad(p.lat - checkpoint.lat) * EARTH_M
  return x, y
end

function M.distance(a, b)
  local x, y = offset(a, b)
  return math.sqrt(x * x + y * y)
end

-- Fraction of the motion segment at which it first enters the checkpoint circle.
function M.entry(before, after, checkpoint, minT)
  local x, y = offset(before, checkpoint)
  local ax, ay = offset(after, checkpoint)
  local dx, dy = ax - x, ay - y
  local t0 = minT or 0
  local sx, sy = x + dx * t0, y + dy * t0
  local radius = checkpoint.radius or 20
  if sx * sx + sy * sy <= radius * radius then return t0 end
  local a = dx * dx + dy * dy
  if a == 0 then return nil end
  local b = 2 * (x * dx + y * dy)
  local c = x * x + y * y - radius * radius
  local disc = b * b - 4 * a * c
  if disc < 0 then return nil end
  local t = (-b - math.sqrt(disc)) / (2 * a)
  if t >= t0 and t <= 1 then return t end
  return nil
end

return M
