-- Public domain API for conversations and normalized review entries.
--
-- All mutations run through store.transaction and the thread document
-- transforms. UI, exports, and the CLI call this module rather than editing
-- persisted tables.

local contracts = require("review.contracts")
local session = require("review.session")
local store = require("review.store")
local thread_ops = require("review.thread")
local reviewed = require("review.reviewed")
local suggestion = require("review.suggestion")
local snapshot = require("review.snapshot")
local ids = require("review.id")
local schema = require("review.schema")

local M = {}

local DISABLED = {
  already_resolved = "already_resolved",
  already_open = "already_open",
  thread_deleted = "thread_deleted",
  anchor_not_confident = "anchor_not_confident",
  immutable_source = "immutable_source",
  suggestion_application_not_implemented = "suggestion_application_not_implemented",
  agent_reports_not_implemented = "agent_reports_not_implemented",
}


local function snapshot_descriptors(values)
  local descriptors = {}
  for id, bytes in pairs(values or {}) do
    local descriptor = snapshot.from_bytes(bytes, { source = "other" })
    if not descriptor.ok then
      return descriptor
    end
    if descriptor.value.id ~= id then
      return contracts.err("snapshot_mismatch", "request snapshot does not match its ID", {
        expected = id,
        actual = descriptor.value.id,
      })
    end
    descriptors[#descriptors + 1] = descriptor.value
  end
  return contracts.ok(descriptors)
end

local function action(id, enabled, reason)
  return {
    id = id,
    enabled = enabled,
    disabled_reason = enabled and nil or reason,
  }
end

local function normalize_comment(comment)
  return vim.deepcopy({
    id = comment.id,
    author = comment.author,
    kind = comment.kind,
    body = comment.body,
    suggestion = comment.suggestion,
    visibility = comment.visibility,
    remote = comment.remote,
    created_at = comment.created_at,
    edited_at = comment.edited_at,
    deleted_at = comment.deleted_at,
    history = comment.history,
    edited = comment.edited_at ~= nil,
    deleted = comment.deleted_at ~= nil,
    draft = comment.visibility == "local",
    conflict = comment.remote and comment.remote.conflict or nil,
    remote_deleted = comment.remote and comment.remote.deleted_remotely == true or false,
  })
end

local function latest_report(thread, document)
  local reports = thread.addressed_reports or {}
  for index = #reports, 1, -1 do
    local report = reports[index]
    if report.applicable_to_current ~= false
      and report.inspected_revision_id == document.current_revision_id
    then
      return report
    end
  end
  return nil
end

local function entry_for(document, thread)
  local original = thread.anchor.original
  local current = thread.anchor.current
  local comments = {}
  for _, comment in ipairs(thread.comments or {}) do
    comments[#comments + 1] = normalize_comment(comment)
  end

  local report = latest_report(thread, document)
  local disposition = report and report.state or nil
  local reports = {}
  local historical_count = 0
  for _, item in ipairs(thread.addressed_reports or {}) do
    reports[#reports + 1] = vim.deepcopy(item)
    if item.historical
      or item.applicable_to_current == false
      or item.inspected_revision_id ~= document.current_revision_id
    then
      historical_count = historical_count + 1
    end
  end
  local deleted = thread.deleted_at ~= nil
  local confident = current.state == "exact" or current.state == "mapped"
  local has_draft = false
  local has_suggestion = false
  for _, comment in ipairs(comments) do
    if comment.visibility == "local" then
      has_draft = true
    end
    if comment.suggestion ~= nil then
      has_suggestion = true
    end
  end

  local apply_enabled = false
  local apply_reason = nil
  if not confident then
    apply_reason = DISABLED.anchor_not_confident
  elseif not has_suggestion then
    apply_reason = "no_suggestion"
  elseif current.availability ~= "saved" and current.availability ~= "buffer_only" then
    apply_reason = DISABLED.immutable_source
  else
    apply_enabled = true
  end

  local range = ""
  if original.start_line ~= nil and original.end_line ~= nil then
    range = (":" .. original.start_line)
    if original.end_line ~= original.start_line then
      range = range .. "-" .. original.end_line
    end
  end

  local actions = {
    action("reply", not deleted, DISABLED.thread_deleted),
    action(
      "resolve",
      not deleted and thread.resolution == "open",
      thread.resolution == "resolved" and DISABLED.already_resolved or DISABLED.thread_deleted
    ),
    action(
      "reopen",
      not deleted and thread.resolution == "resolved",
      thread.resolution == "open" and DISABLED.already_open or DISABLED.thread_deleted
    ),
    action("reanchor", not deleted, DISABLED.thread_deleted),
    action("delete", not deleted, DISABLED.thread_deleted),
    action("apply", not deleted and apply_enabled, apply_reason or DISABLED.thread_deleted),
    action("report", false, "agent_cli_only"),
  }

  return vim.deepcopy({
    id = thread.id,
    kind = "thread",
    session_id = document.id,
    root = document.source and document.source.root,
    type = thread.type,
    origin = thread.origin,
    resolution = thread.resolution,
    unresolved = thread.resolution == "open",
    resolved = thread.resolution == "resolved",
    scope = thread.anchor.scope,
    side = thread.anchor.side,
    path = original.path,
    start_line = original.start_line,
    end_line = original.end_line,
    anchor_state = current.state,
    availability = current.availability,
    original = original,
    current = current,
    amendments = thread.anchor.amendments,
    comments = comments,
    comment_count = #comments,
    has_draft = has_draft,
    disposition = disposition,
    addressed = disposition,
    reports = reports,
    historical_report_count = historical_count,
    applications = vim.deepcopy(thread.applications or {}),
    deleted = deleted,
    deleted_at = thread.deleted_at,
    remote = thread.remote,
    remote_deleted = thread.remote and thread.remote.deleted_remotely == true or false,
    capabilities = thread.remote and thread.remote.capabilities or nil,
    created_at = thread.created_at,
    updated_at = thread.updated_at,
    actions = actions,
    display_label = ("%s %s%s (%s)"):format(thread.type, original.path, range, thread.resolution),
  })
end

local function load_document(opts)
  opts = opts or {}
  local root = store.resolve_root(opts)
  if not root.ok then
    return root
  end
  return store.read_session({
    storage_root = root.value,
    session_id = opts.session or opts.session_id,
  })
end

local function normalize_request(request)
  if type(request) ~= "table" then
    return contracts.err("invalid_request", "mutation request must be a table")
  end
  return contracts.request({
    session = request.session or request.session_id,
    actor = request.actor,
    request_id = request.request_id,
    expected_generation = request.expected_generation,
    expected_file_hash = request.expected_file_hash,
  })
end

local function run_mutation(request, transform, callback)
  local base = normalize_request(request)
  if not base.ok then
    callback(base)
    return nil
  end

  local root = store.resolve_root(request)
  if not root.ok then
    callback(root)
    return nil
  end
  local objects = snapshot_descriptors(request.snapshots)
  if not objects.ok then
    callback(objects)
    return nil
  end

  return store.transaction({
    storage_root = root.value,
    session_id = base.value.session,
    request_id = base.value.request_id,
    expected_generation = base.value.expected_generation,
    objects = objects.value,
    mutate = function(document)
      return transform(document, request)
    end,
  }, function(result)
    if not result.ok then
      callback(result)
      return
    end
    local value = result.value.value or {}
    local document = result.value.document
    local thread = value.thread_id and thread_ops.find_thread(document, value.thread_id) or nil
    local comment = nil
    if value.comment_id then
      local _, found = thread_ops.find_comment(document, value.comment_id)
      comment = found
    end
    callback(contracts.ok({
      entry = thread and entry_for(document, thread) or nil,
      comment = comment and normalize_comment(comment) or nil,
      generation = result.value.generation,
      duplicate = result.value.duplicate == true,
      value = value,
    }))
  end)
end

function M.sessions(opts)
  return session.list(opts)
end

function M.entries(opts)
  opts = opts or {}
  local session_result = load_document(opts)
  if not session_result.ok then
    return session_result
  end
  local document = session_result.value
  local entries = {}

  for _, thread in ipairs(document.threads or {}) do
    local entry = entry_for(document, thread)
    local include = true

    if entry.deleted and opts.include_deleted ~= true then
      include = false
    end
    if opts.resolution == "open" and entry.resolution ~= "open" then
      include = false
    elseif opts.resolution == "resolved" and entry.resolution ~= "resolved" then
      include = false
    end
    if opts.disposition ~= nil and entry.disposition ~= opts.disposition then
      include = false
    end
    if opts.anchor_state ~= nil and entry.anchor_state ~= opts.anchor_state then
      include = false
    end
    if opts.path ~= nil and entry.path ~= opts.path then
      include = false
    end
    if opts.type ~= nil and entry.type ~= opts.type then
      include = false
    end
    if opts.scope ~= nil and entry.scope ~= opts.scope then
      include = false
    end
    if opts.draft_only == true and not entry.has_draft then
      include = false
    end

    if include then
      entries[#entries + 1] = entry
    end
  end

  table.sort(entries, function(left, right)
    if left.path ~= right.path then
      return left.path < right.path
    end
    local left_line = left.start_line or math.huge
    local right_line = right.start_line or math.huge
    if left_line ~= right_line then
      return left_line < right_line
    end
    local left_end = left.end_line or math.huge
    local right_end = right.end_line or math.huge
    if left_end ~= right_end then
      return left_end < right_end
    end
    return left.id < right.id
  end)

  local limit = opts.max_entries
  if limit == nil then
    local ok, root = pcall(require, "review")
    if ok and root.is_configured() then
      local configured = root.config()
      limit = configured.limits and configured.limits.threads or nil
    end
  end
  if limit ~= nil and #entries > limit then
    return contracts.err("limit_exceeded", "conversation count exceeds the configured limit", {
      kind = "threads",
      limit = limit,
      actual = #entries,
    })
  end

  return contracts.ok({ entries = entries, count = #entries })
end

function M.threads(opts)
  return M.entries(opts)
end

function M.thread(opts)
  opts = opts or {}
  local session_result = load_document(opts)
  if not session_result.ok then
    return session_result
  end
  if type(opts.id) ~= "string" then
    return contracts.err("invalid_request", "thread requires an id")
  end
  local thread = thread_ops.find_thread(session_result.value, opts.id)
  if not thread then
    return contracts.err("not_found", "thread does not exist", { thread = opts.id })
  end
  return contracts.ok(entry_for(session_result.value, thread))
end

function M.add_thread(request, callback)
  return run_mutation(request, thread_ops.add_to_document, callback)
end

function M.reply(request, callback)
  return run_mutation(request, thread_ops.reply_to_document, callback)
end

function M.edit_comment(request, callback)
  return run_mutation(request, thread_ops.edit_comment_to_document, callback)
end

function M.set_resolution(request, callback)
  return run_mutation(request, thread_ops.set_resolution_to_document, callback)
end

function M.resolve(request, callback)
  request = vim.deepcopy(request or {})
  request.resolution = "resolved"
  return M.set_resolution(request, callback)
end

function M.reopen(request, callback)
  request = vim.deepcopy(request or {})
  request.resolution = "open"
  return M.set_resolution(request, callback)
end

function M.reanchor(request, callback)
  return run_mutation(request, thread_ops.reanchor_to_document, callback)
end

function M.delete(request, callback)
  return run_mutation(request, thread_ops.delete_to_document, callback)
end

function M.undo(request, callback)
  return run_mutation(request, thread_ops.undo_to_document, callback)
end

function M.report(request, callback)
  return run_mutation(request, thread_ops.report_to_document, callback)
end

function M.set_reviewed(request, callback)
  return run_mutation(request, reviewed.toggle_to_document, callback)
end

function M.reviewed(request)
  request = request or {}
  local document = load_document(request)
  if not document.ok then
    return document
  end
  return reviewed.query(document.value, request)
end

function M.apply_suggestion(request, callback)
  local base = normalize_request(request)
  if not base.ok then
    callback(base)
    return nil
  end
  local root = store.resolve_root(request)
  if not root.ok then
    callback(root)
    return nil
  end
  local loaded = store.read_session({ storage_root = root.value, session_id = base.value.session })
  if not loaded.ok then
    callback(loaded)
    return nil
  end
  local document = loaded.value
  if request.expected_generation ~= nil and document.generation ~= request.expected_generation then
    callback(contracts.err("conflict", "session generation changed", {
      expected = request.expected_generation,
      actual = document.generation,
    }))
    return nil
  end
  if document.source.kind ~= "local" or document.comparison.content_source ~= "worktree" then
    local worktree = require("review.worktree")
    if not (request.root and worktree.is_owned(document, request.root)) then
      callback(contracts.err("immutable_source", "suggestion apply requires an editable local worktree", {
        source = document.source.kind,
        content_source = document.comparison.content_source,
      }))
      return nil
    end
  end
  local thread = thread_ops.find_thread(document, request.thread_id)
  if not thread then
    callback(contracts.err("not_found", "thread does not exist", { thread = request.thread_id }))
    return nil
  end
  local comment = suggestion.find_suggestion(thread, request.comment_id)
  if not comment then
    callback(contracts.err("invalid_action", "thread has no applicable suggestion"))
    return nil
  end
  local path = (thread.anchor.current and thread.anchor.current.path)
    or thread.anchor.original.path
  local root_path = request.root or document.source.root
  if document.source.kind == "local"
    and document.source.root
    and request.root
    and vim.fn.fnamemodify(document.source.root, ":p") ~= vim.fn.fnamemodify(request.root, ":p")
  then
    callback(contracts.err("checkout_mismatch", "suggestion apply target is a different checkout"))
    return nil
  end
  local target = root_path .. "/" .. path
  local bufnr = request.bufnr
  if bufnr == nil or not vim.api.nvim_buf_is_valid(bufnr) then
    bufnr = vim.fn.bufnr(target)
    if bufnr == -1 then
      bufnr = vim.fn.bufadd(target)
    end
    vim.fn.bufload(bufnr)
  end
  if vim.api.nvim_buf_get_name(bufnr) ~= "" then
    local actual = vim.fn.fnamemodify(vim.api.nvim_buf_get_name(bufnr), ":p")
    if actual ~= vim.fn.fnamemodify(target, ":p") then
      callback(contracts.err("checkout_mismatch", "buffer is not the intended editable file", {
        expected = target,
        actual = actual,
      }))
      return nil
    end
  end

  local current_snapshot = require("review.snapshot").read_buffer(bufnr)
  if current_snapshot.ok then
    for _, application in ipairs(thread.applications or {}) do
      if application.comment_id == comment.id
        and application.after_hash == current_snapshot.value.id
      then
        callback(contracts.ok({
          entry = entry_for(document, thread),
          already_applied = true,
          application = application,
        }))
        return nil
      end
    end
  end

  if not vim.bo[bufnr].modified and thread.anchor.current.snapshot_id then
    local saved = require("review.snapshot").read_file(target, { source = "worktree", path = path })
    if saved.ok and saved.value.id ~= thread.anchor.current.snapshot_id then
      callback(contracts.err("source_modified", "file changed on disk since the anchor was resolved", {
        path = path,
        expected = thread.anchor.current.snapshot_id,
        actual = saved.value.id,
      }))
      return nil
    end
  end

  local verified = suggestion.verify_live(thread, comment, bufnr)
  if not verified.ok then
    callback(verified)
    return nil
  end
  if verified.value.already_applied then
    callback(contracts.ok({
      entry = entry_for(document, thread),
      already_applied = true,
    }))
    return nil
  end

  local applied = suggestion.apply_to_buffer(
    bufnr,
    verified.value.start_line,
    verified.value.end_line,
    verified.value.replacement_lines
  )
  if not applied.ok then
    callback(applied)
    return nil
  end

  local transaction = store.transaction({
    storage_root = root.value,
    session_id = document.id,
    request_id = base.value.request_id,
    expected_generation = document.generation,
    objects = {
      applied.value.before_snapshot,
      applied.value.after_snapshot,
    },
    mutate = function(latest)
      local latest_thread = thread_ops.find_thread(latest, thread.id)
      if not latest_thread then
        return contracts.err("not_found", "thread disappeared before receipt")
      end
      latest_thread.applications = latest_thread.applications or {}
      latest_thread.applications[#latest_thread.applications + 1] = {
        id = ids.new("x"),
        comment_id = comment.id,
        before_hash = applied.value.before_hash,
        after_hash = applied.value.after_hash,
        start_line = applied.value.start_line,
        end_line = applied.value.end_line,
        replacement_lines = applied.value.replacement_lines,
        actor = base.value.actor,
        revision_id = latest.current_revision_id,
        applied_at = schema.now(),
        saved = false,
      }
      local report = schema.new_report({
        actor = base.value.actor,
        state = "addressed",
        body = "Suggestion applied to the editor buffer.",
        inspected_revision_id = latest.current_revision_id,
        resulting_hashes = { [path] = applied.value.after_hash },
      })
      if report.ok then
        report.value.applicable_to_current = true
        report.value.verified = true
        latest_thread.addressed_reports = latest_thread.addressed_reports or {}
        latest_thread.addressed_reports[#latest_thread.addressed_reports + 1] = report.value
      end
      latest_thread.updated_at = schema.now()
      return contracts.ok({ document = latest })
    end,
  }, function(result)
    if not result.ok then
      callback(contracts.err("receipt_failed", "suggestion applied but receipt was not persisted", {
        applied = true,
        before_hash = applied.value.before_hash,
        after_hash = applied.value.after_hash,
        cause = result.error,
      }))
      return
    end
    local latest_thread = thread_ops.find_thread(result.value.document, thread.id)
    callback(contracts.ok({
      entry = latest_thread and entry_for(result.value.document, latest_thread) or nil,
      applied = true,
      before_hash = applied.value.before_hash,
      after_hash = applied.value.after_hash,
      saved = false,
    }))
  end)
  return transaction
end

function M.files(opts)
  opts = opts or {}
  local document = load_document(opts)
  if not document.ok then
    return document
  end
  local revision = nil
  for _, candidate in ipairs(document.value.revisions or {}) do
    if candidate.id == document.value.current_revision_id then
      revision = candidate
      break
    end
  end
  local files = vim.deepcopy(revision and revision.files or {})
  return contracts.ok({ files = files, count = #files })
end

function M.hunks()
  return contracts.err("not_implemented", "hunks require the native diff view", {
    use = ":Review hunks",
  })
end

function M.export(request)
  return require("review.export").run(request)
end

function M.jump(entry)
  if type(entry) ~= "table" then
    return contracts.err("invalid_request", "jump requires a normalized entry")
  end
  local current = entry.current or {}
  local path = current.path or entry.path
  local line = current.start_line or entry.start_line
  local root = entry.root
  if type(path) ~= "string" or type(root) ~= "string" then
    return contracts.err("invalid_request", "jump requires a source root and path")
  end
  vim.cmd("edit! " .. vim.fn.fnameescape(root .. "/" .. path))
  if line ~= nil then
    pcall(vim.api.nvim_win_set_cursor, 0, { line, 0 })
  end
  return contracts.ok({ bufnr = vim.api.nvim_get_current_buf(), path = path, line = line })
end

return M
