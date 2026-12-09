-- EFW-009 coverage: native composer, conversation split, selection capture,
-- overlapping-thread choice, and missing-context rendering.

local api = require("review.api")
local composer = require("review.ui.composer")
local contracts = require("review.contracts")
local git = require("review.git")
local lifecycle = require("review.lifecycle")
local local_review = require("review.local")
local session = require("review.session")
local snapshot = require("review.snapshot")
local store = require("review.store")
local thread_view = require("review.ui.thread")
local repo_fixture = require("tests.fixtures.repo")

local function with_cleanup(fn)
  local cleanups = {}
  local function defer(cleanup)
    cleanups[#cleanups + 1] = cleanup
  end

  local ok, err = xpcall(function()
    fn(defer)
  end, debug.traceback)

  for index = #cleanups, 1, -1 do
    pcall(cleanups[index])
  end

  if not ok then
    error(err, 0)
  end
end

local function discover(ctx, cwd)
  return ctx.await(function(done)
    return git.discover({ cwd = cwd }, done)
  end, 15000)
end

local function start(ctx, opts)
  return ctx.await(function(done)
    return session.start(opts, done)
  end, 30000)
end

local function call(ctx, fn, request)
  return ctx.await(function(done)
    return fn(request, done)
  end, 20000)
end

local function request(document, root, request_id, extra)
  local value = {
    session = document.id,
    storage_root = root,
    actor = { name = "reviewer", kind = "human" },
    request_id = request_id,
  }
  for key, entry in pairs(extra or {}) do
    value[key] = entry
  end
  return value
end

local function anchor_for(repo, revision_id, path, start_line, end_line, opts)
  opts = opts or {}
  local lines = vim.fn.readfile(repo.path(path))
  local file = snapshot.read_file(repo.path(path), { source = "worktree", path = path })
  assert(file.ok, vim.inspect(file.error))
  local scope = opts.scope or (start_line == nil and "file" or (start_line == end_line and "line" or "range"))
  local original = {
    revision_id = revision_id,
    path = path,
    source = "worktree",
    snapshot_id = file.value.id,
    start_line = start_line,
    end_line = end_line,
    context_before = {},
    context_after = {},
    availability = opts.availability or "saved",
  }
  local current = {
    revision_id = revision_id,
    path = path,
    snapshot_id = file.value.id,
    state = opts.state or "exact",
    start_line = start_line,
    end_line = end_line,
    availability = opts.availability or "saved",
    reason = opts.reason,
  }
  if scope ~= "file" then
    original.selected_lines = {}
    for line = start_line, end_line do
      original.selected_lines[#original.selected_lines + 1] = lines[line]
    end
  end
  if opts.current_nil then
    current.start_line = nil
    current.end_line = nil
  end
  return { scope = scope, side = "content", original = original, current = current }, original
end

local function new_fixture(ctx, prefix, files)
  local repo = repo_fixture.init(prefix)
  for path, lines in pairs(files) do
    repo.write(path, lines)
  end
  repo.git({ "add", "--", "." })
  repo.git({ "commit", "-q", "-m", "fixture" })
  local repository = discover(ctx, repo.dir).value
  local created = start(ctx, { repository = repository })
  assert(created.ok, vim.inspect(created.error))
  local document = created.value
  local root = store.resolve_root({ repository = repository }).value
  return repo, repository, document, root
end

local function lines_contain(lines, needle)
  for _, line in ipairs(lines) do
    if line:find(needle, 1, true) then
      return true
    end
  end
  return false
end

return {
  {
    name = "composer separates context from body, saves once, and handles modified close choices",
    tags = { "EFW-009", "M1" },
    run = function(ctx)
      with_cleanup(function(defer)
        defer(function()
          lifecycle.disable()
        end)
        local source_buf = vim.api.nvim_create_buf(true, false)
        vim.api.nvim_set_current_buf(source_buf)
        vim.api.nvim_buf_set_lines(source_buf, 0, -1, false, { "source one", "source two" })
        local source_before = vim.api.nvim_buf_get_lines(source_buf, 0, -1, false)

        local submitted = nil
        local opened = composer.open({
          title = "Comment on a.txt:1-2",
          context = { "source one", "source two" },
          body = "initial body",
          on_submit = function(body, done)
            submitted = body
            done(contracts.ok(true))
          end,
        })
        ctx.truthy(opened.ok, "open composer")
        local bufnr = opened.value.bufnr
        local win = opened.value.win
        ctx.truthy(composer.is_composer(bufnr), "composer buffer")
        ctx.eq(composer.body(bufnr), "initial body")
        local lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
        ctx.eq(#lines, 1, "composer contains body only")
        ctx.eq(lines[1], "initial body")
        ctx.falsy(lines_contain(lines, "source one"), "source context is not injected into body")
        local window = vim.api.nvim_win_get_config(win)
        ctx.eq(window.relative, "editor", "composer uses a cursor-anchored floating window")
        ctx.truthy(window.border, "composer has a border")
        ctx.falsy(vim.fn.maparg("q", "i", false, true).buffer, "q not mapped in insert mode")
        ctx.truthy(vim.fn.maparg("q", "n", false, true).buffer, "normal q mapped")
        ctx.neq(vim.api.nvim_get_current_win(), nil)

        composer.set_body(bufnr, "saved body")
        composer.save(bufnr)
        ctx.eq(submitted, "saved body")
        ctx.eq(composer.is_composer(bufnr), false, "composer closes after save")
        ctx.eq(vim.api.nvim_buf_get_lines(source_buf, 0, -1, false), source_before, "source buffer unchanged")

        local discarded = false
        local second = composer.open({
          context = { "source one" },
          body = "",
          on_submit = function(_, done)
            discarded = true
            done(contracts.ok(true))
          end,
        })
        local composer_ns = vim.api.nvim_get_namespaces()["efiew_composer_placeholder"]
        local placeholder = vim.api.nvim_buf_get_extmarks(
          second.value.bufnr,
          composer_ns,
          0,
          -1,
          { details = true }
        )
        ctx.eq(#placeholder, 1, "empty composer shows a ghost placeholder")
        ctx.match(placeholder[1][4].virt_text[1][1], "Write a comment")
        composer.set_body(second.value.bufnr, "discard me")
        local original_select = vim.ui.select
        defer(function()
          vim.ui.select = original_select
        end)
        vim.ui.select = function(_, _, callback)
          callback("Discard")
        end
        composer.close(second.value.bufnr)
        ctx.eq(composer.is_composer(second.value.bufnr), false)
        ctx.eq(discarded, false, "discard does not submit")

        local cancelled = composer.open({
          context = { "source one" },
          body = "",
          on_submit = function(_, done)
            done(contracts.ok(true))
          end,
        })
        composer.set_body(cancelled.value.bufnr, "cancel me")
        vim.ui.select = function(_, _, callback)
          callback("Cancel")
        end
        composer.close(cancelled.value.bufnr)
        ctx.eq(composer.is_composer(cancelled.value.bufnr), true, "cancel keeps composer")
        composer.discard(cancelled.value.bufnr)

        local saved_choice = composer.open({
          context = { "source one" },
          body = "",
          on_submit = function(_, done)
            discarded = true
            done(contracts.ok(true))
          end,
        })
        composer.set_body(saved_choice.value.bufnr, "save choice")
        vim.ui.select = function(_, _, callback)
          callback("Save")
        end
        composer.close(saved_choice.value.bufnr)
        ctx.eq(composer.is_composer(saved_choice.value.bufnr), false, "save choice closes")
      end)
    end,
  },

  {
    name = "selected range and file comments create exactly one durable thread with original evidence",
    tags = { "EFW-009", "M1" },
    run = function(ctx)
      with_cleanup(function(defer)
        local repo, _, document, root = new_fixture(ctx, "efw009-comments", {
          ["a.txt"] = { "one", "two", "three", "four" },
        })
        defer(repo.cleanup)
        defer(function()
          lifecycle.disable()
        end)

        vim.cmd.edit(repo.path("a.txt"))
        local source_buf = vim.api.nvim_get_current_buf()
        local source_before = vim.api.nvim_buf_get_lines(source_buf, 0, -1, false)
        vim.api.nvim_win_set_cursor(0, { 2, 0 })
        vim.cmd("normal! Vj")

        local anchor, original = anchor_for(repo, document.current_revision_id, "a.txt", 2, 3)
        local opened = composer.open({
          title = "Comment on a.txt:2-3",
          context = { "one", "two", "three" },
          body = "",
          split = false,
          on_submit = function(body, done)
            api.add_thread(request(document, root, "ui-comment-1", {
              anchor = anchor,
              body = body,
              type = "issue",
            }), done)
          end,
        })
        ctx.truthy(opened.ok, "range composer")
        composer.set_body(opened.value.bufnr, "Please restructure this range.")
        composer.save(opened.value.bufnr)
        ctx.truthy(
          vim.wait(20000, function()
            return not composer.is_composer(opened.value.bufnr)
          end, 10),
          "composer completes range comment"
        )

        local entries = api.entries({ session = document.id, storage_root = root })
        ctx.eq(entries.value.count, 1)
        local entry = entries.value.entries[1]
        ctx.eq(entry.path, "a.txt")
        ctx.eq(entry.start_line, 2)
        ctx.eq(entry.end_line, 3)
        ctx.eq(entry.comments[1].body, "Please restructure this range.")
        ctx.truthy(vim.deep_equal(entry.original, original), "range original evidence")

        local file_anchor = anchor_for(repo, document.current_revision_id, "a.txt", nil, nil, {
          scope = "file",
        })
        local file_open = composer.open({
          title = "File comment",
          context = { "one", "two", "three", "four" },
          body = "",
          split = false,
          on_submit = function(body, done)
            api.add_thread(request(document, root, "ui-comment-2", {
              anchor = file_anchor,
              body = body,
              type = "note",
            }), done)
          end,
        })
        composer.set_body(file_open.value.bufnr, "Whole-file note.")
        composer.save(file_open.value.bufnr)
        ctx.truthy(
          vim.wait(20000, function()
            return not composer.is_composer(file_open.value.bufnr)
          end, 10)
        )
        local all = api.entries({ session = document.id, storage_root = root })
        ctx.eq(all.value.count, 2)
        local file_entry = nil
        for _, candidate in ipairs(all.value.entries) do
          if candidate.scope == "file" then
            file_entry = candidate
          end
        end
        ctx.truthy(file_entry, "file entry")
        ctx.eq(file_entry.start_line, nil)
        ctx.eq(file_entry.end_line, nil)

        local reopened = store.read_session({ storage_root = root, session_id = document.id })
        ctx.truthy(reopened.ok, "reopen")
        ctx.eq(#reopened.value.threads, 2)
        ctx.eq(vim.api.nvim_buf_get_lines(source_buf, 0, -1, false), source_before, "source bytes unchanged")
      end)
    end,
  },

  {
    name = "conversation split refreshes replies and resolution, renders missing anchors, and never auto-picks overlaps",
    tags = { "EFW-009", "M1" },
    run = function(ctx)
      with_cleanup(function(defer)
        local repo, _, document, root = new_fixture(ctx, "efw009-thread", {
          ["a.txt"] = { "one", "two", "three", "four", "five" },
        })
        defer(repo.cleanup)
        defer(function()
          lifecycle.disable()
        end)

        local anchor, original = anchor_for(repo, document.current_revision_id, "a.txt", 2, 3)
        local created = call(ctx, api.add_thread, request(document, root, "ui-thread-add", {
          anchor = anchor,
          body = "Original feedback.",
        }))
        ctx.truthy(created.ok, "thread")
        local entry = created.value.entry
        local thread_id = entry.id

        local reply_bodies = {}
        local handlers = {
          reply = function(current, body, done)
            reply_bodies[#reply_bodies + 1] = body
            return api.reply(request(document, root, "ui-thread-reply-" .. #reply_bodies, {
              thread_id = current.id,
              body = body,
            }), done)
          end,
          resolve = function(current, done)
            return api.resolve(request(document, root, "ui-thread-resolve", {
              thread_id = current.id,
            }), done)
          end,
        }

        local opened = thread_view.open(entry, { handlers = handlers })
        ctx.truthy(opened.ok, "open thread")
        local bufnr = opened.value.bufnr
        ctx.truthy(thread_view.is_thread(bufnr), "thread buffer")
        local initial_lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
        ctx.truthy(lines_contain(initial_lines, "Original feedback."), "comment rendered")
        ctx.truthy(lines_contain(initial_lines, "two"), "original lines rendered")

        thread_view.reply(bufnr)
        local composer_buf = vim.api.nvim_get_current_buf()
        ctx.truthy(composer.is_composer(composer_buf), "reply composer")
        composer.set_body(composer_buf, "Reply through the split.")
        composer.save(composer_buf)
        ctx.truthy(
          vim.wait(20000, function()
            return not composer.is_composer(composer_buf)
          end, 10)
        )
        local reply_lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
        ctx.truthy(lines_contain(reply_lines, "Reply through the split."), "reply refreshed in split")
        ctx.eq(reply_bodies[1], "Reply through the split.")

        thread_view.resolve(bufnr)
        ctx.truthy(
          vim.wait(20000, function()
            return lines_contain(vim.api.nvim_buf_get_lines(bufnr, 0, -1, false), "[resolved]")
          end, 10),
          "resolution refreshed"
        )

        local ambiguous_anchor = anchor_for(repo, document.current_revision_id, "a.txt", 3, 4, {
          state = "ambiguous",
          current_nil = true,
          reason = "two possible locations",
        })
        local ambiguous = call(ctx, api.add_thread, request(document, root, "ui-thread-ambiguous", {
          anchor = ambiguous_anchor,
          body = "Ambiguous feedback.",
        }))
        ctx.truthy(ambiguous.ok, "ambiguous thread")
        local ambiguous_lines = thread_view.render_lines(ambiguous.value.entry)
        ctx.truthy(lines_contain(ambiguous_lines, "Ambiguous feedback."), "ambiguous comment rendered")
        ctx.truthy(lines_contain(ambiguous_lines, "three"), "ambiguous original evidence readable")
        ctx.truthy(lines_contain(ambiguous_lines, "no canonical location"), "ambiguous current state")
        local ambiguous_view = thread_view.open(ambiguous.value.entry, { handlers = {} })
        ctx.truthy(ambiguous_view.ok, "ambiguous view")
        thread_view.close(ambiguous_view.value.bufnr)

        local second_anchor = anchor_for(repo, document.current_revision_id, "a.txt", 2, 3)
        local second = call(ctx, api.add_thread, request(document, root, "ui-thread-overlap", {
          anchor = second_anchor,
          body = "Overlap two.",
        }))
        ctx.truthy(second.ok, "overlap")
        local first_entry = api.thread({ session = document.id, storage_root = root, id = thread_id }).value
        local second_entry = second.value.entry

        local original_select = vim.ui.select
        defer(function()
          vim.ui.select = original_select
        end)
        local selected = nil
        vim.ui.select = function(items, _, callback)
          callback(items[2], 2)
        end
        thread_view.select({ first_entry, second_entry }, function(choice)
          selected = choice
        end)
        ctx.eq(selected.id, second_entry.id, "chooser selects explicit second thread")

        selected = nil
        vim.ui.select = function(_, _, callback)
          callback(nil, nil)
        end
        thread_view.select({ first_entry, second_entry }, function(choice)
          selected = choice
        end)
        ctx.eq(selected, nil, "chooser cancel selects nothing")

        selected = nil
        thread_view.select({ first_entry }, function(choice)
          selected = choice
        end)
        ctx.eq(selected.id, first_entry.id, "single thread selected directly")
        thread_view.close(bufnr)
      end)
    end,
  },

  {
    name = "native comment command composer submits the string body exactly once",
    tags = { "EFW-009", "M1" },
    run = function(ctx)
      with_cleanup(function(defer)
        local repo, _, document, root = new_fixture(ctx, "efw009-native-comment", {
          ["a.txt"] = { "one", "two", "three" },
        })
        defer(repo.cleanup)
        defer(function()
          lifecycle.disable()
        end)
        vim.cmd.edit(repo.path("a.txt"))
        vim.api.nvim_win_set_cursor(0, { 2, 0 })
        local pending = local_review.comment({
          cwd = repo.dir,
          range = { start_line = 2, end_line = 2 },
        }, function() end)
        ctx.truthy(pending, "comment command starts")
        ctx.wait_for(function()
          return composer.is_composer(vim.api.nvim_get_current_buf())
        end, 5000, "floating composer opens")
        local bufnr = vim.api.nvim_get_current_buf()
        composer.set_body(bufnr, "native comment body")
        composer.save(bufnr)
        ctx.truthy(
          vim.wait(20000, function()
            local entries = api.entries({ session = document.id, storage_root = root })
            return entries.ok and entries.value.count == 1
          end, 10),
          "native comment is persisted"
        )
        local entry = api.entries({ session = document.id, storage_root = root }).value.entries[1]
        ctx.eq(entry.comments[1].body, "native comment body")
        ctx.eq(type(entry.comments[1].body), "string", "body is submitted as a string, not lines")
      end)
    end,
  },
}
