-- Content-addressed byte snapshots and text metadata.
--
-- Snapshots are evidence: the raw bytes, their SHA-256 identity, and newline /
-- emptiness metadata. The module is storage-agnostic; EFW-004 writes objects to
-- the repository store, while this module defines encoding and validation.

local contracts = require("review.contracts")

local M = {}

M.SOURCES = {
  worktree = true,
  index = true,
  commit = true,
  buffer = true,
  remote = true,
  other = true,
}

M.AVAILABILITY = {
  saved = true,
  buffer_only = true,
  snapshot_only = true,
  unavailable = true,
}

local function sha256(bytes)
  return vim.fn.sha256(bytes)
end

local function count_occurrences(value, needle)
  local count = 0
  local position = 1
  while true do
    local found = value:find(needle, position, true)
    if not found then
      return count
    end
    count = count + 1
    position = found + #needle
  end
end

-- Text metadata is derived from raw bytes. It distinguishes an empty file from
-- blank lines, detects CRLF/mixed endings, and records final-newline state.
function M.text_metadata(bytes)
  if type(bytes) ~= "string" then
    error("snapshot.text_metadata: bytes must be a string", 2)
  end

  local size = #bytes
  local sample = bytes:sub(1, 8000)
  local binary = sample:find("\0", 1, true) ~= nil

  local newline_count = count_occurrences(bytes, "\n")
  local crlf_count = count_occurrences(bytes, "\r\n")
  local bare_lf = newline_count - crlf_count
  local bare_cr = count_occurrences(bytes, "\r") - crlf_count

  local eol = nil
  if crlf_count > 0 then
    eol = "\r\n"
  elseif bare_lf > 0 then
    eol = "\n"
  elseif bare_cr > 0 then
    eol = "\r"
  end

  local final_newline = size > 0 and bytes:sub(-1) == "\n"
  if not final_newline and size > 0 and bytes:sub(-1) == "\r" and eol == "\r" then
    final_newline = true
  end

  local normalized = bytes:gsub("\r\n", "\n")
  if eol == "\r" then
    normalized = normalized:gsub("\r", "\n")
  end

  local line_count = 0
  if #normalized > 0 then
    line_count = count_occurrences(normalized, "\n") + 1
    if normalized:sub(-1) == "\n" then
      line_count = line_count - 1
    end
  end

  return {
    size = size,
    empty = size == 0,
    binary = binary,
    eol = eol,
    mixed_eol = crlf_count > 0 and bare_lf > 0,
    final_newline = final_newline,
    line_count = line_count,
  }
end

-- Split raw bytes into logical lines without their terminators.
function M.lines(bytes)
  if type(bytes) ~= "string" then
    error("snapshot.lines: bytes must be a string", 2)
  end
  if bytes == "" then
    return {}
  end
  local normalized = bytes:gsub("\r\n", "\n")
  if not normalized:find("\n", 1, true) and normalized:find("\r", 1, true) then
    normalized = normalized:gsub("\r", "\n")
  end
  local lines = vim.split(normalized, "\n", { plain = true })
  if #lines > 0 and lines[#lines] == "" then
    table.remove(lines)
  end
  return lines
end

local function default_availability(source)
  if source == "buffer" then
    return "buffer_only"
  elseif source == "remote" then
    return "snapshot_only"
  end
  return "saved"
end

function M.validate_descriptor(descriptor)
  if type(descriptor) ~= "table" then
    return contracts.err("invalid_snapshot", "snapshot descriptor must be a table")
  end
  if not M.SOURCES[descriptor.source] then
    return contracts.err("invalid_snapshot", "snapshot.source is not supported", {
      source = descriptor.source,
    })
  end
  if not M.AVAILABILITY[descriptor.availability] then
    return contracts.err("invalid_snapshot", "snapshot.availability is not supported", {
      availability = descriptor.availability,
    })
  end
  if descriptor.path ~= nil and type(descriptor.path) ~= "string" then
    return contracts.err("invalid_snapshot", "snapshot.path must be a string")
  end

  if descriptor.availability == "unavailable" then
    if type(descriptor.evidence) ~= "table" then
      return contracts.err("invalid_snapshot", "unavailable snapshot requires evidence")
    end
    if descriptor.bytes ~= nil or descriptor.id ~= nil or descriptor.hash ~= nil then
      return contracts.err("invalid_snapshot", "unavailable snapshot must not fabricate bytes")
    end
    return contracts.ok(descriptor)
  end

  if type(descriptor.bytes) ~= "string" then
    return contracts.err("invalid_snapshot", "available snapshot requires bytes")
  end
  if type(descriptor.hash) ~= "string" or not descriptor.hash:match("^[0-9a-f]+$") then
    return contracts.err("invalid_snapshot", "snapshot.hash must be a lowercase hex string")
  end
  if descriptor.id ~= "sha256:" .. descriptor.hash then
    return contracts.err("invalid_snapshot", "snapshot.id must match sha256:<hash>")
  end
  local actual_hash = sha256(descriptor.bytes)
  if actual_hash ~= descriptor.hash then
    return contracts.err("snapshot_mismatch", "snapshot bytes do not match their hash", {
      expected = descriptor.hash,
      actual = actual_hash,
    })
  end
  if descriptor.size ~= #descriptor.bytes then
    return contracts.err("snapshot_mismatch", "snapshot size does not match byte length")
  end
  if type(descriptor.text) ~= "table" then
    return contracts.err("invalid_snapshot", "available snapshot requires text metadata")
  end

  local expected_text = M.text_metadata(descriptor.bytes)
  if not vim.deep_equal(descriptor.text, expected_text) then
    return contracts.err("snapshot_mismatch", "snapshot text metadata does not match bytes", {
      expected = expected_text,
      actual = descriptor.text,
    })
  end

  return contracts.ok(descriptor)
