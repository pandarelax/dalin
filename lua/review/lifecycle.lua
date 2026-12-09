-- Owned editor-resource lifecycle.
--
-- Activation is explicit. Disable/close remove only resources efiew created,
-- restore options only when the user has not changed them meanwhile, and never
-- delete source buffers or modified composer/source content.

local contracts = require("review.contracts")
local session = require("review.session")
local store = require("review.store")

local M = {}

local state = {
  active = false,
  session_id = nil,
  generation = nil,
  namespace = nil,
  augroup = nil,
  attached = {},
  owned = {
    windows = {},
    buffers = {},
    mappings = {},
    options = {},
    jobs = {},
    timers = {},
  },
}

local function count(value)
  local total = 0
  for _ in pairs(value) do
    total = total + 1
  end
  return total
end

local function emit(name, payload)
  pcall(vim.api.nvim_exec_autocmds, "User", {
    pattern = name,
    data = payload,
  })
end

local function option_get(spec)
  if spec.scope == "global" then
    return vim.o[spec.name]
  elseif spec.scope == "window" then
    if not vim.api.nvim_win_is_valid(spec.win) then
      return nil
    end
    return vim.wo[spec.win][spec.name]
  elseif spec.scope == "buffer" then
    if not vim.api.nvim_buf_is_valid(spec.bufnr) then
      return nil
    end
    return vim.bo[spec.bufnr][spec.name]
  end
  return nil
end

local function option_set(spec, value)
  if spec.scope == "global" then
    vim.o[spec.name] = value
  elseif spec.scope == "window" then
    if vim.api.nvim_win_is_valid(spec.win) then
      vim.wo[spec.win][spec.name] = value
    end
  elseif spec.scope == "buffer" then
    if vim.api.nvim_buf_is_valid(spec.bufnr) then
      vim.bo[spec.bufnr][spec.name] = value
    end
  end
end

function M.status()
  return vim.deepcopy({
    active = state.active,
    session_id = state.session_id,
    generation = state.generation,
    namespace = state.namespace,
    attached = count(state.attached),
    owned = {
      windows = count(state.owned.windows),
      buffers = count(state.owned.buffers),
      mappings = count(state.owned.mappings),
      options = count(state.owned.options),
      jobs = count(state.owned.jobs),
      timers = count(state.owned.timers),
    },
    message = state.active and "review active" or "review inactive",
  })
end

function M.is_active()
  return state.active
end

function M.current_session_id()
  return state.session_id
end

local function resolve_session(opts)
  if type(opts.session_id) == "string" then
    local root = store.resolve_root(opts)
    if not root.ok then
      return contracts.err("no_session", "no storage context for the selected session", {
        cause = root.error,
      })
    end
    local loaded = store.read_session({
      storage_root = root.value,
      session_id = opts.session_id,
    })
    if not loaded.ok then
      return contracts.err("no_session", "selected review session cannot be loaded", {
        cause = loaded.error,
      })
    end
    return loaded
  end

  if type(opts.repository) == "table" then
    local current = session.current({
      repository = opts.repository,
      storage_root = opts.storage_root,
    })
    if not current.ok then
      return contracts.err(
        "no_session",
        "no active review session for this checkout; run :Review start or select a session",
        { cause = current.error }
      )
    end
    return contracts.ok(current.value.session)
  end

  return contracts.err(
    "no_session",
    "no review session selected; start or select a session before enabling review UI"
  )
end

function M.attach(bufnr)
  bufnr = bufnr or vim.api.nvim_get_current_buf()
  if not vim.api.nvim_buf_is_valid(bufnr) then
    return contracts.err("invalid_request", "attach requires a valid buffer")
  end
  if vim.bo[bufnr].buftype ~= "" then
    return contracts.err("invalid_action", "only ordinary file buffers can be attached", {
      buftype = vim.bo[bufnr].buftype,
    })
  end
  state.attached[bufnr] = true
  return contracts.ok({ bufnr = bufnr })
end

function M.detach(bufnr)
  bufnr = bufnr or vim.api.nvim_get_current_buf()
  state.attached[bufnr] = nil
  return contracts.ok({ bufnr = bufnr })
end

function M.own_option(spec)
  if type(spec) ~= "table" or type(spec.name) ~= "string" then
    return contracts.err("invalid_request", "own_option requires a name")
  end
  local original = option_get(spec)
  if original == nil then
    return contracts.err("invalid_request", "option target is invalid", { scope = spec.scope })
  end
  local key = table.concat({
    spec.scope,
    tostring(spec.win or spec.bufnr or ""),
    spec.name,
  }, ":")
  state.owned.options[key] = {
    scope = spec.scope,
    win = spec.win,
    bufnr = spec.bufnr,
    name = spec.name,
    original = original,
    value = spec.value,
  }
  option_set(spec, spec.value)
  return contracts.ok({ key = key })
end

function M.own_mapping(spec)
  if type(spec) ~= "table" or type(spec.lhs) ~= "string" then
    return contracts.err("invalid_request", "own_mapping requires lhs")
  end
  local mode = spec.mode or "n"
  local options = { desc = spec.desc or "efiew owned mapping" }
  if spec.bufnr ~= nil then
    options.buffer = spec.bufnr
  end
  vim.keymap.set(mode, spec.lhs, spec.rhs, options)
  local key = table.concat({ mode, tostring(spec.bufnr or "global"), spec.lhs }, ":")
  state.owned.mappings[key] = {
    mode = mode,
    bufnr = spec.bufnr,
    lhs = spec.lhs,
  }
  return contracts.ok({ key = key })
end

