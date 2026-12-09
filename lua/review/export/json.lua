-- Deterministic JSON encoding for the feedback export envelope.

local fs = require("review.fs")
local M = {}

local function is_array(value)
  local count = 0
  for key in pairs(value) do
    if type(key) ~= "number" or key ~= math.floor(key) or key < 1 then
      return false
    end
    count = count + 1
  end
  return count == #value
end

local function encode(value)
  local kind = type(value)
  if value == nil then
    return "null"
  elseif kind == "boolean" or kind == "number" then
    return tostring(value)
  elseif kind == "string" then
    return vim.json.encode(value)
  elseif kind == "table" then
    local empty_dict = vim.empty_dict()
    if getmetatable(value) == getmetatable(empty_dict) then
      return "{}"
    end
    if is_array(value) then
      local parts = {}
      for index = 1, #value do
        parts[index] = encode(value[index])
      end
      return "[" .. table.concat(parts, ",") .. "]"
    end
    local keys = {}
    for key in pairs(value) do
      keys[#keys + 1] = key
    end
    table.sort(keys, function(left, right)
      return tostring(left) < tostring(right)
    end)
    local parts = {}
    for _, key in ipairs(keys) do
      parts[#parts + 1] = vim.json.encode(tostring(key)) .. ":" .. encode(value[key])
    end
    return "{" .. table.concat(parts, ",") .. "}"
  end
  return "null"
end

function M.encode(envelope)
  return encode(envelope)
end

function M.write(path, envelope)
  local data = M.encode(envelope)
  local written = fs.write_atomic(path, data)
  if not written.ok then
    return written
  end
  return { ok = true, value = { path = path, bytes = #data } }
end

return M
