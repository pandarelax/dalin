-- Persistent conversation operations.
--
-- These functions are pure document transforms used by api.lua inside store
-- transactions. They never write storage and never mutate the caller's
-- document beyond the copy supplied by the transaction.

local anchor = require("review.anchor")
local contracts = require("review.contracts")
local ids = require("review.id")
local schema = require("review.schema")

local M = {}

local MAX_UNDO = 50

function M.find_thread(document, thread_id)
  for _, thread in ipairs(document.threads or {}) do
    if thread.id == thread_id then
      return thread
    end
  end
  return nil
end

function M.find_comment(document, comment_id)
  for _, thread in ipairs(document.threads or {}) do
    for _, comment in ipairs(thread.comments or {}) do
      if comment.id == comment_id then
        return thread, comment
      end
    end
  end
  return nil, nil
end

local function require_thread(document, thread_id)
  local thread = M.find_thread(document, thread_id)
  if thread == nil then
    return nil, contracts.err("not_found", "thread does not exist", { thread = thread_id })
  end
  if thread.deleted_at ~= nil then
    return nil, contracts.err("invalid_action", "thread is soft-deleted", { thread = thread_id })
  end
  return thread, nil
end

local function new_comment(request)
  return schema.new_comment({
    author = request.actor,
    body = request.body or "",
    kind = request.comment_kind or (request.suggestion and "suggestion" or "text"),
    suggestion = request.suggestion,
    visibility = "local",
  })
end

