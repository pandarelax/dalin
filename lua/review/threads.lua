-- Pure thread, comment, suggestion, report, reviewed, and undo operations.
local store = require("review.store")
local M = {}
local function trim(s) return ((s or ""):gsub("^%s+", ""):gsub("%s+$", "")) end
local function copy(value) return vim.deepcopy(value) end
local function touch(session)
  session.updated_at = store.now()
  session.revision = (session.revision or 0) + 1
end
local function actor_of(actor, default_kind)
  if type(actor) == "string" then return { name = actor, kind = default_kind or "human" } end
  if type(actor) == "table" then
    return { name = actor.name or "reviewer", kind = actor.kind or default_kind or "human" }
  end
  return { name = "reviewer", kind = default_kind or "human" }
end
local function anchor_path(anchor)
  if type(anchor) ~= "table" then return nil end
  if anchor.original and anchor.original.path then return anchor.original.path end
  if anchor.current and anchor.current.path then return anchor.current.path end
  return nil
end
local function anchor_line(anchor)
  if type(anchor) ~= "table" then return nil end
  if anchor.scope == "file" then return nil end
  if anchor.current and anchor.current.start_line then return anchor.current.start_line end
  if anchor.original and anchor.original.start_line then return anchor.original.start_line end
  return nil
end
function M.find(session, thread_id)
  for _, thread in ipairs(session.threads or {}) do
    if thread.id == thread_id then return thread end
  end
  return nil
end
function M.find_comment(session, comment_id)
  for _, thread in ipairs(session.threads or {}) do
    for _, comment in ipairs(thread.comments or {}) do
      if comment.id == comment_id then return thread, comment end
    end
  end
  return nil, nil
