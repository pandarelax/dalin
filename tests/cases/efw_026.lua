-- EFW-026 coverage: owned detached PR worktrees, resume/new-head behavior,
-- dirty retention, cleanup eligibility, foreign-worktree safety, hooks, and apply.

local api = require("review.api")
local contracts = require("review.contracts")
local git = require("review.git")
local lifecycle = require("review.lifecycle")
local schema = require("review.schema")
local session = require("review.session")
local snapshot = require("review.snapshot")
local store = require("review.store")
local suggestion = require("review.suggestion")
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

local function call(ctx, fn)
  return ctx.await(function(done)
    return fn(done)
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

local function setup(ctx, prefix)
  local repo = repo_fixture.init(prefix)
  repo.write("a.txt", { "one", "two", "three" })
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
    name = "PR #1",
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
  })
  local root = store.resolve_root({ repository = repository }).value
  local stored = call(ctx, function(done)
    return store.transaction({
      storage_root = root,
      session_id = document.value.id,
      initial_document = document.value,
      mutate = function(value)
        return contracts.ok({ document = value })
      end,
    }, done)
  end)
  return repo, repository, stored.value.document, root, base, head
end

local function open_worktree(ctx, document, opts)
  return ctx.await(function(done)
    return worktree.open_or_create(document, opts, done)
  end, 30000)
end

