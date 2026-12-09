-- EFW-012 coverage: action panel, explorer queues/filters, stable navigation,
-- picker fallback, sign toggling, and teardown.

local api = require("review.api")
local explorer = require("review.ui.explorer")
local extmarks = require("review.render.extmarks")
local git = require("review.git")
local lifecycle = require("review.lifecycle")
local picker = require("review.pickers.vim_ui")
local session = require("review.session")
local snapshot = require("review.snapshot")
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

local function anchor_for(repo, revision_id, path, start_line, end_line, state)
  local lines = vim.fn.readfile(repo.path(path))
  local file = snapshot.read_file(repo.path(path), { source = "worktree", path = path }).value
  local current = {
    revision_id = revision_id,
    path = path,
    snapshot_id = file.id,
    state = state or "exact",
    start_line = start_line,
    end_line = end_line,
    availability = "saved",
  }
  if state == "ambiguous" or state == "missing" then
    current.start_line = nil
    current.end_line = nil
  end
  return {
    scope = "line",
    side = "content",
    original = {
      revision_id = revision_id,
      path = path,
      source = "worktree",
      snapshot_id = file.id,
      start_line = start_line,
      end_line = end_line,
      selected_lines = { lines[start_line] },
      context_before = {},
      context_after = {},
      availability = "saved",
    },
    current = current,
  }
end

local function synthetic(id, path, line, opts)
  opts = opts or {}
  return {
    id = id,
    kind = "thread",
    type = opts.type or "issue",
    path = path,
    start_line = line,
    end_line = line,
    resolution = opts.resolution or "open",
    disposition = opts.disposition,
    anchor_state = opts.anchor_state or "exact",
    has_draft = opts.has_draft == true,
    deleted = opts.deleted == true,
    display_label = ("%s %s:%d"):format(opts.type or "issue", path, line),
  }
end

local function contains(lines, needle)
  for _, line in ipairs(lines) do
    if line:find(needle, 1, true) then
      return true
    end
  end
  return false
end

