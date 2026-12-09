-- EFW-005 coverage: session identity, revisions, targets, bindings, and
-- checkout context changes.

local H = require("tests.harness")
local git = require("review.git")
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

local function refresh(ctx, opts)
  return ctx.await(function(done)
    return session.refresh(opts, done)
  end, 30000)
end

local function target(ctx, opts)
  return ctx.await(function(done)
    return session.target(opts, done)
  end, 30000)
end

local function select_session(ctx, opts)
  return ctx.await(function(done)
    return session.select(opts, done)
  end, 30000)
end

local function current_revision(document)
  for _, revision in ipairs(document.revisions) do
    if revision.id == document.current_revision_id then
      return revision
    end
  end
  return nil
end

local function list_ids(result)
  local ids = {}
  for _, summary in ipairs(result.value.sessions) do
    ids[summary.id] = summary
  end
  return ids
end

return {
  {
    name = "start resumes checkout binding, --new creates a distinct session, and listing is read-only",
    tags = { "EFW-005", "M0" },
    run = function(ctx)
      with_cleanup(function(defer)
        local repo = repo_fixture.init("efw005-start")
        defer(repo.cleanup)
        local repository = discover(ctx, repo.dir).value

        local first = start(ctx, { repository = repository })
        ctx.truthy(first.ok, "start clean repository: " .. vim.inspect(first.error))
        local document = first.value
        ctx.eq(document.source.kind, "local")
        ctx.eq(document.source.content_source, "worktree")
        ctx.eq(document.source.checkout_id, repository.checkout_id)
        ctx.eq(document.comparison.content_source, "worktree")
        ctx.eq(document.comparison.base_ref, "HEAD")
        ctx.eq(document.comparison.policy, "direct")
        ctx.eq(#document.revisions, 1)
        ctx.eq(#current_revision(document).files, 0, "clean repository has no changed files")

        local resumed = start(ctx, { repository = repository })
        ctx.truthy(resumed.ok, "resume binding")
        ctx.eq(resumed.value.id, document.id, "same session on resume")

        local second = start(ctx, { repository = repository, new = true })
        ctx.truthy(second.ok, "new session")
        ctx.neq(second.value.id, document.id, "new session ID")
        ctx.eq(#second.value.revisions, 1)

        local binding = session.read_binding({ repository = repository })
        ctx.truthy(binding.ok, "binding exists")
        ctx.eq(binding.value.session_id, second.value.id)
        ctx.eq(binding.value.checkout_id, repository.checkout_id)

        local current = session.current({ repository = repository })
        ctx.truthy(current.ok, "current binding")
        ctx.eq(current.value.session.id, second.value.id)

        local listed = session.list({ repository = repository })
        ctx.truthy(listed.ok, "session list")
        ctx.eq(listed.value.count, 2)
        local ids = list_ids(listed)
        ctx.truthy(ids[document.id], "first session listed")
        ctx.truthy(ids[second.value.id], "second session listed")

        local root = store.resolve_root({ repository = repository }).value
        local state_path = root .. "/sessions/" .. document.id .. "/state.json"
        local binding_path = session.binding_file(root, repository.checkout_id)
        local state_before = repo.read_bytes(".git/review/sessions/" .. document.id .. "/state.json")
        local binding_before = repo.read_bytes(".git/review/bindings/" .. repository.checkout_id .. ".json")
        local listed_again = session.list({ repository = repository })
        ctx.truthy(listed_again.ok, "second list")
        ctx.eq(repo.read_bytes(".git/review/sessions/" .. document.id .. "/state.json"), state_before)
        ctx.eq(repo.read_bytes(".git/review/bindings/" .. repository.checkout_id .. ".json"), binding_before)
        ctx.truthy(vim.uv.fs_stat(state_path), "state file path")
        ctx.truthy(vim.uv.fs_stat(binding_path), "binding file path")
      end)
    end,
  },

  {
    name = "linked worktrees keep distinct checkout bindings over shared repository identity",
    tags = { "EFW-005", "M0" },
    run = function(ctx)
      with_cleanup(function(defer)
        local repo = repo_fixture.init("efw005-linked")
        defer(repo.cleanup)
        local parent = ctx.temp_dir("efw005-linked-wt")
        defer(function()
          ctx.rmrf(parent)
        end)
        local linked_path = parent .. "/wt"
        repo.git({ "worktree", "add", "-q", linked_path, "-b", "linked" })
        defer(function()
          pcall(repo.git, { "worktree", "remove", "--force", linked_path })
        end)

        local first = discover(ctx, repo.dir).value
        local second = discover(ctx, linked_path).value
        ctx.eq(first.repository_id, second.repository_id)
        ctx.neq(first.checkout_id, second.checkout_id)

        local first_session = start(ctx, { repository = first })
        ctx.truthy(first_session.ok, "first worktree start")
        local second_blocked = start(ctx, { repository = second })
        ctx.eq(second_blocked.error.code, "selection_required")
        ctx.truthy(#second_blocked.error.details.candidates >= 1, "candidate sessions offered")

        local second_session = start(ctx, { repository = second, new = true })
        ctx.truthy(second_session.ok, "second worktree new")
        ctx.neq(second_session.value.id, first_session.value.id)
        ctx.neq(second_session.value.source.checkout_id, first_session.value.source.checkout_id)
        ctx.eq(second_session.value.source.repository_id, first_session.value.source.repository_id)

        local first_current = session.current({ repository = first })
        local second_current = session.current({ repository = second })
        ctx.eq(first_current.value.session.id, first_session.value.id)
        ctx.eq(second_current.value.session.id, second_session.value.id)

        local selected = select_session(ctx, {
          repository = first,
          session_id = first_session.value.id,
        })
        ctx.truthy(selected.ok, "explicit select")
        ctx.eq(session.current({ repository = first }).value.session.id, first_session.value.id)
      end)
    end,
  },

  {
    name = "local commits append immutable revisions without changing session identity",
    tags = { "EFW-005", "M0" },
    run = function(ctx)
      with_cleanup(function(defer)
        local repo = repo_fixture.init("efw005-revisions")
        defer(repo.cleanup)
        local repository = discover(ctx, repo.dir).value

        local created = start(ctx, { repository = repository })
        ctx.truthy(created.ok, "initial session")
        local original = created.value
        local original_revision = vim.deepcopy(current_revision(original))
        ctx.eq(original.generation, 0)

        repo.write("change.txt", { "first change" })
        repo.git({ "add", "--", "." })
        repo.git({ "commit", "-q", "-m", "second" })
        local second_oid = repo.head()

        local resumed = start(ctx, { repository = repository })
        ctx.truthy(resumed.ok, "resume after commit")
        ctx.eq(resumed.value.id, original.id, "commit does not change session ID")

        local refreshed = refresh(ctx, { repository = repository, session_id = original.id })
        ctx.truthy(refreshed.ok, "refresh after commit: " .. vim.inspect(refreshed.error))
        ctx.eq(refreshed.value.id, original.id)
        ctx.eq(#refreshed.value.revisions, 2)
        ctx.eq(refreshed.value.revisions[1].id, original_revision.id)
        ctx.truthy(
          vim.deep_equal(refreshed.value.revisions[1], original_revision),
          "existing revision immutable"
        )
        ctx.eq(current_revision(refreshed.value).head_oid, second_oid)
        ctx.eq(refreshed.value.source.head_oid, second_oid)
        ctx.eq(refreshed.value.generation, 1)

        local unchanged = refresh(ctx, { repository = repository, session_id = original.id })
        ctx.truthy(unchanged.ok, "unchanged refresh")
        ctx.eq(#unchanged.value.revisions, 2)
        ctx.eq(unchanged.value.generation, 1)

        repo.write("change.txt", { "third change" })
        repo.git({ "commit", "-q", "-am", "third" })
        local third_oid = repo.head()
        local third = refresh(ctx, { repository = repository, session_id = original.id })
        ctx.truthy(third.ok, "refresh after third commit")
        ctx.eq(third.value.id, original.id)
        ctx.eq(#third.value.revisions, 3)
        ctx.eq(current_revision(third.value).head_oid, third_oid)
        ctx.truthy(
          vim.deep_equal(third.value.revisions[1], original_revision),
          "first revision still immutable"
        )

        local listed = session.list({ repository = repository })
        ctx.eq(listed.value.count, 1)
        ctx.eq(listed.value.sessions[1].id, original.id)
      end)
    end,
  },

  {
    name = "target changes base and policy while preserving index and worktree content sources",
    tags = { "EFW-005", "M0" },
    run = function(ctx)
      with_cleanup(function(defer)
        local repo = repo_fixture.init("efw005-target")
        defer(repo.cleanup)

        repo.write("f.txt", { "base" })
        repo.write("g.txt", { "base" })
        repo.git({ "add", "--", "." })
        repo.git({ "commit", "-q", "-m", "base" })
        local base_oid = repo.head()
        repo.git({ "tag", "base-tag" })

        repo.write("f.txt", { "index" })
        repo.git({ "add", "--", "f.txt" })
        repo.write("f.txt", { "worktree" })
        repo.write("g.txt", { "unstaged" })

        local repository = discover(ctx, repo.dir).value
        local index_session = start(ctx, {
          repository = repository,
          content_source = "index",
          new = true,
        })
        ctx.truthy(index_session.ok, "index session")
        ctx.eq(index_session.value.source.content_source, "index")
        ctx.eq(index_session.value.comparison.content_source, "index")

        local worktree_session = start(ctx, {
          repository = repository,
          content_source = "worktree",
          new = true,
        })
        ctx.truthy(worktree_session.ok, "worktree session")
        ctx.eq(worktree_session.value.source.content_source, "worktree")

        local index_target = target(ctx, {
          repository = repository,
          session_id = index_session.value.id,
          base = "HEAD",
        })
        ctx.truthy(index_target.ok, "index target HEAD: " .. vim.inspect(index_target.error))
        ctx.eq(index_target.value.source.content_source, "index")
        ctx.eq(index_target.value.comparison.content_source, "index")
        ctx.eq(index_target.value.comparison.policy, "direct")
        ctx.eq(#current_revision(index_target.value).files, 1, "index target excludes unstaged g")

        local worktree_target = target(ctx, {
          repository = repository,
          session_id = worktree_session.value.id,
          base = "HEAD",
        })
        ctx.truthy(worktree_target.ok, "worktree target HEAD")
        ctx.eq(worktree_target.value.source.content_source, "worktree")
        ctx.eq(worktree_target.value.comparison.content_source, "worktree")
        ctx.eq(#current_revision(worktree_target.value).files, 2, "worktree target includes unstaged g")

        repo.git({ "add", "-A" })
        repo.git({ "commit", "-q", "-m", "second" })
        repo.write("f.txt", { "after-commit" })
        local uncommitted = repo.read("f.txt")[1]

        local index_base = target(ctx, {
          repository = repository,
          session_id = index_session.value.id,
          base = "base-tag",
        })
        ctx.truthy(index_base.ok, "index target base-tag")
        ctx.eq(index_base.value.source.content_source, "index")
        ctx.eq(index_base.value.comparison.content_source, "index")
        ctx.eq(index_base.value.comparison.policy, "merge-base")
        ctx.eq(index_base.value.comparison.base_oid, base_oid)
        ctx.truthy(current_revision(index_base.value).base_oid == base_oid, "index revision base")

        local worktree_base = target(ctx, {
          repository = repository,
          session_id = worktree_session.value.id,
          base = "base-tag",
        })
        ctx.truthy(worktree_base.ok, "worktree target base-tag")
        ctx.eq(worktree_base.value.source.content_source, "worktree")
        ctx.eq(worktree_base.value.comparison.content_source, "worktree")
        ctx.eq(worktree_base.value.comparison.policy, "merge-base")
        ctx.eq(worktree_base.value.comparison.base_oid, base_oid)
        ctx.eq(repo.read("f.txt")[1], uncommitted, "uncommitted work retained")

        local listed = session.list({ repository = repository })
        ctx.eq(listed.value.count, 2)
      end)
    end,
  },

  {
    name = "branch switches and detached contexts require explicit resume",
    tags = { "EFW-005", "M0" },
    run = function(ctx)
      with_cleanup(function(defer)
        local repo = repo_fixture.init("efw005-branches")
        defer(repo.cleanup)
        local repository = discover(ctx, repo.dir).value
        local created = start(ctx, { repository = repository })
        ctx.truthy(created.ok, "main session")

        repo.git({ "checkout", "-q", "-b", "side" })
        local side_repository = discover(ctx, repo.dir).value
        local blocked = start(ctx, { repository = side_repository })
        ctx.eq(blocked.error.code, "branch_changed")
        ctx.eq(blocked.error.details.session_branch, "main")
        ctx.eq(blocked.error.details.current_branch, "side")

        local resumed = start(ctx, { repository = side_repository, resume = true })
        ctx.truthy(resumed.ok, "resume on side branch")
        ctx.eq(resumed.value.id, created.value.id)
        ctx.eq(resumed.value.source.branch, "side")
        local refreshed = refresh(ctx, { repository = side_repository, session_id = created.value.id })
        ctx.truthy(refreshed.ok, "refresh after branch resume")

        repo.git({ "checkout", "-q", "--detach", "HEAD" })
        local detached_repository = discover(ctx, repo.dir).value
        local detached_blocked = start(ctx, { repository = detached_repository })
        ctx.eq(detached_blocked.error.code, "branch_changed")
        local detached = start(ctx, { repository = detached_repository, resume = true })
        ctx.truthy(detached.ok, "resume detached")
        ctx.eq(detached.value.source.detached, true)
        ctx.eq(detached.value.source.branch, nil)
        local detached_refresh = refresh(ctx, {
          repository = detached_repository,
          session_id = created.value.id,
        })
        ctx.truthy(detached_refresh.ok, "refresh detached")

        local new_session = start(ctx, {
          repository = detached_repository,
          new = true,
        })
        ctx.truthy(new_session.ok, "new detached session")
        ctx.neq(new_session.value.id, created.value.id)
        ctx.eq(session.list({ repository = detached_repository }).value.count, 2)
      end)
    end,
  },

  {
    name = "missing and relocated bindings require explicit selection or rebind",
    tags = { "EFW-005", "M0" },
    run = function(ctx)
      with_cleanup(function(defer)
        local parent = ctx.temp_dir("efw005-relocate")
        defer(function()
          ctx.rmrf(parent)
        end)
        local repo = repo_fixture.init("efw005-relocate-repo")
        local original_dir = repo.dir
        local original = discover(ctx, original_dir).value
        local created = start(ctx, { repository = original })
        ctx.truthy(created.ok, "initial session")

        local root = store.resolve_root({ repository = original }).value
        local binding_path = session.binding_file(root, original.checkout_id)
        ctx.truthy(vim.uv.fs_stat(binding_path), "binding before relocation")

        local moved_dir = parent .. "/moved"
        vim.uv.fs_rename(original_dir, moved_dir)
        local moved = discover(ctx, moved_dir).value
        ctx.neq(moved.checkout_id, original.checkout_id, "checkout identity changes on relocation")

        local relocated_start = start(ctx, { repository = moved })
        ctx.eq(relocated_start.error.code, "selection_required")
        ctx.truthy(#relocated_start.error.details.candidates >= 1, "relocation candidate")

        local rebound = start(ctx, {
          repository = moved,
          session_id = created.value.id,
          rebind = true,
        })
        ctx.truthy(rebound.ok, "explicit rebind: " .. vim.inspect(rebound.error))
        ctx.eq(rebound.value.id, created.value.id)
        ctx.eq(rebound.value.source.checkout_id, moved.checkout_id)
        ctx.eq(rebound.value.source.root, moved.root)
        ctx.truthy(session.current({ repository = moved }).ok, "binding after rebind")

        local moved_root = store.resolve_root({ repository = moved }).value
        local moved_binding = session.binding_file(moved_root, moved.checkout_id)
        ctx.truthy(vim.uv.fs_stat(moved_binding), "moved binding")
        vim.uv.fs_unlink(moved_binding)
        ctx.eq(session.current({ repository = moved }).error.code, "no_binding")

        local missing = start(ctx, { repository = moved })
        ctx.eq(missing.error.code, "selection_required")
        ctx.truthy(#missing.error.details.candidates >= 1, "missing binding candidates")

        local new_session = start(ctx, { repository = moved, new = true })
        ctx.truthy(new_session.ok, "new after missing binding")
        ctx.neq(new_session.value.id, created.value.id)
        ctx.eq(session.list({ repository = moved }).value.count, 2)
      end)
    end,
  },

  {
    name = "frozen commit sessions keep their resolved commit and do not follow refs",
    tags = { "EFW-005", "M0" },
    run = function(ctx)
      with_cleanup(function(defer)
        local repo = repo_fixture.init("efw005-commit")
        defer(repo.cleanup)

        repo.write("a.txt", { "A" })
        repo.git({ "add", "--", "." })
        repo.git({ "commit", "-q", "-m", "A" })
        local a_oid = repo.head()

        repo.write("a.txt", { "B" })
        repo.git({ "commit", "-q", "-am", "B" })
        local b_oid = repo.head()

        local repository = discover(ctx, repo.dir).value
        local created = start(ctx, {
          repository = repository,
          source = "commit",
          head = b_oid,
          base = a_oid,
        })
        ctx.truthy(created.ok, "commit session: " .. vim.inspect(created.error))
        ctx.eq(created.value.source.kind, "commit")
        ctx.eq(created.value.source.oid, b_oid)
        ctx.eq(created.value.comparison.content_source, "commit")
        ctx.eq(created.value.comparison.head_oid, b_oid)
        ctx.eq(current_revision(created.value).head_oid, b_oid)

        repo.write("a.txt", { "C" })
        repo.git({ "commit", "-q", "-am", "C" })
        local c_oid = repo.head()

        local resumed = start(ctx, {
          repository = repository,
          source = "commit",
        })
        ctx.truthy(resumed.ok, "resume frozen commit binding")
        ctx.eq(resumed.value.id, created.value.id)
        ctx.eq(resumed.value.source.oid, b_oid)

        local refreshed = refresh(ctx, {
          repository = repository,
          session_id = created.value.id,
        })
        ctx.truthy(refreshed.ok, "refresh frozen commit")
        ctx.eq(refreshed.value.source.oid, b_oid)
        ctx.eq(refreshed.value.generation, created.value.generation)
        ctx.eq(#refreshed.value.revisions, 1)
        ctx.eq(current_revision(refreshed.value).head_oid, b_oid)

        local followed = start(ctx, {
          repository = repository,
          source = "commit",
          head = "main",
        })
        ctx.truthy(followed.ok, "new commit session from ref")
        ctx.neq(followed.value.id, created.value.id)
        ctx.eq(followed.value.source.oid, c_oid)
        ctx.eq(#session.list({ repository = repository }).value.sessions, 2)
      end)
    end,
  },
}
