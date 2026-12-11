-- Optional Snacks picker adapter. This module is loaded lazily; core review
-- never requires it. It only presents normalized items and delegates actions to
-- the caller's domain handlers.

local contracts = require("review.contracts")

local M = {}

function M.available()
  local ok, snacks = pcall(require, "snacks")
  return ok
    and type(snacks) == "table"
    and type(snacks.picker) == "table"
    and type(snacks.picker.pick) == "function"
end

function M.actions(entry)
  local enabled, disabled = {}, {}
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

function M.select(items, opts, on_select)
  opts = opts or {}
  if not M.available() then
    return contracts.err("picker_unavailable", "Snacks picker is not available")
  end
  local snacks = require("snacks")
  local picker = snacks.picker.pick({
    title = opts.prompt or "efiew",
    items = items,
    preview = opts.preview or "preview",
    format = function(item)
      return { { item.text or item.id or tostring(item), "Normal" } }
    end,
    confirm = function(_, item)
      if item ~= nil then
        on_select(item, item.index or item.id)
      else
        on_select(nil, nil)
      end
    end,
  })
  return picker
end

return M
