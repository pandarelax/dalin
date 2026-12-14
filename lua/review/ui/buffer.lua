-- Shared scratch split lifecycle for review UI buffers.

local M = {}
local owned = {}

function M.open_split(opts)
  opts = opts or {}
  local bufnr = vim.api.nvim_create_buf(false, true)
  vim.bo[bufnr].buftype = "nofile"
  vim.bo[bufnr].bufhidden = "wipe"
  vim.bo[bufnr].swapfile = false
  if opts.filetype and opts.filetype ~= "" then vim.bo[bufnr].filetype = opts.filetype end
  if opts.name then pcall(vim.api.nvim_buf_set_name, bufnr, opts.name) end

  local win
  if opts.split == false then
    win = vim.api.nvim_get_current_win()
    vim.api.nvim_win_set_buf(win, bufnr)
  else
    vim.cmd(type(opts.split) == "string" and opts.split or "botright split")
    win = vim.api.nvim_get_current_win()
    vim.api.nvim_win_set_buf(win, bufnr)
  end
  owned[bufnr] = { win = win }
  return bufnr, win
end

function M.set_lines(bufnr, lines)
  local was_modifiable = vim.bo[bufnr].modifiable
  local was_readonly = vim.bo[bufnr].readonly
  vim.bo[bufnr].readonly = false
  vim.bo[bufnr].modifiable = true
  vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, lines)
  vim.bo[bufnr].modifiable = was_modifiable
  vim.bo[bufnr].readonly = was_readonly
end

function M.map(bufnr, mode, lhs, rhs, desc)
  vim.keymap.set(mode, lhs, rhs, { buffer = bufnr, nowait = true, desc = desc })
end

function M.close(bufnr)
  local entry = owned[bufnr]
  if entry and entry.win and vim.api.nvim_win_is_valid(entry.win) then
    pcall(vim.api.nvim_win_close, entry.win, true)
  end
  if vim.api.nvim_buf_is_valid(bufnr) then
    pcall(vim.api.nvim_buf_delete, bufnr, { force = true })
  end
  owned[bufnr] = nil
end

function M.close_all()
  local bufnrs = vim.tbl_keys(owned)
  for _, bufnr in ipairs(bufnrs) do M.close(bufnr) end
  owned = {}
end

function M.is_owned(bufnr)
  return owned[bufnr] ~= nil
end

return M
