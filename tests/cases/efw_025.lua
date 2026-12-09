-- EFW-025 coverage: guarded suggestion apply, undo/redo, repeated apply,
-- stale/external/immutable guards, deletion/blank cases, and receipt failure.

local api = require("review.api")
local git = require("review.git")
local session = require("review.session")
local snapshot = require("review.snapshot")
local store = require("review.store")
local suggestion = require("review.suggestion")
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
  end, 15000).value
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

local function setup(ctx, prefix)
  local repo = repo_fixture.init(prefix)
  repo.write("a.txt", { "one", "two", "three", "four" })
  repo.git({ "add", "--", "." })
  repo.git({ "commit", "-q", "-m", "fixture" })
  local repository = discover(ctx, repo.dir)
  local created = ctx.await(function(done)
    return session.start({ repository = repository }, done)
  end, 30000)
  local root = store.resolve_root({ repository = repository }).value
  return repo, repository, created.value, root
end

local function anchor_for(repo, revision_id, start_line, end_line, side, state)
  local lines = vim.fn.readfile(repo.path("a.txt"))
  local file = snapshot.read_file(repo.path("a.txt"), { source = "worktree", path = "a.txt" }).value
  local current = {
    revision_id = revision_id,
    path = "a.txt",
    snapshot_id = file.id,
    state = state or "exact",
    start_line = start_line,
    end_line = end_line,
    availability = "saved",
  }
  if state == "ambiguous" then
    current.start_line = nil
    current.end_line = nil
  end
  return {
    scope = "range",
    side = side or "content",
    original = {
      revision_id = revision_id,
      path = "a.txt",
      source = "worktree",
      snapshot_id = file.id,
      start_line = start_line,
      end_line = end_line,
      selected_lines = (function()
        local selected = {}
        for line = start_line, end_line do
          selected[#selected + 1] = lines[line]
        end
        return selected
      end)(),
      context_before = {},
      context_after = {},
      availability = "saved",
    },
    current = current,
  }
end

local function add_suggestion(ctx, repo, document, root, id, start_line, end_line, replacement, opts)
  opts = opts or {}
  local payload = suggestion.capture({
    root = repo.dir,
    path = "a.txt",
    start_line = start_line,
    end_line = end_line,
    replacement_lines = replacement,
    buffer = opts.buffer,
  })
  assert(payload.ok, vim.inspect(payload.error))
  local anchor = opts.anchor or anchor_for(repo, document.current_revision_id, start_line, end_line)
  local thread = call(ctx, api.add_thread, request(document, root, id, {
    anchor = anchor,
    body = "Apply this.",
    suggestion = {
      original_snapshot_id = payload.value.original_snapshot_id,
      start_line = payload.value.start_line,
      end_line = payload.value.end_line,
      original_lines = payload.value.original_lines,
      original_hash = payload.value.original_hash,
      replacement_lines = payload.value.replacement_lines,
    },
  }))
  return thread, payload
end

return {
  {
    name = "verified apply is one undo unit, leaves the file unsaved, and is idempotent",
    tags = { "EFW-025", "M4" },
    run = function(ctx)
      with_cleanup(function(defer)
        local repo, _, document, root = setup(ctx, "efw025-apply")
        defer(repo.cleanup)
        local disk_before = repo.read_bytes("a.txt")
        vim.cmd.edit(repo.path("a.txt"))
        local bufnr = vim.api.nvim_get_current_buf()
        local thread = add_suggestion(ctx, repo, document, root, "suggest", 2, 2, { "replacement two", "extra line" })
        ctx.truthy(thread.ok, "suggestion thread")

        local latest = store.read_session({ storage_root = root, session_id = document.id }).value
        local applied = call(ctx, api.apply_suggestion, request(document, root, "apply", {
          thread_id = thread.value.entry.id,
          comment_id = thread.value.entry.comments[1].id,
          bufnr = bufnr,
          expected_generation = latest.generation,
        }))
        ctx.truthy(applied.ok, "apply: " .. vim.inspect(applied.error))
        ctx.eq(applied.value.applied, true)
        ctx.eq(applied.value.saved, false)
        ctx.eq(vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)[2], "replacement two")
        ctx.eq(vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)[3], "extra line")
        ctx.eq(vim.bo[bufnr].modified, true, "buffer left unsaved")
        ctx.eq(repo.read_bytes("a.txt"), disk_before, "disk not written")
        ctx.eq(applied.value.entry.resolution, "open", "apply does not resolve")
        ctx.eq(#applied.value.entry.applications, 1)
        ctx.eq(applied.value.entry.disposition, "addressed")
        ctx.truthy(vim.deep_equal(applied.value.entry.original.selected_lines, { "two" }), "original evidence")

        vim.cmd.undo()
        ctx.eq(vim.api.nvim_buf_get_lines(bufnr, 0, -1, false), { "one", "two", "three", "four" })
        vim.cmd.redo()
        ctx.eq(vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)[2], "replacement two")
        local after_undo = api.thread({ session = document.id, storage_root = root, id = thread.value.entry.id }).value
        ctx.eq(#after_undo.applications, 1, "undo does not erase receipt")

        local repeated = call(ctx, api.apply_suggestion, request(document, root, "apply-again", {
          thread_id = thread.value.entry.id,
          bufnr = bufnr,
        }))
        ctx.truthy(repeated.ok, "repeat apply")
        ctx.eq(repeated.value.already_applied, true)
        ctx.eq(
          #api.thread({ session = document.id, storage_root = root, id = thread.value.entry.id }).value.applications,
          1
        )
        ctx.eq(repo.read_bytes("a.txt"), disk_before, "disk still unchanged")
      end)
    end,
  },

  {
    name = "deletion and one blank line apply distinctly, preserving unrelated unsaved work",
    tags = { "EFW-025", "M4" },
    run = function(ctx)
      with_cleanup(function(defer)
        local repo, _, document, root = setup(ctx, "efw025-cases")
        defer(repo.cleanup)
        vim.cmd.edit(repo.path("a.txt"))
        local bufnr = vim.api.nvim_get_current_buf()
        vim.api.nvim_buf_set_lines(bufnr, 3, 4, false, { "unsaved four" })
        local thread = add_suggestion(ctx, repo, document, root, "delete", 2, 2, {})
        local applied = call(ctx, api.apply_suggestion, request(document, root, "apply-delete", {
          thread_id = thread.value.entry.id,
          bufnr = bufnr,
        }))
        ctx.truthy(applied.ok, "delete apply")
        ctx.eq(vim.api.nvim_buf_get_lines(bufnr, 0, -1, false), { "one", "three", "unsaved four" })
        vim.cmd.undo()
        ctx.eq(vim.api.nvim_buf_get_lines(bufnr, 0, -1, false), { "one", "two", "three", "unsaved four" })

        local blank_thread = add_suggestion(ctx, repo, document, root, "blank", 2, 2, { "" })
        local blank = call(ctx, api.apply_suggestion, request(document, root, "apply-blank", {
          thread_id = blank_thread.value.entry.id,
          bufnr = bufnr,
        }))
        ctx.truthy(blank.ok, "blank apply")
        ctx.eq(vim.api.nvim_buf_get_lines(bufnr, 0, -1, false), { "one", "", "three", "unsaved four" })
        ctx.eq(vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)[4], "unsaved four", "unrelated unsaved work retained")
      end)
    end,
  },

  {
    name = "stale, external, ambiguous, old-side, immutable, wrong-checkout, and receipt-failure paths are guarded",
    tags = { "EFW-025", "M4" },
    run = function(ctx)
      with_cleanup(function(defer)
        local repo, repository, document, root = setup(ctx, "efw025-guards")
        defer(repo.cleanup)
        vim.cmd.edit(repo.path("a.txt"))
        local bufnr = vim.api.nvim_get_current_buf()

        local stale_thread = add_suggestion(ctx, repo, document, root, "stale", 2, 2, { "new" })
        vim.api.nvim_buf_set_lines(bufnr, 1, 2, false, { "edited" })
        local stale = call(ctx, api.apply_suggestion, request(document, root, "apply-stale", {
          thread_id = stale_thread.value.entry.id,
          bufnr = bufnr,
        }))
        ctx.eq(stale.error.code, "source_modified")

        vim.api.nvim_buf_set_lines(bufnr, 1, 2, false, { "two" })
        local ambiguous_thread = add_suggestion(ctx, repo, document, root, "ambiguous", 2, 2, { "new" }, {
          anchor = anchor_for(repo, document.current_revision_id, 2, 2, "content", "ambiguous"),
        })
        local ambiguous = call(ctx, api.apply_suggestion, request(document, root, "apply-ambiguous", {
          thread_id = ambiguous_thread.value.entry.id,
          bufnr = bufnr,
        }))
        ctx.eq(ambiguous.error.code, "anchor_ambiguous")

        local old_thread = add_suggestion(ctx, repo, document, root, "old", 2, 2, { "new" }, {
          anchor = anchor_for(repo, document.current_revision_id, 2, 2, "old"),
        })
        local old = call(ctx, api.apply_suggestion, request(document, root, "apply-old", {
          thread_id = old_thread.value.entry.id,
          bufnr = bufnr,
        }))
        ctx.eq(old.error.code, "unsupported_side")

        local external_thread = add_suggestion(ctx, repo, document, root, "external", 2, 2, { "new" })
        local fd = vim.uv.fs_open(repo.path("a.txt"), "w", 420)
        vim.uv.fs_write(fd, "one\nexternal\nthree\nfour", 0)
        vim.uv.fs_close(fd)
        vim.cmd("edit!")
        local external = call(ctx, api.apply_suggestion, request(document, root, "apply-external", {
          thread_id = external_thread.value.entry.id,
          bufnr = vim.api.nvim_get_current_buf(),
        }))
        ctx.eq(external.error.code, "source_modified")

        local wrong = call(ctx, api.apply_suggestion, request(document, root, "apply-wrong", {
          thread_id = stale_thread.value.entry.id,
          bufnr = bufnr,
          root = "/tmp/not-this-checkout",
        }))
        ctx.eq(wrong.error.code, "checkout_mismatch")

        local commit_session = ctx.await(function(done)
          return session.start({
            repository = repository,
            source = "commit",
            head = repo.head(),
            new = true,
          }, done)
        end, 30000)
        ctx.truthy(commit_session.ok, "commit session")
        local commit_thread = add_suggestion(
          ctx,
          repo,
          commit_session.value,
          root,
          "immutable",
          2,
          2,
          { "new" }
        )
        local immutable = call(ctx, api.apply_suggestion, request(commit_session.value, root, "apply-immutable", {
          thread_id = commit_thread.value.entry.id,
          bufnr = bufnr,
        }))
        ctx.eq(immutable.error.code, "immutable_source")

        vim.cmd.edit(repo.path("a.txt"))
        bufnr = vim.api.nvim_get_current_buf()
        local receipt_thread = add_suggestion(ctx, repo, document, root, "receipt", 3, 3, { "three replacement" })
        store.set_fault_hook(function(boundary)
          if boundary == "before_state_write" then
            return "receipt failure"
          end
        end)
        local failed = call(ctx, api.apply_suggestion, request(document, root, "apply-receipt", {
          thread_id = receipt_thread.value.entry.id,
          bufnr = bufnr,
        }))
        store.set_fault_hook(nil)
        ctx.eq(failed.error.code, "receipt_failed")
        ctx.eq(failed.error.details.applied, true)
        ctx.eq(vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)[3], "three replacement")
        local retry = call(ctx, api.apply_suggestion, request(document, root, "apply-receipt-retry", {
          thread_id = receipt_thread.value.entry.id,
          bufnr = bufnr,
        }))
        ctx.truthy(retry.ok, "retry after receipt failure")
        ctx.eq(retry.value.already_applied, true)
        ctx.eq(vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)[3], "three replacement", "no duplicate replacement")
      end)
    end,
  },
}
