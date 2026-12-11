-- Dependency-free discovery surfaces: action panel, explorer, navigation.
-- All state comes from normalized API entries; filtering never invents state.

local api = require("review.api")
local lifecycle = require("review.lifecycle")
local picker = require("review.pickers")
local thread_view = require("review.ui.thread")

local M = {}

local panel_state = {}
local explorer_state = {}

local function buffer_valid(bufnr)
  return type(bufnr) == "number" and vim.api.nvim_buf_is_valid(bufnr)
end

local function open_scratch(opts, name, filetype)
  local bufnr = vim.api.nvim_create_buf(false, true)
  vim.bo[bufnr].buftype = "nofile"
  vim.bo[bufnr].bufhidden = "wipe"
  vim.bo[bufnr].swapfile = false
  vim.bo[bufnr].filetype = filetype or "markdown"
  pcall(vim.api.nvim_buf_set_name, bufnr, name)
  local win = nil
  if opts.split ~= false then
    vim.cmd("botright split")
    win = vim.api.nvim_get_current_win()
    vim.api.nvim_win_set_buf(win, bufnr)
  else
    win = vim.api.nvim_get_current_win()
    vim.api.nvim_win_set_buf(win, bufnr)
  end
  lifecycle.own_buffer(bufnr, { scratch = true })
  lifecycle.own_window(win, { close = true })
  return bufnr, win
end

local function set_lines(bufnr, lines)
  vim.bo[bufnr].modifiable = true
  vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, lines)
  vim.bo[bufnr].modifiable = false
end

local function close_view(bufnr, state)
  state[bufnr] = nil
  if buffer_valid(bufnr) then
    pcall(vim.api.nvim_buf_delete, bufnr, { force = true })
  end
end

local function sort_entries(entries)
  table.sort(entries, function(left, right)
    if left.path ~= right.path then
      return left.path < right.path
    end
    local left_line = left.start_line or math.huge
    local right_line = right.start_line or math.huge
    if left_line ~= right_line then
      return left_line < right_line
    end
    return left.id < right.id
  end)
  return entries
end

function M.panel_lines(opts)
  local entries = opts.entries or {}
  local unresolved = 0
  local addressed = 0
  local drafts = 0
  for _, entry in ipairs(entries) do
    if not entry.deleted and entry.resolution == "open" then
      unresolved = unresolved + 1
      if entry.disposition == "addressed" then
        addressed = addressed + 1
      end
    end
    if entry.has_draft then
      drafts = drafts + 1
    end
  end
  local lines = {
    "# efiew review",
    "-- session: " .. (opts.session_name or opts.session_id or "review"),
    "-- context: " .. (opts.context or "local checkout"),
    "-- unresolved: " .. unresolved .. " (awaiting verification: " .. addressed .. ")",
    "-- local drafts: " .. drafts,
    "",
    "## Actions",
    "  c  comment at cursor / selection",
    "  t  open conversations",
    "  f  files and explorer",
    "  d  diff",
    "  x  export (not implemented yet)",
    "  ?  help",
    "  q  close panel",
    "",
    "## Queues",
    "  needs action: " .. (unresolved - addressed),
    "  awaiting verification: " .. addressed,
    "  resolved: " .. (opts.resolved_count or 0),
    "  uncertain anchors: " .. (opts.uncertain_count or 0),
  }
  return lines
end

function M.open_panel(opts)
  opts = opts or {}
  local lines = M.panel_lines(opts)
  local bufnr, win = open_scratch(opts, "efiew://actions", "markdown")
  set_lines(bufnr, lines)
  panel_state[bufnr] = { opts = opts, win = win }
  local function map(lhs, rhs, desc)
    vim.keymap.set("n", lhs, rhs, { buffer = bufnr, desc = desc, nowait = true })
  end
  map("q", function()
    close_view(bufnr, panel_state)
  end, "efiew close panel")
  map("c", function()
    if opts.handlers and opts.handlers.comment then
      opts.handlers.comment()
    else
      vim.notify("efiew: no comment handler is attached to this view", vim.log.levels.WARN)
    end
  end, "efiew comment")
  map("t", function()
    if opts.handlers and opts.handlers.threads then
      opts.handlers.threads()
    else
      M.open_explorer(opts)
    end
  end, "efiew threads")
  map("f", function()
    M.open_explorer(opts)
  end, "efiew explorer")
  map("d", function()
    if opts.handlers and opts.handlers.diff then
      opts.handlers.diff()
    else
      vim.notify("efiew: no diff handler is attached to this panel", vim.log.levels.WARN)
    end
  end, "efiew diff")
  map("?", function()
    vim.notify("efiew panel: c comment, t threads, f files, d diff, q close", vim.log.levels.INFO)
  end, "efiew help")
  return { ok = true, value = { bufnr = bufnr, win = win } }
