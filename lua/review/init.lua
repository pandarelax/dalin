-- efiew.nvim setup and activation lifecycle.
--
-- setup() stores validated configuration and registers `:Review` plus explicit
-- built-in handlers only. It creates no namespaces, mappings, autocommands,
-- windows, files, jobs, or network requests.

local config = require("review.config")
local contracts = require("review.contracts")

local M = {}

local state = {
  configured = false,
  config = config.defaults(),
}

function M.setup(opts)
  local resolved
  if opts == nil and state.configured then
    resolved = contracts.ok(state.config)
  else
    resolved = config.resolve(opts, state.configured and state.config or nil)
  end

  if not resolved.ok then
    error("efiew: " .. resolved.error.message, 0)
  end

  state.config = resolved.value
  state.configured = true

  require("review.render.preview").configure({
    mode = resolved.value.ui.preview,
    signs = resolved.value.ui.signs,
    max_lines = resolved.value.limits.render_lines,
  })

  local commands = require("review.commands")
  commands.register_command()
  require("review.lifecycle").register_commands(commands)
  require("review.local").register_commands()
  require("review.pr").register_commands(commands)
  require("review.publication").register_commands(commands)
  require("review.pr_create").register_commands(commands)
  return contracts.ok(vim.deepcopy(state.config))
end

function M.config()
  return vim.deepcopy(state.config)
end

function M.is_configured()
  return state.configured
end

function M.activate(opts)
  return require("review.lifecycle").activate(opts)
end

function M.disable()
  return require("review.lifecycle").disable()
end

function M.close()
  return require("review.lifecycle").close()
end

function M.status()
  return require("review.lifecycle").status()
end

return M
