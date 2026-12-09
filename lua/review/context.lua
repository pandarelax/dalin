-- One operation context: repository/store/session/actor and captured source.
--
-- Explicit request values override configured defaults; an explicit session ID
-- overrides the checkout binding. The repository is discovered whenever the
-- caller did not provide an explicit store root.

local contracts = require("review.contracts")
local git = require("review.git")
local session = require("review.session")
local store = require("review.store")

local M = {}

local function configured()
  local ok, review = pcall(require, "review")
  if ok and review.is_configured() then
    return review.config()
  end
  return nil
end

local function current_actor(opts)
  if opts.actor ~= nil then
    return opts.actor
  end
  local config = configured()
  return config and config.actor or { name = "reviewer", kind = "human" }
end

local function capture_source(opts)
  local bufnr = opts.source_buf or vim.api.nvim_get_current_buf()
  local win = opts.source_win or vim.api.nvim_get_current_win()
  local cursor = { 1, 0 }
  if vim.api.nvim_win_is_valid(win) then
    local ok, value = pcall(vim.api.nvim_win_get_cursor, win)
    if ok then
      cursor = value
    end
  end
  local range = opts.range or { start_line = cursor[1], end_line = cursor[1] }
  return {
    bufnr = bufnr,
    win = win,
    path = vim.api.nvim_buf_get_name(bufnr),
    cursor = cursor,
    range = range,
    modified = vim.bo[bufnr] and vim.bo[bufnr].modified or false,
  }
end

local function relative_path(root, path)
  if type(root) ~= "string" or type(path) ~= "string" or path == "" then
    return path
  end
  local prefix = root .. "/"
  if path:sub(1, #prefix) == prefix then
    return path:sub(#prefix + 1)
  end
  return path
end

local function finish(opts, repository, source, callback)
  local root = store.resolve_root({
    repository = repository,
    storage_root = opts.storage_root,
  })
  if not root.ok then
    callback(root)
    return
  end
  local requested = opts.session_id or opts.session
  local document = nil
  if opts.session_document ~= nil then
    document = opts.session_document
  elseif requested ~= nil then
    local loaded = store.read_session({
      storage_root = root.value,
      session_id = requested,
    })
    if not loaded.ok then
      callback(loaded)
      return
    end
    document = loaded.value
  elseif opts.require_session ~= false then
    if repository == nil then
      callback(contracts.err("no_session", "session selection requires a repository context"))
      return
    end
    local current = session.current({ repository = repository, storage_root = opts.storage_root })
    if not current.ok then
      callback(contracts.err("no_session", "no active review session; run :Review start", {
        cause = current.error,
      }))
      return
    end
    document = current.value.session
  end
  if source.path ~= "" and repository ~= nil then
    source.relative = relative_path(repository.root, source.path)
  end
  local actor = current_actor(opts)
  local normalized = contracts.actor(actor)
  if not normalized.ok then
    callback(normalized)
    return
  end
  callback(contracts.ok({
    repository = repository,
    root = root.value,
    session = document,
    actor = normalized.value,
    source = source,
  }))
end

function M.resolve(opts, callback)
  opts = opts or {}
  local source = capture_source(opts)
  if opts.repository ~= nil then
    finish(opts, opts.repository, source, callback)
    return nil
  end
  if opts.storage_root ~= nil and opts.discover_repository ~= true then
    finish(opts, nil, source, callback)
    return nil
  end
  return git.discover({ cwd = opts.cwd or vim.fn.getcwd() }, function(found)
    if not found.ok then
      callback(found)
      return
    end
    finish(opts, found.value, source, callback)
  end)
end

return M
