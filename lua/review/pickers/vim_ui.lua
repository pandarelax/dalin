-- Mandatory dependency-free picker fallback.

local M = {}

function M.select(items, opts, on_select)
  items = items or {}
  opts = opts or {}
  if #items == 0 then
    on_select(nil, nil)
    return
  end
  vim.ui.select(items, {
    prompt = opts.prompt or "Select",
    format_item = opts.format_item,
  }, function(choice, index)
    on_select(choice, index)
  end)
end

function M.labels(entries)
  local labels = {}
  for index, entry in ipairs(entries) do
    labels[index] = ("%d. %s [%s]"):format(index, entry.display_label or entry.id, entry.id)
  end
  return labels
end

return M
