-- Optional picker facade. The dependency is resolved lazily only when a picker
-- action runs; native vim.ui.select remains the default and fallback.

local contracts = require("review.contracts")
local native = require("review.pickers.vim_ui")

local M = {}

local active = {}

function M.configured_adapter()
  local ok, review = pcall(require, "review")
  if ok and review.is_configured() then
    local config = review.config()
    return config.ui and config.ui.picker or "native"
  end
  return "native"
end

function M.actions(entry)
  local enabled = {}
  local disabled = {}
  for _, action in ipairs(entry.actions or {}) do
    if action.enabled then
      enabled[#enabled + 1] = action.id
    else
      disabled[#disabled + 1] = {
        id = action.id,
        reason = action.disabled_reason or "unavailable",
      }
    end
  end
  return { enabled = enabled, disabled = disabled }
end

function M.items(entries, opts)
  opts = opts or {}
  local items = {}
  for _, entry in ipairs(entries or {}) do
    local include = true
    if opts.resolution ~= nil and entry.resolution ~= opts.resolution then
      include = false
    end
    if opts.path ~= nil and entry.path ~= opts.path then
      include = false
    end
    if opts.type ~= nil and entry.type ~= opts.type then
      include = false
    end
    if opts.draft_only == true and not entry.has_draft then
      include = false
    end
    if include then
      items[#items + 1] = {
        id = entry.id,
        text = entry.display_label or entry.id,
        entry = entry,
        actions = M.actions(entry),
        target = {
          path = entry.path,
          line = entry.current and entry.current.start_line or entry.start_line,
        },
      }
    end
  end
  return items
end

function M.invoke(entry, action_id, handlers, done)
  local action = nil
  for _, candidate in ipairs(entry.actions or {}) do
    if candidate.id == action_id then
      action = candidate
      break
    end
  end
  if action == nil then
    return contracts.err("invalid_action", "picker action is not available", { action = action_id })
  end
  if not action.enabled then
    return contracts.err("invalid_action", "picker action is disabled", {
      action = action_id,
      reason = action.disabled_reason,
    })
  end
  local handler = handlers and handlers[action_id]
  if type(handler) ~= "function" then
    return contracts.err("invalid_action", "picker action has no domain handler", { action = action_id })
  end
  return handler(entry, action, done)
end

function M.close_all()
  for _, picker in ipairs(active) do
    if type(picker) == "table" and type(picker.close) == "function" then
      pcall(picker.close, picker)
    end
  end
  active = {}
  return contracts.ok(true)
end

function M.select(items, opts, on_select)
  opts = opts or {}
  local requested = opts.adapter or M.configured_adapter()
  if requested == "native" then
    native.select(items, opts, on_select)
    return { adapter = "native" }
  end
  local ok, snacks = pcall(require, "review.pickers.snacks")
  local available = ok and snacks.available()
  if not available then
    native.select(items, opts, on_select)
    local warning = {
      code = "picker_unavailable",
      message = "Snacks picker is unavailable; using the native picker",
      adapter = requested,
    }
    if opts.warn ~= false and #vim.api.nvim_list_uis() > 0 then
      vim.notify("efiew: " .. warning.message, vim.log.levels.WARN)
    end
    return { adapter = "native", fallback_reason = warning }
  end
  local handle = snacks.select(items, opts, on_select)
  if type(handle) == "table" then
    active[#active + 1] = handle
  end
  return { adapter = "snacks", handle = handle }
end

return M
