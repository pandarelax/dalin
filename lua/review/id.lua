-- Collision-resistant, process-independent local IDs.
--
-- IDs combine high-resolution time, process identity, a process-local counter,
-- and 16 bytes from the operating system CSPRNG. They are hashed to a stable
-- lowercase hex suffix so independent editors and CLI processes can create IDs
-- without coordination. Remote IDs are handled by the schema as opaque strings.

local M = {}

local PREFIXES = {
  session = "s",
  revision = "r",
  thread = "t",
  comment = "c",
  report = "a",
  publication = "p",
  operation = "o",
  lock = "l",
  undo = "u",
  application = "x",
}

local VALID_PREFIX = {}
for _, prefix in pairs(PREFIXES) do
  VALID_PREFIX[prefix] = true
end

M.PREFIXES = PREFIXES

local counter = 0

local function random_bytes(length)
  local ok, bytes = pcall(vim.uv.random, length)
  if not ok or type(bytes) ~= "string" or #bytes ~= length then
    error("review.id: operating-system entropy is unavailable", 2)
  end
  return bytes
end

function M.new(prefix)
  if not VALID_PREFIX[prefix] then
    error("review.id.new: unknown ID prefix " .. tostring(prefix), 2)
  end
  counter = counter + 1
  local entropy = table.concat({
    tostring(vim.uv.hrtime()),
    tostring(vim.uv.os_getpid()),
    tostring(counter),
    random_bytes(16),
  }, "\0")
  return prefix .. "_" .. vim.fn.sha256(entropy):sub(1, 32)
end

function M.is_valid(value, prefix)
  if type(value) ~= "string" then
    return false
  end
  if prefix ~= nil and not VALID_PREFIX[prefix] then
    return false
  end
  if prefix ~= nil then
    return value:match("^" .. prefix .. "_[0-9a-f]+$") ~= nil
  end
  return value:match("^[a-z]_[0-9a-f]+$") ~= nil
end

return M
