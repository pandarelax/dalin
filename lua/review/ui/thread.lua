-- Clean thread split view with buffer-local actions.

local composer = require("review.ui.composer")
local ui_buffer = require("review.ui.buffer")
local M = {}
local state = {}

local FOOTER = "r reply · e edit · x resolve/reopen · a apply · y copy · S send · d delete · g jump · q close · ? help"

local function author_name(comment)
  if type(comment.author) == "table" then return comment.author.name or "author" end
  if type(comment.author) == "string" and comment.author ~= "" then return comment.author end
  return "author"
end

local function comment_lines(thread, lines)
  local map = {}
  for _, comment in ipairs(thread.comments or {}) do
    local edited = comment.edited_at and " [edited]" or ""
    local local_marker = (comment.remote == nil and thread.remote ~= nil) and " [local]" or ""
    lines[#lines + 1] = ("**%s**%s%s"):format(author_name(comment), edited, local_marker)
    map[#lines] = comment.id
    for _, line in ipairs(vim.split(comment.body or "", "\n", { plain = true })) do
      lines[#lines + 1] = line
      map[#lines] = comment.id
    end
    if comment.suggestion then
      for _, line in ipairs(comment.suggestion.original_lines or {}) do
        lines[#lines + 1] = "- " .. line
        map[#lines] = comment.id
      end
      for _, line in ipairs(comment.suggestion.replacement_lines or {}) do
        lines[#lines + 1] = "+ " .. line
        map[#lines] = comment.id
      end
    end
    lines[#lines + 1] = ""
  end
  return map
end

function M.render_lines(thread)
  local lines = {}
  local anchor = thread.anchor or {}
  local original = anchor.original or {}
  local current = anchor.current or {}
  local path = current.path or original.path or "?"
  local start_line = original.start_line
  local end_line = original.end_line or start_line
  if current.start_line and (current.state == "exact" or current.state == "mapped") then
    start_line, end_line = current.start_line, current.end_line or current.start_line
  end
  local range = ""
  if anchor.scope ~= "file" and type(start_line) == "number" then
    range = start_line == (end_line or start_line) and (":" .. start_line) or (":%d-%d"):format(start_line, end_line)
  end
  local cstate = current.state or "exact"
  local badge = (cstate ~= "exact" and cstate ~= "mapped") and (" [" .. cstate .. "]") or ""
  lines[#lines + 1] = ("# [%s] %s%s (%s)%s"):format(
    thread.type or "issue", path, range, thread.resolution or "open", badge
  )

  if anchor.scope == "file" then
    lines[#lines + 1] = "(file-level comment)"
  else
    for _, line in ipairs(original.context_before or {}) do lines[#lines + 1] = "  " .. line end
    for _, line in ipairs(original.selected_lines or {}) do lines[#lines + 1] = "> " .. line end
    for _, line in ipairs(original.context_after or {}) do lines[#lines + 1] = "  " .. line end
  end

  lines[#lines + 1] = ""
  local row_to_comment = comment_lines(thread, lines)

  if #(thread.reports or {}) > 0 then
    lines[#lines + 1] = "## Reports"
    for _, report in ipairs(thread.reports) do
      local author = author_name(report.actor)
      local body = report.body ~= nil and report.body ~= "" and (" — " .. report.body) or ""
      lines[#lines + 1] = ("- [%s] %s%s"):format(report.state or "report", author, body)
    end
    lines[#lines + 1] = ""
  end
  lines[#lines + 1] = FOOTER
  return lines, row_to_comment
end

function M.is_thread(bufnr)
  return type(bufnr) == "number" and vim.api.nvim_buf_is_valid(bufnr) and state[bufnr] ~= nil
end

local function close(bufnr)
  state[bufnr] = nil
  ui_buffer.close(bufnr)
  return true, nil
end

function M.close(bufnr)
  if not M.is_thread(bufnr) then return nil, "not a thread buffer" end
  return close(bufnr)
end

function M.close_all()
  for _, bufnr in ipairs(vim.tbl_keys(state)) do close(bufnr) end
  state = {}
end

local function refresh(bufnr, thread)
  local info = state[bufnr]
  if not info then return end
  if type(thread) == "table" and thread.id and thread.comments then info.thread = thread end
  local lines, rows = M.render_lines(info.thread)
  info.comment_lines = rows
  ui_buffer.set_lines(bufnr, lines)
  info.lines = lines
end

function M.refresh(bufnr, thread)
  if not M.is_thread(bufnr) then return nil, "not a thread buffer" end
  refresh(bufnr, thread)
  return true, nil
end

function M.current_thread(bufnr)
  local info = state[bufnr or vim.api.nvim_get_current_buf()]
  return info and info.thread or nil
end

function M.current_comment_id(bufnr)
  local info = state[bufnr or vim.api.nvim_get_current_buf()]
  if not info or not info.win or not vim.api.nvim_win_is_valid(info.win) then return nil end
  if vim.api.nvim_get_current_win() ~= info.win then return nil end
  local row = vim.api.nvim_win_get_cursor(info.win)[1]
  return info.comment_lines and info.comment_lines[row] or nil
end

function M.refresh_by_thread_id(thread)
  if type(thread) ~= "table" or not thread.id then return nil, "thread is required" end
  for _, bufnr in ipairs(vim.tbl_keys(state)) do
    local info = state[bufnr]
    if info and info.thread and info.thread.id == thread.id then
      if thread.deleted_at ~= nil then close(bufnr) else refresh(bufnr, thread) end
    end
  end
  return true, nil
end

local function apply_result(bufnr, result, err, close_after)
  if err then
    vim.notify("efiew: " .. tostring(err), vim.log.levels.ERROR)
    return false
  end
  local info = state[bufnr]
  if not info then return true end
  local updated = result
  if type(updated) == "table" and type(updated.thread) == "table" then updated = updated.thread end
  local on_change = info.on_change
  if close_after then
    close(bufnr)
  else
    refresh(bufnr, type(updated) == "table" and updated.id and updated.comments and updated or nil)
  end
  if type(on_change) == "function" then pcall(on_change) end
  return true
end

local function open_reply(bufnr)
  local info = state[bufnr]
  local handler = info.handlers.reply
  if type(handler) ~= "function" then
    vim.notify("efiew: reply handler is not available", vim.log.levels.WARN)
    return
  end
  composer.open({
    title = "Reply",
    placeholder = "Write a reply…",
    body = "",
    on_submit = function(body)
      local result, err = handler(info.thread, body)
      if err then return nil, err end
      apply_result(bufnr, result, nil, false)
      return true, nil
    end,
  })
end

local function open_edit(bufnr)
  local info = state[bufnr]
  local handler = info.handlers.edit
  if type(handler) ~= "function" then
    vim.notify("efiew: edit handler is not available", vim.log.levels.WARN)
    return
  end
  local row = info.win and vim.api.nvim_win_is_valid(info.win) and vim.api.nvim_win_get_cursor(info.win)[1] or 0
  local target
  local comment_id = info.comment_lines and info.comment_lines[row]
  if comment_id then
    for _, comment in ipairs(info.thread.comments or {}) do
      if comment.id == comment_id then target = comment break end
    end
  end
  if not target then
    local comments = info.thread.comments or {}
    target = comments[#comments]
  end
  if not target then
    vim.notify("efiew: no comment to edit", vim.log.levels.WARN)
    return
  end
  composer.open({
    title = "Edit comment",
    placeholder = "Edit comment…",
    body = target.body or "",
    on_submit = function(body)
      local result, err = handler(info.thread, target, body)
      if err then return nil, err end
      apply_result(bufnr, result, nil, false)
      return true, nil
    end,
  })
end

local function run_handler(bufnr, name, close_after, ...)
  local info = state[bufnr]
  local handler = info.handlers[name]
  if type(handler) ~= "function" then
    vim.notify("efiew: " .. name .. " handler is not available", vim.log.levels.WARN)
    return
  end
  local ok, result, err = pcall(handler, info.thread, ...)
  if not ok then
    vim.notify("efiew: " .. tostring(result), vim.log.levels.ERROR)
    return
  end
  apply_result(bufnr, result, err, close_after)
end

local function toggle_resolution(bufnr)
  local info = state[bufnr]
  local name = (info.thread.resolution or "open") == "resolved" and "reopen" or "resolve"
  run_handler(bufnr, name, false)
end

function M.open(thread, opts)
  opts = opts or {}
  if type(thread) ~= "table" then return nil, nil, "thread view requires a thread" end
  local handlers = opts.handlers or opts
  local bufnr, win = ui_buffer.open_split({
    name = "efiew://thread/" .. tostring(thread.id or "thread"),
    filetype = "markdown",
    split = opts.split,
  })
  local info = {
    thread = thread,
    win = win,
    handlers = handlers,
    on_change = opts.on_change,
    comment_lines = {},
  }
  state[bufnr] = info
  vim.b[bufnr].efiew_thread = true
  refresh(bufnr, thread)
  vim.bo[bufnr].modifiable = false
  vim.bo[bufnr].readonly = true

  local function map(lhs, fn, desc) ui_buffer.map(bufnr, "n", lhs, fn, desc) end
  map("r", function() open_reply(bufnr) end, "efiew reply")
  map("e", function() open_edit(bufnr) end, "efiew edit comment")
  map("x", function() toggle_resolution(bufnr) end, "efiew resolve/reopen")
  map("a", function() run_handler(bufnr, "apply", false) end, "efiew apply suggestion")
  map("y", function() run_handler(bufnr, "export", false, "clipboard") end, "efiew copy thread")
  map("S", function() run_handler(bufnr, "export", false, "sidekick") end, "efiew send thread to sidekick")
  map("d", function() run_handler(bufnr, "delete", true) end, "efiew delete thread")
  map("g", function() run_handler(bufnr, "jump", false) end, "efiew jump to source")
  map("q", function() close(bufnr) end, "efiew close thread")
  map("?", function()
    vim.notify("efiew: " .. FOOTER, vim.log.levels.INFO)
  end, "efiew thread help")
  return bufnr, win, nil
end

return M