function M.own_buffer(bufnr, opts)
  opts = opts or {}
  if not vim.api.nvim_buf_is_valid(bufnr) then
    return contracts.err("invalid_request", "own_buffer requires a valid buffer")
  end
  state.owned.buffers[bufnr] = {
    scratch = opts.scratch == true,
    preserve = opts.preserve == true or opts.kind == "composer",
  }
  return contracts.ok({ bufnr = bufnr })
end

function M.own_window(win, opts)
  opts = opts or {}
  if not vim.api.nvim_win_is_valid(win) then
    return contracts.err("invalid_request", "own_window requires a valid window")
  end
  state.owned.windows[win] = { close = opts.close ~= false }
  return contracts.ok({ win = win })
end

function M.own_job(handle)
  state.owned.jobs[#state.owned.jobs + 1] = handle
  return contracts.ok({ count = #state.owned.jobs })
end

function M.own_timer(timer)
  state.owned.timers[#state.owned.timers + 1] = timer
  return contracts.ok({ count = #state.owned.timers })
end

function M.activate(opts)
  opts = opts or {}
  if state.active then
    if opts.session_id == nil or opts.session_id == state.session_id then
      return contracts.ok(M.status())
    end
    M.disable()
  end

  local resolved = resolve_session(opts)
  if not resolved.ok then
    return resolved
  end
  local document = resolved.value

  state.active = true
  state.session_id = document.id
  state.generation = document.generation
  require("review.render.extmarks").set_signs_enabled(
    require("review.render.preview").signs()
  )
  if state.namespace == nil then
    state.namespace = vim.api.nvim_create_namespace("efiew_review")
  end
  state.augroup = vim.api.nvim_create_augroup("efiew_review", { clear = true })

  if opts.attach_current ~= false then
    local bufnr = vim.api.nvim_get_current_buf()
    if vim.bo[bufnr].buftype == "" then
      M.attach(bufnr)
    end
  end

  if type(opts.plug_mappings) == "table" then
    for lhs, rhs in pairs(opts.plug_mappings) do
      M.own_mapping({ mode = "n", lhs = lhs, rhs = rhs, desc = "efiew action" })
    end
  end

  emit("ReviewSessionOpened", {
    session = document.id,
    generation = document.generation,
  })
  return contracts.ok(M.status())
end

local function restore_options()
  for _, option in pairs(state.owned.options) do
    local current = option_get(option)
    if current ~= nil and current == option.value then
      option_set(option, option.original)
    end
  end
end

local function remove_mappings()
  for _, mapping in pairs(state.owned.mappings) do
    local options = {}
    if mapping.bufnr ~= nil then
      options.buffer = mapping.bufnr
    end
    pcall(vim.keymap.del, mapping.mode, mapping.lhs, options)
  end
end

local function cancel_jobs()
  for _, handle in ipairs(state.owned.jobs) do
    if type(handle) == "table" and type(handle.cancel) == "function" then
      pcall(handle.cancel, handle)
    end
  end
end

local function close_timers()
  for _, timer in ipairs(state.owned.timers) do
    pcall(function()
      timer:stop()
      timer:close()
    end)
  end
end

local function close_windows()
  for win in pairs(state.owned.windows) do
    if vim.api.nvim_win_is_valid(win) then
      local bufnr = vim.api.nvim_win_get_buf(win)
      if not vim.bo[bufnr].modified then
        pcall(vim.api.nvim_win_close, win, true)
      end
    end
  end
end

local function close_buffers()
  for bufnr, info in pairs(state.owned.buffers) do
    if vim.api.nvim_buf_is_valid(bufnr) then
      if info.scratch and not info.preserve and not vim.bo[bufnr].modified then
        pcall(vim.api.nvim_buf_delete, bufnr, { force = false })
      end
    end
  end
end

local function clear_namespaces()
  for bufnr in pairs(state.attached) do
    if vim.api.nvim_buf_is_valid(bufnr) and state.namespace ~= nil then
      pcall(vim.api.nvim_buf_clear_namespace, bufnr, state.namespace, 0, -1)
    end
  end
end

function M.disable()
  local was_active = state.active
  local session_id = state.session_id
  local generation = state.generation

  restore_options()
  remove_mappings()
  cancel_jobs()
  close_timers()
  clear_namespaces()
  pcall(require("review.render.extmarks").clear_all)
  pcall(require("review.render.preview").clear_all)
  pcall(require("review.pickers").close_all)
  close_windows()
  close_buffers()

  if state.augroup ~= nil then
    pcall(vim.api.nvim_del_augroup_by_id, state.augroup)
    state.augroup = nil
  end

  state.owned = {
    windows = {},
    buffers = {},
    mappings = {},
    options = {},
    jobs = {},
    timers = {},
  }
  state.attached = {}
  state.active = false
  state.session_id = nil
  state.generation = nil

  if was_active then
    emit("ReviewSessionClosed", { session = session_id, generation = generation })
  end
  return contracts.ok(M.status())
end

function M.close()
  return M.disable()
end

function M.register_commands(commands)
  commands.register("disable", {
    run = function()
      return M.disable()
    end,
  })
  commands.register("close", {
    run = function()
      return M.close()
    end,
  })
  commands.register("attach", {
    run = function()
      return M.attach(vim.api.nvim_get_current_buf())
    end,
  })
  commands.register("detach", {
    run = function()
      return M.detach(vim.api.nvim_get_current_buf())
    end,
  })
  commands.register("status", {
    run = function()
      return contracts.ok(M.status())
    end,
  })
  commands.register("help", {
    run = function()
      if #vim.api.nvim_list_uis() > 0 then
        vim.notify(commands.help(), vim.log.levels.INFO)
      end
      return contracts.ok(true)
    end,
  })
end

return M
