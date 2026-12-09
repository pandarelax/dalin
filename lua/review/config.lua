-- Validated, immutable-per-setup configuration for efiew.nvim.

local contracts = require("review.contracts")

local M = {}

local PREVIEW_MODES = { off = true, virtual_text = true, virtual_lines = true }
local PICKER_ADAPTERS = { native = true, snacks = true }

local defaults = {
  storage = {
    root = nil,
  },
  ui = {
    signs = true,
    preview = "virtual_lines",
    picker = "native",
  },
  actor = {
    name = "reviewer",
    kind = "human",
  },
  limits = {
    threads = 10000,
    files = 10000,
    snapshot_bytes = 10 * 1024 * 1024,
    diff_bytes = 20 * 1024 * 1024,
    render_lines = 20000,
  },
}

local function copy(value)
  return vim.deepcopy(value)
end

local function invalid(message, details)
  return contracts.err(contracts.ERROR_CODES.invalid_config, message, details)
end

local function validate(candidate)
  if type(candidate.storage) ~= "table" then
    return invalid("storage must be a table")
  end
  if candidate.storage.root ~= nil and type(candidate.storage.root) ~= "string" then
    return invalid("storage.root must be a string or nil")
  end
  if candidate.storage.root == "" then
    return invalid("storage.root must not be empty")
  end

  if type(candidate.ui) ~= "table" then
    return invalid("ui must be a table")
  end
  if type(candidate.ui.signs) ~= "boolean" then
    return invalid("ui.signs must be a boolean")
  end
  if not PREVIEW_MODES[candidate.ui.preview] then
    return invalid("ui.preview must be 'off', 'virtual_text', or 'virtual_lines'", {
      preview = candidate.ui.preview,
    })
  end
  if not PICKER_ADAPTERS[candidate.ui.picker] then
    return invalid("ui.picker must be 'native' or 'snacks'", { picker = candidate.ui.picker })
  end

  local actor = contracts.actor(candidate.actor)
  if not actor.ok then
    return invalid(actor.error.message, actor.error.details)
  end

  if type(candidate.limits) ~= "table" then
    return invalid("limits must be a table")
  end
  local limits = {}
  for _, key in ipairs({ "threads", "files", "snapshot_bytes", "diff_bytes", "render_lines" }) do
    local value = candidate.limits[key]
    if type(value) ~= "number" or value ~= math.floor(value) or value < 1 then
      return invalid("limits." .. key .. " must be a positive integer", { key = key })
    end
    limits[key] = value
  end

  return contracts.ok({
    storage = { root = candidate.storage.root },
    ui = { signs = candidate.ui.signs, preview = candidate.ui.preview, picker = candidate.ui.picker },
    actor = actor.value,
    limits = limits,
  })
end

function M.defaults()
  return copy(defaults)
end

-- Merge the caller's options over the current configuration (or defaults) and
-- return a validated, normalized copy. The previous configuration is never
-- mutated, so a failed setup leaves the last valid state intact.
function M.resolve(opts, current)
  if opts ~= nil and type(opts) ~= "table" then
    return invalid("setup options must be a table or nil")
  end

  local candidate = copy(current or defaults)
  if opts ~= nil then
    for key, value in pairs(opts) do
      if type(value) == "table" and type(candidate[key]) == "table" then
        candidate[key] = vim.tbl_deep_extend("force", candidate[key], value)
      else
        candidate[key] = value
      end
    end
  end

  return validate(candidate)
end

return M
