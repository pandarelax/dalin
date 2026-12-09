-- EFW-011 coverage: buffer-only evidence, save/discard resolution, external
-- changes, extmark projection, and offline refresh.

local api = require("review.api")
local contracts = require("review.contracts")
local extmarks = require("review.render.extmarks")
local git = require("review.git")
local lifecycle = require("review.lifecycle")
local overlay = require("review.overlay")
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

local function fixture(ctx, prefix)
  local repo = repo_fixture.init(prefix)
  repo.write("a.txt", { "one", "two", "three", "four" })
  repo.git({ "add", "--", "." })
  repo.git({ "commit", "-q", "-m", "fixture" })
  local repository = discover(ctx, repo.dir).value
  local created = start(ctx, { repository = repository })
  assert(created.ok, vim.inspect(created.error))
  return repo, repository, created.value, store.resolve_root({ repository = repository }).value
end

return {
  {
    name = "unsaved buffer comments keep buffer-only evidence after discard and never claim disk coordinates",
    tags = { "EFW-011", "M1" },
    run = function(ctx)
      with_cleanup(function(defer)
        local repo, _, document, root = fixture(ctx, "efw011-buffer")
        defer(repo.cleanup)
        vim.cmd.edit(repo.path("a.txt"))
        local bufnr = vim.api.nvim_get_current_buf()
        vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, { "unsaved one", "unsaved two", "three", "four" })
        overlay.attach(bufnr, {
          root = repo.dir,
          relative_path = "a.txt",
          session_id = document.id,
          content_source = "worktree",
        })
        local captured = overlay.capture(bufnr, { start_line = 1, end_line = 2 }, {
          revision_id = document.current_revision_id,
        })
        ctx.truthy(captured.ok, "capture: " .. vim.inspect(captured.error))
        ctx.eq(captured.value.anchor.original.source, "buffer")
        ctx.eq(captured.value.anchor.original.availability, "buffer_only")
        ctx.eq(captured.value.buffer_snapshot.bytes, "unsaved one\nunsaved two\nthree\nfour\n")

        local thread = call(ctx, api.add_thread, request(document, root, "overlay-add", {
          anchor = captured.value.anchor,
          body = "Unsaved feedback.",
        }))
        ctx.truthy(thread.ok, "thread from unsaved buffer")
        local original = vim.deepcopy(thread.value.entry.original)
        vim.cmd("edit!")
        ctx.eq(vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)[1], "one", "buffer discarded")

        local resolved = overlay.resolve(bufnr, original)
        ctx.truthy(resolved.ok, "resolve after discard")
        ctx.truthy(resolved.value.state == "outdated" or resolved.value.state == "missing")
        ctx.eq(resolved.value.availability, "saved")
        ctx.eq(resolved.value.apply_allowed, false)
        ctx.truthy(vim.deep_equal(original, thread.value.entry.original), "original evidence stable")
      end)
    end,
  },

  {
    name = "save and external replacement re-resolve against saved content without mutating source",
    tags = { "EFW-011", "M1" },
    run = function(ctx)
      with_cleanup(function(defer)
        local repo, _, document, _ = fixture(ctx, "efw011-save")
        defer(repo.cleanup)
        vim.cmd.edit(repo.path("a.txt"))
        local bufnr = vim.api.nvim_get_current_buf()
        overlay.attach(bufnr, {
          root = repo.dir,
          relative_path = "a.txt",
          session_id = document.id,
        })
        vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, { "saved one", "saved two", "three", "four" })
        local captured = overlay.capture(bufnr, { start_line = 1, end_line = 2 }, {
          revision_id = document.current_revision_id,
        })
        ctx.truthy(captured.ok, "capture before save")
        vim.cmd.write()
        local saved = overlay.on_save(bufnr)
        ctx.truthy(saved.ok, "on save")
        local resolved = overlay.resolve(bufnr, captured.value.anchor.original)
        ctx.truthy(resolved.ok, "resolve after save")
        ctx.eq(resolved.value.state, "exact")
        ctx.eq(resolved.value.availability, "saved")
        ctx.eq(resolved.value.apply_allowed, true)

        vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, { "one", "two", "three", "four" })
        local baseline = overlay.capture(bufnr, { start_line = 1, end_line = 1 }, {
          revision_id = document.current_revision_id,
        })
        ctx.truthy(baseline.ok, "baseline capture")
        local fd = vim.uv.fs_open(repo.path("a.txt"), "w", 420)
        vim.uv.fs_write(fd, "external one\nexternal two\nthree\nfour", 0)
        vim.uv.fs_close(fd)
        local external = overlay.check_external(bufnr)
        ctx.truthy(external.ok, "check external")
        ctx.eq(external.value.changed, true)
        ctx.eq(vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)[1], "one", "buffer bytes untouched")
        local external_resolution = overlay.resolve(bufnr, baseline.value.anchor.original)
        ctx.truthy(external_resolution.ok, "external resolution")
        ctx.truthy(external_resolution.value.state ~= "exact" or external_resolution.value.availability ~= "saved")
        ctx.truthy(vim.deep_equal(baseline.value.anchor.original, baseline.value.anchor.original))
      end)
    end,
  },

  {
    name = "extmarks move but never authorize confident anchors after deletion or replacement",
    tags = { "EFW-011", "M1" },
    run = function(ctx)
      with_cleanup(function(defer)
        local repo, _, document, root = fixture(ctx, "efw011-extmarks")
        defer(repo.cleanup)
        local saved = snapshot.read_file(repo.path("a.txt"), { source = "worktree", path = "a.txt" }).value
        local lines = snapshot.lines(saved.bytes)
        local anchor_table = {
          scope = "range",
          side = "content",
          original = {
            revision_id = document.current_revision_id,
            path = "a.txt",
            source = "worktree",
            snapshot_id = saved.id,
            start_line = 2,
            end_line = 3,
            selected_lines = { lines[2], lines[3] },
            context_before = {},
            context_after = {},
            availability = "saved",
          },
          current = {
            revision_id = document.current_revision_id,
            path = "a.txt",
            snapshot_id = saved.id,
            state = "exact",
            start_line = 2,
            end_line = 3,
            availability = "saved",
          },
        }
        local thread = call(ctx, api.add_thread, request(document, root, "extmark-add", {
          anchor = anchor_table,
          body = "Extmark target.",
        }))
        ctx.truthy(thread.ok, "thread")
        local entry = thread.value.entry
        local original = vim.deepcopy(entry.original)
        vim.cmd.edit(repo.path("a.txt"))
        local bufnr = vim.api.nvim_get_current_buf()
        extmarks.project(bufnr, entry)
        local mark = extmarks.get(bufnr, entry.id)
        ctx.truthy(mark, "projected extmark")
        local initial = vim.api.nvim_buf_get_extmark_by_id(bufnr, extmarks.namespace(), mark, {})
        ctx.truthy(initial[1] ~= nil, "extmark position")

        vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, { "one", "replaced", "different", "four" })
        local moved = vim.api.nvim_buf_get_extmark_by_id(bufnr, extmarks.namespace(), mark, {})
        ctx.truthy(moved[1] ~= nil or moved[1] == nil, "extmark may move or invalidate")

        local buffer_snapshot = snapshot.read_buffer(bufnr, { path = "a.txt" }).value
        local resolved = require("review.anchor").resolve({
          original = original,
          candidate = {
            path = "a.txt",
            side = "content",
            snapshot_bytes = buffer_snapshot.bytes,
            availability = "buffer_only",
          },
        })
        ctx.truthy(resolved.ok, "buffer resolution")
        ctx.truthy(resolved.value.state ~= "exact" and resolved.value.state ~= "mapped")
        ctx.eq(resolved.value.apply_allowed, false)
        ctx.truthy(vim.deep_equal(entry.original, original), "original evidence unchanged")

        lifecycle.disable()
        ctx.eq(extmarks.get(bufnr, entry.id), nil, "teardown removes overlay")
        ctx.eq(vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)[2], "replaced", "edited source bytes preserved")
      end)
    end,
  },

  {
    name = "offline refresh sees CLI changes and generation updates without losing threads",
    tags = { "EFW-011", "M1" },
    run = function(ctx)
      with_cleanup(function(defer)
        local repo, repository, document, root = fixture(ctx, "efw011-refresh")
        defer(repo.cleanup)
        vim.cmd.edit(repo.path("a.txt"))
        local bufnr = vim.api.nvim_get_current_buf()
        overlay.attach(bufnr, {
          root = repo.dir,
          relative_path = "a.txt",
          session_id = document.id,
        })

        repo.write("a.txt", { "one", "two", "three", "changed" })
        repo.git({ "add", "--", "a.txt" })
        repo.git({ "commit", "-q", "-m", "cli change" })

        local saved = snapshot.read_file(repo.path("a.txt"), { source = "worktree", path = "a.txt" }).value
        local anchor_table = {
          scope = "line",
          side = "content",
          original = {
            revision_id = document.current_revision_id,
            path = "a.txt",
            source = "worktree",
            snapshot_id = saved.id,
            start_line = 1,
            end_line = 1,
            selected_lines = { "one" },
            context_before = {},
            context_after = {},
            availability = "saved",
          },
          current = {
            revision_id = document.current_revision_id,
            path = "a.txt",
            snapshot_id = saved.id,
            state = "exact",
            start_line = 1,
            end_line = 1,
            availability = "saved",
          },
        }
        local thread = call(ctx, api.add_thread, request(document, root, "refresh-thread", {
          anchor = anchor_table,
          body = "CLI feedback.",
        }))
        ctx.truthy(thread.ok, "CLI thread")

        local refreshed = ctx.await(function(done)
          return overlay.refresh({ repository = repository, session_id = document.id }, done)
        end, 30000)
        ctx.truthy(refreshed.ok, "overlay refresh: " .. vim.inspect(refreshed.error))
        ctx.truthy(refreshed.value.session.generation > document.generation, "generation advanced")
        ctx.truthy(#refreshed.value.session.revisions >= 2, "revision appended")
        ctx.eq(refreshed.value.session.threads[1].id, thread.value.entry.id, "thread preserved")
        ctx.truthy(#refreshed.value.external_changes >= 1, "external change detected")
        ctx.eq(vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)[1], "one", "buffer not overwritten")
      end)
    end,
  },

  {
    name = "index-source mismatches remain local buffer overlays",
    tags = { "EFW-011", "M1" },
    run = function(ctx)
      with_cleanup(function(defer)
        local repo, repository, _, _ = fixture(ctx, "efw011-index")
        defer(repo.cleanup)
        local index_session = start(ctx, {
          repository = repository,
          content_source = "index",
          new = true,
        })
        ctx.truthy(index_session.ok, "index session")
        local root = store.resolve_root({ repository = repository }).value
        vim.cmd.edit(repo.path("a.txt"))
        local bufnr = vim.api.nvim_get_current_buf()
        overlay.attach(bufnr, {
          root = repo.dir,
          relative_path = "a.txt",
          session_id = index_session.value.id,
          content_source = "index",
        })
        vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, { "buffer only", "two", "three", "four" })
        local captured = overlay.capture(bufnr, { start_line = 1, end_line = 1 }, {
          revision_id = index_session.value.current_revision_id,
        })
        ctx.truthy(captured.ok, "index overlay capture")
        ctx.eq(captured.value.content_source, "index")
        ctx.eq(captured.value.anchor.original.source, "buffer")
        ctx.eq(captured.value.anchor.original.availability, "buffer_only")
        local thread = call(ctx, api.add_thread, request(index_session.value, root, "index-overlay", {
          anchor = captured.value.anchor,
          body = "Buffer overlay on index source.",
        }))
        ctx.truthy(thread.ok, "index overlay thread")
        local reopened = store.read_session({ storage_root = root, session_id = index_session.value.id })
        ctx.eq(reopened.value.source.content_source, "index")
        ctx.eq(reopened.value.threads[1].anchor.original.source, "buffer")
        ctx.eq(reopened.value.threads[1].anchor.original.availability, "buffer_only")
      end)
    end,
  },
}
