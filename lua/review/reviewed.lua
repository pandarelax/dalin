-- Reviewed fingerprints and validity. A mark is valid only while the same
-- comparison/path/mode/version fingerprint is still present.

local contracts = require("review.contracts")
local schema = require("review.schema")
local snapshot = require("review.snapshot")

local M = {}

local function mode_for(stat)
  local bit = require("bit")
  if stat and stat.mode and bit.band(stat.mode, 64) ~= 0 then
    return "100755"
  end
  return "100644"
end

local function path_for(entry)
  return entry.path_new or entry.path_old
end

function M.comparison_id(document)
  local comparison = document.comparison or {}
  local identity = table.concat({
    document.source and document.source.kind or "",
    comparison.content_source or "",
    comparison.base_oid or "",
    comparison.head_oid or "",
    comparison.policy or "",
  }, "\0")
  return vim.fn.sha256(identity)
end

local function hash_fingerprint(fingerprint)
  return vim.fn.sha256(vim.json.encode(fingerprint))
end

function M.fingerprint(entry, comparison_id)
  local fingerprint = {
    scope = "diff",
    comparison_id = comparison_id,
    path_old = entry.path_old,
    path_new = entry.path_new,
    mode_old = entry.old_mode,
    mode_new = entry.new_mode,
    version_old = entry.old_version,
    version_new = entry.new_version,
    status = entry.status,
    kind = entry.kind,
  }
  fingerprint.path = path_for(entry)
  fingerprint.hash = hash_fingerprint(fingerprint)
  return fingerprint
end

function M.file_fingerprint(root, path, comparison_id)
  if type(root) ~= "string" or type(path) ~= "string" then
    return contracts.err("invalid_request", "file fingerprint requires root and path")
  end
  local absolute = root .. "/" .. path
  local stat = vim.uv.fs_lstat(absolute)
  if not stat then
    return contracts.err("not_found", "file is unavailable", { path = path })
  end
  local saved = snapshot.read_file(absolute, { source = "worktree", path = path })
  if not saved.ok then
    return saved
  end
  local fingerprint = {
    scope = "file",
    comparison_id = comparison_id,
    path = path,
    mode = mode_for(stat),
    version = saved.value.id,
    source = "worktree",
  }
  fingerprint.hash = hash_fingerprint(fingerprint)
  return contracts.ok(fingerprint)
end

local function key_for(comparison_id, path)
  return comparison_id .. "\0" .. path
end

local function find_mark(document, comparison_id, path)
  local exact = key_for(comparison_id, path)
  if document.reviewed[exact] then
    return exact, document.reviewed[exact], true
  end
  for key, mark in pairs(document.reviewed) do
    if mark.path == path then
      return key, mark, false
    end
  end
  return nil, nil, false
end

function M.toggle_to_document(document, request)
  local comparison_id = M.comparison_id(document)
  local fingerprint = nil
  if request.entry then
    fingerprint = M.fingerprint(request.entry, comparison_id)
  else
    local path = request.path
    local root = request.root or (document.source and document.source.root)
    local current = M.file_fingerprint(root, path, comparison_id)
    if not current.ok then
      return current
    end
    fingerprint = current.value
  end

  local key = key_for(comparison_id, fingerprint.path)
  local existing = document.reviewed[key]
  if existing and existing.fingerprint_hash == fingerprint.hash then
    document.reviewed[key] = nil
    return contracts.ok({
      document = document,
      value = { reviewed = false, path = fingerprint.path },
    })
  end
  document.reviewed[key] = {
    path = fingerprint.path,
    comparison_id = comparison_id,
    fingerprint = fingerprint,
    fingerprint_hash = fingerprint.hash,
    scope = fingerprint.scope,
    reviewed_at = schema.now(),
    actor = request.actor,
  }
  return contracts.ok({
    document = document,
    value = { reviewed = true, path = fingerprint.path, fingerprint = fingerprint },
  })
end

local function reasons(previous, current)
  if previous.comparison_id ~= current.comparison_id then
    return "comparison_changed"
  end
  if previous.path ~= current.path
    or previous.path_old ~= current.path_old
    or previous.path_new ~= current.path_new
  then
    return "rename_changed"
  end
  if previous.mode ~= current.mode then
    return "mode_changed"
  end
  if previous.version ~= current.version then
    return "content_changed"
  end
  if previous.mode_old ~= current.mode_old or previous.mode_new ~= current.mode_new then
    return "mode_changed"
  end
  if previous.version_old ~= current.version_old
    or previous.version_new ~= current.version_new
  then
    return "content_changed"
  end
  return "fingerprint_changed"
end

function M.query(document, request)
  local comparison_id = M.comparison_id(document)
  local path = request.path
  if path == nil and request.entry then
    path = path_for(request.entry)
  end
  local key, mark, exact = find_mark(document, comparison_id, path)
  if not mark then
    return contracts.ok({ reviewed = false, path = path })
  end

  local current = nil
  if request.entry then
    current = M.fingerprint(request.entry, comparison_id)
  else
    local root = request.root or (document.source and document.source.root)
    local file = M.file_fingerprint(root, path, comparison_id)
    if not file.ok then
      return contracts.ok({
        reviewed = true,
        valid = false,
        reason = file.error.code,
        mark = mark,
        path = path,
      })
    end
    current = file.value
  end

  if exact and mark.fingerprint_hash == current.hash then
    return contracts.ok({
      reviewed = true,
      valid = true,
      key = key,
      mark = mark,
      current = current,
      path = path,
    })
  end
  return contracts.ok({
    reviewed = true,
    valid = false,
    reason = exact and reasons(mark.fingerprint or {}, current) or "comparison_changed",
    key = key,
    mark = mark,
    current = current,
    path = path,
  })
end

return M