end

function M.from_bytes(bytes, opts)
  opts = opts or {}
  if type(bytes) ~= "string" then
    return contracts.err("invalid_snapshot", "snapshot bytes must be a string")
  end
  if opts.max_bytes ~= nil and #bytes > opts.max_bytes then
    return contracts.err("limit_exceeded", "snapshot content exceeds the configured byte limit", {
      kind = "snapshot_bytes",
      limit = opts.max_bytes,
      actual = #bytes,
    })
  end
  local source = opts.source or "worktree"
  local availability = opts.availability or default_availability(source)
  local hash = sha256(bytes)
  local descriptor = {
    id = "sha256:" .. hash,
    hash = hash,
    size = #bytes,
    source = source,
    path = opts.path,
    availability = availability,
    bytes = bytes,
    text = M.text_metadata(bytes),
  }
  return M.validate_descriptor(descriptor)
end

M.from_text = M.from_bytes

function M.unavailable(opts)
  opts = opts or {}
  local descriptor = {
    id = nil,
    hash = nil,
    size = nil,
    source = opts.source or "remote",
    path = opts.path,
    availability = "unavailable",
    bytes = nil,
    text = nil,
    evidence = opts.evidence or {},
  }
  return M.validate_descriptor(descriptor)
end

function M.to_bytes(descriptor)
  local valid = M.validate_descriptor(descriptor)
  if not valid.ok then
    return valid
  end
  if descriptor.availability == "unavailable" then
    return contracts.err("unavailable_snapshot", "snapshot content is unavailable", {
      path = descriptor.path,
      evidence = descriptor.evidence,
    })
  end
  return contracts.ok(descriptor.bytes)
end

local function read_file_bytes(path)
  local fd, open_error = vim.uv.fs_open(path, "r", 438)
  if not fd then
    return nil, open_error
  end
  local stat = vim.uv.fs_fstat(fd)
  local bytes = ""
  if stat and stat.size and stat.size > 0 then
    bytes = vim.uv.fs_read(fd, stat.size, 0)
  end
  vim.uv.fs_close(fd)
  return bytes
end

function M.read_file(path, opts)
  opts = opts or {}
  if type(path) ~= "string" or path == "" then
    return contracts.err("invalid_snapshot", "snapshot.read_file requires a path")
  end
  local bytes, read_error = read_file_bytes(path)
  if bytes == nil then
    return contracts.err("snapshot_read_failed", "could not read snapshot file", {
      path = path,
      error = tostring(read_error),
    })
  end
  return M.from_bytes(bytes, {
    source = opts.source or "worktree",
    path = opts.path or path,
    availability = opts.availability,
    max_bytes = opts.max_bytes,
  })
end

local function buffer_eol(bufnr)
  local fileformat = vim.bo[bufnr].fileformat
  if fileformat == "dos" then
    return "\r\n"
  elseif fileformat == "mac" then
    return "\r"
  end
  return "\n"
end

function M.read_buffer(bufnr, opts)
  opts = opts or {}
  if not vim.api.nvim_buf_is_valid(bufnr) then
    return contracts.err("invalid_snapshot", "snapshot.read_buffer requires a valid buffer")
  end

  local lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
  local eol = buffer_eol(bufnr)
  local endofline = vim.bo[bufnr].endofline
  if endofline == nil then
    endofline = true
  end

  local bytes = table.concat(lines, eol)
  if endofline then
    bytes = bytes .. eol
  end

  local name = opts.path
  if name == nil then
    local buffer_name = vim.api.nvim_buf_get_name(bufnr)
    if buffer_name ~= "" then
      name = buffer_name
    end
  end

  return M.from_bytes(bytes, {
    source = "buffer",
    path = name,
    availability = "buffer_only",
    max_bytes = opts.max_bytes,
  })
end

-- In-memory content-addressed store used by schema tests and later storage
-- tickets. Identical content shares one object key.
function M.memory_store()
  local objects = {}
  local count = 0
  local api = {}

  function api.put(descriptor)
    local valid = M.validate_descriptor(descriptor)
    if not valid.ok then
      return valid
    end
    if descriptor.availability == "unavailable" then
      return contracts.err("unavailable_snapshot", "cannot store unavailable snapshot bytes")
    end
    if not objects[descriptor.id] then
      objects[descriptor.id] = descriptor.bytes
      count = count + 1
    end
    return contracts.ok(descriptor.id)
  end

  function api.get(id)
    if not objects[id] then
      return contracts.err("unknown_snapshot", "snapshot object is not present", { id = id })
    end
    return M.from_bytes(objects[id], {
      source = "other",
      availability = "snapshot_only",
    })
  end

  function api.has(id)
    return objects[id] ~= nil
  end

  function api.count()
    return count
  end

  return api
end

return M
