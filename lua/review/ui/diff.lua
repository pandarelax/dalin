-- Clean unified diff viewer and immutable snapshot buffer viewer.

local anchor = require("review.anchor")
local ui_buffer = require("review.ui.buffer")
local M = {}
local state = {}
local seq = 0

local function add_line(lines, row_map, text, row)
  lines[#lines + 1] = text
  row_map[#row_map + 1] = row
end

function M.render(comparison)
  local lines, row_map, hunks = {}, {}, {}
  for _, file in ipairs(comparison.files or {}) do
    local path = file.path or file.path_new or file.path_old or "?"
    local header = ("### %s [%s]"):format(path, file.status or "modified")
    if file.status == "renamed" and file.path_old then header = header .. (" (from %s)"):format(file.path_old) end
    add_line(lines, row_map, header, {
      kind = "header", path_old = file.path_old, path_new = file.path_new,
    })
    for _, hunk in ipairs(file.hunks or {}) do
      local hunk_header = hunk.header or ("@@ -%d,%d +%d,%d @@"):format(
        hunk.old_start or 0, hunk.old_count or 0, hunk.new_start or 0, hunk.new_count or 0
      )
      local header_row = #lines + 1
      add_line(lines, row_map, hunk_header, {
        kind = "header", path_old = file.path_old, path_new = file.path_new,
      })
      local first_row = #lines + 1
      for _, row in ipairs(hunk.rows or {}) do
        local prefix = row.kind == "addition" and "+" or (row.kind == "deletion" and "-" or " ")
        add_line(lines, row_map, prefix .. (row.text or ""), {
          kind = row.kind, path_old = file.path_old, path_new = file.path_new,
          old_line = row.old_line, new_line = row.new_line,
        })
      end
      hunks[#hunks + 1] = {
        header_row = header_row, start_row = first_row, end_row = #lines, path = path,
      }
    end
  end
  return lines, row_map, hunks
end

local function convert(row_map, start_row, end_row, side)
  if type(start_row) ~= "number" or type(end_row) ~= "number" or start_row < 1 or end_row < start_row then
    return nil, "selection range is empty or inverted"
  end
  local target_new = side ~= "old"
  local path, first_line, last_line
  for index = start_row, end_row do
    local row = row_map[index]
    if not row then return nil, "selection is outside the diff" end
    if row.kind == "header" then return nil, "selection includes a header row; select changed lines" end
    local line = target_new and row.new_line or row.old_line
    local row_path = target_new and row.path_new or row.path_old
    if line == nil or row_path == nil then return nil, "selection crosses old/new sides" end
    if path ~= nil and path ~= row_path then return nil, "selection crosses files" end
    path = row_path
    if first_line == nil then
      first_line = line
    elseif line ~= last_line + 1 then
      return nil, "selection is not contiguous on one side"
    end
    last_line = line
  end
  local result_side = side == "old" and "old" or (side == "new" and "new" or "content")
  return { path = path, side = result_side, start_line = first_line, end_line = last_line }, nil
end

local function buffer_valid(bufnr)
  return type(bufnr) == "number" and vim.api.nvim_buf_is_valid(bufnr)
end

function M.is_diff(bufnr)
  return buffer_valid(bufnr) and state[bufnr] ~= nil and state[bufnr].kind == "diff"
end

function M.is_snapshot(bufnr)
  return buffer_valid(bufnr) and state[bufnr] ~= nil and state[bufnr].kind == "snapshot"
end

function M.resolve_selection(bufnr, start_row, end_row, side)
  if not M.is_diff(bufnr) then return nil, "not a diff viewer buffer" end
  return convert(state[bufnr].row_map, start_row, end_row, side)
end

local function close(bufnr)
  state[bufnr] = nil
  ui_buffer.close(bufnr)
  return true, nil
end

function M.close(bufnr)
  return close(bufnr)
end

function M.close_all()
  for _, bufnr in ipairs(vim.tbl_keys(state)) do close(bufnr) end
  state = {}
end

function M.next_hunk(bufnr)
  local info = state[bufnr]
  if not info or info.kind ~= "diff" then return nil, "not a diff viewer buffer" end
  if #info.hunks == 0 then return nil, "no hunks" end
  info.hunk_index = math.min(info.hunk_index + 1, #info.hunks)
  local hunk = info.hunks[info.hunk_index]
  if info.win and vim.api.nvim_win_is_valid(info.win) then
    pcall(vim.api.nvim_win_set_cursor, info.win, { hunk.header_row, 0 })
  end
  return hunk, nil
end

function M.prev_hunk(bufnr)
  local info = state[bufnr]
  if not info or info.kind ~= "diff" then return nil, "not a diff viewer buffer" end
  if #info.hunks == 0 then return nil, "no hunks" end
  info.hunk_index = math.max(info.hunk_index - 1, 1)
  local hunk = info.hunks[info.hunk_index]
  if info.win and vim.api.nvim_win_is_valid(info.win) then
    pcall(vim.api.nvim_win_set_cursor, info.win, { hunk.header_row, 0 })
  end
  return hunk, nil
end

local function cursor_selection(bufnr, visual, side)
  local info = state[bufnr]
  local start_row, end_row
  if visual then
    local first, last = vim.fn.line("'<"), vim.fn.line("'>")
    if first == 0 or last == 0 then
      local row = vim.api.nvim_win_get_cursor(info.win)[1]
      first, last = row, row
    end
    start_row, end_row = math.min(first, last), math.max(first, last)
  else
    local row = vim.api.nvim_win_get_cursor(info.win)[1]
    start_row, end_row = row, row
  end
  return convert(info.row_map, start_row, end_row, side)
end

local function notify_error(err)
  vim.notify("efiew: " .. tostring(err), vim.log.levels.WARN)
end

local function do_jump(bufnr, selection)
  local info = state[bufnr]
  local opts = info.opts or {}
  if type(opts.on_jump) == "function" then
    opts.on_jump(selection)
    return
  end
  if selection.path and type(opts.root) == "string" and vim.uv.fs_stat(opts.root .. "/" .. selection.path) then
    vim.cmd("edit! " .. vim.fn.fnameescape(opts.root .. "/" .. selection.path))
    pcall(vim.api.nvim_win_set_cursor, 0, { selection.start_line or 1, 0 })
    return
  end
  if selection.path and type(opts.snapshot_loader) == "function" then
    local bytes = opts.snapshot_loader(selection.path)
    if type(bytes) == "string" then
      M.open_snapshot({ path = selection.path, bytes = bytes, session_id = opts.session_id })
      return
    end
  end
  vim.notify("efiew: no local file or snapshot for " .. tostring(selection.path), vim.log.levels.WARN)
end

function M.open(comparison, opts)
  opts = opts or {}
  local lines, row_map, hunks = M.render(comparison)
  seq = seq + 1
  local name = ("efiew://diff/%s-%d"):format(tostring(opts.session_id or "view"), seq)
  local bufnr, win = ui_buffer.open_split({ name = name, filetype = "diff", split = opts.split })
  ui_buffer.set_lines(bufnr, lines)
  vim.bo[bufnr].modifiable = false
  vim.bo[bufnr].readonly = true
  state[bufnr] = {
    kind = "diff", row_map = row_map, hunks = hunks, comparison = comparison,
    opts = opts, win = win, hunk_index = 0,
  }
  vim.b[bufnr].efiew_diff = true

  local function map(mode, lhs, fn, desc) ui_buffer.map(bufnr, mode, lhs, fn, desc) end
  map("n", "q", function() close(bufnr) end, "efiew close diff")
  map("n", "]h", function() M.next_hunk(bufnr) end, "efiew next hunk")
  map("n", "[h", function() M.prev_hunk(bufnr) end, "efiew previous hunk")

  local function comment_action(visual)
    local selection, err = cursor_selection(bufnr, visual, opts.comment_side or "content")
    if not selection then return notify_error(err) end
    if type(opts.on_comment) == "function" then return opts.on_comment(selection) end
    vim.notify("efiew: no comment handler attached to diff view", vim.log.levels.WARN)
  end
  local function suggest_action(visual)
    local selection, err = cursor_selection(bufnr, visual, "new")
    if not selection then return notify_error(err) end
    if type(opts.on_suggest) == "function" then return opts.on_suggest(selection) end
    vim.notify("efiew: no suggest handler attached to diff view", vim.log.levels.WARN)
  end
  map("n", "c", function() comment_action(false) end, "efiew comment on diff row")
  map("x", "c", function()
    local first, last = vim.fn.line("'<"), vim.fn.line("'>")
    local selection, err = convert(state[bufnr].row_map, math.min(first, last), math.max(first, last), opts.comment_side or "content")
    vim.cmd("normal! \27")
    if not selection then return notify_error(err) end
    if type(opts.on_comment) == "function" then return opts.on_comment(selection) end
    vim.notify("efiew: no comment handler attached to diff view", vim.log.levels.WARN)
  end, "efiew comment on diff selection")
  map("n", "s", function() suggest_action(false) end, "efiew suggest on diff row")
  map("x", "s", function()
    local first, last = vim.fn.line("'<"), vim.fn.line("'>")
    local selection, err = convert(state[bufnr].row_map, math.min(first, last), math.max(first, last), "new")
    vim.cmd("normal! \27")
    if not selection then return notify_error(err) end
    if type(opts.on_suggest) == "function" then return opts.on_suggest(selection) end
    vim.notify("efiew: no suggest handler attached to diff view", vim.log.levels.WARN)
  end, "efiew suggest on diff selection")
  map("n", "<CR>", function()
    local selection, err = cursor_selection(bufnr, false, opts.comment_side or "content")
    if not selection then return notify_error(err) end
    do_jump(bufnr, selection)
  end, "efiew jump to source")
  return bufnr, win, nil
end

function M.open_snapshot(opts)
  opts = opts or {}
  if type(opts.bytes) ~= "string" then return nil, nil, "snapshot viewer requires bytes" end
  local path = opts.path or "snapshot"
  local filetype = vim.filetype.match({ filename = path }) or ""
  local bufnr, win = ui_buffer.open_split({
    name = "efiew://snapshot/" .. path,
    filetype = filetype,
    split = opts.split,
  })
  local lines = anchor.split_lines(opts.bytes)
  if #lines == 0 then lines = { "" } end
  ui_buffer.set_lines(bufnr, lines)
  vim.bo[bufnr].modifiable = false
  vim.bo[bufnr].readonly = true
  state[bufnr] = { kind = "snapshot", win = win, path = path, bytes = opts.bytes }
  vim.b[bufnr].efiew_snapshot = true
  ui_buffer.map(bufnr, "n", "q", function() close(bufnr) end, "efiew close snapshot")
  return bufnr, win, nil
end

return M
