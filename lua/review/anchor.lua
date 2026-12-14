-- Anchor capture and conservative re-resolution against file snapshots.
local store = require("review.store")
local M = {}
function M.split_lines(bytes)
  if bytes == nil or bytes == "" then return {} end
  local text = bytes:gsub("\r\n", "\n"):gsub("\r", "\n")
  if text:sub(-1) == "\n" then text = text:sub(1, -2) end
  local lines = {}
  for line in (text .. "\n"):gmatch("(.-)\n") do lines[#lines + 1] = line end
  return lines
end
local function canonical(path)
  if not path or path == "" then return nil end
  local real = vim.uv.fs_realpath(path)
  if real then return real end
  local r = vim.fn.fnamemodify(path, ":p")
  return #r > 1 and r:gsub("/+$", "") or r
end
function M.relative_path(repo_root, abs_path)
  if type(repo_root) ~= "string" or repo_root == "" then return nil, "repo root is required" end
  if type(abs_path) ~= "string" or abs_path == "" then return nil, "path is required" end
  local root = canonical(repo_root)
  local abs = canonical(abs_path)
  if not root or not abs then return nil, "could not resolve path" end
  local prefix = root .. "/"
  if abs:sub(1, #prefix) ~= prefix then return nil, "path is outside repository" end
  return abs:sub(#prefix + 1), nil
end
function M.capture_lines(bytes, opts)
  opts = opts or {}
  if type(bytes) ~= "string" then return nil, nil, "bytes must be a string" end
  if type(opts.path) ~= "string" or opts.path == "" then return nil, nil, "path is required" end
  local lines = M.split_lines(bytes)
  local context_lines = opts.context_lines or 3
  local anchor = {
    scope = "file",
    side = opts.side or "content",
    original = {
      path = opts.path,
      snapshot_id = opts.snapshot_id,
      start_line = nil,
      end_line = nil,
      selected_lines = {},
      context_before = {},
      context_after = {},
      buffer_only = opts.buffer_only == true,
    },
    current = {
      path = opts.path,
      start_line = nil,
      end_line = nil,
      state = "exact",
      reason = nil,
    },
  }
  if not opts.file then
    local start_line = opts.start_line
    local end_line = opts.end_line or start_line
    if type(start_line) ~= "number" or type(end_line) ~= "number"
      or start_line ~= math.floor(start_line) or end_line ~= math.floor(end_line)
      or start_line < 1 or end_line < start_line or end_line > #lines then
      return nil, nil, "line range is outside the file"
    end
    local selected, before, after = {}, {}, {}
    for i = start_line, end_line do selected[#selected + 1] = lines[i] end
    for i = math.max(1, start_line - context_lines), start_line - 1 do
      before[#before + 1] = lines[i]
    end
    for i = end_line + 1, math.min(#lines, end_line + context_lines) do
      after[#after + 1] = lines[i]
    end
    anchor.scope = start_line == end_line and "line" or "range"
    anchor.original.start_line = start_line
    anchor.original.end_line = end_line
    anchor.original.selected_lines = selected
    anchor.original.context_before = before
    anchor.original.context_after = after
    anchor.current.start_line = start_line
    anchor.current.end_line = end_line
  end
  if opts.store_root then
    local id, err = store.put_object(opts.store_root, bytes)
    if not id then return nil, nil, err end
    anchor.original.snapshot_id = id
  end
  return anchor, bytes, nil
end
function M.capture_buffer(bufnr, repo_root, opts)
  opts = vim.deepcopy(opts or {})
  local rel_path = opts.path
  if not rel_path then
    local name = vim.api.nvim_buf_get_name(bufnr)
    local err
    rel_path, err = M.relative_path(repo_root, name)
    if not rel_path then return nil, nil, err end
  end
  local lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
  local bytes = table.concat(lines, "\n")
  if #lines > 0 and vim.bo[bufnr].endofline then bytes = bytes .. "\n" end
  opts.path = rel_path
  opts.buffer_only = vim.bo[bufnr].modified == true
  return M.capture_lines(bytes, opts)
end
function M.capture_file(repo_root, rel_path, opts)
  opts = vim.deepcopy(opts or {})
  if type(rel_path) ~= "string" or rel_path == "" then return nil, nil, "path is required" end
  local bytes, err = store.read_bytes(repo_root .. "/" .. rel_path)
  if not bytes then return nil, nil, err or ("could not read file: " .. rel_path) end
  opts.path = rel_path
  opts.buffer_only = false
  return M.capture_lines(bytes, opts)
end
local function build_line_map(old_lines, new_lines)
  local map = {}
  local ok, hunks = pcall(vim.text.diff, table.concat(old_lines, "\n"), table.concat(new_lines, "\n"), {
    result_type = "indices",
  })
  if not ok or type(hunks) ~= "table" then return map end
  local old_cursor, new_cursor = 1, 1
  for _, hunk in ipairs(hunks) do
    local sa, ca, sb, cb = hunk[1], hunk[2], hunk[3], hunk[4]
    local old_before = ca > 0 and sa - 1 or sa
    local new_before = cb > 0 and sb - 1 or sb
    for i = old_cursor, old_before do
      map[i] = new_cursor + (i - old_cursor)
    end
    old_cursor = ca > 0 and (sa + ca) or (sa + 1)
    new_cursor = cb > 0 and (sb + cb) or (sb + 1)
  end
  for i = old_cursor, #old_lines do
    local mapped = new_cursor + (i - old_cursor)
    if mapped <= #new_lines then map[i] = mapped end
  end
  return map
end
local function search_matches(current_lines, selected, before, after)
  local matches = {}
  if #selected == 0 or #selected > #current_lines then return matches end
  for start = 1, #current_lines - #selected + 1 do
    local found = true
    for j = 1, #selected do
      if current_lines[start + j - 1] ~= selected[j] then
        found = false
        break
      end
    end
    if found then matches[#matches + 1] = start end
  end
  if #matches <= 1 then return matches end
  local filtered = {}
  for _, start in ipairs(matches) do
    local ok = true
    for j = 1, #before do
      local index = start - #before + j - 1
      if index < 1 or current_lines[index] ~= before[j] then
        ok = false
        break
      end
    end
    if ok then
      for j = 1, #after do
        local index = start + #selected + j - 1
        if index > #current_lines or current_lines[index] ~= after[j] then
          ok = false
          break
        end
      end
    end
    if ok then filtered[#filtered + 1] = start end
  end
  return filtered
end
local function current_table(path, start_line, end_line, state, reason)
  return {
    path = path,
    start_line = start_line,
    end_line = end_line,
    state = state,
    reason = reason,
  }
end
function M.resolve(anchor, current_bytes, original_bytes)
  local original = anchor and anchor.original or {}
  local path = original.path or (anchor.current and anchor.current.path)
  if anchor and anchor.scope == "file" then
    if current_bytes == nil then
      return current_table(path, nil, nil, "missing", "file missing")
    end
    return current_table(path, nil, nil, "exact", nil)
  end
  if current_bytes == nil then
    return current_table(path, nil, nil, "missing", "file missing")
  end
  local start_line, end_line = original.start_line, original.end_line
  if type(start_line) ~= "number" or type(end_line) ~= "number" then
    return current_table(path, nil, nil, "missing", "invalid original anchor")
  end
  if original_bytes ~= nil and current_bytes == original_bytes then
    return current_table(path, start_line, end_line, "exact", nil)
  end
  local current_lines = M.split_lines(current_bytes)
  if original_bytes ~= nil then
    local old_lines = M.split_lines(original_bytes)
    local map = build_line_map(old_lines, current_lines)
    local contiguous = true
    local mapped_start = map[start_line]
    if not mapped_start then
      contiguous = false
    else
      for i = start_line + 1, end_line do
        if map[i] ~= map[i - 1] + 1 then
          contiguous = false
          break
        end
      end
    end
    if contiguous then
      local mapped_end = map[end_line]
      local state = mapped_start == start_line and "exact" or "mapped"
      return current_table(path, mapped_start, mapped_end, state, nil)
    end
  end
  local selected = original.selected_lines or {}
  local before = original.context_before or {}
  local after = original.context_after or {}
  local matches = search_matches(current_lines, selected, before, after)
  if #matches == 1 then
    local start = matches[1]
    return current_table(path, start, start + #selected - 1, "mapped", nil)
  end
  if #matches > 1 then
    return current_table(path, nil, nil, "ambiguous", "multiple matches")
  end
  return current_table(path, nil, nil, "missing", "lines modified or removed")
end
function M.refresh_session(session, store_root, repo_root)
  local result = { updated = 0, exact = 0, mapped = 0, ambiguous = 0, missing = 0 }
  for _, thread in ipairs(session.threads or {}) do
    local anchor = thread.anchor
    if not thread.deleted_at and thread.resolution ~= "resolved"
      and type(anchor) == "table" and type(anchor.original) == "table" then
      local original = anchor.original
      local path = original.path
      local current_bytes = nil
      if type(path) == "string" and path ~= "" then
        current_bytes = store.read_bytes(repo_root .. "/" .. path)
      end
      local original_bytes = nil
      if original.snapshot_id and store_root then
        original_bytes = store.get_object(store_root, original.snapshot_id)
      end
      local current = M.resolve(anchor, current_bytes, original_bytes)
      anchor.current = current
      result.updated = result.updated + 1
      if result[current.state] then result[current.state] = result[current.state] + 1 end
    end
  end
  return result
end
return M