return {
  {
    name = "explicit worktree creation is detached, verified, hook-free, and resumable",
    tags = { "EFW-026", "M4" },
    run = function(ctx)
      with_cleanup(function(defer)
        local repo, repository, document, root, base, head = setup(ctx, "efw026-open")
        defer(repo.cleanup)
        local head_before = repo.head()
        local branch_before = vim.trim(repo.git({ "symbolic-ref", "--short", "HEAD" }).stdout)
        local status_before = repo.git({ "status", "--porcelain=v2", "-z" }).stdout
        local hook_marker = repo.path("hook-ran")
        repo.write(".git/hooks/post-checkout", {
          "#!/bin/sh",
          "echo ran > " .. vim.fn.shellescape(hook_marker),
        })
        repo.chmod(".git/hooks/post-checkout", 493)

        local opened = open_worktree(ctx, document, { worktree = true, repository = repository })
        ctx.truthy(opened.ok, "worktree create: " .. vim.inspect(opened.error))
        ctx.eq(opened.value.editable, true)
        ctx.truthy(vim.uv.fs_stat(opened.value.path), "worktree path exists")
        local wt_head = vim.trim(vim.system({ "git", "-C", opened.value.path, "rev-parse", "HEAD" }, { text = true }):wait().stdout)
        ctx.eq(wt_head, head)
        ctx.eq(vim.trim(vim.system({ "git", "-C", opened.value.path, "symbolic-ref", "-q", "--short", "HEAD" }, { text = true }):wait().stdout), "", "detached worktree")
        ctx.eq(vim.uv.fs_stat(hook_marker), nil, "post-checkout hook did not run")
        ctx.eq(repo.head(), head_before, "existing HEAD unchanged")
        ctx.eq(vim.trim(repo.git({ "symbolic-ref", "--short", "HEAD" }).stdout), branch_before)
        ctx.eq(repo.git({ "status", "--porcelain=v2", "-z" }).stdout, status_before, "existing checkout unchanged")
        ctx.eq(vim.fn.readfile(opened.value.path .. "/a.txt")[3], "feature", "PR snapshot content")

        local reloaded = store.read_session({ storage_root = root, session_id = document.id }).value
        ctx.eq(#worktree.resources(reloaded), 1)
        ctx.truthy(worktree.is_owned(reloaded, opened.value.path), "resource owned")

        local resumed = open_worktree(ctx, reloaded, { worktree = true, repository = repository })
        ctx.truthy(resumed.ok, "resume worktree")
        ctx.eq(resumed.value.path, opened.value.path, "same path on resume")
        local after_resume = store.read_session({ storage_root = root, session_id = document.id }).value
        ctx.eq(#worktree.resources(after_resume), 1, "no duplicate resource")
      end)
    end,
  },

  {
    name = "dirty and modified-buffer worktrees are retained through disable, close, and new heads",
    tags = { "EFW-026", "M4" },
    run = function(ctx)
      with_cleanup(function(defer)
        local repo, repository, document, root, base, head = setup(ctx, "efw026-dirty")
        defer(repo.cleanup)
        local opened = open_worktree(ctx, document, { worktree = true, repository = repository })
        local path = opened.value.path
        vim.fn.writefile({ "edited locally" }, path .. "/a.txt")
        vim.fn.writefile({ "untracked" }, path .. "/new.txt")
        local dirty = worktree.inspect(store.read_session({ storage_root = root, session_id = document.id }).value, worktree.resources(store.read_session({ storage_root = root, session_id = document.id }).value)[1])
        ctx.eq(dirty.value.dirty, true)
        ctx.eq(dirty.value.eligible, false)
        local remove = ctx.await(function(done)
          return worktree.remove(store.read_session({ storage_root = root, session_id = document.id }).value, path, { repository = repository }, done)
        end, 20000)
        ctx.eq(remove.error.code, "invalid_action")
        ctx.truthy(vim.uv.fs_stat(path), "dirty worktree retained")

        lifecycle.disable()
        lifecycle.close()
        ctx.truthy(vim.uv.fs_stat(path), "disable/close do not delete worktree")

        repo.git({ "checkout", "-q", "feature" })
        vim.fn.writefile({ "one", "two", "feature two" }, repo.path("a.txt"))
        repo.git({ "commit", "-q", "-am", "new head" })
        local new_head = repo.head()
        repo.git({ "checkout", "-q", "main" })
        local revision = schema.new_revision({
          content_source = "pr",
          source_head_oid = new_head,
          base_ref = base,
          base_oid = base,
          head_oid = new_head,
          policy = "merge-base",
          files = {},
        })
        local appended = ctx.await(function(done)
          return store.transaction({
            storage_root = root,
            session_id = document.id,
            mutate = function(value)
              value.revisions[#value.revisions + 1] = revision.value
              value.current_revision_id = revision.value.id
              value.comparison.head_oid = new_head
              return contracts.ok({ document = value })
            end,
          }, done)
        end, 20000)
        ctx.truthy(appended.ok, "append revision")
        local updated = store.read_session({ storage_root = root, session_id = document.id }).value
        local created = open_worktree(ctx, updated, { worktree = true, repository = repository })
        ctx.truthy(created.ok, "new head worktree")
        ctx.neq(created.value.path, path, "new revision gets a new worktree")
        ctx.truthy(vim.uv.fs_stat(path), "old dirty worktree retained")
        ctx.truthy(vim.uv.fs_stat(created.value.path), "new worktree exists")
      end)
    end,
  },

  {
    name = "cleanup is explicit and owned-only, and apply can target the owned editable worktree",
    tags = { "EFW-026", "M4" },
    run = function(ctx)
      with_cleanup(function(defer)
        local repo, repository, document, root, base, head = setup(ctx, "efw026-apply")
        defer(repo.cleanup)
        local opened = open_worktree(ctx, document, { worktree = true, repository = repository })
        local path = opened.value.path
        local current = store.read_session({ storage_root = root, session_id = document.id }).value
        local resource = worktree.resources(current)[1]
        ctx.eq(worktree.cleanup_eligible(current, path).value.eligible, true)

        local foreign = repo.path("../foreign-worktree")
        vim.fn.delete(foreign, "rf")
        repo.git({ "worktree", "add", "--detach", foreign, head })
        ctx.eq(worktree.cleanup_eligible(current, foreign).value.reason, "foreign_worktree")
        local foreign_remove = ctx.await(function(done)
          return worktree.remove(current, foreign, { repository = repository }, done)
        end, 20000)
        ctx.eq(foreign_remove.error.code, "invalid_action")
        ctx.truthy(vim.uv.fs_stat(foreign), "foreign worktree retained")
        repo.git({ "worktree", "remove", foreign })

        local file = snapshot.read_file(path .. "/a.txt", { source = "worktree", path = "a.txt" }).value
        local anchor = {
          scope = "line",
          side = "content",
          original = {
            revision_id = current.current_revision_id,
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
            revision_id = current.current_revision_id,
            path = "a.txt",
            snapshot_id = file.id,
            state = "exact",
            start_line = 3,
            end_line = 3,
            availability = "saved",
          },
        }
        local suggestion_payload = suggestion.capture({
          root = path,
          path = "a.txt",
          start_line = 3,
          end_line = 3,
          replacement_lines = { "edited in worktree" },
        })
        local thread = call(ctx, function(done)
          return api.add_thread(request(current, root, "worktree-suggestion", {
            anchor = anchor,
            body = "edit here",
            suggestion = {
              original_snapshot_id = suggestion_payload.value.original_snapshot_id,
              start_line = 3,
              end_line = 3,
              original_lines = suggestion_payload.value.original_lines,
              original_hash = suggestion_payload.value.original_hash,
              replacement_lines = suggestion_payload.value.replacement_lines,
            },
          }), done)
        end)
        ctx.truthy(thread.ok, "thread")
        vim.cmd.edit(path .. "/a.txt")
        local bufnr = vim.api.nvim_get_current_buf()
        local applied = call(ctx, function(done)
          return api.apply_suggestion(request(current, root, "worktree-apply", {
            thread_id = thread.value.entry.id,
            bufnr = bufnr,
            root = path,
          }), done)
        end)
        ctx.truthy(applied.ok, "apply in owned worktree: " .. vim.inspect(applied.error))
        ctx.eq(vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)[3], "edited in worktree")
        local head_now = vim.trim(vim.system({ "git", "-C", path, "rev-parse", "HEAD" }, { text = true }):wait().stdout)
        ctx.eq(head_now, head, "worktree HEAD unchanged by apply")

        vim.cmd("edit!")
        vim.api.nvim_buf_delete(bufnr, { force = true })
        local removed = ctx.await(function(done)
          return worktree.remove(store.read_session({ storage_root = root, session_id = document.id }).value, path, { repository = repository }, done)
        end, 30000)
        ctx.truthy(removed.ok, "clean remove: " .. vim.inspect(removed.error))
        ctx.eq(vim.uv.fs_stat(path), nil, "clean worktree removed")
        local final = store.read_session({ storage_root = root, session_id = document.id }).value
        ctx.eq(#worktree.resources(final), 0, "owned resource removed")
        ctx.truthy(vim.uv.fs_stat(repo.dir), "existing checkout still exists")
      end)
    end,
  },
}
