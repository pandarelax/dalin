-- Builtin unified diff viewer and immutable full-file snapshot buffers.

local contracts = require("review.contracts")
local lifecycle = require("review.lifecycle")
local snapshot = require("review.snapshot")

local M = {}

local state = {}

local function buffer_valid(bufnr)
  return type(bufnr) == "number" and vim.api.nvim_buf_is_valid(bufnr)
end

local function add_line(lines, row_map, text, row)
  lines[#lines + 1] = text
  row_map[#row_map + 1] = row
end

function M.render(comparison)
  local lines = {}
  local row_map = {}
  local hunks = {}

  for _, file in ipairs(comparison.files or {}) do
    add_line(lines, row_map, ("### %s [%s]"):format(file.display_path, file.status), {
      kind = "header",
      file_id = file.id,
      path_old = file.path_old,
      path_new = file.path_new,
    })
    add_line(lines, row_map, ("-- old: %s %s %s"):format(
      file.path_old or "(none)",
      file.old_mode or "-",
      file.old_version or "-"
    ), {
      kind = "metadata",
      file_id = file.id,
      path_old = file.path_old,
      path_new = file.path_new,
    })
    add_line(lines, row_map, ("-- new: %s %s %s"):format(
      file.path_new or "(none)",
      file.new_mode or "-",
      file.new_version or "-"
    ), {
      kind = "metadata",
      file_id = file.id,
      path_old = file.path_old,
      path_new = file.path_new,
    })

    if file.unsupported then
      add_line(lines, row_map, "-- unsupported: " .. file.unsupported, {
        kind = "metadata",
        file_id = file.id,
        path_old = file.path_old,
        path_new = file.path_new,
      })
    elseif file.mode_only then
      add_line(lines, row_map, "-- mode-only change", {
        kind = "metadata",
        file_id = file.id,
        path_old = file.path_old,
        path_new = file.path_new,
      })
    end

    for _, hunk in ipairs(file.hunks or {}) do
      local header_row = #lines + 1
      add_line(lines, row_map, ("@@ -%d,%d +%d,%d @@ %s"):format(
        hunk.old_start,
        hunk.old_count,
        hunk.new_start,
        hunk.new_count,
        hunk.heading or ""
      ), {
        kind = "header",
        file_id = file.id,
        hunk_id = hunk.id,
        path_old = file.path_old,
        path_new = file.path_new,
      })
      local first_row = #lines + 1
      for _, row in ipairs(hunk.rows) do
        local prefix = " "
        if row.kind == "addition" then
          prefix = "+"
        elseif row.kind == "deletion" then
          prefix = "-"
        end
        add_line(lines, row_map, prefix .. (row.text or ""), {
          kind = row.kind,
          file_id = file.id,
          hunk_id = row.hunk_id,
          path_old = row.path_old,
          path_new = row.path_new,
          old_line = row.old_line,
          new_line = row.new_line,
          old_version = row.old_version,
          new_version = row.new_version,
        })
      end
      hunks[#hunks + 1] = {
        id = hunk.id,
        header_row = header_row,
        start_row = first_row,
        end_row = #lines,
        path = file.display_path,
      }
    end
  end

  return lines, row_map, hunks
end

function M.convert(row_map, start_row, end_row, requested_side)
  if start_row == nil or end_row == nil or start_row > end_row then
    return contracts.err("invalid_range", "selection range is empty or inverted")
  end
  local target_new = requested_side ~= "old"
  local path = nil
  local first_line = nil
  local last_line = nil
  local version = nil
  local hunk_id = nil

  for index = start_row, end_row do
    local row = row_map[index]
    if row == nil or row.kind == "header" or row.kind == "metadata" then
      return contracts.err("invalid_range", "selection includes a header or metadata row", {
        row = index,
      })
    end
    local line = target_new and row.new_line or row.old_line
    local row_path = target_new and row.path_new or row.path_old
    local row_version = target_new and row.new_version or row.old_version
    if line == nil or row_path == nil then
      return contracts.err("invalid_range", "selection crosses old/new sides", {
        row = index,
        requested_side = requested_side,
      })
    end
    if path ~= nil and path ~= row_path then
      return contracts.err("invalid_range", "selection crosses files", { row = index })
    end
    path = row_path
    if version == nil then
      version = row_version
    elseif row_version ~= nil and version ~= row_version then
      return contracts.err("invalid_range", "selection crosses content versions", { row = index })
    end
    if first_line == nil then
      first_line = line
    elseif line ~= last_line + 1 then
      return contracts.err("invalid_range", "selection is not contiguous on one side", {
        row = index,
      })
    end
    last_line = line
    if hunk_id ~= nil and row.hunk_id ~= hunk_id then
      return contracts.err("invalid_range", "selection crosses hunks", { row = index })
    end
    hunk_id = row.hunk_id
  end

  local side = requested_side == "old" and "old"
    or (requested_side == "new" and "new" or "content")
  return contracts.ok({
    path = path,
    side = side,
    diff_side = target_new and "new" or "old",
    start_line = first_line,
    end_line = last_line,
    version = version,
    hunk_id = hunk_id,
    scope = first_line == last_line and "line" or "range",
  })
end

local function close_buffer(bufnr)
  state[bufnr] = nil
  if vim.api.nvim_buf_is_valid(bufnr) then
    pcall(vim.api.nvim_buf_delete, bufnr, { force = true })
  end
end

local function open_scratch(opts, name, filetype)
  local bufnr = vim.api.nvim_create_buf(false, true)
  vim.bo[bufnr].buftype = "nofile"
  vim.bo[bufnr].bufhidden = "wipe"
  vim.bo[bufnr].swapfile = false
  if filetype and filetype ~= "" then
    vim.bo[bufnr].filetype = filetype
  end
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

local function selection_at_cursor(bufnr, visual, side)
  local info = state[bufnr]
  local start_row
  local end_row
  if visual then
    local first = vim.fn.line("'<")
    local last = vim.fn.line("'>")
    start_row = math.min(first, last)
    end_row = math.max(first, last)
  else
    start_row = vim.api.nvim_win_get_cursor(0)[1]
    end_row = start_row
  end
  return M.convert(info.row_map, start_row, end_row, side or "content")
end

function M.selection(bufnr, start_row, end_row, side)
  if not buffer_valid(bufnr) or state[bufnr] == nil then
    return contracts.err("invalid_request", "not a diff viewer buffer")
  end
  return M.convert(state[bufnr].row_map, start_row, end_row, side)
end

function M.open(comparison, opts)
  opts = opts or {}
  local lines, row_map, hunks = M.render(comparison)
  local identity = vim.fn.sha256(vim.json.encode({
    session = opts.session_id or "",
    revision = opts.revision_id or "",
  })):sub(1, 16)
  local bufnr, win = open_scratch(opts, "efiew://diff/" .. identity, "diff")
  vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, lines)
  vim.bo[bufnr].modifiable = false
  vim.bo[bufnr].readonly = true
  state[bufnr] = {
    kind = "diff",
    row_map = row_map,
    hunks = hunks,
    comparison = comparison,
    opts = opts,
    win = win,
    hunk_index = 0,
  }
  vim.b[bufnr].efiew_diff = true

  local function map(mode, lhs, rhs, desc)
    vim.keymap.set(mode, lhs, rhs, { buffer = bufnr, desc = desc, nowait = true })
  end
  map("n", "q", function()
    close_buffer(bufnr)
  end, "efiew close diff")
  map("n", "]h", function()
    M.next_hunk(bufnr)
  end, "efiew next hunk")
  map("n", "[h", function()
    M.prev_hunk(bufnr)
  end, "efiew previous hunk")
  map("n", "c", function()
    local selection = selection_at_cursor(bufnr, false, "content")
    if not selection.ok then
      vim.notify("efiew: " .. selection.error.message, vim.log.levels.WARN)
      return
    end
    if opts.on_comment then
      opts.on_comment(selection.value)
    else
      vim.notify("efiew: no comment handler is attached to this view", vim.log.levels.WARN)
    end
  end, "efiew comment")
  map("x", "c", function()
    local selection = selection_at_cursor(bufnr, true, "content")
    if not selection.ok then
      vim.notify("efiew: " .. selection.error.message, vim.log.levels.WARN)
      return
    end
    if opts.on_comment then
      opts.on_comment(selection.value)
    else
      vim.notify("efiew: no comment handler is attached to this view", vim.log.levels.WARN)
    end
  end, "efiew comment selection")

  return contracts.ok({ bufnr = bufnr, win = win, row_map = row_map, hunks = hunks })
end

function M.refresh(bufnr, comparison)
  if not buffer_valid(bufnr) or state[bufnr] == nil or state[bufnr].kind ~= "diff" then
    return contracts.err("invalid_request", "not a diff viewer buffer")
  end
  local info = state[bufnr]
  local cursor = vim.api.nvim_win_get_cursor(info.win)
  local current_row = info.row_map[cursor[1]]
  local current_hunk = current_row and current_row.hunk_id
  local lines, row_map, hunks = M.render(comparison)
  info.comparison = comparison
  info.row_map = row_map
  info.hunks = hunks
  vim.bo[bufnr].modifiable = true
  vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, lines)
  vim.bo[bufnr].modifiable = false
  local target = math.min(cursor[1], #lines)
  for index, row in ipairs(row_map) do
    if current_hunk ~= nil and row.hunk_id == current_hunk then
      target = index
      break
    end
  end
  pcall(vim.api.nvim_win_set_cursor, info.win, { target, 0 })
  return contracts.ok(true)
end

function M.next_hunk(bufnr)
  local info = state[bufnr]
  if info == nil or #info.hunks == 0 then
    return contracts.err("not_found", "no hunks")
  end
  info.hunk_index = math.min(info.hunk_index + 1, #info.hunks)
  vim.api.nvim_win_set_cursor(info.win, { info.hunks[info.hunk_index].header_row, 0 })
  return contracts.ok(info.hunks[info.hunk_index])
end

function M.prev_hunk(bufnr)
  local info = state[bufnr]
  if info == nil or #info.hunks == 0 then
    return contracts.err("not_found", "no hunks")
  end
  info.hunk_index = math.max(info.hunk_index - 1, 1)
  vim.api.nvim_win_set_cursor(info.win, { info.hunks[info.hunk_index].header_row, 0 })
  return contracts.ok(info.hunks[info.hunk_index])
end

function M.close(bufnr)
  if state[bufnr] and state[bufnr].win and vim.api.nvim_win_is_valid(state[bufnr].win) then
    pcall(vim.api.nvim_win_close, state[bufnr].win, true)
  end
  close_buffer(bufnr)
  return contracts.ok(true)
end

function M.open_snapshot(opts)
  if type(opts.bytes) ~= "string" then
    return contracts.err("invalid_request", "snapshot viewer requires bytes")
  end
  local path = opts.path or "snapshot"
  local identity = vim.fn.sha256(table.concat({
    opts.session_id or "",
    opts.version or "",
    path,
  }, "\0")):sub(1, 16)
  local filetype = vim.filetype.match({ filename = path }) or ""
  local bufnr, win = open_scratch(
    opts,
    ("efiew://snapshot/%s/%s"):format(identity, vim.fn.fnamemodify(path, ":t")),
    filetype
  )
  local lines = snapshot.lines(opts.bytes)
  if #lines == 0 then
    lines = { "" }
  end
  vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, lines)
  vim.bo[bufnr].modifiable = false
  vim.bo[bufnr].readonly = true
  state[bufnr] = {
    kind = "snapshot",
    win = win,
    path = path,
    version = opts.version,
    bytes = opts.bytes,
  }
  vim.b[bufnr].efiew_snapshot = true
  vim.b[bufnr].efiew_snapshot_id = opts.version
  vim.keymap.set("n", "q", function()
    close_buffer(bufnr)
  end, { buffer = bufnr, desc = "efiew close snapshot" })
  return contracts.ok({ bufnr = bufnr, win = win })
end

function M.is_snapshot(bufnr)
  return buffer_valid(bufnr) and state[bufnr] ~= nil and state[bufnr].kind == "snapshot"
end

function M.jump_local(selection)
  if type(selection) ~= "table" or type(selection.path) ~= "string" then
    return contracts.err("invalid_request", "local jump requires a selection path")
  end
  if type(selection.root) ~= "string" then
    return contracts.err("invalid_request", "local jump requires a repository root")
  end
  vim.cmd("edit! " .. vim.fn.fnameescape(selection.root .. "/" .. selection.path))
  if selection.start_line ~= nil then
    pcall(vim.api.nvim_win_set_cursor, 0, { selection.start_line, 0 })
  end
  return contracts.ok({ buf = vim.api.nvim_get_current_buf() })
end

return M
