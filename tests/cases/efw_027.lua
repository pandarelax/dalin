-- EFW-027 coverage: native suggestion command/apply/undo, stale payload guard,
-- report/application independence, and editable PR worktree suggestions.

local api = require("review.api")
local contracts = require("review.contracts")
local git = require("review.git")
local lifecycle = require("review.lifecycle")
local local_review = require("review.local")
local schema = require("review.schema")
local session = require("review.session")
local snapshot = require("review.snapshot")
local store = require("review.store")
local suggestion = require("review.suggestion")
local thread_view = require("review.ui.thread")
local worktree = require("review.worktree")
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

local function call(ctx, fn, opts)
  return ctx.await(function(done)
    return fn(opts, done)
  end, 30000)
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

local function setup_local(ctx, prefix)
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

local function action(entry, id)
  for _, item in ipairs(entry.actions or {}) do
    if item.id == id then
      return item
    end
  end
  return nil
end

return {
  {
    name = "native local suggestion flow applies once, undoes cleanly, and never resolves or publishes",
    tags = { "EFW-027", "M4" },
    run = function(ctx)
      with_cleanup(function(defer)
        require("review").setup()
        local repo, _, document, root = setup_local(ctx, "efw027-local")
        defer(repo.cleanup)
        local disk_before = repo.read_bytes("a.txt")
        vim.cmd.edit(repo.path("a.txt"))
        local bufnr = vim.api.nvim_get_current_buf()

        local created = call(ctx, local_review.suggest, {
          body = "replacement two\nreplacement extra",
          range = { start_line = 2, end_line = 2 },
          comment_body = "Native suggestion.",
          cwd = repo.dir,
        })
        ctx.truthy(created.ok, "native suggest: " .. vim.inspect(created.error))
        local entry = created.value.entry
        local apply_action = action(entry, "apply")
        ctx.truthy(apply_action and apply_action.enabled, "apply action enabled")
        ctx.eq(action(entry, "resolve").enabled, true)

        local rendered = thread_view.render_lines(entry)
        local has_apply = false
        for _, line in ipairs(rendered) do
          if line:find("apply", 1, true) then
            has_apply = true
          end
        end
        ctx.truthy(has_apply, "apply visible in conversation view")

        local applied = call(ctx, local_review.apply_suggestion, {
          id = entry.id,
          cwd = repo.dir,
        })
        ctx.truthy(applied.ok, "native apply: " .. vim.inspect(applied.error))
        ctx.eq(applied.value.saved, false)
        ctx.eq(applied.value.entry.resolution, "open", "apply does not resolve")
        ctx.eq(applied.value.entry.disposition, "addressed")
        ctx.eq(#applied.value.entry.applications, 1)
        ctx.eq(vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)[2], "replacement two")
        ctx.eq(repo.read_bytes("a.txt"), disk_before, "disk unchanged")

        vim.cmd.undo()
        ctx.eq(vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)[2], "two")
        local after_undo = api.thread({ session = document.id, storage_root = root, id = entry.id }).value
        ctx.eq(#after_undo.applications, 1, "receipt remains after undo")
        ctx.eq(after_undo.disposition, "addressed")
        ctx.eq(after_undo.resolution, "open")

        vim.cmd.redo()
        local second = call(ctx, local_review.suggest, {
          body = "stale replacement",
          range = { start_line = 3, end_line = 3 },
          comment_body = "Stale target.",
          cwd = repo.dir,
        })
        ctx.truthy(second.ok, "second suggestion")
        vim.api.nvim_buf_set_lines(bufnr, 2, 3, false, { "manually changed" })
        local stale = call(ctx, local_review.apply_suggestion, {
          id = second.value.entry.id,
          cwd = repo.dir,
        })
        ctx.eq(stale.error.code, "source_modified")
        ctx.eq(vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)[3], "manually changed", "stale apply unchanged")

        ctx.truthy(require("review.commands").dispatch("publish").ok, "publish preview is registered")
        ctx.truthy(require("review.commands").dispatch("help").ok, "all commands have handlers")

        lifecycle.disable()
        lifecycle.close()
        ctx.truthy(vim.api.nvim_buf_is_valid(bufnr), "modified source buffer survives close")
        ctx.eq(vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)[3], "manually changed")
      end)
    end,
  },

  {
    name = "the same suggestion payload applies in an owned editable PR worktree and retains dirty resources",
    tags = { "EFW-027", "M4" },
    run = function(ctx)
      with_cleanup(function(defer)
        local repo = repo_fixture.init("efw027-pr")
        defer(repo.cleanup)
        repo.write("a.txt", { "one", "two", "base" })
        repo.git({ "add", "--", "." })
        repo.git({ "commit", "-q", "-m", "base" })
        local base = repo.head()
        repo.git({ "checkout", "-q", "-b", "feature" })
        repo.write("a.txt", { "one", "two", "feature" })
        repo.git({ "commit", "-q", "-am", "feature" })
        local head = repo.head()
        repo.git({ "checkout", "-q", "main" })
        local repository = discover(ctx, repo.dir)
        local revision = schema.new_revision({
          content_source = "pr",
          source_head_oid = head,
          base_ref = base,
          base_oid = base,
          head_oid = head,
          policy = "merge-base",
          files = {},
        })
        local document = schema.new_session({
          name = "PR suggestion",
          source = {
            kind = "pr",
            content_source = "pr",
            provider = { hostname = "github.com", owner = "base", repo = "repo", number = 1 },
            root = repo.dir,
          },
          comparison = {
            content_source = "pr",
            base_ref = base,
            base_oid = base,
            head_oid = head,
            policy = "merge-base",
          },
          revisions = { revision.value },
          current_revision_id = revision.value.id,
        }).value
        local root = store.resolve_root({ repository = repository }).value
        local stored = ctx.await(function(done)
          return store.transaction({
            storage_root = root,
            session_id = document.id,
            initial_document = document,
            mutate = function(value)
              return contracts.ok({ document = value })
            end,
          }, done)
        end, 20000)
        document = stored.value.document

        local opened = ctx.await(function(done)
          return worktree.open_or_create(document, { worktree = true, repository = repository }, done)
        end, 30000)
        ctx.truthy(opened.ok, "PR worktree: " .. vim.inspect(opened.error))
        local path = opened.value.path
        local file = snapshot.read_file(path .. "/a.txt", { source = "worktree", path = "a.txt" }).value
        local anchor = {
          scope = "line",
          side = "content",
          original = {
            revision_id = document.current_revision_id,
            path = "a.txt",
            source = "worktree",
            snapshot_id = file.id,
            start_line = 3,
            end_line = 3,
            selected_lines = { "feature" },
            context_before = {},
            context_after = {},
            availability = "saved",
          },
          current = {
            revision_id = document.current_revision_id,
            path = "a.txt",
            snapshot_id = file.id,
            state = "exact",
            start_line = 3,
            end_line = 3,
            availability = "saved",
          },
        }
        local payload = suggestion.capture({
          root = path,
          path = "a.txt",
          start_line = 3,
          end_line = 3,
          replacement_lines = { "feature edited" },
        })
        local thread = ctx.await(function(done)
          return api.add_thread(request(document, root, "pr-suggestion", {
            anchor = anchor,
            body = "PR suggestion.",
            suggestion = {
              original_snapshot_id = payload.value.original_snapshot_id,
              start_line = 3,
              end_line = 3,
              original_lines = payload.value.original_lines,
              original_hash = payload.value.original_hash,
              replacement_lines = payload.value.replacement_lines,
            },
          }), done)
        end, 20000)
        ctx.truthy(thread.ok, "PR thread")
        vim.cmd.edit(path .. "/a.txt")
        local bufnr = vim.api.nvim_get_current_buf()
        local applied = ctx.await(function(done)
          return api.apply_suggestion(request(document, root, "pr-apply", {
            thread_id = thread.value.entry.id,
            bufnr = bufnr,
            root = path,
          }), done)
        end, 20000)
        ctx.truthy(applied.ok, "PR worktree apply: " .. vim.inspect(applied.error))
        ctx.eq(vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)[3], "feature edited")
        ctx.eq(applied.value.entry.resolution, "open")
        ctx.eq(applied.value.saved, false)

        lifecycle.disable()
        lifecycle.close()
        ctx.truthy(vim.uv.fs_stat(path), "worktree retained")
        ctx.eq(vim.uv.fs_stat(repo.path("a.txt")) and vim.fn.readfile(repo.path("a.txt"))[3], "base", "existing checkout remains on main")
        local resources = worktree.resources(store.read_session({ storage_root = root, session_id = document.id }).value)
        ctx.eq(#resources, 1)
        local inspected = worktree.inspect(store.read_session({ storage_root = root, session_id = document.id }).value, resources[1])
        ctx.eq(inspected.value.eligible, false, "modified buffer keeps worktree ineligible")
        ctx.eq(inspected.value.modified_buffer, true)
      end)
    end,
  },
}
