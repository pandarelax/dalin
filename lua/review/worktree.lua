-- Owned temporary PR worktrees. Cleanup is never automatic; dirty or modified
-- worktrees are retained with their path for explicit resume/reconciliation.

local contracts = require("review.contracts")
local git = require("review.git")
local ids = require("review.id")
local schema = require("review.schema")
local store = require("review.store")

local M = {}

local function resource_key(session_id, revision_id)
  return session_id .. "\0" .. revision_id
end

local function is_dirty_buffer(root)
  local prefix = vim.fn.fnamemodify(root, ":p")
  if prefix:sub(-1) ~= "/" then
    prefix = prefix .. "/"
  end
  for _, bufnr in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_valid(bufnr) and vim.bo[bufnr].modified then
      local name = vim.fn.fnamemodify(vim.api.nvim_buf_get_name(bufnr), ":p")
      if name:sub(1, #prefix) == prefix then
        return true
      end
    end
  end
  return false
end

function M.is_owned(document, path)
  if type(path) ~= "string" then
    return false
  end
  local target = vim.fn.fnamemodify(path, ":p")
  for _, resource in ipairs(document.owned_resources or {}) do
    if resource.kind == "worktree"
      and resource.path
      and vim.fn.fnamemodify(resource.path, ":p") == target
    then
      return resource
    end
  end
  return false
end

function M.resources(document)
  local values = {}
  for _, resource in ipairs(document.owned_resources or {}) do
    if resource.kind == "worktree" then
      values[#values + 1] = resource
    end
  end
  return values
end

local function git_run(cwd, args, callback)
  return git.exec({ cwd = cwd, args = args }, callback)
end

local function verify_worktree(root, head_oid, callback)
  git_run(root, { "rev-parse", "HEAD" }, function(result)
    if not result.ok then
      callback(result)
      return
    end
    if vim.trim(result.value.stdout) ~= head_oid then
      callback(contracts.err("checkout_mismatch", "worktree HEAD does not match the PR revision", {
        expected = head_oid,
        actual = vim.trim(result.value.stdout),
      }))
      return
    end
    callback(contracts.ok({ path = root, head_oid = head_oid, editable = true }))
  end)
end

local function record_resource(root, document, resource, callback)
  local transaction = store.transaction({
    storage_root = root,
    session_id = document.id,
    request_id = ids.new("o"),
    mutate = function(latest)
      latest.owned_resources = latest.owned_resources or {}
      local seen = false
      for _, existing in ipairs(latest.owned_resources) do
        if existing.kind == "worktree" and existing.path == resource.path then
          seen = true
        end
      end
      if not seen then
        latest.owned_resources[#latest.owned_resources + 1] = resource
      end
      return contracts.ok({ document = latest })
    end,
  }, callback)
  return transaction
end

local function next_path(base)
  local path = base
  local index = 2
  while vim.uv.fs_stat(path) do
    path = base .. "-" .. index
    index = index + 1
  end
  return path
end

function M.open_or_create(session_document, opts, callback)
  opts = opts or {}
  if not opts.worktree then
    callback(contracts.ok({ editable = false, reason = "worktree_not_requested" }))
    return nil
  end
  local root_result = store.resolve_root(opts)
  if not root_result.ok then
    callback(root_result)
    return nil
  end
  local root = root_result.value
  local revision = nil
  for _, candidate in ipairs(session_document.revisions or {}) do
    if candidate.id == session_document.current_revision_id then
      revision = candidate
      break
    end
  end
  if not revision or not revision.head_oid then
    callback(contracts.err("invalid_request", "session has no PR head revision"))
    return nil
  end

  for _, resource in ipairs(M.resources(session_document)) do
    if resource.revision_id == revision.id and resource.path and vim.uv.fs_stat(resource.path) then
      return verify_worktree(resource.path, revision.head_oid, callback)
    end
  end

  local base = root .. "/worktrees/" .. session_document.id .. "/" .. revision.id
  local path = next_path(base)
  if vim.fn.mkdir(vim.fn.fnamemodify(path, ":h"), "p") ~= 1
    and vim.fn.isdirectory(vim.fn.fnamemodify(path, ":h")) ~= 1
  then
    callback(contracts.err("store_io_error", "could not create worktree parent", { path = path }))
    return nil
  end
  local repository = session_document.source and session_document.source.root
  if not repository then
    callback(contracts.err("invalid_request", "session has no repository root"))
    return nil
  end
  local created = git_run(repository, {
    "-c",
    "core.hooksPath=/dev/null",
    "worktree",
    "add",
    "--detach",
    path,
    revision.head_oid,
  }, function(result)
    if not result.ok then
      callback(result)
      return
    end
    verify_worktree(path, revision.head_oid, function(verified)
      if not verified.ok then
        callback(verified)
        return
      end
      local resource = {
        kind = "worktree",
        path = path,
        head_oid = revision.head_oid,
        revision_id = revision.id,
        session_id = session_document.id,
        created_at = schema.now(),
      }
      local transaction = record_resource(root, session_document, resource, function(stored)
        if not stored.ok then
          callback(stored)
          return
        end
        callback(contracts.ok({ editable = true, path = path, head_oid = revision.head_oid, resource = resource }))
      end)
      return transaction
    end)
  end)
  return created
end

function M.inspect(session_document, resource)
  if resource == nil or not resource.path then
    return contracts.err("invalid_request", "worktree resource is missing")
  end
  if vim.uv.fs_stat(resource.path) == nil then
    return contracts.ok({ path = resource.path, exists = false, dirty = true, eligible = false, reason = "missing" })
  end
  local command = { "status", "--porcelain=v1", "-z" }
  local result = vim.system(
    vim.list_extend({ "git", "-C", resource.path }, command),
    { text = true, timeout = 15000 }
  ):wait()
  local dirty = result.code ~= 0 or (result.stdout or "") ~= ""
  local buffer_dirty = is_dirty_buffer(resource.path)
  return contracts.ok({
    path = resource.path,
    exists = true,
    dirty = dirty,
    modified_buffer = buffer_dirty,
    eligible = not dirty and not buffer_dirty,
    reason = dirty and "dirty_worktree" or (buffer_dirty and "modified_buffer" or nil),
  })
end

function M.cleanup_eligible(session_document, path)
  local resource = M.is_owned(session_document, path)
  if not resource then
    return contracts.ok({ eligible = false, reason = "foreign_worktree" })
  end
  local inspected = M.inspect(session_document, resource)
  if not inspected.ok then
    return inspected
  end
  return contracts.ok(inspected.value)
end

function M.remove(session_document, path, opts, callback)
  opts = opts or {}
  local resource = M.is_owned(session_document, path)
  if not resource then
    callback(contracts.err("invalid_action", "worktree is not owned by this session", { path = path }))
    return nil
  end
  local inspected = M.inspect(session_document, resource)
  if not inspected.ok then
    callback(inspected)
    return nil
  end
  if not inspected.value.eligible and not opts.allow_dirty then
    callback(contracts.err("invalid_action", "worktree is dirty or has modified buffers", inspected.value))
    return nil
  end
  if opts.allow_dirty then
    callback(contracts.err("invalid_action", "force removal of dirty worktrees is not supported"))
    return nil
  end
  local repository = session_document.source.root
  return git.exec({
    cwd = repository,
    args = { "-c", "core.hooksPath=/dev/null", "worktree", "remove", resource.path },
  }, function(result)
    if not result.ok then
      callback(result)
      return
    end
    local root = store.resolve_root({ repository = opts.repository, storage_root = opts.storage_root })
    if not root.ok then
      callback(contracts.ok({ removed = true, path = resource.path }))
      return
    end
    store.transaction({
      storage_root = root.value,
      session_id = session_document.id,
      request_id = ids.new("o"),
      mutate = function(latest)
        local kept = {}
        for _, item in ipairs(latest.owned_resources or {}) do
          if not (item.kind == "worktree" and item.path == resource.path) then
            kept[#kept + 1] = item
          end
        end
        latest.owned_resources = kept
        return contracts.ok({ document = latest })
      end,
    }, function(stored)
      callback(contracts.ok({ removed = true, path = resource.path, stored = stored.ok }))
    end)
    return nil
  end)
end

return M
