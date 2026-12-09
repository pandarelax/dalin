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

local M = {}

local DISABLED = {
  already_resolved = "already_resolved",
  already_open = "already_open",
  thread_deleted = "thread_deleted",
  anchor_not_confident = "anchor_not_confident",
  suggestion_application_not_implemented = "suggestion_application_not_implemented",
  agent_reports_not_implemented = "agent_reports_not_implemented",
}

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
  for _, comment in ipairs(comments) do
    if comment.visibility == "local" then
      has_draft = true
      break
    end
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
    action(
      "apply",
      false,
      confident and DISABLED.suggestion_application_not_implemented
        or DISABLED.anchor_not_confident
    ),
    action("report", false, "agent_cli_only"),
  }

  return vim.deepcopy({
    id = thread.id,
    kind = "thread",
    session_id = document.id,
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

  return store.transaction({
    storage_root = root.value,
    session_id = base.value.session,
    request_id = base.value.request_id,
    expected_generation = base.value.expected_generation,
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

local function unavailable(feature, ticket)
  return contracts.not_implemented(feature, ticket)
end

function M.files()
  return unavailable("files", "EFW-010")
end

function M.hunks()
  return unavailable("hunks", "EFW-010")
end

function M.apply_suggestion()
  return unavailable("apply_suggestion", "EFW-025")
end

function M.export(request)
  return require("review.export").run(request)
end

function M.jump()
  return unavailable("jump", "EFW-013")
end

return M