end
function M.latest_report(thread)
  local reports = thread and thread.reports or {}
  return reports[#reports]
end
function M.list(session, filters)
  filters = filters or {}
  local wanted
  if filters.ids ~= nil then
    wanted = {}
    if vim.islist(filters.ids) then
      for _, id in ipairs(filters.ids) do wanted[id] = true end
    else
      for id, enabled in pairs(filters.ids) do
        if enabled then wanted[id] = true end
      end
    end
  end
  local resolution = filters.resolution
  if resolution == nil then resolution = wanted ~= nil and "all" or "open" end
  local result = {}
  for _, thread in ipairs(session.threads or {}) do
    local keep = filters.include_deleted or not thread.deleted_at
    if keep and wanted and not wanted[thread.id] then keep = false end
    if keep and resolution ~= "all" then
      local current_resolution = thread.resolution or "open"
      if current_resolution ~= resolution then keep = false end
    end
    if keep and filters.path and anchor_path(thread.anchor) ~= filters.path then keep = false end
    if keep and filters.type and thread.type ~= filters.type then keep = false end
    if keep and filters.addressed_only then
      local report = M.latest_report(thread)
      if not report or report.state ~= "addressed" then keep = false end
    end
    if keep then result[#result + 1] = thread end
  end
  table.sort(result, function(a, b)
    local pa, pb = anchor_path(a.anchor) or "", anchor_path(b.anchor) or ""
    if pa ~= pb then return pa < pb end
    local la, lb = anchor_line(a.anchor), anchor_line(b.anchor)
    if la ~= lb then
      if la == nil then return false end
      if lb == nil then return true end
      return la < lb
    end
    return tostring(a.id) < tostring(b.id)
  end)
  return result
end
function M.at_location(session, rel_path, line)
  local result = {}
  for _, thread in ipairs(session.threads or {}) do
    if not thread.deleted_at and (thread.resolution or "open") == "open" then
      local anchor = thread.anchor or {}
      local current = anchor.current
      local active = current
      if not active or (active.start_line == nil and anchor.scope ~= "file") then
        active = anchor.original or current or {}
      end
      local path = active.path or anchor_path(anchor)
      if path == rel_path then
        local scope_file = anchor.scope == "file"
        local start_line = active.start_line
        local end_line = active.end_line or start_line
        if scope_file or start_line == nil then
          result[#result + 1] = thread
        elseif line and line >= start_line and line <= end_line then
          result[#result + 1] = thread
        end
      end
    end
  end
  return result
end
function M.counts(session)
  local counts = { open = 0, addressed = 0, resolved = 0, total = 0 }
  for _, thread in ipairs(session.threads or {}) do
    if not thread.deleted_at then
      counts.total = counts.total + 1
      if (thread.resolution or "open") == "resolved" then
        counts.resolved = counts.resolved + 1
      else
        counts.open = counts.open + 1
        local report = M.latest_report(thread)
        if report and report.state == "addressed" then counts.addressed = counts.addressed + 1 end
      end
    end
  end
  return counts
end
function M.add(session, opts)
  opts = opts or {}
  if type(opts.anchor) ~= "table" then return nil, "anchor is required" end
  local body = type(opts.body) == "string" and opts.body or ""
  if trim(body) == "" and opts.suggestion == nil then return nil, "comment body is required" end
  session.threads = session.threads or {}
  local now = store.now()
  local comment = {
    id = store.new_id("c"),
    author = actor_of(opts.actor),
    body = body,
    created_at = now,
    suggestion = opts.suggestion and copy(opts.suggestion) or nil,
    remote = opts.remote and copy(opts.remote) or nil,
  }
  local thread = {
    id = store.new_id("t"),
    type = opts.type or "issue",
    resolution = "open",
    created_at = now,
    updated_at = now,
    anchor = copy(opts.anchor),
    comments = { comment },
    reports = {},
    remote = opts.remote and copy(opts.remote) or nil,
  }
  session.threads[#session.threads + 1] = thread
  touch(session)
  return thread, comment, nil
end
function M.reply(session, thread_id, opts)
  opts = opts or {}
  local thread = M.find(session, thread_id)
  if not thread then return nil, "thread not found" end
  if thread.deleted_at then return nil, "thread is deleted" end
  local body = type(opts.body) == "string" and opts.body or ""
  if trim(body) == "" and opts.suggestion == nil then return nil, "reply body is required" end
  local comment = {
    id = store.new_id("c"),
    author = actor_of(opts.actor),
    body = body,
    created_at = store.now(),
    suggestion = opts.suggestion and copy(opts.suggestion) or nil,
  }
  thread.comments = thread.comments or {}
  thread.comments[#thread.comments + 1] = comment
  thread.updated_at = store.now()
  touch(session)
  return comment, nil
end
function M.edit_comment(session, comment_id, body)
  local thread, comment = M.find_comment(session, comment_id)
  if not comment then return nil, "comment not found" end
  if comment.deleted_at then return nil, "comment is deleted" end
  if type(body) ~= "string" or trim(body) == "" then return nil, "comment body is required" end
  comment.body = body
  comment.edited_at = store.now()
  if thread then thread.updated_at = store.now() end
  touch(session)
  return comment, nil
end
function M.set_resolution(session, thread_id, resolution)
  if resolution ~= "open" and resolution ~= "resolved" then return nil, "resolution must be open or resolved" end
  local thread = M.find(session, thread_id)
  if not thread then return nil, "thread not found" end
  thread.resolution = resolution
  thread.updated_at = store.now()
  touch(session)
  return thread, nil
end
function M.set_resolution_many(session, thread_ids, resolution)
  if resolution ~= "open" and resolution ~= "resolved" then return nil, "resolution must be open or resolved" end
  if type(thread_ids) ~= "table" or #thread_ids == 0 then return nil, "thread_ids is required" end
  local now, seen, updated, changed = store.now(), {}, {}, false
  for _, thread_id in ipairs(thread_ids) do
    local thread = not seen[thread_id] and M.find(session, thread_id) or nil
    seen[thread_id] = true
    if thread and not thread.deleted_at then
      if thread.resolution ~= resolution then
        thread.resolution, thread.updated_at, changed = resolution, now, true
      end
      updated[#updated + 1] = thread
    end
  end
  if #updated == 0 then return nil, "no matching threads" end
  if changed then touch(session) end
  return updated, nil
end
function M.delete_many(session, thread_ids)
  if type(thread_ids) ~= "table" or #thread_ids == 0 then return nil, "thread_ids is required" end
  local now, seen, deleted_ids, deleted = store.now(), {}, {}, {}
  for _, thread_id in ipairs(thread_ids) do
    local thread = not seen[thread_id] and M.find(session, thread_id) or nil
    seen[thread_id] = true
    if thread and not thread.deleted_at then
      thread.deleted_at, thread.updated_at = now, now
      deleted_ids[#deleted_ids + 1], deleted[#deleted + 1] = thread.id, thread
    end
  end
  if #deleted == 0 then return nil, "no matching threads" end
  session.undo = session.undo or {}
  local entry = #deleted_ids == 1
    and { kind = "delete_thread", thread_id = deleted_ids[1], at = now }
    or { kind = "delete_threads", thread_ids = deleted_ids, at = now }
  session.undo[#session.undo + 1] = entry
  while #session.undo > 50 do table.remove(session.undo, 1) end
  touch(session)
  return deleted, nil
end
function M.delete(session, thread_id)
  local thread = M.find(session, thread_id)
  if not thread then return nil, "thread not found" end
  local now = store.now()
  if not thread.deleted_at then
    thread.deleted_at = now
    session.undo = session.undo or {}
    session.undo[#session.undo + 1] = { kind = "delete_thread", thread_id = thread_id, at = now }
    while #session.undo > 50 do table.remove(session.undo, 1) end
  end
  thread.updated_at = now
  touch(session)
  return thread, nil
end
function M.undo(session)
  local entries = session.undo or {}
  local entry = table.remove(entries, #entries)
  if not entry then return nil, "nothing to undo" end
  session.undo = entries
  if entry.kind == "delete_thread" then
    local thread = M.find(session, entry.thread_id)
    if not thread then return nil, "thread not found" end
    thread.deleted_at = nil
    thread.updated_at = store.now()
    touch(session)
    return thread, nil
  end
  if entry.kind == "delete_threads" then
    local restored, now = {}, store.now()
    for _, thread_id in ipairs(entry.thread_ids or {}) do
      local thread = M.find(session, thread_id)
      if thread then
        thread.deleted_at, thread.updated_at = nil, now
        restored[#restored + 1] = thread
      end
    end
    if #restored == 0 then return nil, "thread not found" end
    touch(session)
    return restored, nil
  end
  touch(session)
  return nil, "unknown undo entry"
end
local REPORT_STATES = { addressed = true, needs_clarification = true, declined = true }
function M.add_report(session, thread_id, opts)
  opts = opts or {}
  if not REPORT_STATES[opts.state] then return nil, "invalid report state" end
  local thread = M.find(session, thread_id)
  if not thread then return nil, "thread not found" end
  local report = {
    id = store.new_id("r"),
    state = opts.state,
    body = type(opts.body) == "string" and opts.body or "",
    actor = actor_of(opts.actor, "agent"),
    revision = opts.revision or session.revision or 1,
    created_at = store.now(),
  }
  thread.reports = thread.reports or {}
  thread.reports[#thread.reports + 1] = report
  thread.updated_at = store.now()
  touch(session)
  return report, nil
end
function M.make_suggestion(original_lines, replacement_lines)
  local original, replacement = copy(original_lines or {}), copy(replacement_lines or {})
  return {
    original_lines = original,
    replacement_lines = replacement,
    original_hash = store.sha256(table.concat(original, "\n")),
    applied_at = nil,
  }
end
function M.encode_suggestion_markdown(replacement_lines)
  local lines = replacement_lines or {}
  local body = table.concat(lines, "\n")
  local longest = 0
  for run in body:gmatch("`+") do
    if #run > longest then longest = #run end
  end
  local fence = string.rep("`", math.max(3, longest + 1))
  return fence .. "suggestion\n" .. body .. "\n" .. fence
end
function M.apply_suggestion(session, thread_id, bufnr, opts)
  opts = opts or {}
  local thread = M.find(session, thread_id)
  if not thread then return nil, "thread not found" end
  if thread.deleted_at then return nil, "thread is deleted" end
  local comment
  if opts.comment_id then
    for _, candidate in ipairs(thread.comments or {}) do
      if candidate.id == opts.comment_id then comment = candidate break end
    end
  else
    for index = #(thread.comments or {}), 1, -1 do
      if thread.comments[index].suggestion then comment = thread.comments[index] break end
    end
  end
  if not comment or not comment.suggestion then return nil, "no suggestion found" end
  local suggestion = comment.suggestion
  local current = thread.anchor and thread.anchor.current
  if not current or (current.state ~= "exact" and current.state ~= "mapped")
    or type(current.start_line) ~= "number" or type(current.end_line) ~= "number" then
    return nil, "anchor is not confident"
  end
  local start_line, end_line = current.start_line, current.end_line
  local ok, buf_lines = pcall(vim.api.nvim_buf_get_lines, bufnr, start_line - 1, end_line, false)
  if not ok then return nil, "could not read buffer lines" end
  if store.sha256(table.concat(buf_lines, "\n")) ~= suggestion.original_hash then
    return nil, "target lines changed since suggestion was created"
  end
  local replacement = copy(suggestion.replacement_lines or {})
  local applied = pcall(vim.api.nvim_buf_set_lines, bufnr, start_line - 1, end_line, false, replacement)
  if not applied then return nil, "could not apply suggestion" end
  suggestion.applied_at = store.now()
  current.end_line = start_line + #replacement - 1
  M.add_report(session, thread_id, {
    state = "addressed",
    body = "suggestion applied",
    actor = opts.actor or { name = "reviewer", kind = "human" },
  })
  thread.updated_at = store.now()
  return { start_line = start_line, end_line = current.end_line, comment_id = comment.id }, nil
end
function M.toggle_reviewed(session, rel_path, file_bytes)
  session.reviewed = session.reviewed or {}
  local hash = store.sha256(file_bytes)
  if session.reviewed[rel_path] then
    session.reviewed[rel_path] = nil
    touch(session)
    return { reviewed = false, hash = hash }, nil
  end
  session.reviewed[rel_path] = { hash = hash, at = store.now() }
  touch(session)
  return { reviewed = true, hash = hash }, nil
end
function M.reviewed_status(session, rel_path, current_bytes)
  local mark = session.reviewed and session.reviewed[rel_path]
  if not mark then return { marked = false, valid = false }, nil end
  local valid = current_bytes ~= nil and store.sha256(current_bytes) == mark.hash
  return { marked = true, valid = valid }, nil
end
return M