function M.add_to_document(document, request)
  local anchor_valid = schema.validate_anchor(request.anchor)
  if not anchor_valid.ok then
    return anchor_valid
  end
  if request.body == nil and request.suggestion == nil then
    return contracts.err("invalid_request", "thread creation requires a body or suggestion")
  end

  local comment = nil
  local comments = {}
  if request.body ~= nil or request.suggestion ~= nil then
    local created = new_comment(request)
    if not created.ok then
      return created
    end
    comment = created.value
    comments[1] = comment
  end

  local created_thread = schema.new_thread({
    type = request.type or "issue",
    origin = request.origin or "local",
    anchor = request.anchor,
    comments = comments,
    remote = request.remote,
  })
  if not created_thread.ok then
    return created_thread
  end

  document.threads = document.threads or {}
  document.threads[#document.threads + 1] = created_thread.value
  return contracts.ok({
    document = document,
    value = {
      thread_id = created_thread.value.id,
      comment_id = comment and comment.id or nil,
    },
  })
end

function M.reply_to_document(document, request)
  local thread, thread_error = require_thread(document, request.thread_id)
  if not thread then
    return thread_error
  end
  local created = new_comment(request)
  if not created.ok then
    return created
  end
  thread.comments[#thread.comments + 1] = created.value
  thread.updated_at = schema.now()
  return contracts.ok({
    document = document,
    value = { thread_id = thread.id, comment_id = created.value.id },
  })
end

function M.edit_comment_to_document(document, request)
  local thread, comment = M.find_comment(document, request.comment_id)
  if not thread then
    return contracts.err("not_found", "comment does not exist", { comment = request.comment_id })
  end
  if thread.deleted_at ~= nil or comment.deleted_at ~= nil then
    return contracts.err("invalid_action", "comment is soft-deleted", { comment = comment.id })
  end

  comment.history = comment.history or {}
  comment.history[#comment.history + 1] = {
    body = comment.body,
    suggestion = vim.deepcopy(comment.suggestion),
    edited_at = schema.now(),
  }
  if request.body ~= nil then
    comment.body = request.body
  end
  if request.suggestion ~= nil then
    comment.suggestion = vim.deepcopy(request.suggestion)
    comment.kind = "suggestion"
  end
  comment.edited_at = schema.now()
  thread.updated_at = schema.now()

  local valid = schema.validate_comment(comment)
  if not valid.ok then
    return valid
  end
  return contracts.ok({
    document = document,
    value = { thread_id = thread.id, comment_id = comment.id },
  })
end

function M.set_resolution_to_document(document, request)
  local thread, thread_error = require_thread(document, request.thread_id)
  if not thread then
    return thread_error
  end
  local resolution = request.resolution
  if resolution ~= "open" and resolution ~= "resolved" then
    return contracts.err("invalid_request", "resolution must be open or resolved")
  end
  thread.resolution = resolution
  thread.updated_at = schema.now()
  return contracts.ok({ document = document, value = { thread_id = thread.id } })
end

function M.reanchor_to_document(document, request)
  local thread, thread_error = require_thread(document, request.thread_id)
  if not thread then
    return thread_error
  end
  local selection = vim.deepcopy(request.selection or {})
  selection.actor = selection.actor or request.actor
  local amended = anchor.reattach(thread.anchor, selection)
  if not amended.ok then
    return amended
  end
  thread.anchor = amended.value
  thread.updated_at = schema.now()
  return contracts.ok({ document = document, value = { thread_id = thread.id } })
end

local function push_undo(document, entry)
  document.undo = document.undo or {}
  document.undo[#document.undo + 1] = entry
  while #document.undo > MAX_UNDO do
    table.remove(document.undo, 1)
  end
end

function M.delete_to_document(document, request)
  local target = request.target
  local target_id = request.id or request.target_id
  if target == nil then
    if type(target_id) == "string" and target_id:sub(1, 2) == "t_" then
      target = "thread"
    elseif type(target_id) == "string" and target_id:sub(1, 2) == "c_" then
      target = "comment"
    else
      return contracts.err("invalid_request", "delete requires a thread/comment ID or target")
    end
  end

  if target == "thread" then
    local thread = M.find_thread(document, target_id)
    if not thread then
      return contracts.err("not_found", "thread does not exist", { thread = target_id })
    end
    if thread.deleted_at ~= nil then
      return contracts.ok({
        document = document,
        value = { thread_id = thread.id, target = "thread", already_deleted = true },
      })
    end
    thread.deleted_at = schema.now()
    thread.updated_at = thread.deleted_at
    push_undo(document, {
      id = ids.new("u"),
      kind = "thread_delete",
      target_id = thread.id,
      thread_id = thread.id,
      at = thread.deleted_at,
      actor = request.actor,
    })
    return contracts.ok({
      document = document,
      value = { thread_id = thread.id, target = "thread" },
    })
  elseif target == "comment" then
    local thread, comment = M.find_comment(document, target_id)
    if not thread then
      return contracts.err("not_found", "comment does not exist", { comment = target_id })
    end
    if comment.deleted_at ~= nil then
      return contracts.ok({
        document = document,
        value = { thread_id = thread.id, comment_id = comment.id, target = "comment", already_deleted = true },
      })
    end
    comment.deleted_at = schema.now()
    thread.updated_at = comment.deleted_at
    push_undo(document, {
      id = ids.new("u"),
      kind = "comment_delete",
      target_id = comment.id,
      thread_id = thread.id,
      at = comment.deleted_at,
      actor = request.actor,
    })
    return contracts.ok({
      document = document,
      value = { thread_id = thread.id, comment_id = comment.id, target = "comment" },
    })
  end

  return contracts.err("invalid_request", "delete target must be thread or comment")
end

function M.undo_to_document(document, request)
  document.undo = document.undo or {}
  if #document.undo == 0 then
    return contracts.err("not_found", "no undoable operation", { session = document.id })
  end
  local entry = table.remove(document.undo)
  local thread = M.find_thread(document, entry.thread_id)
  if not thread then
    return contracts.err("not_found", "undo target thread does not exist", { thread = entry.thread_id })
  end

  if entry.kind == "thread_delete" then
    thread.deleted_at = nil
  elseif entry.kind == "comment_delete" then
    local _, comment = M.find_comment(document, entry.target_id)
    if not comment then
      return contracts.err("not_found", "undo target comment does not exist", {
        comment = entry.target_id,
      })
    end
    comment.deleted_at = nil
  else
    return contracts.err("invalid_action", "undo entry kind is not supported", { kind = entry.kind })
  end

  thread.updated_at = schema.now()
  return contracts.ok({
    document = document,
    value = {
      thread_id = thread.id,
      comment_id = entry.kind == "comment_delete" and entry.target_id or nil,
      target = entry.kind == "thread_delete" and "thread" or "comment",
      undone = entry.id,
    },
  })
end

function M.report_to_document(document, request)
  local thread, thread_error = require_thread(document, request.thread_id)
  if not thread then
    return thread_error
  end
  local revision_exists = false
  for _, revision in ipairs(document.revisions or {}) do
    if revision.id == request.inspected_revision_id then
      revision_exists = true
      break
    end
  end
  if not revision_exists then
    return contracts.err("invalid_report_revision", "report references an unknown revision", {
      revision = request.inspected_revision_id,
    })
  end
  if thread.anchor.original.availability == "buffer_only" and request.state == "addressed" then
    return contracts.err("unsaved_overlay", "agent cannot verify an unsaved buffer overlay", {
      thread = thread.id,
    })
  end
  if type(request.current_hashes) == "table" then
    for path, hash in pairs(request.resulting_hashes or {}) do
      if request.current_hashes[path] ~= nil and request.current_hashes[path] ~= hash then
        return contracts.err("source_modified", "saved result hash changed since inspection", {
          path = path,
          expected = hash,
          actual = request.current_hashes[path],
        })
      end
    end
  end

  local report = schema.new_report({
    actor = request.actor,
    state = request.state,
    body = request.body or "",
    inspected_revision_id = request.inspected_revision_id,
    resulting_hashes = request.resulting_hashes or {},
    created_at = request.created_at,
  })
  if not report.ok then
    return report
  end
  local applicable = request.inspected_revision_id == document.current_revision_id
  report.value.applicable_to_current = applicable
  report.value.historical = not applicable
  report.value.verified = applicable and thread.anchor.original.availability ~= "buffer_only"
  thread.addressed_reports[#thread.addressed_reports + 1] = report.value
  thread.updated_at = schema.now()
  return contracts.ok({
    document = document,
    value = { thread_id = thread.id, report_id = report.value.id },
  })
end

return M
