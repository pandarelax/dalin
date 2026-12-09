-- Transaction-safe merge of normalized remote observations.
--
-- Matches by remote identities, preserves local replies/edits/drafts and
-- tombstones, and never deletes state based on incomplete pagination.

local contracts = require("review.contracts")
local schema = require("review.schema")
local store = require("review.store")

local M = {}

local function comment_for(thread, observation)
  for _, comment in ipairs(thread.comments or {}) do
    local remote = comment.remote or {}
    if remote.node_id ~= nil and remote.node_id == observation.remote_id then
      return comment
    end
  end
  for _, comment in ipairs(thread.comments or {}) do
    local remote = comment.remote or {}
    if remote.node_id == nil
      and remote.rest_id ~= nil
      and observation.rest_id ~= nil
      and remote.rest_id == observation.rest_id
    then
      return comment
    end
  end
  return nil
end

local function new_remote_comment(observation, thread_id)
  local created = schema.new_comment({
    author = observation.author,
    body = observation.body,
    visibility = "remote",
    created_at = observation.created_at,
    edited_at = observation.updated_at ~= observation.created_at and observation.updated_at or nil,
    remote = {
      node_id = observation.remote_id,
      graphql_id = observation.remote_id,
      rest_id = observation.rest_id,
      thread_node_id = thread_id,
      author = observation.author.name,
      body = observation.body,
      commit_oid = observation.current_commit_oid,
      original_commit_oid = observation.original_commit_oid,
      last_observed_body = observation.body,
    },
  })
  return created
end

local function make_anchor(observation, revision_id)
  local path = observation.path or "<unknown>"
  local scope = observation.scope or "range"
  if scope ~= "file"
    and observation.start_line == nil
    and observation.original_start_line == nil
  then
    scope = "file"
  end
  local original = {
    revision_id = revision_id,
    path = path,
    source = "remote",
    start_line = observation.original_start_line or observation.start_line,
    end_line = observation.original_end_line or observation.end_line,
    selected_lines = nil,
    context_before = {},
    context_after = {},
    availability = "unavailable",
  }
  local current = {
    revision_id = revision_id,
    path = path,
    state = observation.outdated and "outdated" or (observation.start_line and "exact" or "missing"),
    start_line = observation.start_line,
    end_line = observation.end_line,
    availability = "unavailable",
    reason = observation.outdated and "remote conversation is outdated" or "imported remote conversation",
  }
  if scope == "file" then
    original.start_line = nil
    original.end_line = nil
    current.start_line = nil
    current.end_line = nil
  end
  return {
    scope = scope,
    side = observation.side or "content",
    original = original,
    current = current,
  }
end

