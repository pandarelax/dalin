-- Local M1 integration: command handlers and a complete native review loop.

local anchor = require("review.anchor")
local api = require("review.api")
local commands = require("review.commands")
local composer = require("review.ui.composer")
local context_mod = require("review.context")
local contracts = require("review.contracts")
local diff_ui = require("review.ui.diff")
local explorer = require("review.ui.explorer")
local git = require("review.git")
local ids = require("review.id")
local lifecycle = require("review.lifecycle")
local overlay = require("review.overlay")
local pickers = require("review.pickers")
local session = require("review.session")
local snapshot = require("review.snapshot")
local store = require("review.store")
local thread_view = require("review.ui.thread")

local M = {}

local render_presentation

local function notify_result(result)
  if not result.ok then
    vim.notify("efiew: " .. result.error.message, vim.log.levels.ERROR)
    return
  end
  vim.notify("efiew: done", vim.log.levels.INFO)
end

local function with_context(opts, callback)
  opts = opts or {}
  return context_mod.resolve(opts, function(result)
    if not result.ok then
      callback(result)
      return
    end
    if opts.actor == nil then
      opts.actor = result.value.actor
    end
    callback(result)
  end)
end

local function request(session_doc, root, opts, extra)
  local value = {
    session = session_doc.id,
    storage_root = root,
    actor = opts.actor or { name = "reviewer", kind = "human" },
    request_id = opts.request_id or ids.new("o"),
  }
  for key, entry in pairs(extra or {}) do
    value[key] = entry
  end
  return value
end

