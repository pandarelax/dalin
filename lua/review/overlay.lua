-- Buffer overlays and offline refresh.
--
-- Modified buffers are captured deliberately as `buffer_only` evidence. Saved
-- coordinates are re-resolved against the actual file; extmarks never become
-- authoritative anchors.

local anchor = require("review.anchor")
local contracts = require("review.contracts")
local extmarks = require("review.render.extmarks")
local session = require("review.session")
local snapshot = require("review.snapshot")
local store = require("review.store")

local M = {}

local state = {}

local function relative_path(root, path)
  if type(root) ~= "string" or type(path) ~= "string" then
    return path
  end
  local prefix = root .. "/"
  if path:sub(1, #prefix) == prefix then
    return path:sub(#prefix + 1)
  end
  return path
end

local function read_saved(path)
  local result = snapshot.read_file(path, {
    source = "worktree",
    availability = "saved",
    path = path,
  })
  if not result.ok then
    return nil
  end
  return result.value
end

function M.attach(bufnr, opts)
  opts = opts or {}
  if not vim.api.nvim_buf_is_valid(bufnr) then
    return contracts.err("invalid_request", "overlay.attach requires a valid buffer")
  end
  local path = opts.path or vim.api.nvim_buf_get_name(bufnr)
  if path == "" then
    return contracts.err("invalid_request", "overlay.attach requires a file path")
  end
  local root = opts.root
  local saved = read_saved(path)
  state[bufnr] = {
    bufnr = bufnr,
    path = path,
    relative_path = opts.relative_path or relative_path(root, path),
    root = root,
    session_id = opts.session_id,
    content_source = opts.content_source or "worktree",
    saved_snapshot = saved,
    saved_hash = saved and saved.id or nil,
    external_changed = false,
    paused = false,
    buffer_only = vim.bo[bufnr].modified,
  }
  return contracts.ok({ bufnr = bufnr, saved_hash = saved and saved.id or nil })
end

function M.detach(bufnr)
  extmarks.clear(bufnr)
  state[bufnr] = nil
  return contracts.ok(true)
end

function M.status(bufnr)
  local info = state[bufnr]
  if not info then
    return contracts.err("not_found", "buffer is not attached")
  end
  return contracts.ok(vim.deepcopy({
    bufnr = info.bufnr,
    path = info.relative_path,
    session_id = info.session_id,
    content_source = info.content_source,
    saved_hash = info.saved_hash,
    external_changed = info.external_changed,
    paused = info.paused,
    modified = vim.bo[bufnr].modified,
  }))
end

function M.set_paused(bufnr, paused)
  if state[bufnr] then
    state[bufnr].paused = paused == true
  end
end

function M.capture(bufnr, selection, opts)
  opts = opts or {}
  local info = state[bufnr]
  if not info then
    return contracts.err("invalid_request", "buffer is not attached")
  end
  local buffer_snapshot = snapshot.read_buffer(bufnr, { path = info.relative_path })
  if not buffer_snapshot.ok then
    return buffer_snapshot
  end
  local lines = snapshot.lines(buffer_snapshot.value.bytes)
  local start_line = selection.start_line
  local end_line = selection.end_line or start_line
  local range = contracts.range(start_line, end_line)
  if not range.ok then
    return range
  end
  local selected = {}
  for line = start_line, end_line do
    selected[#selected + 1] = lines[line]
  end
  local revision_id = opts.revision_id
  if type(revision_id) ~= "string" then
    return contracts.err("invalid_request", "overlay.capture requires revision_id")
  end
  local original = {
    revision_id = revision_id,
    path = info.relative_path,
    source = "buffer",
    snapshot_id = buffer_snapshot.value.id,
    start_line = start_line,
    end_line = end_line,
    selected_lines = selected,
    context_before = opts.context_before or {},
    context_after = opts.context_after or {},
    availability = "buffer_only",
  }
  local current = vim.deepcopy(original)
  current.state = "exact"
  info.last_buffer_snapshot = buffer_snapshot.value
  return contracts.ok({
    anchor = {
      scope = start_line == end_line and "line" or "range",
      side = "content",
      original = original,
      current = current,
    },
    availability = "buffer_only",
    saved_hash = info.saved_hash,
    buffer_snapshot = buffer_snapshot.value,
    content_source = info.content_source,
  })
end

function M.resolve(bufnr, original)
  local info = state[bufnr]
  if not info then
    return contracts.err("invalid_request", "buffer is not attached")
  end
  local saved = read_saved(info.path)
  local candidate = {
    path = info.relative_path,
    side = original.side or "content",
    availability = saved and "saved" or "unavailable",
  }
  if saved then
    candidate.snapshot_id = saved.id
    candidate.snapshot_bytes = saved.bytes
  end
  local snapshots = {}
  if info.last_buffer_snapshot then
    snapshots[info.last_buffer_snapshot.id] = info.last_buffer_snapshot.bytes
  end
  if saved then
    snapshots[saved.id] = saved.bytes
  end
  return anchor.resolve({ original = original, candidate = candidate }, { snapshots = snapshots })
end

function M.check_external(bufnr)
  local info = state[bufnr]
  if not info then
    return contracts.err("invalid_request", "buffer is not attached")
  end
  local saved = read_saved(info.path)
  local current_hash = saved and saved.id or nil
  local changed = current_hash ~= info.saved_hash
  info.external_changed = changed
  return contracts.ok({
    changed = changed,
    previous = info.saved_hash,
    current = current_hash,
  })
end

function M.on_save(bufnr)
  local info = state[bufnr]
  if not info then
    return contracts.err("invalid_request", "buffer is not attached")
  end
  local saved = read_saved(info.path)
  info.saved_snapshot = saved
  info.saved_hash = saved and saved.id or nil
  info.external_changed = false
  info.buffer_only = false
  return M.status(bufnr)
end

function M.project(bufnr, entries)
  return extmarks.refresh(bufnr, entries)
end

function M.clear(bufnr)
  extmarks.clear(bufnr)
end

function M.clear_all()
  extmarks.clear_all()
end

-- Offline refresh: reread the latest store generation, check attached saved
-- files for external changes, then run the normal session refresh. No provider
-- or network call is involved.
function M.refresh(opts, callback)
  opts = opts or {}
  local latest = store.read_session({
    storage_root = opts.storage_root,
    repository = opts.repository,
    session_id = opts.session_id,
  })
  local external_changes = {}
  for bufnr in pairs(state) do
    if vim.api.nvim_buf_is_valid(bufnr) then
      local checked = M.check_external(bufnr)
      if checked.ok and checked.value.changed then
        external_changes[#external_changes + 1] = {
          bufnr = bufnr,
          path = state[bufnr].relative_path,
        }
      end
    end
  end

  local handle = session.refresh(opts, function(result)
    if not result.ok then
      callback(result)
      return
    end
    callback(contracts.ok({
      session = result.value,
      generation_before = latest.ok and latest.value.generation or nil,
      generation_after = result.value.generation,
      external_changes = external_changes,
    }))
  end)
  return handle
end

return M