local function new_remote_thread(observation, revision_id, now)
  local comments = {}
  for _, item in ipairs(observation.comments or {}) do
    local created = new_remote_comment(item, observation.remote_id)
    if not created.ok then
      return created
    end
    comments[#comments + 1] = created.value
  end
  local thread = schema.new_thread({
    type = "issue",
    origin = "remote",
    resolution = observation.resolved and "resolved" or "open",
    anchor = make_anchor(observation, revision_id),
    comments = comments,
    created_at = now,
    updated_at = now,
    remote = {
      thread_node_id = observation.remote_id,
      resolved = observation.resolved == true,
      outdated = observation.outdated == true,
      last_observed_resolution = observation.resolved == true,
      capabilities = {
        can_reply = true,
        can_resolve = true,
        can_edit = false,
      },
      last_imported_at = now,
      deleted_remotely = false,
    },
  })
  return thread
end

local function merge_comment(thread, observation, now)
  local existing = comment_for(thread, observation)
  if existing == nil then
    local created = new_remote_comment(observation, thread.remote.thread_node_id)
    if not created.ok then
      return created, false
    end
    thread.comments[#thread.comments + 1] = created.value
    return nil, true
  end

  local remote = existing.remote or {}
  local last = remote.last_observed_body
  if last == nil then
    last = existing.body
  end
  local local_body = existing.body or ""
  local remote_body = observation.body or ""
  if local_body ~= last and remote_body ~= last and local_body ~= remote_body then
    existing.remote.conflict = {
      local_body = local_body,
      remote_body = remote_body,
      observed_at = now,
    }
  elseif local_body == last and remote_body ~= last then
    existing.body = remote_body
    existing.history = existing.history or {}
    existing.history[#existing.history + 1] = {
      body = local_body,
      source = "remote",
      edited_at = now,
    }
  end
  existing.remote.last_observed_body = remote_body
  existing.remote.body = remote_body
  existing.remote.node_id = observation.remote_id
  existing.remote.graphql_id = observation.remote_id
  existing.remote.rest_id = observation.rest_id
  existing.remote.author = observation.author and observation.author.name or nil
  existing.remote.commit_oid = observation.current_commit_oid
  existing.remote.original_commit_oid = observation.original_commit_oid
  existing.remote.deleted_remotely = false
  return nil, false
end

function M.merge_document(document, observation, opts)
  opts = opts or {}
  local revision_id = opts.revision_id or document.current_revision_id
  local now = schema.now()
  local complete = observation.complete == true
  local by_remote = {}
  for _, thread in ipairs(document.threads or {}) do
    if thread.remote and thread.remote.thread_node_id then
      by_remote[thread.remote.thread_node_id] = thread
    end
  end

  local observed = {}
  local counts = { created = 0, updated = 0, conflicts = 0, deleted_remotely = 0 }
  for _, item in ipairs(observation.threads or {}) do
    observed[item.remote_id] = true
    local thread = by_remote[item.remote_id]
    if thread == nil then
      local created = new_remote_thread(item, revision_id, now)
      if not created.ok then
        return created
      end
      document.threads[#document.threads + 1] = created.value
      by_remote[item.remote_id] = created.value
      counts.created = counts.created + 1
    else
      local last = thread.remote.last_observed_resolution
      local local_override = last ~= nil and thread.resolution ~= (last and "resolved" or "open")
      if not local_override then
        thread.resolution = item.resolved and "resolved" or "open"
      end
      thread.remote.last_observed_resolution = item.resolved == true
      thread.remote.resolved = item.resolved == true
      thread.remote.outdated = item.outdated == true
      if thread.anchor and thread.anchor.current then
        if item.outdated then
          thread.anchor.current.state = "outdated"
          thread.anchor.current.reason = "remote conversation is outdated"
        elseif thread.anchor.current.state == "outdated" then
          thread.anchor.current.state = thread.anchor.current.start_line and "exact" or "missing"
          thread.anchor.current.reason = "remote conversation is current"
        end
      end
      thread.remote.last_imported_at = now
      thread.remote.deleted_remotely = false
      if local_override then
        thread.remote.pending_resolution = thread.resolution
      end
      for _, comment in ipairs(item.comments or {}) do
        local error_result, created = merge_comment(thread, comment, now)
        if error_result then
          return error_result
        end
        if created then
          counts.created = counts.created + 1
        end
        if existing_conflict(thread, comment.remote_id) then
          counts.conflicts = counts.conflicts + 1
        end
      end
      if item.complete and complete then
        for _, comment in ipairs(thread.comments or {}) do
          local remote = comment.remote or {}
          if remote.node_id and not observed_comment(item, remote.node_id) then
            if not remote.deleted_remotely then
              remote.deleted_remotely = true
            end
          end
        end
      end
      counts.updated = counts.updated + 1
    end
  end

  if complete then
    for remote_id, thread in pairs(by_remote) do
      if not observed[remote_id] then
        thread.remote.deleted_remotely = true
        counts.deleted_remotely = counts.deleted_remotely + 1
      end
    end
  end

  document.remote_activity = document.remote_activity or {}
  local seen = {}
  for _, entry in ipairs(document.remote_activity) do
    if entry.kind and entry.remote_id then
      seen[entry.kind .. ":" .. entry.remote_id] = true
    elseif entry.kind == "pr_metadata" then
      seen["pr_metadata"] = true
    end
  end
  for _, entry in ipairs(observation.activity or {}) do
    local key = entry.kind == "pr_metadata" and "pr_metadata"
      or (entry.kind .. ":" .. tostring(entry.remote_id))
    if not seen[key] then
      document.remote_activity[#document.remote_activity + 1] = entry
      seen[key] = true
    end
  end

  return contracts.ok({ document = document, value = counts })
end

function existing_conflict(thread, remote_id)
  for _, comment in ipairs(thread.comments or {}) do
    if comment.remote and comment.remote.node_id == remote_id and comment.remote.conflict then
      return true
    end
  end
  return false
end

function observed_comment(thread_observation, remote_id)
  for _, comment in ipairs(thread_observation.comments or {}) do
    if comment.remote_id == remote_id then
      return true
    end
  end
  return false
end

function M.merge(request, callback)
  request = request or {}
  local root = store.resolve_root(request)
  if not root.ok then
    callback(root)
    return nil
  end
  return store.transaction({
    storage_root = root.value,
    session_id = request.session or request.session_id,
    expected_generation = request.expected_generation,
    request_id = request.request_id,
    mutate = function(document)
      return M.merge_document(document, request.observation, {
        revision_id = request.revision_id,
      })
    end,
  }, function(result)
    if not result.ok then
      callback(result)
      return
    end
    callback(contracts.ok({
      session = result.value.document,
      generation = result.value.generation,
      counts = result.value.value,
    }))
  end)
end

return M