local function overlay_path(root, path)
  if type(root) ~= "string" or type(path) ~= "string" then
    return path
  end
  local prefix = root .. "/"
  if path:sub(1, #prefix) == prefix then
    return path:sub(#prefix + 1)
  end
  return path
end

local function build_anchor(context, opts)
  opts = opts or {}
  local source = context.source or {}
  local buffer = opts.source_buf or source.bufnr or vim.api.nvim_get_current_buf()
  local path = opts.source_path or source.path or vim.api.nvim_buf_get_name(buffer)
  if path == "" then
    return contracts.err("invalid_request", "current buffer has no file path")
  end
  local relative = overlay_path(context.repository.root, path)
  local range = opts.range or source.range
  if range == nil then
    local line = vim.api.nvim_win_get_cursor(0)[1]
    range = { start_line = line, end_line = line }
  end
  local scope = opts.file and "file" or (range.start_line == range.end_line and "line" or "range")
  local revision_id = context.session.current_revision_id
  local modified = vim.bo[buffer].modified
  local content_source = context.session.comparison.content_source

  if scope == "file" then
    return contracts.ok({
      scope = "file",
      side = "content",
      original = {
        revision_id = revision_id,
        path = relative,
        source = modified and "buffer" or "worktree",
        snapshot_id = nil,
        availability = modified and "buffer_only" or "saved",
      },
      current = {
        revision_id = revision_id,
        path = relative,
        state = "exact",
        availability = modified and "buffer_only" or "saved",
      },
    })
  end

  if modified or content_source ~= "worktree" then
    overlay.attach(buffer, {
      root = context.repository.root,
      relative_path = relative,
      session_id = context.session.id,
      content_source = content_source,
    })
    local captured = overlay.capture(buffer, range, { revision_id = revision_id })
    if not captured.ok then
      return captured
    end
    local result = contracts.ok(captured.value.anchor)
    if captured.value.buffer_snapshot ~= nil then
      result.objects = {
        [captured.value.buffer_snapshot.id] = captured.value.buffer_snapshot.bytes,
      }
    end
    return result
  end

  local saved = snapshot.read_file(path, { source = "worktree", path = relative })
  if not saved.ok then
    return saved
  end
  local lines = snapshot.lines(saved.value.bytes)
  local selected = {}
  for line = range.start_line, range.end_line do
    selected[#selected + 1] = lines[line]
  end
  return (function()
    local result = contracts.ok({
      scope = scope,
      side = "content",
      original = {
        revision_id = revision_id,
        path = relative,
        source = "worktree",
        snapshot_id = saved.value.id,
        start_line = range.start_line,
        end_line = range.end_line,
        selected_lines = selected,
        context_before = {},
        context_after = {},
        availability = "saved",
      },
      current = {
        revision_id = revision_id,
        path = relative,
        snapshot_id = saved.value.id,
        state = "exact",
        start_line = range.start_line,
        end_line = range.end_line,
        availability = "saved",
      },
    })
    result.objects = { [saved.value.id] = saved.value.bytes }
    return result
  end)()
end

local function editable_root(context, bufnr)
  local name = vim.api.nvim_buf_get_name(bufnr)
  local absolute = vim.fn.fnamemodify(name, ":p")
  for _, resource in ipairs(context.session.owned_resources or {}) do
    if resource.kind == "worktree" and resource.path then
      local prefix = vim.fn.fnamemodify(resource.path, ":p")
      if prefix:sub(-1) ~= "/" then
        prefix = prefix .. "/"
      end
      if absolute:sub(1, #prefix) == prefix then
        return resource.path
      end
    end
  end
  return context.session.source.root or context.repository.root
end

local function editable_source_root(context)
  for _, resource in ipairs(context.session.owned_resources or {}) do
    if resource.kind == "worktree" and resource.path and vim.uv.fs_stat(resource.path) then
      return resource.path
    end
  end
  return context.session.source.root or context.repository.root
end

local function editable_target(context, entry)
  local path = (entry.current and entry.current.path) or entry.original.path
  if type(path) ~= "string" then
    return nil
  end
  local root = editable_source_root(context)
  if type(root) ~= "string" then
    return nil
  end
  return root .. "/" .. path
end


function M.start(opts, callback)
  opts = opts or {}
  local discovery = git.discover({ cwd = opts.cwd or vim.fn.getcwd() }, function(found)
    if not found.ok then
      callback(found)
      return
    end
    local repository = found.value
    local started = session.start({
      repository = repository,
      new = opts.new,
      name = opts.name,
      source = opts.source,
      head = opts.head,
      content_source = opts.content_source,
      base = opts.base,
      session_id = opts.session_id,
      resume = opts.resume,
      rebind = opts.rebind,
    }, function(result)
      if not result.ok then
        callback(result)
        return
      end
      local activated = lifecycle.activate({ repository = repository })
      if not activated.ok then
        callback(activated)
        return
      end
      local root = store.resolve_root({ repository = repository }).value
      local source_buf = vim.api.nvim_get_current_buf()
      local source_win = vim.api.nvim_get_current_win()
      local ok_render, render_error = pcall(render_presentation, {
        session = result.value,
        repository = repository,
        root = root,
      }, source_buf)
      if not ok_render then
        vim.notify("efiew: preview failed: " .. tostring(render_error), vim.log.levels.WARN)
      end
      local entries = api.entries({ session = result.value.id, storage_root = root })
      local panel = explorer.open_panel({
        session = result.value.id,
        storage_root = root,
        session_id = result.value.id,
        session_name = result.value.name,
        context = repository.context.branch or "detached",
        entries = entries.ok and entries.value.entries or {},
        handlers = {
          comment = function()
            if vim.api.nvim_win_is_valid(source_win) then
              vim.api.nvim_set_current_win(source_win)
            end
            M.comment({
              cwd = repository.root,
              session_id = result.value.id,
              source_buf = source_buf,
              source_win = source_win,
            }, notify_result)
          end,
          diff = function()
            M.open_diff({ cwd = repository.root, session_id = result.value.id }, notify_result)
          end,
          threads = function()
            M.threads_command({ cwd = repository.root, session_id = result.value.id }, notify_result)
          end,
        },
      })
      callback(contracts.ok({ session = result.value, panel = panel.value }))
    end)
  end)
  return discovery
end

function M.comment(opts, callback)
  opts = opts or {}
  return with_context(opts, function(context)
    if not context.ok then
      callback(context)
      return
    end
    local built = build_anchor(context.value, opts)
    if not built.ok then
      callback(built)
      return
    end
    local body = opts.body
    local source_buf = vim.api.nvim_get_current_buf()
    local function submit(text, done)
      api.add_thread(request(context.value.session, context.value.root, opts, {
        anchor = built.value,
        body = text,
        type = opts.type or "issue",
        snapshots = built.objects,
      }), function(result)
        if result.ok then
          render_presentation(context.value, source_buf)
        end
        done(result)
      end)
    end
    if body ~= nil then
      submit(body, function(result)
        callback(result)
      end)
      return
    end
    composer.open({
      title = "Comment",
      context = opts.context or {},
      body = "",
      on_submit = function(body, done)
        submit(body, done)
      end,
    })
    callback(contracts.ok({ pending = true }))
  end)
end

local function thread_handlers(context, entry, opts)
  return {
    reply = function(current, body, done)
      return api.reply(request(context.session, context.root, opts, {
        thread_id = entry.id,
        body = body,
      }), done)
    end,
    resolve = function(current, done)
      return api.resolve(request(context.session, context.root, opts, {
        thread_id = entry.id,
      }), done)
    end,
    reopen = function(current, done)
      return api.reopen(request(context.session, context.root, opts, {
        thread_id = entry.id,
      }), done)
    end,
    apply = function(current, comment, done)
      local target = editable_target(context, entry)
      if target == nil then
        return contracts.err("invalid_request", "conversation has no editable target path")
      end
      if vim.fn.fnamemodify(vim.api.nvim_buf_get_name(0), ":p") ~= vim.fn.fnamemodify(target, ":p") then
        vim.cmd.edit(vim.fn.fnameescape(target))
      end
      local buffer = vim.api.nvim_get_current_buf()
      return api.apply_suggestion(request(context.session, context.root, opts, {
        thread_id = entry.id,
        comment_id = comment.id,
        bufnr = buffer,
        root = editable_root(context, buffer),
      }), done)
    end,
  }
end

function M.open_thread(opts, callback)
  opts = opts or {}
  return with_context(opts, function(context)
    if not context.ok then
      callback(context)
      return
    end
    local entries = api.entries({
      session = context.value.session.id,
      storage_root = context.value.root,
      include_deleted = opts.include_deleted == true,
    })
    if not entries.ok then
      callback(entries)
      return
    end
    local candidates = {}
    local path = vim.api.nvim_buf_get_name(0)
    local relative = path ~= "" and overlay_path(context.value.repository.root, path) or nil
    local line = vim.api.nvim_win_get_cursor(0)[1]
    for _, entry in ipairs(entries.value.entries) do
      if opts.id ~= nil then
        if entry.id == opts.id then
          candidates[#candidates + 1] = entry
        end
      elseif entry.path == relative
        and entry.start_line ~= nil
        and line >= entry.start_line
        and line <= (entry.end_line or entry.start_line)
      then
        candidates[#candidates + 1] = entry
      end
    end
    if #candidates == 0 then
      callback(contracts.err("not_found", "no conversation at the cursor", { path = relative, line = line }))
      return
    end
    thread_view.select(candidates, function(entry)
      if entry == nil then
        callback(contracts.ok({ cancelled = true }))
        return
      end
      local handlers = thread_handlers(context.value, entry, opts)
      local opened = thread_view.open(entry, { handlers = handlers })
      callback(opened)
    end)
  end)
end

function M.reply(opts, callback)
  opts = opts or {}
  return with_context(opts, function(context)
    if not context.ok then
      callback(context)
      return
    end
    if opts.body == nil then
      callback(contracts.err("invalid_request", "reply requires --body for headless integration"))
      return
    end
    api.reply(request(context.value.session, context.value.root, opts, {
      thread_id = opts.id or opts.thread_id,
      body = opts.body,
    }), callback)
  end)
end

local function resolution(opts, callback, action)
  opts = opts or {}
  return with_context(opts, function(context)
    if not context.ok then
      callback(context)
      return
    end
    api[action](request(context.value.session, context.value.root, opts, {
      thread_id = opts.id or opts.thread_id,
      resolution = action == "resolve" and "resolved" or "open",
    }), callback)
  end)
end

function M.resolve(opts, callback)
  return resolution(opts, callback, "resolve")
end

function M.reopen(opts, callback)
  return resolution(opts, callback, "reopen")
end

function M.delete(opts, callback)
  opts = opts or {}
  return with_context(opts, function(context)
    if not context.ok then
      callback(context)
      return
    end
    api.delete(request(context.value.session, context.value.root, opts, {
      id = opts.id,
    }), callback)
  end)
end

function M.undo(opts, callback)
  opts = opts or {}
  return with_context(opts, function(context)
    if not context.ok then
      callback(context)
      return
    end
    api.undo(request(context.value.session, context.value.root, opts), callback)
  end)
end

function M.refresh(opts, callback)
  opts = opts or {}
  return with_context(opts, function(context)
    if not context.ok then
      callback(context)
      return
    end
    overlay.refresh({
      repository = context.value.repository,
      session_id = context.value.session.id,
    }, callback)
  end)
end

function M.open_explorer(opts, callback)
  opts = opts or {}
  return with_context(opts, function(context)
    if not context.ok then
      callback(context)
      return
    end
    local result = explorer.open_explorer({
      session = context.value.session.id,
      storage_root = context.value.root,
      changed_files = opts.changed_files or {},
    })
    callback(result)
  end)
end

local function selection_descriptor(context, selection)
  local path = selection.path
  local revision = nil
  for _, candidate in ipairs(context.session.revisions or {}) do
    if candidate.id == context.session.current_revision_id then
      revision = candidate
      break
    end
  end
  local content_source = context.session.comparison.content_source
  if content_source == "pr" and revision ~= nil then
    for _, file in ipairs(revision.files or {}) do
      if file.path == path and file.snapshot_id ~= nil then
        local object = store.read_object({ storage_root = context.root }, file.snapshot_id)
        if object.ok then
          local descriptor = snapshot.from_bytes(object.value, {
            source = "worktree",
            path = path,
            availability = "saved",
          })
          if descriptor.ok then
            return descriptor.value
          end
        end
      end
    end
  end
  local saved = snapshot.read_file(context.repository.root .. "/" .. path, {
    source = "worktree",
    path = path,
  })
  if saved.ok then
    return saved.value
  end
  return nil
end

function M.comment_selection(opts, selection, callback)
  opts = opts or {}
  return with_context(opts, function(context)
    if not context.ok then
      callback(context)
      return
    end
    local descriptor = selection_descriptor(context.value, selection)
    if descriptor == nil then
      callback(contracts.err("invalid_request", "selected file content is unavailable", {
        path = selection.path,
      }))
      return
    end
    local lines = snapshot.lines(descriptor.bytes)
    local selected = {}
    for line = selection.start_line, selection.end_line do
      if lines[line] == nil then
        callback(contracts.err("invalid_range", "selection exceeds file content", { line = line }))
        return
      end
      selected[#selected + 1] = lines[line]
    end
    local revision_id = context.value.session.current_revision_id
    local anchor = {
      scope = selection.scope or (selection.start_line == selection.end_line and "line" or "range"),
      side = selection.side or "content",
      original = {
        revision_id = revision_id,
        path = selection.path,
        source = "worktree",
        snapshot_id = descriptor.id,
        start_line = selection.start_line,
        end_line = selection.end_line,
        selected_lines = selected,
        context_before = {},
        context_after = {},
        availability = "saved",
      },
      current = {
        revision_id = revision_id,
        path = selection.path,
        snapshot_id = descriptor.id,
        state = "exact",
        start_line = selection.start_line,
        end_line = selection.end_line,
        availability = "saved",
      },
    }
    composer.open({
      title = ("Comment on %s:%d"):format(selection.path, selection.start_line),
      body = "",
      on_submit = function(body, done)
        api.add_thread(request(context.value.session, context.value.root, opts, {
          anchor = vim.deepcopy(anchor),
          body = body,
          snapshots = { [descriptor.id] = descriptor.bytes },
        }), function(result)
          if result.ok then
            render_presentation(context.value)
          end
          done(result)
        end)
      end,
    })
    callback(contracts.ok({ pending = true }))
  end)
end

function M.open_diff(opts, callback)
  opts = opts or {}
  return with_context(opts, function(context)
    if not context.ok then
      callback(context)
      return
    end
    local document = context.value.session
    local comparison = document.comparison
    git.compare({
      repository = context.value.repository,
      content_source = comparison.content_source,
      head = document.source.kind == "commit" and document.source.oid or nil,
      base = comparison.base_ref,
      policy = comparison.policy,
    }, function(result)
      if not result.ok then
        callback(result)
        return
      end
      local on_comment = opts.on_comment
      if on_comment == nil then
        on_comment = function(selection)
          M.comment_selection({ cwd = context.value.repository.root, session_id = document.id }, selection, notify_result)
        end
      end
      callback(diff_ui.open(result.value, {
        session_id = document.id,
        revision_id = document.current_revision_id,
        on_comment = on_comment,
      }))
    end)
  end)
end

function M.reanchor(opts, callback)
  opts = opts or {}
  return with_context(opts, function(context)
    if not context.ok then
      callback(context)
      return
    end
    local built = build_anchor(context.value, opts)
    if not built.ok then
      callback(built)
      return
    end
    api.reanchor(request(context.value.session, context.value.root, opts, {
      thread_id = opts.id,
      selection = built.value.original,
      snapshots = built.objects,
    }), callback)
  end)
end

function M.toggle_reviewed(opts, callback)
  opts = opts or {}
  return with_context(opts, function(context)
    if not context.ok then
      callback(context)
      return
    end
    local path = opts.path
    if path == nil then
      local current = vim.api.nvim_buf_get_name(0)
      if current == "" then
        callback(contracts.err("invalid_request", "reviewed requires a file buffer or --path"))
        return
      end
      path = overlay_path(context.value.repository.root, current)
    end
    api.set_reviewed(request(context.value.session, context.value.root, opts, {
      path = path,
      entry = opts.entry,
    }), callback)
  end)
end

function M.suggest(opts, callback)
  opts = opts or {}
  return with_context(opts, function(context)
    if not context.ok then
      callback(context)
      return
    end
    local buffer = vim.api.nvim_get_current_buf()
    local path = vim.api.nvim_buf_get_name(buffer)
    if path == "" then
      callback(contracts.err("invalid_request", "suggest requires a file buffer"))
      return
    end
    local relative = overlay_path(context.value.repository.root, path)
    local range = opts.range
    if range == nil then
      local line = vim.api.nvim_win_get_cursor(0)[1]
      range = { start_line = line, end_line = line }
    end
    local replacement = opts.replacement_lines
    if replacement == nil and opts.body ~= nil then
      replacement = vim.split(opts.body, "\n", { plain = true })
    end
    local function submit(lines, done)
      local payload = require("review.suggestion").capture({
        root = editable_root(context.value, buffer),
        path = relative,
        start_line = range.start_line,
        end_line = range.end_line,
        replacement_lines = lines,
        buffer = vim.bo[buffer].modified and buffer or nil,
      })
      if not payload.ok then
        done(payload)
        return
      end
      local built = build_anchor(context.value, {
        range = range,
        file = false,
        source_buf = buffer,
        source_path = path,
      })
      if not built.ok then
        done(built)
        return
      end
      local snapshots = {}
      for id, bytes in pairs(built.objects or {}) do
        snapshots[id] = bytes
      end
      if payload.value.snapshot ~= nil then
        snapshots[payload.value.snapshot.id] = payload.value.snapshot.bytes
      end
      api.add_thread(request(context.value.session, context.value.root, opts, {
        anchor = built.value,
        body = opts.comment_body or "Suggested replacement.",
        snapshots = snapshots,
        suggestion = {
          original_snapshot_id = payload.value.original_snapshot_id,
          start_line = payload.value.start_line,
          end_line = payload.value.end_line,
          original_lines = payload.value.original_lines,
          original_hash = payload.value.original_hash,
          replacement_lines = payload.value.replacement_lines,
        },
      }), done)
    end
    if replacement ~= nil then
      submit(replacement, callback)
      return
    end
    composer.open({
      title = "Suggestion replacement",
      context = vim.api.nvim_buf_get_lines(buffer, range.start_line - 1, range.end_line, false),
      body = "",
      on_submit = function(body, done)
      submit(vim.split(body, "\n", { plain = true }), done)
    end,
    })
    callback(contracts.ok({ pending = true }))
  end)
end

function M.apply_suggestion(opts, callback)
  opts = opts or {}
  return with_context(opts, function(context)
    if not context.ok then
      callback(context)
      return
    end
    local buffer = vim.api.nvim_get_current_buf()
    api.apply_suggestion(request(context.value.session, context.value.root, opts, {
      thread_id = opts.id,
      comment_id = opts.comment_id,
      bufnr = buffer,
      root = editable_root(context.value, buffer),
    }), callback)
  end)
end

function M.export_feedback(opts, callback)
  opts = opts or {}
  if opts.bundle then
    return with_context(opts, function(context)
      if not context.ok then
        callback(context)
        return
      end
      callback(require("review.export.bundle").write({
        session = context.value.session.id,
        storage_root = context.value.root,
        repository = context.value.repository,
        out = opts.out,
      }))
    end)
  end
  return with_context(opts, function(context)
    if not context.ok then
      callback(context)
      return
    end
    local result = api.export({
      session = context.value.session.id,
      storage_root = context.value.root,
      out = opts.out,
      format = opts.format,
      resolution = opts.resolution,
      include_resolved = opts.include_resolved,
      include_deleted = opts.include_deleted,
      path = opts.path,
      anchor_state = opts.anchor_state,
      disposition = opts.disposition,
    })
    callback(result)
  end)
end

function M.clear_maintenance(opts, callback)
  opts = opts or {}
  return with_context(opts, function(context)
    if not context.ok then
      callback(context)
      return
    end
    require("review.maintenance").clear({
      storage_root = context.value.root,
      repository = context.value.repository,
      session_id = opts.session_id or context.value.session.id,
      scope = opts.scope,
      dry_run = opts.dry_run == true,
    }, callback)
  end)
end

function M.gc_maintenance(opts, callback)
  opts = opts or {}
  local function run(root)
    require("review.maintenance").gc({
      storage_root = root,
      repository_root = opts.repository_root,
      older_than_days = opts.older_than_days,
      dry_run = opts.dry_run == true,
    }, callback)
  end
  if opts.storage_root ~= nil then
    local root = store.resolve_root({ storage_root = opts.storage_root })
    if not root.ok then
      callback(root)
      return nil
    end
    run(root.value)
    return nil
  end
  return git.discover({ cwd = opts.cwd or vim.fn.getcwd() }, function(found)
    if not found.ok then
      callback(found)
      return
    end
    local root = store.resolve_root({ repository = found.value })
    if not root.ok then
      callback(root)
      return
    end
    opts.repository_root = found.value.root
    run(root.value)
  end)
end

render_presentation = function(context, bufnr)
  local entries = api.entries({
    session = context.session.id,
    storage_root = context.root,
    include_deleted = false,
  })
  if not entries.ok then
    return entries
  end
  bufnr = bufnr or vim.api.nvim_get_current_buf()
  if not vim.api.nvim_buf_is_valid(bufnr) then
    return contracts.ok({ rendered = nil })
  end
  local path = vim.api.nvim_buf_get_name(bufnr)
  local relative = path ~= "" and overlay_path(context.repository.root, path) or nil
  local visible = {}
  for _, entry in ipairs(entries.value.entries) do
    if relative == nil or entry.path == relative then
      visible[#visible + 1] = entry
    end
  end
  require("review.render.extmarks").refresh(bufnr, visible)
  local config = require("review").config()
  local rendered = require("review.render.preview").render(bufnr, visible, {
    max_lines = config.limits.render_lines,
    expanded_ids = {},
  })
  if not rendered.ok then
    return rendered
  end
  return contracts.ok({ render = rendered.value, entries = #visible })
end

function M.refresh_presentation(opts, callback)
  opts = opts or {}
  return with_context(opts, function(context)
    if not context.ok then
      callback(context)
      return
    end
    callback(render_presentation(context.value))
  end)
end

function M.toggle_presentation(opts, callback)
  opts = opts or {}
  local preview = require("review.render.preview")
  local name = opts.name or opts.toggle
  if name == nil then
    callback(contracts.err("invalid_request", "toggle requires signs, preview, or resolved"))
    return nil
  end
  local changed = preview.toggle(name, opts.value)
  if not changed.ok then
    callback(changed)
    return nil
  end
  return with_context(opts, function(context)
    if not context.ok then
      callback(context)
      return
    end
    local rendered = render_presentation(context.value)
    callback(contracts.ok({
      presentation = changed.value,
      render = rendered.ok and rendered.value.render or nil,
      error = rendered.ok and nil or rendered.error,
    }))
  end)
end

function M.enable_session(opts, callback)
  opts = opts or {}
  return with_context(opts, function(context)
    if not context.ok then
      callback(context)
      return
    end
    local activated = lifecycle.activate({
      session_id = context.value.session.id,
      storage_root = context.value.root,
    })
    if not activated.ok then
      callback(activated)
      return
    end
    render_presentation(context.value)
    callback(activated)
  end)
end

function M.sessions_command(opts, callback)
  opts = opts or {}
  return git.discover({ cwd = opts.cwd or vim.fn.getcwd() }, function(found)
    if not found.ok then
      callback(found)
      return
    end
    local repository = found.value
    if opts.id ~= nil then
      return session.select({ repository = repository, session_id = opts.id }, function(selected)
        if not selected.ok then
          callback(selected)
          return
        end
        lifecycle.activate({ repository = repository })
        callback(selected)
      end)
    end
    callback(session.list({ repository = repository }))
  end)
end

function M.target_session(opts, callback)
  opts = opts or {}
  return with_context(opts, function(context)
    if not context.ok then
      callback(context)
      return
    end
    session.target({
      repository = context.value.repository,
      session_id = context.value.session.id,
      base = opts.base,
      policy = opts.policy,
    }, callback)
  end)
end

function M.threads_command(opts, callback)
  opts = opts or {}
  return with_context(opts, function(context)
    if not context.ok then
      callback(context)
      return
    end
    local filters = {}
    local filter = opts.filter
    if filter == "drafts" then
      filters.draft_only = true
    elseif filter == "resolved" then
      filters.resolution = "resolved"
    elseif filter == "open" or filter == nil then
      filters.resolution = "open"
    elseif filter == "uncertain" then
      filters.anchor_state = "ambiguous"
    end
    local entries = api.entries({
      session = context.value.session.id,
      storage_root = context.value.root,
    })
    if not entries.ok then
      callback(entries)
      return
    end
    local filtered = explorer.filter(entries.value.entries, filters)
    if #filtered == 0 then
      callback(contracts.ok({ count = 0, cancelled = true }))
      return
    end
    local items = pickers.items(filtered)
    for _, item in ipairs(items) do
      local entry = item.entry
      local body = ""
      for _, comment in ipairs(entry.comments or {}) do
        if not comment.deleted and (comment.body or "") ~= "" then
          local author = comment.author and comment.author.name or "comment"
          body = author .. ": " .. (vim.split(comment.body, "\n", { plain = true })[1] or "")
          break
        end
      end
      local location = entry.path
      if entry.start_line ~= nil then
        location = location .. ":" .. entry.start_line
      end
      item.text = body ~= "" and (location .. "  " .. body) or location
    end
    pickers.select(items, {
      prompt = "Review comments",
      format_item = function(item)
        return item.text
      end,
    }, function(item)
      if item == nil then
        callback(contracts.ok({ count = #filtered, cancelled = true }))
        return
      end
      callback(thread_view.open(item.entry, {
        handlers = thread_handlers(context.value, item.entry, opts),
      }))
    end)
    return nil
  end)
end

function M.open_hunks(opts, callback)
  opts = opts or {}
  return M.open_diff(opts, function(result)
    if not result.ok then
      callback(result)
      return
    end
    local moved = require("review.ui.diff").next_hunk(result.value.bufnr)
    callback(contracts.ok({ bufnr = result.value.bufnr, hunk = moved.value }))
  end)
end

function M.navigate(opts, callback)
  opts = opts or {}
  local direction = opts.direction or 1
  return with_context(opts, function(context)
    if not context.ok then
      callback(context)
      return
    end
    local entries = api.entries({
      session = context.value.session.id,
      storage_root = context.value.root,
      resolution = "open",
    })
    if not entries.ok then
      callback(entries)
      return
    end
    local current = vim.api.nvim_buf_get_name(0)
    local relative = current ~= "" and overlay_path(context.value.repository.root, current) or nil
    local line = vim.api.nvim_win_get_cursor(0)[1]
    local list = entries.value.entries
    if #list == 0 then
      callback(contracts.ok({ cancelled = true }))
      return
    end
    local index = nil
    if relative ~= nil then
      for position, entry in ipairs(list) do
        if entry.path == relative
          and entry.start_line ~= nil
          and (direction > 0 and entry.start_line > line or direction < 0 and entry.start_line < line)
        then
          index = position
          break
        end
      end
    end
    if index == nil then
      index = direction > 0 and 1 or #list
    end
    local target = list[index]
    local absolute = context.value.repository.root .. "/" .. target.path
    if vim.api.nvim_buf_get_name(0) ~= absolute then
      vim.cmd.edit(vim.fn.fnameescape(absolute))
    end
    if target.start_line ~= nil then
      pcall(vim.api.nvim_win_set_cursor, 0, { target.start_line, 0 })
    end
    callback(contracts.ok({
      entry_id = target.id,
      path = target.path,
      line = target.start_line,
    }))
  end)
end

function M.health_report(opts, callback)
  opts = opts or {}
  require("review.health").health({
    cwd = opts.cwd or vim.fn.getcwd(),
    storage_root = opts.storage_root,
  }, callback)
end

function M.migrate_session(opts, callback)
  opts = opts or {}
  return with_context(opts, function(context)
    if not context.ok then
      callback(context)
      return
    end
    store.migrate_session({
      storage_root = context.value.root,
      session_id = opts.session_id or context.value.session.id,
    }, callback)
  end)
end

function M.restore_bundle(opts, callback)
  opts = opts or {}
  if opts.bundle_path == nil and opts.bundle == nil then
    callback(contracts.err("invalid_request", "restore requires a bundle path"))
    return nil
  end
  local function restore(repository)
    require("review.export.bundle").restore({
      path = opts.bundle_path,
      bundle = type(opts.bundle) == "table" and opts.bundle or nil,
      repository = repository,
      storage_root = opts.storage_root,
      session_id = opts.session_id,
      merge = opts.merge == true,
    }, callback)
  end
  if opts.repository ~= nil then
    restore(opts.repository)
    return nil
  end
  return git.discover({ cwd = opts.cwd or vim.fn.getcwd() }, function(found)
    if not found.ok then
      callback(found)
      return
    end
    restore(found.value)
  end)
end

local function async_handler(function_name)
  return {
    run = function(parsed)
      local opts = {
        new = parsed.flags.new,
        name = parsed.flags.name,
        source = parsed.flags.commit and "commit" or "local",
        head = parsed.flags.commit,
        content_source = parsed.flags.source,
        base = parsed.flags.base,
        session_id = parsed.flags.session,
        resume = parsed.flags.resume,
        rebind = parsed.flags.rebind,
        id = parsed.flags.id,
        type = parsed.flags.type,
        body = parsed.flags.body,
        file = parsed.flags.file,
        range = parsed.range,
        out = parsed.flags.out,
        format = parsed.flags.json and "json" or (parsed.flags.md and "markdown" or nil),
        bundle = parsed.flags.bundle == true,
        cwd = vim.fn.getcwd(),
      }
      M[function_name](opts, notify_result)
      return contracts.ok({ pending = true })
    end,
  }
end

function M.register_commands()
  commands.register("start", async_handler("start"))
  commands.register("comment", async_handler("comment"))
  commands.register("thread", async_handler("open_thread"))
  commands.register("reply", async_handler("reply"))
  commands.register("resolve", async_handler("resolve"))
  commands.register("reopen", async_handler("reopen"))
  commands.register("delete", async_handler("delete"))
  commands.register("undo", async_handler("undo"))
  commands.register("refresh", async_handler("refresh"))
  commands.register("explorer", async_handler("open_explorer"))
  commands.register("files", async_handler("open_explorer"))
  commands.register("diff", async_handler("open_diff"))
  commands.register("reanchor", async_handler("reanchor"))
  commands.register("reviewed", async_handler("toggle_reviewed"))
  commands.register("export", async_handler("export_feedback"))
  commands.register("suggest", async_handler("suggest"))
  commands.register("apply", async_handler("apply_suggestion"))
  commands.register("enable", async_handler("enable_session"))
  commands.register("sessions", {
    run = function(parsed)
      M.sessions_command({
        cwd = vim.fn.getcwd(),
        id = parsed.positionals[1] or parsed.flags.session,
      }, notify_result)
      return contracts.ok({ pending = true })
    end,
  })
  commands.register("target", {
    run = function(parsed)
      M.target_session({
        cwd = vim.fn.getcwd(),
        session_id = parsed.flags.session,
        base = parsed.positionals[1] or parsed.flags.base,
        policy = parsed.flags["merge-base"] and "merge-base" or "direct",
      }, notify_result)
      return contracts.ok({ pending = true })
    end,
  })
  local threads_handler = {
    run = function(parsed)
      M.threads_command({
        cwd = vim.fn.getcwd(),
        session_id = parsed.flags.session,
        filter = parsed.flags.filter,
      }, notify_result)
      return contracts.ok({ pending = true })
    end,
  }
  commands.register("threads", threads_handler)
  commands.register("find", threads_handler)
  commands.register("hunks", {
    run = function(parsed)
      M.open_hunks({ cwd = vim.fn.getcwd(), session_id = parsed.flags.session }, notify_result)
      return contracts.ok({ pending = true })
    end,
  })
  commands.register("next", {
    run = function(parsed)
      M.navigate({ cwd = vim.fn.getcwd(), session_id = parsed.flags.session, direction = 1 }, notify_result)
      return contracts.ok({ pending = true })
    end,
  })
  commands.register("prev", {
    run = function(parsed)
      M.navigate({ cwd = vim.fn.getcwd(), session_id = parsed.flags.session, direction = -1 }, notify_result)
      return contracts.ok({ pending = true })
    end,
  })
  commands.register("clear", {
    run = function(parsed)
      M.clear_maintenance({
        cwd = vim.fn.getcwd(),
        session_id = parsed.flags.session,
        scope = parsed.positionals[1] or parsed.flags.scope,
        dry_run = parsed.flags["dry-run"] == true,
      }, notify_result)
      return contracts.ok({ pending = true })
    end,
  })
  commands.register("gc", {
    run = function(parsed)
      M.gc_maintenance({
        cwd = vim.fn.getcwd(),
        older_than_days = tonumber(parsed.flags["older-than"]),
        dry_run = parsed.flags["dry-run"] == true,
      }, notify_result)
      return contracts.ok({ pending = true })
    end,
  })
  commands.register("health", {
    run = function(parsed)
      M.health_report({
        cwd = vim.fn.getcwd(),
        storage_root = parsed.flags["storage-root"],
      }, function(result)
        if result.ok then
          vim.notify("efiew: health ok", vim.log.levels.INFO)
        else
          notify_result(result)
        end
      end)
      return contracts.ok({ pending = true })
    end,
  })
  commands.register("migrate", {
    run = function(parsed)
      M.migrate_session({
        cwd = vim.fn.getcwd(),
        session_id = parsed.flags.session,
        storage_root = parsed.flags["storage-root"],
      }, notify_result)
      return contracts.ok({ pending = true })
    end,
  })
  commands.register("toggle", {
    run = function(parsed)
      local name = parsed.positionals[1]
      if name == nil then
        if parsed.flags.signs then
          name = "signs"
        elseif parsed.flags.preview then
          name = "preview"
        elseif parsed.flags.resolved then
          name = "resolved"
        end
      end
      M.toggle_presentation({
        cwd = vim.fn.getcwd(),
        session_id = parsed.flags.session,
        name = name,
        value = parsed.flags.value,
      }, notify_result)
      return contracts.ok({ pending = true })
    end,
  })
  commands.register("restore", {
    run = function(parsed)
      M.restore_bundle({
        cwd = vim.fn.getcwd(),
        bundle_path = parsed.positionals[1] or parsed.flags.bundle_path,
        storage_root = parsed.flags["storage-root"],
        session_id = parsed.flags.session,
        merge = parsed.flags.merge == true,
      }, notify_result)
      return contracts.ok({ pending = true })
    end,
  })
end

return M
