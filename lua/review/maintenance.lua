-- Explicit clear and garbage-collection maintenance.
--
-- Planning never mutates. Execution re-reads sessions and resource state before
-- each removal so stale candidate discovery cannot erase a new reference.

local bundle = require("review.export.bundle")
local contracts = require("review.contracts")
local ids = require("review.id")
local schema = require("review.schema")
local session = require("review.session")
local store = require("review.store")
local worktree = require("review.worktree")

local M = {}

M.SCHEMA = "efiew.maintenance-plan/1"

local function read_sessions(root)
  local listed = store.list_sessions({ storage_root = root })
  if not listed.ok then
    return listed
  end
  local documents = {}
  for _, summary in ipairs(listed.value.sessions) do
    if summary.error == nil then
      local loaded = store.read_session({ storage_root = root, session_id = summary.id })
      if loaded.ok then
        documents[#documents + 1] = loaded.value
      end
    end
  end
  return contracts.ok(documents)
end

local function reachable(documents)
  local set = {}
  for _, document in ipairs(documents) do
    for id in pairs(bundle.collect_ids(document)) do
      set[id] = true
    end
  end
  return set
end

local function cutoff(days)
  if days == nil then
    return nil
  end
  return os.date("!%Y-%m-%dT%H:%M:%SZ", os.time() - math.floor(days * 86400))
end

local function old_enough(timestamp, days)
  if days == nil then
    return true
  end
  if type(timestamp) ~= "string" then
    return false
  end
  return timestamp <= cutoff(days)
end

local function local_drafts(thread)
  for _, comment in ipairs(thread.comments or {}) do
    if comment.visibility == "local" and comment.deleted_at == nil then
      return true
    end
  end
  return false
end

local function unresolved_publication(document, thread_id)
  for _, attempt in ipairs(document.publication_attempts or {}) do
    for _, operation in ipairs(attempt.operations or {}) do
      if operation.thread_id == thread_id
        and (operation.state == "uncertain" or operation.state == "in_flight")
      then
        return true
      end
    end
  end
  return false
end

local function clear_candidates(document, scope)
  local candidates = {}
  local protected = {}
  if scope == "tombstones" or scope == "all" then
    for _, thread in ipairs(document.threads or {}) do
      if thread.deleted_at ~= nil then
        candidates[#candidates + 1] = {
          kind = "thread",
          id = thread.id,
          reason = "deleted_thread",
        }
      else
        for _, comment in ipairs(thread.comments or {}) do
          if comment.deleted_at ~= nil then
            candidates[#candidates + 1] = {
              kind = "comment",
              id = comment.id,
              thread_id = thread.id,
              reason = "deleted_comment",
            }
          end
        end
      end
    end
  end
  if scope == "resolved" or scope == "all" then
    for _, thread in ipairs(document.threads or {}) do
      if thread.deleted_at == nil and thread.resolution == "resolved" then
        if local_drafts(thread) then
          protected[#protected + 1] = {
            kind = "thread",
            id = thread.id,
            reason = "local_draft",
          }
        elseif unresolved_publication(document, thread.id) then
          protected[#protected + 1] = {
            kind = "thread",
            id = thread.id,
            reason = "uncertain_publication",
          }
        else
          candidates[#candidates + 1] = {
            kind = "thread",
            id = thread.id,
            reason = "resolved_thread",
          }
        end
      end
    end
  end
  return candidates, protected
end

local function remove_candidates(document, candidates)
  local thread_ids = {}
  local comment_ids = {}
  for _, candidate in ipairs(candidates) do
    if candidate.kind == "thread" then
      thread_ids[candidate.id] = true
    elseif candidate.kind == "comment" then
      comment_ids[candidate.id] = true
    end
  end
  local threads = {}
  for _, thread in ipairs(document.threads or {}) do
    if not thread_ids[thread.id] then
      local comments = {}
      for _, comment in ipairs(thread.comments or {}) do
        if not comment_ids[comment.id] then
          comments[#comments + 1] = comment
        end
      end
      thread.comments = comments
      threads[#threads + 1] = thread
    end
  end
  document.threads = threads
  local undo = {}
  for _, entry in ipairs(document.undo or {}) do
    if not thread_ids[entry.thread_id] and not comment_ids[entry.target_id] then
      undo[#undo + 1] = entry
    end
  end
  document.undo = undo
  return document
end

function M.plan_clear(opts)
  opts = opts or {}
  local root = store.resolve_root(opts)
  if not root.ok then
    return root
  end
  local session_id = opts.session_id or opts.session
  if session_id == nil then
    return contracts.err("invalid_request", "clear requires a session")
  end
  local loaded = store.read_session({ storage_root = root.value, session_id = session_id })
  if not loaded.ok then
    return loaded
  end
  local scope = opts.scope or "tombstones"
  if scope ~= "tombstones" and scope ~= "resolved" and scope ~= "all" and scope ~= "session" then
    return contracts.err("invalid_request", "unknown clear scope", { scope = scope })
  end
  if scope == "session" then
    return contracts.ok({
      schema = M.SCHEMA,
      operation = "clear",
      dry_run = opts.dry_run == true,
      scope = scope,
      session_id = session_id,
      candidates = { { kind = "session", id = session_id, reason = "explicit_session_clear" } },
      protected = {},
    })
  end
  local candidates, protected = clear_candidates(loaded.value, scope)
  return contracts.ok({
    schema = M.SCHEMA,
    operation = "clear",
    dry_run = opts.dry_run == true,
    scope = scope,
    session_id = session_id,
    candidates = candidates,
    protected = protected,
  })
end

function M.clear(opts, callback)
  opts = opts or {}
  local planned = M.plan_clear(opts)
  if not planned.ok then
    callback(planned)
    return nil
  end
  if opts.dry_run == true then
    callback(planned)
    return nil
  end
  local plan = planned.value
  if plan.scope == "session" then
    local removed = store.delete_session({
      storage_root = opts.storage_root,
      repository = opts.repository,
      session_id = plan.session_id,
    })
    callback(removed)
    return nil
  end
  local root = store.resolve_root(opts)
  if not root.ok then
    callback(root)
    return nil
  end
  return store.transaction({
    storage_root = root.value,
    session_id = plan.session_id,
    mutate = function(document)
      local candidates, protected = clear_candidates(document, plan.scope)
      remove_candidates(document, candidates)
      return contracts.ok({
        document = document,
        value = {
          removed = candidates,
          protected = protected,
          scope = plan.scope,
        },
      })
    end,
  }, function(result)
    if not result.ok then
      callback(result)
      return
    end
    callback(contracts.ok(result.value.value))
  end)
end

local function object_candidates(root, referenced, days)
  local directory = root .. "/objects/sha256"
  local candidates = {}
  local protected = {}
  if vim.fn.isdirectory(directory) ~= 1 then
    return candidates, protected
  end
  local names = vim.fn.readdir(directory)
  table.sort(names)
  for _, name in ipairs(names) do
    if name:match("^[0-9a-f]+$") then
      local id = "sha256:" .. name
      local path = directory .. "/" .. name
      local stat = vim.uv.fs_stat(path)
      if referenced[id] then
        protected[#protected + 1] = {
          kind = "object",
          id = id,
          reason = "referenced",
        }
      elseif stat and old_enough(os.date("!%Y-%m-%dT%H:%M:%SZ", stat.mtime.sec), days) then
        candidates[#candidates + 1] = {
          kind = "object",
          id = id,
          path = path,
          reason = "unreachable_snapshot",
        }
      else
        protected[#protected + 1] = {
          kind = "object",
          id = id,
          reason = days ~= nil and "younger_than_filter" or "unreadable",
        }
      end
    end
  end
  return candidates, protected
end

local function ref_sessions(root, documents, days, repository_root)
  local repositories = {}
  if repository_root ~= nil then
    repositories[repository_root] = true
  end
  for _, document in ipairs(documents) do
    local repo = document.source and document.source.root
    if repo ~= nil then
      repositories[repo] = true
    end
  end
  local live = {}
  for _, document in ipairs(documents) do
    live[document.id] = true
  end
  local candidates = {}
  local protected = {}
  for repository in pairs(repositories) do
    local result = vim.system(
      { "git", "-C", repository, "for-each-ref", "--format=%(refname)", "refs/review" },
      { text = true, timeout = 15000 }
    ):wait()
    if result.code == 0 then
      for _, ref in ipairs(vim.split(result.stdout or "", "\n", { trimempty = true })) do
        local session_id = ref:match("^refs/review/(s_[0-9a-f]+)/")
        if session_id ~= nil and session_id:match("^s_") then
          if live[session_id] then
            protected[#protected + 1] = {
              kind = "git_ref",
              ref = ref,
              reason = "live_session",
            }
          else
            candidates[#candidates + 1] = {
              kind = "git_ref",
              ref = ref,
              repository_root = repository,
              reason = "unowned_or_deleted_session",
            }
          end
        end
      end
    end
  end
  return candidates, protected
end

function M.plan_gc(opts)
  opts = opts or {}
  local root = store.resolve_root(opts)
  if not root.ok then
    return root
  end
  local documents = read_sessions(root.value)
  if not documents.ok then
    return documents
  end
  local referenced = reachable(documents.value)
  local days = opts.older_than_days
  local object_values, object_protected = object_candidates(root.value, referenced, days)
  local worktrees = {}
  local worktree_protected = {}
  for _, document in ipairs(documents.value) do
    for _, resource in ipairs(worktree.resources(document)) do
      local inspected = worktree.inspect(document, resource)
      if not inspected.ok then
        worktree_protected[#worktree_protected + 1] = {
          kind = "worktree",
          session_id = document.id,
          path = resource.path,
          reason = "inspect_failed",
        }
      elseif inspected.value.exists == false then
        worktrees[#worktrees + 1] = {
          kind = "worktree",
          session_id = document.id,
          path = resource.path,
          action = "forget",
          reason = "missing_worktree",
        }
      elseif not inspected.value.eligible then
        worktree_protected[#worktree_protected + 1] = {
          kind = "worktree",
          session_id = document.id,
          path = resource.path,
          reason = inspected.value.reason or "dirty_worktree",
        }
      elseif old_enough(resource.created_at, days) then
        worktrees[#worktrees + 1] = {
          kind = "worktree",
          session_id = document.id,
          path = resource.path,
          action = "remove",
          reason = "clean_unused_worktree",
        }
      else
        worktree_protected[#worktree_protected + 1] = {
          kind = "worktree",
          session_id = document.id,
          path = resource.path,
          reason = "younger_than_filter",
        }
      end
    end
  end
  local refs, ref_protected = ref_sessions(root.value, documents.value, days, opts.repository_root)
  return contracts.ok({
    schema = M.SCHEMA,
    operation = "gc",
    dry_run = opts.dry_run == true,
    older_than_days = days,
    sessions = #documents.value,
    reachable_objects = vim.tbl_count(referenced),
    objects = object_values,
    worktrees = worktrees,
    refs = refs,
    caches = {},
    protected = vim.list_extend(vim.list_extend(object_protected, worktree_protected), ref_protected),
  })
end

local function current_references(root)
  local documents = read_sessions(root)
  if not documents.ok then
    return nil
  end
  return reachable(documents.value)
end

local function remove_object(root, id)
  local path = root .. "/objects/sha256/" .. id:sub(8)
  local unlinked, error_message = vim.uv.fs_unlink(path)
  if not unlinked and vim.uv.fs_stat(path) then
    return contracts.err("store_io_error", "could not remove object", {
      id = id,
      error = tostring(error_message),
    })
  end
  return contracts.ok({ id = id })
end

local function run_worktrees(root, values, index, result, callback)
  if index > #values then
    callback(contracts.ok(result))
    return
  end
  local item = values[index]
  local loaded = store.read_session({ storage_root = root, session_id = item.session_id })
  if not loaded.ok then
    result.protected[#result.protected + 1] = {
      kind = "worktree",
      session_id = item.session_id,
      path = item.path,
      reason = "session_missing",
    }
    run_worktrees(root, values, index + 1, result, callback)
    return
  end
  local document = loaded.value
  local resource = worktree.is_owned(document, item.path)
  if not resource then
    result.protected[#result.protected + 1] = {
      kind = "worktree",
      session_id = item.session_id,
      path = item.path,
      reason = "no_longer_owned",
    }
    run_worktrees(root, values, index + 1, result, callback)
    return
  end
  local inspected = worktree.inspect(document, resource)
  if not inspected.ok or inspected.value.exists == false then
    store.transaction({
      storage_root = root,
      session_id = document.id,
      mutate = function(latest)
        local kept = {}
        for _, candidate in ipairs(latest.owned_resources or {}) do
          if not (candidate.kind == "worktree" and candidate.path == item.path) then
            kept[#kept + 1] = candidate
          end
        end
        latest.owned_resources = kept
        return contracts.ok({ document = latest })
      end,
    }, function()
      result.worktrees_removed[#result.worktrees_removed + 1] = {
        session_id = item.session_id,
        path = item.path,
        action = "forget",
      }
      run_worktrees(root, values, index + 1, result, callback)
    end)
    return
  end
  if not inspected.value.eligible then
    result.protected[#result.protected + 1] = {
      kind = "worktree",
      session_id = item.session_id,
      path = item.path,
      reason = inspected.value.reason or "dirty_worktree",
    }
    run_worktrees(root, values, index + 1, result, callback)
    return
  end
  return worktree.remove(document, item.path, { storage_root = root }, function(removed)
    if not removed.ok then
      result.protected[#result.protected + 1] = {
        kind = "worktree",
        session_id = item.session_id,
        path = item.path,
        reason = "remove_failed",
        error = removed.error,
      }
    else
      result.worktrees_removed[#result.worktrees_removed + 1] = {
        session_id = item.session_id,
        path = item.path,
        action = "remove",
      }
    end
    run_worktrees(root, values, index + 1, result, callback)
  end)
end

local function run_refs(values, index, root, result, callback)
  if index > #values then
    callback(contracts.ok(result))
    return
  end
  local item = values[index]
  local documents = read_sessions(root)
  if documents.ok then
    local live = {}
    for _, document in ipairs(documents.value) do
      live[document.id] = true
    end
    local session_id = item.ref:match("^refs/review/(s_[0-9a-f]+)/")
    if session_id ~= nil and live[session_id] then
      result.protected[#result.protected + 1] = {
        kind = "git_ref",
        ref = item.ref,
        reason = "live_session",
      }
      run_refs(values, index + 1, root, result, callback)
      return
    end
  end
  local removed = vim.system(
    { "git", "-C", item.repository_root, "update-ref", "-d", item.ref },
    { text = true, timeout = 15000 }
  ):wait()
  if removed.code == 0 then
    result.refs_removed[#result.refs_removed + 1] = { ref = item.ref }
  else
    result.protected[#result.protected + 1] = {
      kind = "git_ref",
      ref = item.ref,
      reason = "remove_failed",
      stderr = removed.stderr,
    }
  end
  run_refs(values, index + 1, root, result, callback)
end

function M.gc(opts, callback)
  opts = opts or {}
  local plan = M.plan_gc(opts)
  if not plan.ok then
    callback(plan)
    return nil
  end
  if opts.dry_run == true then
    callback(plan)
    return nil
  end
  local root = store.resolve_root(opts)
  if not root.ok then
    callback(root)
    return nil
  end
  local result = {
    objects_removed = {},
    worktrees_removed = {},
    refs_removed = {},
    protected = {},
    plan = plan.value,
  }
  for _, candidate in ipairs(plan.value.objects) do
    local referenced = current_references(root.value)
    if referenced == nil or referenced[candidate.id] then
      result.protected[#result.protected + 1] = {
        kind = "object",
        id = candidate.id,
        reason = "referenced_concurrently",
      }
    else
      local removed = remove_object(root.value, candidate.id)
      if removed.ok then
        result.objects_removed[#result.objects_removed + 1] = { id = candidate.id }
      else
        result.protected[#result.protected + 1] = {
          kind = "object",
          id = candidate.id,
          reason = "remove_failed",
          error = removed.error,
        }
      end
    end
  end
  return run_worktrees(root.value, plan.value.worktrees, 1, result, function(after_worktrees)
    if not after_worktrees.ok then
      callback(after_worktrees)
      return
    end
    run_refs(plan.value.refs, 1, root.value, result, callback)
  end)
end

return M
