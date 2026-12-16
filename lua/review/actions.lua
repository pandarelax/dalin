-- Interactive Neovim implementations for :Review local actions.

local anchor = require("review.anchor")
local export = require("review.export")
local git = require("review.git")
local picker = require("review.picker")
local render = require("review.render")
local store = require("review.store")
local threads = require("review.threads")

local M = {}
local handlers = {}

local function notify(message, level)
  vim.notify("efiew: " .. tostring(message), level or vim.log.levels.INFO)
end

local function active_context()
  local review = require("review")
  local st = review.state()
  if not st.active then return nil, "no active review session" end
  return {
    session_id = st.session_id,
    store_root = st.store_root,
    repo_root = st.repo_root,
    config = review.config(),
  }, nil
end

local function load_session(ctx)
  return store.read_session(ctx.store_root, ctx.session_id)
end

local function resolve_root_for_repo(info)
  local cfg = require("review").config()
  return store.resolve_root({ storage_root = cfg.storage.root, repository = info })
end

local function buffer_rel(ctx, bufnr)
  bufnr = bufnr or vim.api.nvim_get_current_buf()
  local name = vim.api.nvim_buf_get_name(bufnr)
  if name == "" then return nil, "current buffer is not a file" end
  local rel = anchor.relative_path(ctx.repo_root, name)
  if not rel then return nil, "current buffer is outside the repository" end
  return rel, nil
end

local function buffer_bytes(bufnr)
  local lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
  local bytes = table.concat(lines, "\n")
  if #lines > 0 and vim.bo[bufnr].endofline then bytes = bytes .. "\n" end
  return bytes
end

local function range_for(cmd)
  if cmd.range then
    local start_line = cmd.range.start_line or cmd.range.line1
    local end_line = cmd.range.end_line or cmd.range.line2
    if type(start_line) == "number" and type(end_line) == "number" then
      return math.min(start_line, end_line), math.max(start_line, end_line)
    end
  end
  local line = vim.api.nvim_win_get_cursor(0)[1]
  return line, line
end

local function path_of(thread)
  local a = thread.anchor or {}
  return (a.current and a.current.path) or (a.original and a.original.path) or ""
end

local function line_of(thread)
  local a = thread.anchor or {}
  if a.current and a.current.start_line then return a.current.start_line end
  if a.original and a.original.start_line then return a.original.start_line end
  return math.huge
end

local function mutate_thread(ctx, thread_id, mutator)
  local saved, result, err = store.update_session(ctx.store_root, ctx.session_id, function(doc)
    local value, merr = mutator(doc, threads.find(doc, thread_id))
    if merr then return nil, merr end
    return { value = value, thread = threads.find(doc, thread_id) }
  end)
  if not saved then return nil, err end
  require("review").render_all()
  return result, nil
end

