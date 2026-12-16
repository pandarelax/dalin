-- Defaults and lightweight validation for efiew.nvim configuration.

local M = {}
local PREVIEW = { off = true, virtual_text = true, virtual_lines = true }
local PICKERS = { native = true, snacks = true }
local KINDS = { human = true, agent = true }
local EXPORT_TARGETS = { clipboard = true, sidekick = true }
local EXPORT_FORMATS = { prompt = true, md = true, json = true }
local TOP = {
  storage = true, ui = true, actor = true, export = true,
  context_lines = true, max_render_lines = true,
}

local function defaults()
  return {
    storage = { root = nil },
    ui = { signs = true, preview = "virtual_lines", picker = "native" },
    actor = { name = "reviewer", kind = "human" },
    export = { target = "clipboard", format = "prompt" },
    context_lines = 3,
    max_render_lines = 20000,
  }
end

local function unknown(tbl, allowed, prefix)
  for key in pairs(tbl) do
    if not allowed[key] then
      return ((prefix and prefix .. "." or "") .. tostring(key) .. " is not a supported option")
    end
  end
end

local function validate(c)
  if type(c.storage) ~= "table" then return nil, "storage must be a table" end
  if c.storage.root ~= nil then
    if type(c.storage.root) ~= "string" or c.storage.root == "" then
      return nil, "storage.root must be a non-empty string or nil"
    end
    if c.storage.root:sub(1, 1) ~= "/" then return nil, "storage.root must be an absolute path" end
  end
  local err = unknown(c.storage, { root = true }, "storage")
  if err then return nil, err end
  if type(c.ui) ~= "table" then return nil, "ui must be a table" end
  if type(c.ui.signs) ~= "boolean" then return nil, "ui.signs must be a boolean" end
  if not PREVIEW[c.ui.preview] then return nil, "ui.preview must be 'off', 'virtual_text', or 'virtual_lines'" end
  if not PICKERS[c.ui.picker] then return nil, "ui.picker must be 'native' or 'snacks'" end
  err = unknown(c.ui, { signs = true, preview = true, picker = true }, "ui")
  if err then return nil, err end
  if type(c.actor) ~= "table" then return nil, "actor must be a table" end
  if type(c.actor.name) ~= "string" or c.actor.name == "" then return nil, "actor.name must be a non-empty string" end
  if not KINDS[c.actor.kind] then return nil, "actor.kind must be 'human' or 'agent'" end
  err = unknown(c.actor, { name = true, kind = true }, "actor")
  if err then return nil, err end
  if type(c.export) ~= "table" then return nil, "export must be a table" end
  if not EXPORT_TARGETS[c.export.target] then
    return nil, "export.target must be 'clipboard' or 'sidekick'"
  end
  if not EXPORT_FORMATS[c.export.format] then
    return nil, "export.format must be 'prompt', 'md', or 'json'"
  end
  err = unknown(c.export, { target = true, format = true }, "export")
  if err then return nil, err end
  for _, key in ipairs({ "context_lines", "max_render_lines" }) do
    local v = c[key]
    if type(v) ~= "number" or v ~= math.floor(v) or v < 1 then return nil, key .. " must be a positive integer" end
  end
  return c, nil
end

function M.defaults() return vim.deepcopy(defaults()) end

-- Merge `opts` over `base` (or defaults) and validate. Returns config, err.
function M.resolve(opts, base)
  if opts ~= nil and type(opts) ~= "table" then return nil, "setup options must be a table or nil" end
  if base ~= nil and type(base) ~= "table" then return nil, "base config must be a table or nil" end
  local err = opts and unknown(opts, TOP)
  if err then return nil, err end
  local cfg = defaults()
  local function merge(value)
    for key, val in pairs(value) do
      if type(val) == "table" and type(cfg[key]) == "table" then
        for k, v in pairs(val) do cfg[key][k] = vim.deepcopy(v) end
      else
        cfg[key] = vim.deepcopy(val)
      end
    end
  end
  if base then merge(base) end
  if opts then merge(opts) end
  return validate(cfg)
end

return M