return {
  {
    name = "action panel is useful in a clean repository with unchanged-code feedback",
    tags = { "EFW-012", "M1" },
    run = function(ctx)
      with_cleanup(function(defer)
        local repo = repo_fixture.init("efw012-panel")
        defer(repo.cleanup)
        repo.write("a.txt", { "one", "two" })
        repo.git({ "add", "--", "." })
        repo.git({ "commit", "-q", "-m", "clean" })
        local repository = discover(ctx, repo.dir).value
        local created = start(ctx, { repository = repository })
        ctx.truthy(created.ok, "session")
        local root = store.resolve_root({ repository = repository }).value
        local anchor = anchor_for(repo, created.value.current_revision_id, "a.txt", 1, 1)
        local thread = call(ctx, api.add_thread, request(created.value, root, "panel-thread", {
          anchor = anchor,
          body = "Clean-repo feedback.",
        }))
        ctx.truthy(thread.ok, "thread")
        local entries = api.entries({ session = created.value.id, storage_root = root }).value.entries

        local opened = explorer.open_panel({
          session_id = created.value.id,
          session_name = created.value.name,
          context = "main",
          entries = entries,
        })
        ctx.truthy(opened.ok, "panel")
        local lines = vim.api.nvim_buf_get_lines(opened.value.bufnr, 0, -1, false)
        ctx.truthy(contains(lines, "unresolved: 1"), "unresolved count")
        ctx.truthy(contains(lines, "c  comment"), "comment action")
        ctx.truthy(vim.fn.maparg("q", "n", false, true).buffer, "panel close mapping")
        ctx.truthy(vim.fn.maparg("f", "n", false, true).buffer, "panel explorer mapping")
        explorer.close_panel(opened.value.bufnr)
        ctx.truthy(api.entries({ session = created.value.id, storage_root = root }).ok, "session usable after close")
      end)
    end,
  },

  {
    name = "explorer groups queues, filters states, counts overlaps, and keeps stable order",
    tags = { "EFW-012", "M1" },
    run = function(ctx)
      local entries = {
        synthetic("t_a1", "a.txt", 1, { has_draft = true }),
        synthetic("t_a2", "a.txt", 1, { has_draft = true }),
        synthetic("t_b", "b.txt", 2, { resolution = "resolved" }),
        synthetic("t_c", "c.txt", 3, { anchor_state = "ambiguous" }),
        synthetic("t_d", "d.txt", 4, { disposition = "addressed" }),
      }
      local lines, line_map = explorer.render(entries, { changed_files = { "a.txt" } })
      ctx.truthy(contains(lines, "Needs action (3)"), "needs action queue")
      ctx.truthy(contains(lines, "Awaiting verification (1)"), "awaiting queue")
      ctx.truthy(contains(lines, "Uncertain anchors (1)"), "uncertain queue")
      ctx.truthy(contains(lines, "Resolved (1)"), "resolved queue")
      ctx.truthy(contains(lines, "Local drafts (2)"), "drafts queue")
      ctx.truthy(contains(lines, "a.txt  [changed]"), "changed file")
      ctx.truthy(contains(lines, "b.txt  [annotated]"), "annotated file")
      ctx.truthy(contains(lines, "[x2]"), "overlap count")

      local resolved = explorer.filter(entries, { resolution = "resolved" })
      ctx.eq(#resolved, 1)
      ctx.eq(resolved[1].id, "t_b")
      local uncertain = explorer.filter(entries, { anchor_state = "ambiguous" })
      ctx.eq(uncertain[1].id, "t_c")
      ctx.eq(#explorer.filter(entries, { path = "a.txt" }), 2)

      local queued = explorer.queues(entries)
      ctx.eq(#queued.needs_action, 3)
      ctx.eq(#queued.awaiting_verification, 1)
      ctx.eq(#queued.drafts, 2)

      local sorted = explorer.filter(entries, {})
      local ids = {}
      for _, entry in ipairs(sorted) do
        ids[#ids + 1] = entry.id
      end
      ctx.eq(ids, { "t_a1", "t_a2", "t_b", "t_c", "t_d" })

      local selected, index = nil, nil
      local original_select = vim.ui.select
      local ok = pcall(function()
        vim.ui.select = function(items, _, callback)
          callback(items[2], 2)
        end
        picker.select({ "one", "two" }, { prompt = "pick" }, function(choice, choice_index)
          selected = choice
          index = choice_index
        end)
      end)
      vim.ui.select = original_select
      ctx.truthy(ok, "picker select")
      ctx.eq(selected, "two")
      ctx.eq(index, 2)

      local cancelled = false
      vim.ui.select = function(_, _, callback)
        callback(nil, nil)
      end
      picker.select({ "one" }, { prompt = "pick" }, function(choice)
        cancelled = choice == nil
      end)
      vim.ui.select = original_select
      ctx.eq(cancelled, true, "picker cancel")
    end,
  },

  {
    name = "real explorer navigates, refreshes surviving entries, and leaves the session usable",
    tags = { "EFW-012", "M1" },
    run = function(ctx)
      with_cleanup(function(defer)
        local repo = repo_fixture.init("efw012-explorer")
        defer(repo.cleanup)
        for _, name in ipairs({ "a.txt", "b.txt", "c.txt" }) do
          repo.write(name, { name .. " one", name .. " two" })
        end
        repo.git({ "add", "--", "." })
        repo.git({ "commit", "-q", "-m", "fixture" })
        local repository = discover(ctx, repo.dir).value
        local created = start(ctx, { repository = repository })
        local root = store.resolve_root({ repository = repository }).value
        local ids = {}
        for index, path in ipairs({ "a.txt", "b.txt", "c.txt" }) do
          local thread = call(ctx, api.add_thread, request(created.value, root, "explorer-" .. index, {
            anchor = anchor_for(repo, created.value.current_revision_id, path, 1, 1),
            body = "feedback " .. index,
          }))
          ids[#ids + 1] = thread.value.entry.id
        end
        call(ctx, api.resolve, request(created.value, root, "explorer-resolve", {
          thread_id = ids[3],
        }))

        local opened = explorer.open_explorer({
          session = created.value.id,
          storage_root = root,
          changed_files = { "a.txt" },
        })
        ctx.truthy(opened.ok, "explorer")
        local bufnr = opened.value.bufnr
        defer(function()
          explorer.close_explorer(bufnr)
        end)
        local first = explorer.next_entry(bufnr, 1)
        ctx.truthy(first, "first entry")
        ctx.eq(first.id, ids[1], "stable first entry")
        local second = explorer.next_entry(bufnr, 1)
        ctx.eq(second.id, ids[2])
        local previous = explorer.next_entry(bufnr, -1)
        ctx.eq(previous.id, ids[1], "previous navigation")

        call(ctx, api.delete, request(created.value, root, "explorer-delete", {
          id = ids[2],
        }))
        local refreshed = explorer.refresh(bufnr, {
          session = created.value.id,
          storage_root = root,
          changed_files = { "a.txt" },
        })
        ctx.truthy(refreshed.ok, "refresh")
        local lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
        ctx.truthy(contains(lines, ids[1]), "selected entry survives")
        ctx.falsy(contains(lines, ids[2]), "deleted entry removed")
        explorer.close_explorer(bufnr)
        ctx.truthy(api.entries({ session = created.value.id, storage_root = root }).ok, "session usable")
      end)
    end,
  },

  {
    name = "signs are configurable ASCII projections and teardown preserves code",
    tags = { "EFW-012", "M1" },
    run = function(ctx)
      with_cleanup(function(defer)
        local repo = repo_fixture.init("efw012-signs")
        defer(repo.cleanup)
        repo.write("a.txt", { "one", "two" })
        repo.git({ "add", "--", "." })
        repo.git({ "commit", "-q", "-m", "signs" })
        local repository = discover(ctx, repo.dir).value
        local created = start(ctx, { repository = repository })
        local root = store.resolve_root({ repository = repository }).value
        local thread = call(ctx, api.add_thread, request(created.value, root, "sign-thread", {
          anchor = anchor_for(repo, created.value.current_revision_id, "a.txt", 1, 1),
          body = "sign",
        }))
        local entry = thread.value.entry
        vim.cmd.edit(repo.path("a.txt"))
        local bufnr = vim.api.nvim_get_current_buf()
        local before_mappings = #vim.api.nvim_buf_get_keymap(bufnr, "n")
        local before_bytes = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)

        extmarks.set_enabled(true)
        extmarks.project(bufnr, entry)
        local mark = extmarks.get(bufnr, entry.id)
        ctx.truthy(mark, "sign extmark")
        local position = vim.api.nvim_buf_get_extmark_by_id(bufnr, extmarks.namespace(), mark, {})
        ctx.eq(position[1], 0, "sign starts at first line")

        extmarks.set_enabled(false)
        ctx.eq(extmarks.project(bufnr, entry), nil, "signs disabled")
        ctx.eq(#vim.api.nvim_buf_get_keymap(bufnr, "n"), before_mappings, "no code mappings")
        ctx.eq(vim.api.nvim_buf_get_lines(bufnr, 0, -1, false), before_bytes, "code bytes untouched")
        extmarks.set_enabled(true)
        extmarks.project(bufnr, entry)
        ctx.truthy(extmarks.get(bufnr, entry.id), "signs re-enabled")

        lifecycle.disable()
        ctx.eq(extmarks.get(bufnr, entry.id), nil, "teardown removes projection")
        ctx.eq(vim.api.nvim_buf_get_lines(bufnr, 0, -1, false), before_bytes, "teardown preserves code")
      end)
    end,
  },
}