local function with_target_thread(ctx, cmd, fn)
  local session, err = load_session(ctx)
  if not session then return nil, err end
  if cmd.flags.id then
    local thread = threads.find(session, cmd.flags.id)
    if not thread then return nil, "thread not found: " .. tostring(cmd.flags.id) end
    return fn(thread)
  end
  local open_thread = require("review.ui.thread").current_thread(vim.api.nvim_get_current_buf())
  if open_thread then
    local fresh = threads.find(session, open_thread.id)
    if not fresh then return nil, "thread not found" end
    return fn(fresh)
  end
  local rel, rel_err = buffer_rel(ctx)
  if not rel then return nil, rel_err end
  local line = vim.api.nvim_win_get_cursor(0)[1]
  local matches = threads.at_location(session, rel, line)
  if #matches == 0 then return nil, "no thread at cursor" end
  if #matches == 1 then return fn(matches[1]) end
  local items = {}
  for _, thread in ipairs(matches) do items[#items + 1] = picker.format_thread_item(thread, ctx.repo_root) end
  picker.select(items, { picker = ctx.config.ui.picker, title = "Select thread" }, function(item)
    if not item then return end
    local fresh = load_session(ctx)
    local thread = fresh and threads.find(fresh, item.id) or item.thread
    local _, action_err = fn(thread)
    if action_err then notify(action_err, vim.log.levels.ERROR) end
  end)
  return true, nil
end

local function jump_to_thread(ctx, thread)
  local path = path_of(thread)
  if path == "" then return nil, "thread has no file path" end
  local abs = ctx.repo_root .. "/" .. path
  if not vim.uv.fs_stat(abs) then return nil, "file is not available on disk: " .. path end
  vim.cmd("edit! " .. vim.fn.fnameescape(abs))
  local line = line_of(thread)
  if type(line) == "number" and line ~= math.huge then
    pcall(vim.api.nvim_win_set_cursor, 0, { line, 0 })
  end
  return true, nil
end

local function apply_for_thread(ctx, thread)
  local path = path_of(thread)
  if path == "" then return nil, "thread has no file path" end
  local abs = ctx.repo_root .. "/" .. path
  local current_buf = vim.api.nvim_get_current_buf()
  local current_rel = buffer_rel(ctx, current_buf)
  local target_bufnr
  if current_rel == path then
    target_bufnr = current_buf
  else
    if not vim.uv.fs_stat(abs) then return nil, "file is not available on disk: " .. path end
    target_bufnr = vim.fn.bufadd(abs)
    vim.fn.bufload(target_bufnr)
  end
  local saved, result, err = store.update_session(ctx.store_root, ctx.session_id, function(doc)
    local res, apply_err = threads.apply_suggestion(doc, thread.id, target_bufnr, {})
    if apply_err then return nil, apply_err end
    return { result = res, thread = threads.find(doc, thread.id) }
  end)
  if not saved then return nil, err end
  require("review").render_all()
  notify("suggestion applied (u to undo)")
  return result, nil
end

local function parse_id_list(raw)
  local ids = {}
  for part in tostring(raw or ""):gmatch("[^,]+") do
    local id = part:gsub("^%s+", ""):gsub("%s+$", "")
    if id ~= "" then ids[#ids + 1] = id end
  end
  if #ids == 0 then return nil, "--ids requires at least one thread id" end
  return ids, nil
end

local function export_threads(ctx, session, opts)
  opts = opts or {}
  local format = opts.format
  if not format and opts.out then
    local ext = opts.out:lower():match("%.([^./]+)$")
    format = ext == "json" and "json" or (ext == "md" or ext == "markdown") and "md"
      or ext == "prompt" and "prompt" or nil
  end
  format = format or (ctx.config.export and ctx.config.export.format) or "prompt"
  if format == "markdown" then format = "md" end
  local target = opts.out and "file" or opts.to
    or (ctx.config.export and ctx.config.export.target) or "clipboard"
  if target ~= "file" and target ~= "clipboard" and target ~= "sidekick" then
    return nil, "export target must be 'file', 'clipboard', or 'sidekick'"
  end
  local result, run_err = export.run(session, {
    resolution = opts.resolution, path = opts.path, ids = opts.ids, format = format,
  })
  if not result then return nil, run_err end
  local count = result.envelope.count or 0
  if count == 0 then
    notify("no matching threads to export")
    return result, nil
  end
  local text
  if format == "json" then text = result.json
  elseif format == "md" then text = result.markdown
  else text = result.prompt end
  local used_target, deliver_err = export.deliver(text, { out = opts.out, target = target })
  if not used_target then return nil, deliver_err end
  local messages = {
    file = ("exported %d thread(s) to %s"):format(count, tostring(opts.out)),
    sidekick = ("sent %d thread(s) to sidekick"):format(count),
    clipboard = ("copied %d thread(s) to clipboard"):format(count),
  }
  notify(messages[used_target] or messages.clipboard)
  return { envelope = result.envelope, text = text, format = format, target = used_target, out = opts.out }, nil
end

local function export_items(ctx, selected, opts)
  local ids = vim.tbl_map(function(item) return item.id or (item.thread and item.thread.id) end, selected or {})
  if #ids == 0 then return nil, nil end
  local fresh, read_err = load_session(ctx)
  if not fresh then return nil, read_err end
  opts = vim.tbl_extend("force", { ids = ids }, opts or {})
  return export_threads(ctx, fresh, opts)
end

local function apply_thread_batch(ctx, mutator)
  local saved, result, err = store.update_session(ctx.store_root, ctx.session_id, function(doc)
    local value, merr = mutator(doc)
    if merr then return nil, merr end
    return value
  end)
  if not saved then return nil, err end
  local ui_thread = require("review.ui.thread")
  for _, thread in ipairs(result or {}) do ui_thread.refresh_by_thread_id(thread) end
  require("review").render_all()
  return result, nil
end

local function resolve_ids(ctx, thread_ids, resolution, verb)
  local updated, err = apply_thread_batch(ctx, function(doc)
    return threads.set_resolution_many(doc, thread_ids, resolution)
  end)
  if not updated then return nil, err end
  local action = verb or "resolved"
  notify(#updated == 1 and action or ("%s %d threads"):format(action, #updated))
  return updated, nil
end

local function delete_ids(ctx, thread_ids)
  local deleted, err = apply_thread_batch(ctx, function(doc)
    return threads.delete_many(doc, thread_ids)
  end)
  if not deleted then return nil, err end
  notify(#deleted == 1 and "deleted" or ("deleted %d threads (undo with :Review undo)"):format(#deleted))
  return deleted, nil
end

local function selected_ids(selected)
  local ids = {}
  for _, item in ipairs(selected or {}) do
    local id = item.id or (item.thread and item.thread.id)
    if id then ids[#ids + 1] = id end
  end
  return ids
end

local function pick_threads_for_action(ctx, title, fn)
  local session, read_err = load_session(ctx)
  if not session then return nil, read_err end
  local list = threads.list(session, { resolution = "open" })
  if #list == 0 then
    notify("no open threads")
    return { threads = {} }, nil
  end
  local items = vim.tbl_map(function(thread) return picker.format_thread_item(thread, ctx.repo_root) end, list)
  local handle = picker.pick_many(items, { picker = ctx.config.ui.picker, title = title }, function(selected)
    local ids = selected_ids(selected)
    if #ids == 0 then return end
    local _, action_err = fn(ids)
    if action_err then notify(action_err, vim.log.levels.ERROR) end
  end)
  return { items = items, bufnr = handle }, nil
end

local function open_thread_ui(ctx, thread)
  local function mutation(thread_id, fn)
    local result, err = mutate_thread(ctx, thread_id, fn)
    if not result then return nil, err end
    return result, nil
  end
  local ui_handlers = {
    reply = function(th, body)
      return mutation(th.id, function(doc)
        local comment, err = threads.reply(doc, th.id, { body = body, actor = ctx.config.actor })
        if err then return nil, err end
        return comment
      end)
    end,
    edit = function(th, comment, body)
      return mutation(th.id, function(doc)
        local edited, err = threads.edit_comment(doc, comment.id, body)
        if err then return nil, err end
        return edited
      end)
    end,
    resolve = function(th)
      return mutation(th.id, function(doc)
        local thread, err = threads.set_resolution(doc, th.id, "resolved")
        if err then return nil, err end
        return thread
      end)
    end,
    reopen = function(th)
      return mutation(th.id, function(doc)
        local thread, err = threads.set_resolution(doc, th.id, "open")
        if err then return nil, err end
        return thread
      end)
    end,
    apply = function(th) return apply_for_thread(ctx, th) end,
    delete = function(th)
      local result, err = mutation(th.id, function(doc)
        local thread, del_err = threads.delete(doc, th.id)
        if del_err then return nil, del_err end
        return thread
      end)
      if not result then return nil, err end
      return true, nil
    end,
    jump = function(th) return jump_to_thread(ctx, th) end,
    export = function(th, target)
      local fresh, read_err = load_session(ctx)
      if not fresh then return nil, read_err end
      return export_threads(ctx, fresh, { ids = { th.id }, to = target })
    end,
  }
  return require("review.ui.thread").open(thread, {
    handlers = ui_handlers,
    on_change = function() require("review").render_all() end,
  })
end

local function create_comment(ctx, anchor_obj, body, thread_type)
  local saved, result, err = store.update_session(ctx.store_root, ctx.session_id, function(doc)
    local thread, comment = threads.add(doc, {
      anchor = anchor_obj, body = body, type = thread_type or "issue", actor = ctx.config.actor,
    })
    if not thread then return nil, comment end
    return { thread = thread, comment = comment }
  end)
  if not saved then return nil, err end
  require("review").render_all()
  notify("comment saved")
  return result, nil
end

local function capture_for_selection(ctx, selection, comparison)
  local path, side = selection.path, selection.side or "content"
  local start_line, end_line = selection.start_line, selection.end_line
  local abs = ctx.repo_root .. "/" .. path
  if side ~= "old" and vim.uv.fs_stat(abs) then
    local a, _, err = anchor.capture_file(ctx.repo_root, path, {
      start_line = start_line, end_line = end_line, side = side,
      context_lines = ctx.config.context_lines, store_root = ctx.store_root,
    })
    if a then return a, nil end
    return nil, err
  end
  local session = load_session(ctx)
  local ref = comparison.base_oid
  if side ~= "old" then
    ref = comparison.head_oid
    if session and session.source and session.source.kind == "pr" and type(session.source.pr) == "table" then
      ref = session.source.pr.fetched_head_ref or comparison.head_oid
    end
  end
  if not ref then return nil, "source content is not available" end
  local bytes, err = git.show_file(ctx.repo_root, ref, path)
  if not bytes then return nil, err end
  local a, _, cap_err = anchor.capture_lines(bytes, {
    path = path, start_line = start_line, end_line = end_line, side = side,
    context_lines = ctx.config.context_lines, store_root = ctx.store_root,
  })
  if not a then return nil, cap_err end
  return a, nil
end

local function suggest_from_anchor(ctx, anchor_obj, replacement_text)
  local original = anchor_obj.original.selected_lines or {}
  local replacement = vim.split(replacement_text or "", "\n", { plain = true })
  local suggestion = threads.make_suggestion(original, replacement)
  local saved, result, err = store.update_session(ctx.store_root, ctx.session_id, function(doc)
    local thread, comment = threads.add(doc, {
      anchor = anchor_obj, body = "", type = "suggestion",
      suggestion = suggestion, actor = ctx.config.actor,
    })
    if not thread then return nil, comment end
    return { thread = thread, comment = comment }
  end)
  if not saved then return nil, err end
  require("review").render_all()
  notify("suggestion saved")
  return result, nil
end

handlers.start = function(cmd)
  local cwd = cmd.positionals[1] or vim.fn.getcwd()
  local info, err = git.discover_sync(cwd)
  if not info then return nil, err or "not inside a git repository" end
  local root, root_err = resolve_root_for_repo(info)
  if not root then return nil, root_err end
  local session
  if not cmd.flags.new then
    session = store.current_session(root, info.checkout_id)
  end
  if not session then
    session = store.new_session({
      name = cmd.flags.name,
      source = {
        kind = "local", root = info.root, checkout_id = info.checkout_id,
        branch = info.branch, detached = info.detached,
        content_source = cmd.flags.source or "worktree",
        base_ref = cmd.flags.base or "HEAD", policy = "direct",
      },
    })
    local saved, save_err = store.save_session(root, session)
    if not saved then return nil, save_err end
    session = saved
  end
  local binding, bind_err = store.write_binding(root, info.checkout_id, {
    session_id = session.id, branch = info.branch, detached = info.detached, root = info.root,
  })
  if not binding then return nil, bind_err end
  local ok, act_err = require("review").activate(session, root, info.root)
  if not ok then return nil, act_err end
  notify("started (" .. tostring(session.name) .. ")")
  return session, nil
end

handlers.stop = function()
  require("review").stop()
  notify("stopped")
  return true, nil
end

handlers.status = function()
  local ctx, err = active_context()
  if not ctx then
    notify("inactive")
    return "inactive", nil
  end
  local session, read_err = load_session(ctx)
  if not session then return nil, read_err end
  local counts = threads.counts(session)
  local source = session.source or {}
  local label = source.branch or "detached"
  if source.kind == "pr" and type(source.pr) == "table" then label = "PR #" .. tostring(source.pr.number) end
  local text = ("%s (%s) — %d open, %d addressed, %d resolved"):format(
    session.name, label, counts.open, counts.addressed, counts.resolved
  )
  notify(text)
  return text, nil
end

local function session_label(session)
  local source = session.source or {}
  if source.kind == "pr" and type(source.pr) == "table" then
    return ("PR #%s (%s/%s)"):format(source.pr.number, source.pr.owner, source.pr.repo)
  end
  return source.branch or "detached"
end

handlers.sessions = function(cmd)
  local active = require("review").state()
  local root, info
  if active.active then
    root = active.store_root
  else
    local discovered, err = git.discover_sync(vim.fn.getcwd())
    if not discovered then return nil, err or "not inside a git repository" end
    info = discovered
    root = resolve_root_for_repo(discovered)
  end
  if not root then return nil, "could not resolve store root" end
  local function switch(session)
    local checkout_id = session.source and session.source.checkout_id
      or (info and info.checkout_id) or "default"
    local repo_root = (session.source and session.source.root) or (info and info.root) or active.repo_root
    local binding, bind_err = store.write_binding(root, checkout_id, {
      session_id = session.id, branch = session.source and session.source.branch,
      detached = session.source and session.source.detached, root = repo_root,
    })
    if not binding then return nil, bind_err end
    local ok, act_err = require("review").activate(session, root, repo_root)
    if not ok then return nil, act_err end
    notify("started (" .. tostring(session.name) .. ")")
    return session, nil
  end
  if cmd.positionals[1] then
    local session, err = store.read_session(root, cmd.positionals[1])
    if not session then return nil, err end
    return switch(session)
  end
  local summaries, err = store.list_sessions(root)
  if not summaries then return nil, err end
  if #summaries == 0 then
    notify("no sessions")
    return {}, nil
  end
  local items = {}
  for _, summary in ipairs(summaries) do
    items[#items + 1] = {
      id = summary.id,
      text = ("%s — %s"):format(summary.name or summary.id, session_label(summary)),
      summary = summary,
    }
  end
  local picker_kind = require("review").config().ui.picker
  picker.select(items, { picker = picker_kind, title = "Review sessions" }, function(item)
    if not item then return end
    local session, read_err = store.read_session(root, item.id)
    if not session then return notify(read_err, vim.log.levels.ERROR) end
    local _, switch_err = switch(session)
    if switch_err then notify(switch_err, vim.log.levels.ERROR) end
  end)
  return { items = items }, nil
end

handlers.comment = function(cmd)
  local ctx, err = active_context()
  if not ctx then return nil, err end
  local bufnr = vim.api.nvim_get_current_buf()
  local rel, rel_err = buffer_rel(ctx, bufnr)
  if not rel then return nil, rel_err end
  local start_line, end_line = range_for(cmd)
  local anchor_obj, _, cap_err = anchor.capture_buffer(bufnr, ctx.repo_root, {
    path = rel, start_line = start_line, end_line = end_line, file = cmd.flags.file == true,
    context_lines = ctx.config.context_lines, store_root = ctx.store_root,
  })
  if not anchor_obj then return nil, cap_err end
  if cmd.flags.body ~= nil then
    return create_comment(ctx, anchor_obj, cmd.flags.body, cmd.flags.type or "issue")
  end
  local _, _, open_err = require("review.ui.composer").open({
    title = "Comment", placeholder = "Write a comment…", body = "",
    on_submit = function(body)
      local _, save_err = create_comment(ctx, anchor_obj, body, cmd.flags.type or "issue")
      if save_err then return nil, save_err end
      return true, nil
    end,
  })
  if open_err then return nil, open_err end
  return true, nil
end

handlers.suggest = function(cmd)
  local ctx, err = active_context()
  if not ctx then return nil, err end
  local bufnr = vim.api.nvim_get_current_buf()
  local rel, rel_err = buffer_rel(ctx, bufnr)
  if not rel then return nil, rel_err end
  local start_line, end_line = range_for(cmd)
  local anchor_obj, _, cap_err = anchor.capture_buffer(bufnr, ctx.repo_root, {
    path = rel, start_line = start_line, end_line = end_line,
    context_lines = ctx.config.context_lines, store_root = ctx.store_root,
  })
  if not anchor_obj then return nil, cap_err end
  if cmd.flags.body ~= nil then
    return suggest_from_anchor(ctx, anchor_obj, cmd.flags.body)
  end
  local original = table.concat(anchor_obj.original.selected_lines or {}, "\n")
  local _, _, open_err = require("review.ui.composer").open({
    title = "Suggest replacement", placeholder = "Replacement lines…", body = original,
    on_submit = function(text)
      local _, save_err = suggest_from_anchor(ctx, anchor_obj, text)
      if save_err then return nil, save_err end
      return true, nil
    end,
  })
  if open_err then return nil, open_err end
  return true, nil
end

handlers.apply = function(cmd)
  local ctx, err = active_context()
  if not ctx then return nil, err end
  return with_target_thread(ctx, cmd, function(thread) return apply_for_thread(ctx, thread) end)
end

handlers.thread = function(cmd)
  local ctx, err = active_context()
  if not ctx then return nil, err end
  return with_target_thread(ctx, cmd, function(thread)
    local bufnr, win, open_err = open_thread_ui(ctx, thread)
    if not bufnr then return nil, open_err end
    return { bufnr = bufnr, win = win }, nil
  end)
end

handlers.reply = function(cmd)
  local ctx, err = active_context()
  if not ctx then return nil, err end
  return with_target_thread(ctx, cmd, function(thread)
    local function save(body)
      local result, save_err = mutate_thread(ctx, thread.id, function(doc)
        local comment, reply_err = threads.reply(doc, thread.id, { body = body, actor = ctx.config.actor })
        if reply_err then return nil, reply_err end
        return comment
      end)
      if not result then return nil, save_err end
      notify("replied")
      return result, nil
    end
    if cmd.flags.body ~= nil then return save(cmd.flags.body) end
    local _, _, open_err = require("review.ui.composer").open({
      title = "Reply", placeholder = "Write a reply…", body = "",
      on_submit = function(body)
        local _, save_err = save(body)
        if save_err then return nil, save_err end
        return true, nil
      end,
    })
    if open_err then return nil, open_err end
    return true, nil
  end)
end

local function resolution_action(cmd, resolution, message)
  local ctx, err = active_context()
  if not ctx then return nil, err end
  return with_target_thread(ctx, cmd, function(thread)
    local result, action_err = mutate_thread(ctx, thread.id, function(doc)
      local updated, set_err = threads.set_resolution(doc, thread.id, resolution)
      if set_err then return nil, set_err end
      return updated
    end)
    if not result then return nil, action_err end
    require("review.ui.thread").refresh_by_thread_id(result.thread or result)
    notify(message)
    return result, nil
  end)
end

local function has_conflicting_scope(flags)
  local count = (flags.id and 1 or 0) + (flags.select and 1 or 0) + (flags.all and 1 or 0)
  if count > 1 then return "provide only one of --id, --select, or --all" end
  return nil
end

handlers.resolve = function(cmd)
  local ctx, err = active_context()
  if not ctx then return nil, err end
  local conflict = has_conflicting_scope(cmd.flags)
  if conflict then return nil, conflict end
  if cmd.flags.select then
    return pick_threads_for_action(ctx, "Resolve threads", function(ids)
      return resolve_ids(ctx, ids, "resolved", "resolved")
    end)
  end
  if cmd.flags.all then
    local session, read_err = load_session(ctx)
    if not session then return nil, read_err end
    local list = threads.list(session, { resolution = "open" })
    if #list == 0 then
      notify("no open threads")
      return { threads = {} }, nil
    end
    return resolve_ids(ctx, vim.tbl_map(function(thread) return thread.id end, list), "resolved", "resolved")
  end
  return resolution_action(cmd, "resolved", "resolved")
end
handlers.reopen = function(cmd) return resolution_action(cmd, "open", "reopened") end

handlers["delete"] = function(cmd)
  local ctx, err = active_context()
  if not ctx then return nil, err end
  local conflict = has_conflicting_scope(cmd.flags)
  if conflict then return nil, conflict end
  if cmd.flags.select then
    return pick_threads_for_action(ctx, "Delete threads", function(ids) return delete_ids(ctx, ids) end)
  end
  if cmd.flags.all then
    local session, read_err = load_session(ctx)
    if not session then return nil, read_err end
    local list = threads.list(session, { resolution = "open" })
    if #list == 0 then
      notify("no open threads")
      return { threads = {} }, nil
    end
    return delete_ids(ctx, vim.tbl_map(function(thread) return thread.id end, list))
  end
  return with_target_thread(ctx, cmd, function(thread)
    local result, action_err = mutate_thread(ctx, thread.id, function(doc)
      local deleted, del_err = threads.delete(doc, thread.id)
      if del_err then return nil, del_err end
      return deleted
    end)
    if not result then return nil, action_err end
    require("review.ui.thread").refresh_by_thread_id(result.thread or result)
    notify("deleted")
    return result, nil
  end)
end

handlers.edit = function(cmd)
  local ctx, err = active_context()
  if not ctx then return nil, err end
  return with_target_thread(ctx, cmd, function(thread)
    local ui_thread = require("review.ui.thread")
    local target
    local comment_id = ui_thread.current_comment_id()
    if comment_id then
      for _, comment in ipairs(thread.comments or {}) do
        if comment.id == comment_id and not comment.deleted_at then target = comment break end
      end
    end
    if not target then
      for index = #(thread.comments or {}), 1, -1 do
        local comment = thread.comments[index]
        if not comment.deleted_at then target = comment break end
      end
    end
    if not target then return nil, "no comment to edit" end
    local function save(body)
      local result, save_err = mutate_thread(ctx, thread.id, function(doc)
        return threads.edit_comment(doc, target.id, body)
      end)
      if not result then return nil, save_err end
      ui_thread.refresh_by_thread_id(result.thread or result)
      notify("comment updated")
      return result, nil
    end
    if cmd.flags.body ~= nil then return save(cmd.flags.body) end
    local _, _, open_err = require("review.ui.composer").open({
      title = "Edit comment", placeholder = "Edit comment…", body = target.body or "",
      on_submit = function(body)
        local _, save_err = save(body)
        if save_err then return nil, save_err end
        return true, nil
      end,
    })
    if open_err then return nil, open_err end
    return true, nil
  end)
end

handlers.close = function(_)
  local ctx, err = active_context()
  if not ctx then return nil, err end
  local session, read_err = load_session(ctx)
  if not session then return nil, read_err end
  local open_threads = threads.list(session, { resolution = "open" })
  if #open_threads == 0 then
    notify("no open threads")
    return { items = {} }, nil
  end
  local ui_thread = require("review.ui.thread")
  local focused = ui_thread.current_thread(vim.api.nvim_get_current_buf()) ~= nil
  if not focused then
    local rel = buffer_rel(ctx)
    if rel then
      local line = vim.api.nvim_win_get_cursor(0)[1]
      focused = #threads.at_location(session, rel, line) > 0
    end
  end
  local choices = {}
  if focused then
    choices[#choices + 1] = { id = "resolve_current", label = "Resolve current thread" }
    choices[#choices + 1] = { id = "delete_current", label = "Delete current thread" }
  end
  choices[#choices + 1] = { id = "resolve_selected", label = "Resolve selected threads…" }
  choices[#choices + 1] = { id = "delete_selected", label = "Delete selected threads…" }
  choices[#choices + 1] = {
    id = "resolve_all", label = ("Resolve all open threads (%d)"):format(#open_threads),
  }
  choices[#choices + 1] = {
    id = "delete_all", label = ("Delete all open threads (%d)"):format(#open_threads),
  }
  vim.ui.select(choices, {
    prompt = "Close / remove comments",
    format_item = function(item) return item.label end,
  }, function(choice)
    if not choice then return end
    local routes = {
      resolve_current = { "resolve", {} }, delete_current = { "delete", {} },
      resolve_selected = { "resolve", { select = true } }, delete_selected = { "delete", { select = true } },
      resolve_all = { "resolve", { all = true } }, delete_all = { "delete", { all = true } },
    }
    local route = routes[choice.id]
    if not route then return end
    local _, action_err = handlers[route[1]]({ flags = route[2] })
    if action_err then notify(action_err, vim.log.levels.ERROR) end
  end)
  return { items = choices }, nil
end

handlers.undo = function()
  local ctx, err = active_context()
  if not ctx then return nil, err end
  local saved, result, undo_err = store.update_session(ctx.store_root, ctx.session_id, function(doc)
    local thread, uerr = threads.undo(doc)
    if uerr then return nil, uerr end
    return thread
  end)
  if not saved then return nil, undo_err end
  require("review").render_all()
  if type(result) == "table" and result.id == nil and #result > 0 then
    notify(("restored %d threads"):format(#result))
  else
    notify("undone")
  end
  return result, nil
end

handlers.find = function(cmd)
  local ctx, err = active_context()
  if not ctx then return nil, err end
  local session, read_err = load_session(ctx)
  if not session then return nil, read_err end
  local resolution = cmd.flags.all and "all" or (cmd.flags.resolved and "resolved" or "open")
  local list = threads.list(session, {
    resolution = resolution, addressed_only = cmd.flags.addressed == true,
  })
  if #list == 0 then
    notify("no threads")
    return { threads = {} }, nil
  end
  local items = {}
  for _, thread in ipairs(list) do items[#items + 1] = picker.format_thread_item(thread, ctx.repo_root) end
  local function export_selected(selected, target)
    local _, export_err = export_items(ctx, selected, { to = target })
    if export_err then notify(export_err, vim.log.levels.ERROR) end
  end
  local function resolve_selected(selected)
    local ids = selected_ids(selected)
    if #ids == 0 then return end
    local _, action_err = resolve_ids(ctx, ids, "resolved", "resolved")
    if action_err then notify(action_err, vim.log.levels.ERROR) end
  end
  local function delete_selected(selected)
    local ids = selected_ids(selected)
    if #ids == 0 then return end
    local _, action_err = delete_ids(ctx, ids)
    if action_err then notify(action_err, vim.log.levels.ERROR) end
  end
  local key_actions = {
    ["<c-y>"] = { name = "efiew_copy", fn = function(items) export_selected(items, "clipboard") end },
    ["<a-a>"] = { name = "efiew_send", fn = function(items) export_selected(items, "sidekick") end },
    ["<c-x>"] = { name = "efiew_resolve", fn = function(items) resolve_selected(items) end },
    ["<c-d>"] = { name = "efiew_delete", fn = function(items) delete_selected(items) end },
  }
  picker.select(items, {
    picker = ctx.config.ui.picker, title = "Review threads", key_actions = key_actions,
  }, function(item)
    if not item then return end
    local thread = item.thread
    jump_to_thread(ctx, thread)
    local bufnr, _, open_err = open_thread_ui(ctx, thread)
    if not bufnr then notify(open_err, vim.log.levels.ERROR) end
  end)
  return { items = items }, nil
end

local function navigate(cmd, direction)
  local ctx, err = active_context()
  if not ctx then return nil, err end
  local session, read_err = load_session(ctx)
  if not session then return nil, read_err end
  local list = threads.list(session, { resolution = cmd.flags.all and "all" or "open" })
  if #list == 0 then
    notify("no threads")
    return nil, nil
  end
  local cur_buf = vim.api.nvim_get_current_buf()
  local rel = buffer_rel(ctx, cur_buf)
  local cursor_line = vim.api.nvim_win_get_cursor(0)[1]
  local target
  if direction > 0 then
    for _, thread in ipairs(list) do
      local p, l = path_of(thread), line_of(thread)
      if rel == nil or p > rel or (p == rel and l > cursor_line) then target = thread break end
    end
    target = target or list[1]
  else
    for i = #list, 1, -1 do
      local p, l = path_of(list[i]), line_of(list[i])
      if rel == nil or p < rel or (p == rel and l < cursor_line) then target = list[i] break end
    end
    target = target or list[#list]
  end
  local a = target.anchor or {}
  local state = a.current and a.current.state
  local path = path_of(target)
  local line = a.current and a.current.start_line or (a.original and a.original.start_line)
  if (state == "exact" or state == "mapped") and path ~= "" and type(line) == "number"
    and vim.uv.fs_stat(ctx.repo_root .. "/" .. path) then
    vim.cmd("edit! " .. vim.fn.fnameescape(ctx.repo_root .. "/" .. path))
    pcall(vim.api.nvim_win_set_cursor, 0, { line, 0 })
  else
    local bufnr, _, open_err = open_thread_ui(ctx, target)
    if not bufnr then return nil, open_err end
  end
  return target, nil
end

handlers.next = function(cmd) return navigate(cmd, 1) end
handlers.prev = function(cmd) return navigate(cmd, -1) end

handlers.diff = function(cmd)
  local ctx, err = active_context()
  if not ctx then return nil, err end
  local session, read_err = load_session(ctx)
  if not session then return nil, read_err end
  local source = session.source or {}
  local diff_opts = { root = ctx.repo_root, context = ctx.config.context_lines }
  if source.kind == "pr" and type(source.pr) == "table" then
    local pr = source.pr
    local prefix = "refs/efiew/pr/" .. tostring(pr.number)
    diff_opts.content_source = "pr"
    diff_opts.base_ref = pr.fetched_base_ref or (prefix .. "/base")
    diff_opts.head_ref = pr.fetched_head_ref or (prefix .. "/head")
    diff_opts.policy = "direct"
  else
    diff_opts.content_source = cmd.flags.staged and "index" or (source.content_source or "worktree")
    diff_opts.base_ref = cmd.flags.base or source.base_ref or "HEAD"
    diff_opts.policy = source.policy or "direct"
    if cmd.flags.base then diff_opts.content_source = cmd.flags.staged and "index" or "worktree" end
  end
  git.diff(diff_opts, function(comparison, diff_err)
    if diff_err then return notify(diff_err, vim.log.levels.ERROR) end
    local function on_comment(selection)
      local anchor_obj, cap_err = capture_for_selection(ctx, selection, comparison)
      if not anchor_obj then return notify(cap_err, vim.log.levels.ERROR) end
      require("review.ui.composer").open({
        title = "Comment on diff", placeholder = "Write a comment…", body = "",
        on_submit = function(body)
          local _, save_err = create_comment(ctx, anchor_obj, body, "issue")
          if save_err then return nil, save_err end
          return true, nil
        end,
      })
    end
    local function on_suggest(selection)
      local anchor_obj, cap_err = capture_for_selection(ctx, selection, comparison)
      if not anchor_obj then return notify(cap_err, vim.log.levels.ERROR) end
      local original = table.concat(anchor_obj.original.selected_lines or {}, "\n")
      require("review.ui.composer").open({
        title = "Suggest replacement", placeholder = "Replacement lines…", body = original,
        on_submit = function(text)
          local _, save_err = suggest_from_anchor(ctx, anchor_obj, text)
          if save_err then return nil, save_err end
          return true, nil
        end,
      })
    end
    local function open_snapshot_for(selection)
      local ref = selection.side == "old" and comparison.base_oid or comparison.head_oid
      if source.kind == "pr" and type(source.pr) == "table" then
        local pr = source.pr
        ref = selection.side == "old"
          and (pr.fetched_base_ref or ("refs/efiew/pr/" .. tostring(pr.number) .. "/base"))
          or (pr.fetched_head_ref or ("refs/efiew/pr/" .. tostring(pr.number) .. "/head"))
      end
      if not ref then return notify("source content is not available", vim.log.levels.WARN) end
      local bytes, show_err = git.show_file(ctx.repo_root, ref, selection.path)
      if not bytes then return notify(show_err, vim.log.levels.ERROR) end
      require("review.ui.diff").open_snapshot({
        path = selection.path, bytes = bytes, session_id = ctx.session_id,
      })
    end
    local function on_jump(selection)
      local abs = ctx.repo_root .. "/" .. selection.path
      if selection.side ~= "old" and vim.uv.fs_stat(abs) then
        vim.cmd("edit! " .. vim.fn.fnameescape(abs))
        pcall(vim.api.nvim_win_set_cursor, 0, { selection.start_line or 1, 0 })
        return
      end
      open_snapshot_for(selection)
    end
    local bufnr, _, open_err = require("review.ui.diff").open(comparison, {
      on_comment = on_comment, on_suggest = on_suggest, on_jump = on_jump,
      root = ctx.repo_root, session_id = ctx.session_id,
    })
    if not bufnr then notify(open_err, vim.log.levels.ERROR) end
  end)
  return true, nil
end

handlers.refresh = function()
  local ctx, err = active_context()
  if not ctx then return nil, err end
  local saved, summary, update_err = store.update_session(ctx.store_root, ctx.session_id, function(doc)
    return anchor.refresh_session(doc, ctx.store_root, ctx.repo_root)
  end)
  if not saved then return nil, update_err end
  require("review").render_all()
  local uncertain = (summary.ambiguous or 0) + (summary.missing or 0)
  notify(("refreshed (%d exact, %d mapped, %d uncertain)"):format(
    summary.exact or 0, summary.mapped or 0, uncertain
  ))
  return summary, nil
end

handlers.reviewed = function()
  local ctx, err = active_context()
  if not ctx then return nil, err end
  local bufnr = vim.api.nvim_get_current_buf()
  local rel, rel_err = buffer_rel(ctx, bufnr)
  if not rel then return nil, rel_err end
  local bytes = buffer_bytes(bufnr)
  local saved, result, update_err = store.update_session(ctx.store_root, ctx.session_id, function(doc)
    return threads.toggle_reviewed(doc, rel, bytes)
  end)
  if not saved then return nil, update_err end
  require("review").render_all()
  notify((result.reviewed and "reviewed: " or "unreviewed: ") .. rel)
  return result, nil
end

handlers.toggle = function(cmd)
  local target = cmd.positionals[1] or "preview"
  local state, toggle_err = render.toggle(target)
  if not state then return nil, toggle_err end
  require("review").render_all()
  if target == "preview" then notify("preview: " .. state.mode)
  elseif target == "signs" then notify("signs: " .. tostring(state.signs))
  else notify("resolved: " .. tostring(state.show_resolved)) end
  return state, nil
end

handlers.export = function(cmd)
  local ctx, err = active_context()
  if not ctx then return nil, err end
  local session, read_err = load_session(ctx)
  if not session then return nil, read_err end
  local flags = cmd.flags
  local format_count = (flags.prompt and 1 or 0) + (flags.md and 1 or 0) + (flags.json and 1 or 0)
  if format_count > 1 then return nil, "provide only one of --prompt, --md, or --json" end
  local scope_count = (flags.current and 1 or 0) + (flags.select and 1 or 0)
    + (flags.id and 1 or 0) + (flags.ids and 1 or 0)
  if scope_count > 1 then
    return nil, "provide only one of --current, --select, --id, or --ids"
  end
  local format = flags.prompt and "prompt" or flags.md and "md" or flags.json and "json" or nil
  if flags.id or flags.current then
    return with_target_thread(ctx, cmd, function(thread)
      return export_threads(ctx, session, { ids = { thread.id }, format = format, out = flags.out, to = flags.to })
    end)
  end
  if flags.ids then
    local ids, ids_err = parse_id_list(flags.ids)
    if not ids then return nil, ids_err end
    return export_threads(ctx, session, { ids = ids, format = format, out = flags.out, to = flags.to })
  end
  if flags.select then
    local list = threads.list(session, {
      resolution = flags.all and "all" or "open", path = flags.path,
    })
    if #list == 0 then
      notify("no threads")
      return { threads = {} }, nil
    end
    local items = vim.tbl_map(function(t) return picker.format_thread_item(t, ctx.repo_root) end, list)
    local handle = picker.pick_many(items, { picker = ctx.config.ui.picker }, function(selected)
      local _, export_err = export_items(ctx, selected, {
        format = format, out = flags.out, to = flags.to,
      })
      if export_err then notify(export_err, vim.log.levels.ERROR) end
    end)
    return { items = items, bufnr = handle }, nil
  end
  return export_threads(ctx, session, {
    resolution = flags.all and "all" or "open", path = flags.path,
    format = format, out = flags.out, to = flags.to,
  })
end

handlers.help = function()
  local text = require("review.commands").help_text()
  notify(text)
  return text, nil
end


handlers.pr = function(cmd)
  local target = cmd.positionals[1]
  if not target then return nil, "pr requires a number or URL" end
  local cfg = require("review").config()
  local opts = {
    arg = target, cached = cmd.flags.cached == true, remote = cmd.flags.remote,
    cwd = vim.fn.getcwd(), storage_root = cfg.storage.root,
  }
  require("review.github.pr").open(opts, function(result, open_err)
    if not result then return notify(open_err, vim.log.levels.ERROR) end
    local ok, act_err = require("review").activate(result.session, result.store_root, result.repository.root)
    if not ok then return notify(act_err, vim.log.levels.ERROR) end
    local pr = result.session.source and result.session.source.pr or {}
    notify(("PR #%s ready"):format(tostring(pr.number or "?")))
  end)
  return true, nil
end

handlers.import = function()
  local ctx, err = active_context()
  if not ctx then return nil, err end
  local session, read_err = load_session(ctx)
  if not session then return nil, read_err end
  if not (session.source and session.source.kind == "pr") then
    return nil, "active session is not a PR review"
  end
  require("review.github.pr").import({
    session_id = ctx.session_id, store_root = ctx.store_root, repo = ctx.repo_root,
  }, function(result, import_err)
    if not result then return notify(import_err, vim.log.levels.ERROR) end
    require("review").render_all()
    local merge = result.merge or { created = 0, updated = 0 }
    notify(("imported (+%d new, %d updated)"):format(merge.created or 0, merge.updated or 0))
  end)
  return true, nil
end

handlers.publish = function(cmd)
  local ctx, err = active_context()
  if not ctx then return nil, err end
  local session, read_err = load_session(ctx)
  if not session then return nil, read_err end
  if not (session.source and session.source.kind == "pr") then
    return nil, "active session is not a PR review"
  end
  local pr_source = session.source.pr or {}
  local locator = {
    hostname = pr_source.hostname, owner = pr_source.owner,
    repo = pr_source.repo, number = pr_source.number,
  }
  local transport = require("review.github.transport").new()
  local github_publish = require("review.github.publish")
  github_publish.fetch_context(transport, locator, function(fetch_ctx, fetch_err)
    if not fetch_ctx then return notify(fetch_err, vim.log.levels.ERROR) end
    local opts = {
      approve = cmd.flags.approve, request_changes = cmd.flags["request-changes"],
      comment = cmd.flags.comment, pending = cmd.flags.pending, body = cmd.flags.body,
    }
    local plan = github_publish.build_plan(session, fetch_ctx, opts)
    if cmd.flags["dry-run"] then
      notify(("publish plan: %d eligible, %d blocked (%s)"):format(
        #plan.operations, #plan.blocked, plan.pending and "PENDING" or plan.event
      ))
      return
    end
    local ui = require("review.ui.publish")
    local bufnr, _, open_err = ui.open(plan, {
      locator = locator,
      on_submit = function(selected_ids, done)
        github_publish.execute(plan, selected_ids, fetch_ctx, transport, ctx.store_root, ctx.session_id,
          function(result, exec_err)
            if not result then return done(nil, exec_err) end
            require("review").render_all()
            if #(result.failed or {}) > 0 then
              notify(("published %d, %d failed"):format(result.sent or 0, #result.failed), vim.log.levels.WARN)
            else
              notify(("published %d operations"):format(result.sent or 0))
            end
            done(result, nil)
          end)
      end,
    })
    if not bufnr then notify(open_err, vim.log.levels.ERROR) end
  end)
  return true, nil
end

function M.register(commands)
  for name, fn in pairs(handlers) do commands.register(name, fn) end
  return true, nil
end

M.handlers = handlers

return M
