-- Floating Markdown composer for comments, replies, edits, and PR bodies.
--
-- The buffer contains only the body. A ghost placeholder is shown while empty.
-- Source context is not injected into the editable buffer. Enter inserts a
-- newline; <C-s> saves; Esc/q cancels. Source buffers, undo state, and window
-- options are never changed.

local contracts = require("review.contracts")
local lifecycle = require("review.lifecycle")

local M = {}

local state = {}
local placeholder_ns = vim.api.nvim_create_namespace("efiew_composer_placeholder")

local function buffer_valid(bufnr)
  return type(bufnr) == "number" and vim.api.nvim_buf_is_valid(bufnr)
end

function M.is_composer(bufnr)
  return buffer_valid(bufnr) and state[bufnr] ~= nil
end

local function body_lines(body)
  if body == nil or body == "" then
    return { "" }
  end
  return vim.split(body, "\n", { plain = true })
end

local function anchor_position(info)
  local win = info.source_win
  if not (type(win) == "number" and vim.api.nvim_win_is_valid(win)) then
    return { row = 1, col = 1 }
  end
  local ok, position = pcall(vim.fn.screenpos, win, info.source_line, info.source_col)
  if not ok or type(position) ~= "table" or position.row == 0 then
    return { row = 1, col = 1 }
  end
  return position
end

local function window_config(info)
  local width = math.max(20, math.min(info.width or 60, vim.o.columns - 4))
  local height = math.max(1, math.min(vim.api.nvim_buf_line_count(info.bufnr), info.max_height or 10))
  local position = anchor_position(info)
  local row = position.row
  if row + height + 2 > vim.o.lines then
    row = position.row - height - 2
  end
  row = math.max(0, math.min(row, math.max(0, vim.o.lines - height - 3)))
  local col = math.max(0, math.min(position.col - 1, math.max(0, vim.o.columns - width - 3)))
  local title = info.title or "Comment"
  if #title > width - 4 then
    title = title:sub(1, width - 7) .. "..."
  end
  return {
    relative = "editor",
    row = row,
    col = col,
    width = width,
    height = height,
    style = "minimal",
    border = "rounded",
    title = " " .. title .. " ",
    title_pos = "left",
  }
end

local function layout(info)
  if not (type(info.win) == "number" and vim.api.nvim_win_is_valid(info.win)) then
    return
  end
  vim.api.nvim_win_set_config(info.win, window_config(info))
end

local function refresh(bufnr)
  local info = state[bufnr]
  if info == nil or not buffer_valid(bufnr) then
    return
  end
  local lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
  local empty = #lines == 1 and lines[1] == ""
  vim.api.nvim_buf_clear_namespace(bufnr, placeholder_ns, 0, -1)
  if empty then
    vim.api.nvim_buf_set_extmark(bufnr, placeholder_ns, 0, 0, {
      virt_text = { { info.placeholder or "Write a comment…", "Comment" } },
      virt_text_pos = "overlay",
      hl_eol = false,
      priority = 10,
    })
  end
  layout(info)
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

function M.body(bufnr)
  if not M.is_composer(bufnr) then
    return nil
  end
  return table.concat(vim.api.nvim_buf_get_lines(bufnr, 0, -1, false), "\n")
end

function M.set_body(bufnr, body)
  if not M.is_composer(bufnr) then
    return contracts.err("invalid_request", "not a composer buffer")
  end
  vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, body_lines(body))
  refresh(bufnr)
  return contracts.ok(true)
end

function M.is_dirty(bufnr)
  if not M.is_composer(bufnr) then
    return false
  end
  return M.body(bufnr) ~= state[bufnr].initial_body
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

  local source_win = vim.api.nvim_get_current_win()
  local cursor = vim.api.nvim_win_get_cursor(source_win)
  local bufnr = vim.api.nvim_create_buf(false, true)
  local initial_body = opts.body or ""
  vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, body_lines(initial_body))
  vim.bo[bufnr].buftype = "nofile"
  vim.bo[bufnr].bufhidden = "wipe"
  vim.bo[bufnr].swapfile = false
  vim.bo[bufnr].filetype = "markdown"

  local info = {
    opts = opts,
    bufnr = bufnr,
    source_win = source_win,
    source_line = cursor[1],
    source_col = math.max(1, cursor[2] + 1),
    body_start = 1,
    initial_body = initial_body,
    saving = false,
    placeholder = opts.placeholder or "Write a comment…",
    title = opts.title or "Comment",
    width = opts.width or 60,
    max_height = opts.max_height or 10,
  }
  state[bufnr] = info
  local config = window_config(info)
  local ok, win = pcall(vim.api.nvim_open_win, bufnr, true, config)
  if not ok then
    state[bufnr] = nil
    pcall(vim.api.nvim_buf_delete, bufnr, { force = true })
    return contracts.err("invalid_request", "could not open composer window", { error = tostring(win) })
  end
  info.win = win
  vim.b[bufnr].efiew_composer = true
  vim.wo[win].wrap = true
  vim.wo[win].linebreak = true
  vim.wo[win].cursorline = false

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
  map("n", "<Esc>", function()
    M.close(bufnr)
  end, "efiew close composer")

  vim.api.nvim_buf_attach(bufnr, false, {
    on_lines = function()
      vim.schedule(function()
        if buffer_valid(bufnr) then
          refresh(bufnr)
        end
      end)
    end,
  })
  refresh(bufnr)
  local last_line = vim.api.nvim_buf_line_count(bufnr)
  local last = vim.api.nvim_buf_get_lines(bufnr, last_line - 1, last_line, false)[1] or ""
  pcall(vim.api.nvim_win_set_cursor, win, { last_line, #last })

  lifecycle.own_buffer(bufnr, { scratch = true, kind = "composer" })
  lifecycle.own_window(win, { close = true })
  if opts.insert ~= false and #vim.api.nvim_list_uis() > 0 then
    vim.cmd.startinsert()
  end
  return contracts.ok({ bufnr = bufnr, win = win, body_start = 1 })
end

return M
