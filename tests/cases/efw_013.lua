-- EFW-013 coverage: complete local command-backed review loop and M1 gate.

local api = require("review.api")
local commands = require("review.commands")
local explorer = require("review.ui.explorer")
local lifecycle = require("review.lifecycle")
local local_review = require("review.local")
local session = require("review.session")
local store = require("review.store")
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

local function call(ctx, fn, opts)
  return ctx.await(function(done)
    return fn(opts, done)
  end, 40000)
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
    name = "one start action drives comment, reply, thread, resolve, refresh, explorer, diff, delete, and undo",
    tags = { "EFW-013", "M1" },
    run = function(ctx)
      with_cleanup(function(defer)
        local repo = repo_fixture.init("efw013-local")
        defer(repo.cleanup)
        repo.write("a.txt", { "one", "two", "three", "four" })
        repo.git({ "add", "--", "." })
        repo.git({ "commit", "-q", "-m", "fixture" })
        defer(function()
          lifecycle.disable()
        end)

        local started = call(ctx, local_review.start, { cwd = repo.dir })
        ctx.truthy(started.ok, "start: " .. vim.inspect(started.error))
        ctx.eq(lifecycle.status().active, true, "lifecycle active")
        local document = started.value.session
        local panel = started.value.panel
        ctx.truthy(panel and panel.bufnr, "panel opened")
        local panel_lines = vim.api.nvim_buf_get_lines(panel.bufnr, 0, -1, false)
        ctx.truthy(lines_contain(panel_lines, "unresolved: 0"), "panel counts")

        local root = nil
        -- Resolve the binding through the session module for the API requests.
        local discovered = ctx.await(function(done)
          return require("review.git").discover({ cwd = repo.dir }, done)
        end, 15000).value
        root = store.resolve_root({ repository = discovered }).value

        vim.cmd.edit(repo.path("a.txt"))
        vim.api.nvim_win_set_cursor(0, { 2, 0 })
        local commented = call(ctx, local_review.comment, {
          body = "Please explain this line.",
          range = { start_line = 2, end_line = 2 },
          cwd = repo.dir,
        })
        ctx.truthy(commented.ok, "comment: " .. vim.inspect(commented.error))
        ctx.truthy(commented.value.entry, "comment entry")
        local thread_id = commented.value.entry.id

        local replied = call(ctx, local_review.reply, {
          id = thread_id,
          body = "Adds the missing explanation.",
          cwd = repo.dir,
        })
        ctx.truthy(replied.ok, "reply")
        ctx.eq(replied.value.entry.comment_count, 2)

        local picker_items = nil
        local original_select = vim.ui.select
        vim.ui.select = function(items, _, choose)
          picker_items = items
          choose(items[1], 1)
        end
        local picked = call(ctx, local_review.threads_command, { cwd = repo.dir })
        vim.ui.select = original_select
        ctx.truthy(picked.ok, "picker finder: " .. vim.inspect(picked.error))
        ctx.match(picker_items[1].text, "a%.txt:2")
        ctx.match(picker_items[1].text, "reviewer: Please explain this line%.")
        ctx.truthy(require("review.ui.thread").is_thread(picked.value.bufnr), "picker selection opens thread")
        require("review.ui.thread").close(picked.value.bufnr)

        local thread = call(ctx, local_review.open_thread, { id = thread_id, cwd = repo.dir })
        ctx.truthy(thread.ok, "thread view")
        local thread_lines = vim.api.nvim_buf_get_lines(thread.value.bufnr, 0, -1, false)
        ctx.truthy(lines_contain(thread_lines, "Please explain this line."), "original comment visible")
        ctx.truthy(lines_contain(thread_lines, "Adds the missing explanation."), "reply visible")
        require("review.ui.thread").close(thread.value.bufnr)

        local resolved = call(ctx, local_review.resolve, { id = thread_id, cwd = repo.dir })
        ctx.truthy(resolved.ok, "resolve")
        ctx.eq(resolved.value.entry.resolution, "resolved")
        ctx.eq(resolved.value.entry.anchor_state, "exact")

        local refreshed = call(ctx, local_review.refresh, { cwd = repo.dir })
        ctx.truthy(refreshed.ok, "refresh")
        ctx.eq(refreshed.value.session.id, document.id, "same session after refresh")

        local opened = call(ctx, local_review.open_explorer, { cwd = repo.dir })
        ctx.truthy(opened.ok, "explorer")
        local explorer_lines = vim.api.nvim_buf_get_lines(opened.value.bufnr, 0, -1, false)
        ctx.truthy(lines_contain(explorer_lines, "a.txt"), "annotated file grouped")
        explorer.close_explorer(opened.value.bufnr)

        repo.write("a.txt", { "one", "two", "three", "changed" })
        local diff = call(ctx, local_review.open_diff, { cwd = repo.dir })
        ctx.truthy(diff.ok, "diff viewer")
        local diff_lines = vim.api.nvim_buf_get_lines(diff.value.bufnr, 0, -1, false)
        ctx.truthy(lines_contain(diff_lines, "+changed"), "diff rendered")
        require("review.ui.diff").close(diff.value.bufnr)

        local deleted = call(ctx, local_review.delete, { id = thread_id, cwd = repo.dir })
        ctx.truthy(deleted.ok, "delete")
        ctx.eq(deleted.value.entry.deleted, true)
        local undone = call(ctx, local_review.undo, { cwd = repo.dir })
        ctx.truthy(undone.ok, "undo")
        ctx.eq(undone.value.entry.deleted, false)
        ctx.eq(undone.value.entry.resolution, "resolved")

        local reopened = store.read_session({ storage_root = root, session_id = document.id })
        ctx.truthy(reopened.ok, "restart persistence")
        ctx.eq(reopened.value.threads[1].id, thread_id)
        ctx.eq(reopened.value.threads[1].comments[2].body, "Adds the missing explanation.")
        ctx.truthy(reopened.value.revisions[1].id, "immutable revision retained")
        local source_after = vim.fn.readfile(repo.path("a.txt"))
        ctx.eq(source_after[4], "changed", "source edit preserved")

        lifecycle.disable()
        lifecycle.close()
        ctx.eq(lifecycle.status().active, false, "repeated close")
        ctx.truthy(api.entries({ session = document.id, storage_root = root }).ok, "session usable after close")
      end)
    end,
  },

  {
    name = "branch context interruption and command registration never report success for unavailable work",
    tags = { "EFW-013", "M1" },
    run = function(ctx)
      with_cleanup(function(defer)
        local repo = repo_fixture.init("efw013-gate")
        defer(repo.cleanup)
        repo.write("a.txt", { "one", "two" })
        repo.git({ "add", "--", "." })
        repo.git({ "commit", "-q", "-m", "fixture" })
        defer(function()
          lifecycle.disable()
        end)
        local created = call(ctx, local_review.start, { cwd = repo.dir })
        ctx.truthy(created.ok, "start")
        local document = created.value.session
        repo.git({ "checkout", "-q", "-b", "side" })
        local blocked = call(ctx, local_review.start, { cwd = repo.dir })
        ctx.eq(blocked.error.code, "branch_changed")
        ctx.eq(lifecycle.status().session_id, document.id, "active session retained on blocked resume")

        require("review").setup()
        ctx.eq(commands.dispatch("nope").error.code, "unknown_action")
        ctx.eq(commands.parse("start --new --name \"Second review\"").value.flags.name, "Second review")
        ctx.eq(commands.parse("start --commit abc").value.flags.commit, "abc")
      end)
    end,
  },
}
