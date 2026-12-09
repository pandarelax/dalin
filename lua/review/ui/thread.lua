-- Conversation split and overlapping-thread selection.
--
-- The view is driven by normalized domain entries. It never edits source text
-- and never picks one overlapping thread silently.

local contracts = require("review.contracts")
local lifecycle = require("review.lifecycle")
local composer = require("review.ui.composer")

local M = {}

local state = {}

local function buffer_valid(bufnr)
  return type(bufnr) == "number" and vim.api.nvim_buf_is_valid(bufnr)
end

function M.is_thread(bufnr)
  return buffer_valid(bufnr) and state[bufnr] ~= nil
end

local function range_text(entry)
  if entry.start_line == nil then
    return ""
  end
  if entry.end_line == entry.start_line then
    return ":" .. entry.start_line
  end
  return (":%d-%d"):format(entry.start_line, entry.end_line)
end

function M.render_lines(entry)
  local lines = {}
  local comment_lines = {}

  lines[#lines + 1] = ("# %s %s%s [%s]"):format(entry.type, entry.path, range_text(entry), entry.resolution)
  lines[#lines + 1] = ("-- anchor: %s / %s / %s"):format(
    entry.scope,
    entry.anchor_state,
    entry.availability
  )
  lines[#lines + 1] = ""
  lines[#lines + 1] = "## Original evidence"
  local original = entry.original or {}
  for _, line in ipairs(original.context_before or {}) do
    lines[#lines + 1] = "  " .. line
  end
  if #(original.selected_lines or {}) > 0 then
    for _, line in ipairs(original.selected_lines) do
      lines[#lines + 1] = "> " .. line
    end
  elseif entry.scope == "file" then
    lines[#lines + 1] = "  (file-level conversation)"
  else
    lines[#lines + 1] = "  (original lines unavailable)"
  end
  for _, line in ipairs(original.context_after or {}) do
    lines[#lines + 1] = "  " .. line
  end

  lines[#lines + 1] = ""
  lines[#lines + 1] = "## Current"
  if entry.current and entry.current.start_line ~= nil then
    lines[#lines + 1] = ("  %s:%d-%d (%s)"):format(
      entry.current.path,
      entry.current.start_line,
      entry.current.end_line,
      entry.current.state
    )
  else
    lines[#lines + 1] = ("  no canonical location (%s)"):format(
      entry.current and entry.current.state or "missing"
    )
  end
  if entry.current and entry.current.reason then
    lines[#lines + 1] = "  reason: " .. entry.current.reason
  end
  if entry.deleted then
    lines[#lines + 1] = "  (locally deleted)"
  end

  lines[#lines + 1] = ""
  lines[#lines + 1] = "## Comments"
  for _, comment in ipairs(entry.comments or {}) do
    local marker = comment.deleted and " [deleted]" or ""
    local edited = comment.edited and " [edited]" or ""
    comment_lines[#lines + 1] = comment.id
    lines[#lines + 1] = ("[%s]%s%s"):format(comment.author and comment.author.name or "author", edited, marker)
    for _, line in ipairs(vim.split(comment.body or "", "\n", { plain = true })) do
      lines[#lines + 1] = "  " .. line
    end
    lines[#lines + 1] = ""
  end

  if #(entry.reports or {}) > 0 then
    lines[#lines + 1] = "## Agent reports"
    for _, report in ipairs(entry.reports) do
      local historical = report.historical or report.applicable_to_current == false
      lines[#lines + 1] = ("[%s]%s inspected %s"):format(
        report.state,
        historical and " (historical)" or "",
        report.inspected_revision_id or "?"
      )
      for _, line in ipairs(vim.split(report.body or "", "\n", { plain = true })) do
        lines[#lines + 1] = "  " .. line
      end
      lines[#lines + 1] = ""
    end
  end

  lines[#lines + 1] = "## Actions (buffer-local)"
  for _, action in ipairs(entry.actions or {}) do
    if action.enabled then
      lines[#lines + 1] = "  " .. action.id
    else
      lines[#lines + 1] = ("  %s (disabled: %s)"):format(action.id, action.disabled_reason or "unavailable")
    end
  end

  return lines, comment_lines
end

local function set_lines(bufnr, lines)
  vim.bo[bufnr].modifiable = true
  vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, lines)
  vim.bo[bufnr].modifiable = false
end

function M.action(entry, id)
  for _, action in ipairs(entry.actions or {}) do
    if action.id == id then
      return action
    end
  end
  return nil
end

local function finish_action(bufnr, result)
  if not result.ok then
    vim.notify("efiew: " .. result.error.message, vim.log.levels.ERROR)
    return
  end
  if result.value and result.value.entry then
    M.refresh(bufnr, result.value.entry)
  end
end

local function invoke(bufnr, handler, first, second)
  local completed = false
  local function done(result)
    if completed then
      return
    end
    completed = true
    finish_action(bufnr, result)
  end
  local ok, returned
  if second == nil then
    ok, returned = pcall(handler, first, done)
  else
    ok, returned = pcall(handler, first, second, done)
  end
  if not ok then
    vim.notify("efiew: " .. tostring(returned), vim.log.levels.ERROR)
    return
  end
  if contracts.is_result(returned) then
    done(returned)
  end
end

local function context_lines(entry)
  local context = {}
  for _, line in ipairs(entry.original.context_before or {}) do
    context[#context + 1] = line
  end
  for _, line in ipairs(entry.original.selected_lines or {}) do
    context[#context + 1] = line
  end
  for _, line in ipairs(entry.original.context_after or {}) do
    context[#context + 1] = line
  end
  return context
end

local function submit_with(handler, first, body, done, view_bufnr)
  local completed = false
  local function finish(result)
    if completed then
      return
    end
    completed = true
    if result.ok then
      finish_action(view_bufnr, result)
    end
    done(result)
  end
  local ok, returned = pcall(handler, first, body, finish)
  if not ok then
    done(contracts.err("invalid_request", "composer handler failed", { error = tostring(returned) }))
    return
  end
  if contracts.is_result(returned) then
    finish(returned)
  end
end

local function open_reply(bufnr)
  local info = state[bufnr]
  local action = M.action(info.entry, "reply")
  if not action or not action.enabled then
    vim.notify("efiew: reply disabled: " .. (action and action.disabled_reason or "unavailable"), vim.log.levels.WARN)
    return
  end
  local opener = info.handlers.reply
  if opener == nil then
    vim.notify("efiew: reply handler is not available", vim.log.levels.WARN)
    return
  end
  composer.open({
    title = "Reply to " .. info.entry.display_label,
    context = context_lines(info.entry),
    body = "",
    on_submit = function(body, done)
      submit_with(opener, info.entry, body, done, bufnr)
    end,
  })
end

local function open_edit(bufnr)
  local info = state[bufnr]
  local cursor = vim.api.nvim_win_get_cursor(0)[1]
  local comment_id = info.comment_lines[cursor]
  if comment_id == nil then
    vim.notify("efiew: place the cursor on a comment header to edit", vim.log.levels.WARN)
    return
  end
  local target = nil
  for _, comment in ipairs(info.entry.comments or {}) do
    if comment.id == comment_id then
      target = comment
      break
    end
  end
  if not target or target.deleted then
    vim.notify("efiew: comment cannot be edited", vim.log.levels.WARN)
    return
  end
  local handler = info.handlers.edit
  if handler == nil then
    vim.notify("efiew: edit handler is not available", vim.log.levels.WARN)
    return
  end
  composer.open({
    title = "Edit comment",
    context = context_lines(info.entry),
    body = target.body,
    on_submit = function(body, done)
      submit_with(handler, target, body, done, bufnr)
    end,
  })
end

local function run_named(bufnr, action_id, handler_id)
  local info = state[bufnr]
  local action = M.action(info.entry, action_id)
  if not action or not action.enabled then
    vim.notify(
      "efiew: " .. action_id .. " disabled: " .. (action and action.disabled_reason or "unavailable"),
      vim.log.levels.WARN
    )
    return
  end
  local handler = info.handlers[handler_id]
  if handler == nil then
    vim.notify("efiew: " .. action_id .. " handler is not available", vim.log.levels.WARN)
    return
  end
  invoke(bufnr, handler, info.entry)
end

local function run_apply(bufnr)
  local info = state[bufnr]
  local action = M.action(info.entry, "apply")
  if not action or not action.enabled then
    vim.notify(
      "efiew: apply disabled: " .. (action and action.disabled_reason or "unavailable"),
      vim.log.levels.WARN
    )
    return
  end
  local suggestion_comment = nil
  for _, comment in ipairs(info.entry.comments or {}) do
    if comment.suggestion and not comment.deleted then
      suggestion_comment = comment
      break
    end
  end
  if suggestion_comment == nil then
    vim.notify("efiew: no suggestion payload", vim.log.levels.WARN)
    return
  end
  local handler = info.handlers.apply
  if handler == nil then
    vim.notify("efiew: apply handler is not available", vim.log.levels.WARN)
    return
  end
  invoke(bufnr, handler, info.entry, suggestion_comment)
end

function M.reply(bufnr)
  open_reply(bufnr)
end

function M.edit(bufnr)
  open_edit(bufnr)
end

function M.resolve(bufnr)
  run_named(bufnr, "resolve", "resolve")
end

function M.reopen(bufnr)
  run_named(bufnr, "reopen", "reopen")
end

function M.open(entry, opts)
  opts = opts or {}
  if type(entry) ~= "table" then
    return contracts.err("invalid_request", "thread view requires an entry")
  end
  local bufnr = vim.api.nvim_create_buf(false, true)
  vim.bo[bufnr].buftype = "nofile"
  vim.bo[bufnr].bufhidden = "wipe"
  vim.bo[bufnr].swapfile = false
  vim.bo[bufnr].filetype = "markdown"

  local lines, comment_lines = M.render_lines(entry)
  set_lines(bufnr, lines)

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
    entry = entry,
    win = win,
    handlers = opts.handlers or {},
    comment_lines = comment_lines,
  }
  vim.b[bufnr].efiew_thread = true

  local function map(lhs, rhs, desc)
    vim.keymap.set("n", lhs, rhs, { buffer = bufnr, desc = desc, nowait = true })
  end
  map("q", function()
    M.close(bufnr)
  end, "efiew close thread")
  map("r", function()
    open_reply(bufnr)
  end, "efiew reply")
  map("e", function()
    open_edit(bufnr)
  end, "efiew edit comment")
  map("x", function()
    run_named(bufnr, "resolve", "resolve")
  end, "efiew resolve")
  map("X", function()
    run_named(bufnr, "reopen", "reopen")
  end, "efiew reopen")
  map("a", function()
    run_apply(bufnr)
  end, "efiew apply suggestion")
  map("?", function()
    vim.notify("efiew thread: q close, r reply, e edit, x resolve, X reopen", vim.log.levels.INFO)
  end, "efiew help")

  lifecycle.own_buffer(bufnr, { scratch = true })
  lifecycle.own_window(win, { close = true })
  return contracts.ok({ bufnr = bufnr, win = win })
end

function M.refresh(bufnr, entry)
  if not M.is_thread(bufnr) then
    return contracts.err("invalid_request", "not a thread buffer")
  end
  local info = state[bufnr]
  local cursor = vim.api.nvim_win_get_cursor(info.win)
  local lines, comment_lines = M.render_lines(entry)
  info.entry = entry
  info.comment_lines = comment_lines
  set_lines(bufnr, lines)
  pcall(vim.api.nvim_win_set_cursor, info.win, {
    math.min(cursor[1], #lines),
    cursor[2],
  })
  return contracts.ok(true)
end

function M.close(bufnr)
  if not M.is_thread(bufnr) then
    return contracts.err("invalid_request", "not a thread buffer")
  end
  local info = state[bufnr]
  state[bufnr] = nil
  if info.win and vim.api.nvim_win_is_valid(info.win) then
    pcall(vim.api.nvim_win_close, info.win, true)
  end
  if vim.api.nvim_buf_is_valid(bufnr) then
    pcall(vim.api.nvim_buf_delete, bufnr, { force = true })
  end
  return contracts.ok(true)
end

-- Overlapping threads always produce a chooser; a single entry is returned
-- directly and an empty list selects nothing.
function M.select(entries, on_select)
  if type(entries) ~= "table" then
    on_select(nil)
    return
  end
  if #entries == 0 then
    on_select(nil)
    return
  end
  if #entries == 1 then
    on_select(entries[1])
    return
  end
  local labels = {}
  for index, entry in ipairs(entries) do
    labels[index] = ("%d. %s [%s]"):format(index, entry.display_label, entry.id)
  end
  vim.ui.select(labels, { prompt = "Select a conversation" }, function(_, index)
    on_select(index and entries[index] or nil)
  end)
end

return M
