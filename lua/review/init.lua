-- efiew.nvim setup, active session lifecycle, and clean teardown.

local config = require("review.config")

local M = {}
local state = {
  configured = false,
  config = config.defaults(),
  active = false,
  session_id = nil,
  store_root = nil,
  repo_root = nil,
  augroup = nil,
}

function M.setup(opts)
  local resolved, err
  if opts == nil and state.configured then
    resolved, err = state.config, nil
  else
    resolved, err = config.resolve(opts, state.configured and state.config or nil)
  end
  if not resolved then return nil, err end
  state.config = resolved
  state.configured = true

  local render = require("review.render")
  render.configure({
    mode = resolved.ui.preview,
    signs = resolved.ui.signs,
    max_lines = resolved.max_render_lines,
  })
  local commands = require("review.commands")
  commands.setup_user_command()
  require("review.actions").register(commands)
  return vim.deepcopy(state.config), nil
end

function M.config()
  return vim.deepcopy(state.config)
end

function M.is_configured()
  return state.configured
end

function M.active()
  return state.active
end

function M.session_id()
  return state.session_id
end

function M.store_root()
  return state.store_root
end

function M.repo_root()
  return state.repo_root
end

function M.state()
  return {
    active = state.active,
    session_id = state.session_id,
    store_root = state.store_root,
    repo_root = state.repo_root,
  }
end

local function relative_buffer_path(bufnr, repo_root)
  if not vim.api.nvim_buf_is_valid(bufnr) or not vim.api.nvim_buf_is_loaded(bufnr) then return nil end
  if vim.bo[bufnr].buftype ~= "" then return nil end
  local name = vim.api.nvim_buf_get_name(bufnr)
  if name == "" then return nil end
  local anchor = require("review.anchor")
  local rel = anchor.relative_path(repo_root, name)
  return rel
end

local function file_threads(session, rel_path)
  local result = {}
  for _, thread in ipairs(session.threads or {}) do
    local a = thread.anchor or {}
    local path = (a.current and a.current.path) or (a.original and a.original.path)
    if path == rel_path then result[#result + 1] = thread end
  end
  return result
end

local function render_file_buffer(bufnr, session)
  local rel = relative_buffer_path(bufnr, state.repo_root)
  if not rel then return end
  require("review.render").render_buffer(bufnr, file_threads(session, rel))
end

function M.render_all()
  if not state.active then return end
  local store = require("review.store")
  local session = store.read_session(state.store_root, state.session_id)
  if not session then return end
  for _, bufnr in ipairs(vim.api.nvim_list_bufs()) do
    local rel = relative_buffer_path(bufnr, state.repo_root)
    if rel then
      require("review.render").render_buffer(bufnr, file_threads(session, rel))
    end
  end
end

local function on_buf_enter(args)
  if not state.active then return end
  local store = require("review.store")
  local session = store.read_session(state.store_root, state.session_id)
  if not session then return end
  render_file_buffer(args.buf, session)
end

local function on_buf_write_post(args)
  if not state.active then return end
  local rel = relative_buffer_path(args.buf, state.repo_root)
  if not rel then return end
  local store = require("review.store")
  local anchor = require("review.anchor")
  local session = store.read_session(state.store_root, state.session_id)
  if not session then return end
  anchor.refresh_session(session, state.store_root, state.repo_root)
  store.save_session(state.store_root, session)
  render_file_buffer(args.buf, session)
end

function M.activate(session, store_root, repo_root)
  if type(session) ~= "table" or not session.id then return nil, "session is required" end
  state.active = true
  state.session_id = session.id
  state.store_root = store_root
  state.repo_root = repo_root
  if state.augroup then pcall(vim.api.nvim_del_augroup_by_id, state.augroup) end
  local augroup = vim.api.nvim_create_augroup("efiew_review", { clear = true })
  state.augroup = augroup
  vim.api.nvim_create_autocmd("BufEnter", { group = augroup, callback = on_buf_enter })
  vim.api.nvim_create_autocmd("BufWritePost", { group = augroup, callback = on_buf_write_post })
  M.render_all()
  vim.api.nvim_exec_autocmds("User", { pattern = "ReviewSessionOpened" })
  return true, nil
end

function M.stop()
  local was_active = state.active
  if state.augroup then
    pcall(vim.api.nvim_del_augroup_by_id, state.augroup)
    state.augroup = nil
  end
  pcall(function() require("review.ui.thread").close_all() end)
  pcall(function() require("review.ui.diff").close_all() end)
  pcall(function() require("review.ui.publish").close_all() end)
  pcall(function() require("review.render").clear_all() end)
  pcall(function() require("review.picker").close_all() end)
  pcall(function() require("review.ui.composer").close_all() end)
  pcall(function() require("review.ui.buffer").close_all() end)
  state.active = false
  state.session_id = nil
  state.store_root = nil
  state.repo_root = nil
  if was_active then vim.api.nvim_exec_autocmds("User", { pattern = "ReviewSessionClosed" }) end
  return true, nil
end

M.disable = M.stop

return M
