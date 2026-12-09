-- efiew.nvim setup and activation lifecycle.
--
-- setup() stores validated configuration and registers `:Review` only. It
-- creates no namespaces, mappings, autocommands, windows, files, jobs, or
-- network requests. Feature activation belongs to later tickets.

local config = require("review.config")
local contracts = require("review.contracts")

local M = {}

local state = {
  configured = false,
  config = config.defaults(),
}

-- Idempotent setup. A call without options keeps the current configuration;
-- a call with options merges them over it. Commands are (re)registered on
-- every successful call without accumulating editor resources.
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

  require("review.commands").register()
  return contracts.ok(vim.deepcopy(state.config))
end

function M.config()
  return vim.deepcopy(state.config)
end

function M.is_configured()
  return state.configured
end

return M
