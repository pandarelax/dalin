-- Live extmark/sign projection for conversation anchors.
--
-- Extmarks are projections, not evidence. They may move after edits, but the
-- original snapshot/range in the domain store is never rewritten from them.

local M = {}

local namespace = vim.api.nvim_create_namespace("efiew_overlays")
local by_buffer = {}
local enabled = true
local signs_enabled = true

function M.set_enabled(value)
  enabled = value == true
end

function M.is_enabled()
  return enabled
end

function M.set_signs_enabled(value)
  signs_enabled = value == true
end

function M.signs_enabled()
  return signs_enabled
end

function M.namespace()
  return namespace
end

function M.clear(bufnr)
  if vim.api.nvim_buf_is_valid(bufnr) then
    vim.api.nvim_buf_clear_namespace(bufnr, namespace, 0, -1)
  end
  by_buffer[bufnr] = nil
end

function M.clear_all()
  for bufnr in pairs(by_buffer) do
    M.clear(bufnr)
  end
end

function M.project(bufnr, entry)
  if not enabled or not vim.api.nvim_buf_is_valid(bufnr) then
    return nil
  end
  local current = entry.current
  if current == nil
    or current.start_line == nil
    or current.end_line == nil
    or (current.state ~= "exact" and current.state ~= "mapped")
  then
    return nil
  end
  local line_count = vim.api.nvim_buf_line_count(bufnr)
  if current.start_line > line_count then
    return nil
  end
  local end_row = math.min(current.end_line, line_count)
  local options = {
    end_row = end_row,
    end_col = 0,
    hl_group = "Visual",
    priority = 10,
  }
  if signs_enabled then
    options.sign_text = "!"
    options.sign_hl_group = "DiagnosticWarn"
  end
  local id = vim.api.nvim_buf_set_extmark(bufnr, namespace, current.start_line - 1, 0, options)
  by_buffer[bufnr] = by_buffer[bufnr] or {}
  by_buffer[bufnr][entry.id] = id
  return id
end

function M.get(bufnr, thread_id)
  if by_buffer[bufnr] == nil then
    return nil
  end
  return by_buffer[bufnr][thread_id]
end

function M.refresh(bufnr, entries)
  M.clear(bufnr)
  for _, entry in ipairs(entries or {}) do
    M.project(bufnr, entry)
  end
end

return M
