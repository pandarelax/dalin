-- Native Markdown composer for comments, replies, and edits.
--
-- Source context is captured before focus moves and rendered separately from
-- the editable Markdown body. Only body lines are submitted. Normal-mode q
-- closes (with save/discard/cancel for changed bodies); insert-mode q is text.

local contracts = require("review.contracts")
local lifecycle = require("review.lifecycle")

local M = {}

local state = {}
local BODY_MARKER = "-- body (Markdown)"

local function buffer_valid(bufnr)
  return type(bufnr) == "number" and vim.api.nvim_buf_is_valid(bufnr)
end

function M.is_composer(bufnr)
  return buffer_valid(bufnr) and state[bufnr] ~= nil
end

local function lines_for(opts)
  local lines = {
    "-- " .. (opts.title or "efiew comment"),
    "-- source context (read-only)",
  }
  local context = opts.context or {}
  if #context == 0 then
    lines[#lines + 1] = "-- (no source context)"
  else
    for _, line in ipairs(context) do
      lines[#lines + 1] = line
    end
  end
  lines[#lines + 1] = BODY_MARKER
  local body = opts.body or ""
  for _, line in ipairs(vim.split(body, "\n", { plain = true })) do
    lines[#lines + 1] = line
  end
  if #lines > 0 and lines[#lines] == "" and body == "" then
    table.remove(lines)
  end
  return lines
end

function M.body(bufnr)
  if not M.is_composer(bufnr) then
    return nil
  end
  local info = state[bufnr]
  local lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
  local body = {}
  for index = info.body_start, #lines do
    body[#body + 1] = lines[index]
  end
  return table.concat(body, "\n")
end

function M.set_body(bufnr, body)
  if not M.is_composer(bufnr) then
    return contracts.err("invalid_request", "not a composer buffer")
  end
  local info = state[bufnr]
  local lines = vim.api.nvim_buf_get_lines(bufnr, 0, info.body_start - 1, false)
  for _, line in ipairs(vim.split(body, "\n", { plain = true })) do
    lines[#lines + 1] = line
  end
  vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, lines)
  return contracts.ok(true)
end

function M.is_dirty(bufnr)
  if not M.is_composer(bufnr) then
    return false
  end
  return M.body(bufnr) ~= state[bufnr].initial_body
end

local function close_buffer(bufnr)
  local info = state[bufnr]
  if not info then
    return
  end
  state[bufnr] = nil
  if info.win and vim.api.nvim_win_is_valid(info.win) then
    pcall(vim.api.nvim_win_close, info.win, true)
  end
  if vim.api.nvim_buf_is_valid(bufnr) then
    pcall(vim.api.nvim_buf_delete, bufnr, { force = true })
  end
end

local function finish(bufnr, result)
  local info = state[bufnr]
  if not info then
    return
  end
  if not result.ok then
    vim.notify("efiew: " .. result.error.message, vim.log.levels.ERROR)
    info.saving = false
    return
  end
  close_buffer(bufnr)
end

function M.save(bufnr)
  if not M.is_composer(bufnr) then
    return contracts.err("invalid_request", "not a composer buffer")
  end
  local info = state[bufnr]
  if info.saving then
    return contracts.ok(true)
  end
  info.saving = true
  local body = M.body(bufnr)
  local completed = false
  local function done(result)
    if completed then
      return
    end
    completed = true
    finish(bufnr, result)
  end
  local ok, returned = pcall(info.opts.on_submit, body, done)
  if not ok then
    info.saving = false
    return contracts.err("invalid_request", "composer submit failed", { error = tostring(returned) })
  end
  if contracts.is_result(returned) then
    done(returned)
  end
  return contracts.ok(true)
end

function M.discard(bufnr)
  if not M.is_composer(bufnr) then
    return contracts.err("invalid_request", "not a composer buffer")
  end
  if M.is_dirty(bufnr) and state[bufnr].opts.on_discard then
    state[bufnr].opts.on_discard()
  end
  close_buffer(bufnr)
  return contracts.ok(true)
end

function M.close(bufnr, choice)
  if not M.is_composer(bufnr) then
    return contracts.err("invalid_request", "not a composer buffer")
  end
  if not M.is_dirty(bufnr) then
    return M.discard(bufnr)
  end
  if choice == "save" then
    return M.save(bufnr)
  elseif choice == "discard" then
    return M.discard(bufnr)
  elseif choice == "cancel" then
    return contracts.ok(false)
  end

  vim.ui.select({ "Save", "Discard", "Cancel" }, {
    prompt = "Composer has unsaved changes:",
  }, function(selected)
    if selected == "Save" then
      M.save(bufnr)
    elseif selected == "Discard" then
      M.discard(bufnr)
    end
  end)
  return contracts.ok(true)
end

function M.open(opts)
  opts = opts or {}
  if type(opts.on_submit) ~= "function" then
    return contracts.err("invalid_request", "composer requires on_submit")
  end

  local bufnr = vim.api.nvim_create_buf(false, true)
  local lines = lines_for(opts)
  vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, lines)
  vim.bo[bufnr].buftype = "nofile"
  vim.bo[bufnr].bufhidden = "wipe"
  vim.bo[bufnr].swapfile = false
  vim.bo[bufnr].filetype = "markdown"

  local body_start = #lines
  for index, line in ipairs(lines) do
    if line == BODY_MARKER then
      body_start = index + 1
      break
    end
  end

  local win = nil
  if opts.split ~= false then
    vim.cmd("botright split")
    win = vim.api.nvim_get_current_win()
    vim.api.nvim_win_set_buf(win, bufnr)
  else
    win = vim.api.nvim_get_current_win()
    vim.api.nvim_win_set_buf(win, bufnr)
  end

  state[bufnr] = {
    opts = opts,
    win = win,
    body_start = body_start,
    initial_body = opts.body or "",
    saving = false,
  }
  vim.b[bufnr].efiew_composer = true

  local function map(mode, lhs, rhs, desc)
    vim.keymap.set(mode, lhs, rhs, { buffer = bufnr, desc = desc, nowait = true })
  end
  map("n", "<C-s>", function()
    M.save(bufnr)
  end, "efiew save comment")
  map("i", "<C-s>", function()
    M.save(bufnr)
  end, "efiew save comment")
  map("n", "q", function()
    M.close(bufnr)
  end, "efiew close composer")

  lifecycle.own_buffer(bufnr, { scratch = true, kind = "composer" })
  if win then
    lifecycle.own_window(win, { close = true })
  end

  if opts.cursor == "body" then
    vim.api.nvim_win_set_cursor(win, { math.min(body_start, #lines), 0 })
  end
  return contracts.ok({ bufnr = bufnr, win = win, body_start = body_start })
end

return M