end

function M.filter(entries, filters)
  filters = filters or {}
  local selected = {}
  for _, entry in ipairs(entries) do
    local include = not entry.deleted or filters.include_deleted == true
    if entry.deleted and filters.include_deleted ~= true then
      include = false
    end
    if filters.resolution and filters.resolution ~= "all" and entry.resolution ~= filters.resolution then
      include = false
    end
    if filters.disposition and entry.disposition ~= filters.disposition then
      include = false
    end
    if filters.anchor_state and entry.anchor_state ~= filters.anchor_state then
      include = false
    end
    if filters.path and entry.path ~= filters.path then
      include = false
    end
    if filters.type and entry.type ~= filters.type then
      include = false
    end
    if filters.scope and entry.scope ~= filters.scope then
      include = false
    end
    if include then
      selected[#selected + 1] = entry
    end
  end
  return sort_entries(selected)
end

function M.queues(entries)
  local queues = {
    needs_action = {},
    awaiting_verification = {},
    resolved = {},
    uncertain = {},
    drafts = {},
  }
  for _, entry in ipairs(entries) do
    if entry.resolution == "open" then
      if entry.disposition == "addressed" then
        queues.awaiting_verification[#queues.awaiting_verification + 1] = entry
      else
        queues.needs_action[#queues.needs_action + 1] = entry
      end
    else
      queues.resolved[#queues.resolved + 1] = entry
    end
    if entry.anchor_state == "ambiguous"
      or entry.anchor_state == "missing"
      or entry.anchor_state == "outdated"
    then
      queues.uncertain[#queues.uncertain + 1] = entry
    end
    if entry.has_draft then
      queues.drafts[#queues.drafts + 1] = entry
    end
  end
  return queues
end

function M.render(entries, opts)
  opts = opts or {}
  local sorted = sort_entries(vim.deepcopy(entries or {}))
  local queues = M.queues(sorted)
  local changed = {}
  for _, path in ipairs(opts.changed_files or {}) do
    changed[path] = true
  end
  local overlaps = {}
  for _, entry in ipairs(sorted) do
    local key = tostring(entry.path) .. ":" .. tostring(entry.start_line) .. ":" .. tostring(entry.end_line)
    overlaps[key] = (overlaps[key] or 0) + 1
  end

  local lines = { "# Review explorer", "" }
  local line_map = {}
  local files = {}
  for _, entry in ipairs(sorted) do
    files[entry.path] = true
  end
  lines[#lines + 1] = "## Files"
  local file_names = {}
  for path in pairs(files) do
    file_names[#file_names + 1] = path
  end
  table.sort(file_names)
  for _, path in ipairs(file_names) do
    local badge = ""
    local mark = opts.reviewed and opts.reviewed[path]
    if mark then
      badge = mark.valid and " [reviewed]" or (" [review invalid: " .. (mark.reason or "changed") .. "]")
    end
    lines[#lines + 1] = ("  %s  [%s]%s"):format(path, changed[path] and "changed" or "annotated", badge)
  end
  if #file_names == 0 then
    lines[#lines + 1] = "  (no annotated files)"
  end

  local sections = {
    { id = "needs_action", title = "Needs action" },
    { id = "awaiting_verification", title = "Awaiting verification" },
    { id = "uncertain", title = "Uncertain anchors" },
    { id = "resolved", title = "Resolved" },
    { id = "drafts", title = "Local drafts" },
  }
  for _, section in ipairs(sections) do
    lines[#lines + 1] = ""
    lines[#lines + 1] = ("## %s (%d)"):format(section.title, #queues[section.id])
    for _, entry in ipairs(queues[section.id]) do
      local key = tostring(entry.path) .. ":" .. tostring(entry.start_line) .. ":" .. tostring(entry.end_line)
      local overlap = overlaps[key] > 1 and (" [x%d]"):format(overlaps[key]) or ""
      lines[#lines + 1] = ("[%s] %s%s%s %s%s"):format(
        entry.type,
        entry.path,
        entry.start_line and (":" .. entry.start_line) or "",
        entry.end_line and entry.end_line ~= entry.start_line and ("-" .. entry.end_line) or "",
        entry.id,
        overlap
      )
      line_map[#lines] = entry
    end
  end
  return lines, line_map
end

function M.open_explorer(opts)
  opts = opts or {}
  local result = api.entries(opts)
  if not result.ok then
    return result
  end
  local entries = M.filter(result.value.entries, opts.filters or {})
  local lines, line_map = M.render(entries, opts)
  local bufnr, win = open_scratch(opts, "efiew://explorer", "markdown")
  set_lines(bufnr, lines)
  explorer_state[bufnr] = {
    entries = entries,
    line_map = line_map,
    opts = opts,
    win = win,
  }
  local function map(lhs, rhs, desc)
    vim.keymap.set("n", lhs, rhs, { buffer = bufnr, desc = desc, nowait = true })
  end
  map("q", function()
    close_view(bufnr, explorer_state)
  end, "efiew close explorer")
  map("<CR>", function()
    local info = explorer_state[bufnr]
    local entry = info.line_map[vim.api.nvim_win_get_cursor(0)[1]]
    if entry then
      thread_view.open(entry, { handlers = opts.handlers or {} })
    end
  end, "efiew open conversation")
  map("]t", function()
    M.next_entry(bufnr, 1)
  end, "efiew next conversation")
  map("[t", function()
    M.next_entry(bufnr, -1)
  end, "efiew previous conversation")
  return { ok = true, value = { bufnr = bufnr, win = win } }
end

function M.refresh(bufnr, opts)
  opts = opts or {}
  local info = explorer_state[bufnr]
  if not info then
    return { ok = false, error = { code = "invalid_request", message = "not an explorer buffer" } }
  end
  local cursor = vim.api.nvim_win_get_cursor(info.win)[1]
  local current = info.line_map[cursor]
  local result = api.entries(opts)
  if not result.ok then
    return result
  end
  local entries = M.filter(result.value.entries, opts.filters or {})
  local lines, line_map = M.render(entries, opts)
  info.entries = entries
  info.line_map = line_map
  info.opts = opts
  set_lines(bufnr, lines)
  local target = nil
  for index, entry in ipairs(line_map) do
    if current and entry.id == current.id then
      target = index
      break
    end
  end
  target = target or math.min(cursor, #lines)
  pcall(vim.api.nvim_win_set_cursor, info.win, { target, 0 })
  return { ok = true, value = { target = target } }
end

function M.next_entry(bufnr, direction)
  local info = explorer_state[bufnr]
  if not info then
    return nil
  end
  local cursor = vim.api.nvim_win_get_cursor(info.win)[1]
  local rows = {}
  for row in pairs(info.line_map) do
    rows[#rows + 1] = row
  end
  table.sort(rows)
  if #rows == 0 then
    return nil
  end
  local target = rows[1]
  if direction > 0 then
    for _, row in ipairs(rows) do
      if row > cursor then
        target = row
        break
      end
    end
  else
    target = rows[#rows]
    for index = #rows, 1, -1 do
      if rows[index] < cursor then
        target = rows[index]
        break
      end
    end
  end
  vim.api.nvim_win_set_cursor(info.win, { target, 0 })
  return info.line_map[target]
end

function M.pick_thread(entries, on_select)
  return picker.select(entries, { prompt = "Select a conversation" }, on_select)
end

function M.close_panel(bufnr)
  close_view(bufnr, panel_state)
end

function M.close_explorer(bufnr)
  close_view(bufnr, explorer_state)
end

return M
