-- EFW-015 coverage: immutable PR snapshots, owned refs, head updates, races,
-- missing history, and local checkout integrity.

local github = require("review.providers.github")
local github_transport = require("review.providers.github_transport")
local repo_fixture = require("tests.fixtures.repo")
local session_store = require("review.store")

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

local function metadata(repo, head, base, title)
  return {
    number = 1,
    title = title or "Test PR",
    head = {
      sha = head,
      ref = "feature",
      repo = { full_name = "fork/repo", clone_url = repo.dir },
    },
    base = {
      sha = base,
      ref = "main",
      repo = { full_name = "base/repo", clone_url = repo.dir },
    },
  }
end

local function fake_transport(fn)
  local calls = 0
  local exec = function(_, _, on_exit)
    calls = calls + 1
    local payload = fn(calls)
    on_exit({ code = 0, stdout = vim.json.encode(payload), stderr = "" })
    return { kill = function() end }
  end
  return github_transport.new({ exec = exec }), function()
    return calls
  end
end

local function open_pr(ctx, opts)
  return ctx.await(function(done)
    return github.open_pr(opts, done)
  end, 30000)
end

return {
  {
    name = "PR snapshots open without checking out the PR and preserve local state",
    tags = { "EFW-015", "M2" },
    run = function(ctx)
      with_cleanup(function(defer)
        local repo = repo_fixture.init("efw015-open")
        defer(repo.cleanup)
        repo.write("a.txt", { "one", "two", "three" })
        repo.git({ "add", "--", "." })
        repo.git({ "commit", "-q", "-m", "base" })
        local base = repo.head()
        repo.git({ "checkout", "-q", "-b", "feature" })
        repo.write("a.txt", { "one", "two", "three", "four" })
        repo.git({ "commit", "-q", "-am", "feature" })
        local head = repo.head()
        repo.git({ "checkout", "-q", "main" })
        repo.write("untracked.txt", { "keep me" })
        repo.write("a.txt", { "one", "dirty", "three" })
        repo.git({ "add", "--", "a.txt" })

        local status_before = repo.git({ "status", "--porcelain=v2", "-z" }).stdout
        local head_before = repo.head()
        local branch_before = vim.trim(repo.git({ "symbolic-ref", "--short", "HEAD" }).stdout)
        local index_before = repo.read_bytes(".git/index")
        local dirty_before = repo.read_bytes("a.txt")
        local untracked_before = repo.read_bytes("untracked.txt")

        local transport = fake_transport(function()
          return metadata(repo, head, base)
        end)
        local opened = open_pr(ctx, {
          cwd = repo.dir,
          number = 1,
          hostname = "github.com",
          owner = "base",
          repo = "repo",
          transport = transport,
        })
        ctx.truthy(opened.ok, "open PR: " .. vim.inspect(opened.error))
        local document = opened.value.session
        ctx.eq(document.source.kind, "pr")
        ctx.eq(document.source.provider.owner, "base")
        ctx.eq(document.source.provider.repo, "repo")
        ctx.eq(document.source.provider.number, 1)
        ctx.eq(document.comparison.content_source, "pr")
        ctx.eq(document.comparison.head_oid, head)
        ctx.eq(document.comparison.policy, "merge-base")
        ctx.eq(#document.revisions, 1)
        ctx.eq(document.revisions[1].content_source, "pr")
        ctx.truthy(#document.owned_resources >= 2, "owned refs recorded")
        for _, resource in ipairs(document.owned_resources) do
          if resource.kind == "git_ref" then
            ctx.truthy(repo.git({ "rev-parse", resource.ref }).stdout ~= "", "owned ref exists")
          end
        end

        ctx.eq(repo.head(), head_before, "HEAD unchanged")
        ctx.eq(vim.trim(repo.git({ "symbolic-ref", "--short", "HEAD" }).stdout), branch_before)
        ctx.eq(repo.git({ "status", "--porcelain=v2", "-z" }).stdout, status_before, "status unchanged")
        ctx.eq(repo.read_bytes(".git/index"), index_before, "index unchanged")
        ctx.eq(repo.read_bytes("a.txt"), dirty_before, "dirty file unchanged")
        ctx.eq(repo.read_bytes("untracked.txt"), untracked_before, "untracked file unchanged")

        local file = ctx.await(function(done)
          return github.read_file({ cwd = repo.dir, oid = head, path = "a.txt" }, done)
        end, 10000)
        ctx.truthy(file.ok, "full-file source")
        ctx.eq(file.value.bytes, "one\ntwo\nthree\nfour\n")

        local repeated = open_pr(ctx, {
          cwd = repo.dir,
          number = 1,
          hostname = "github.com",
          owner = "base",
          repo = "repo",
          transport = fake_transport(function()
            return metadata(repo, head, base)
          end),
        })
        ctx.truthy(repeated.ok, "reopen same head")
        ctx.eq(repeated.value.session.id, document.id, "same session")
        ctx.eq(repeated.value.fetched, false, "no new revision")
        ctx.eq(#repeated.value.session.revisions, 1)
      end)
    end,
  },

  {
    name = "successive heads keep session identity and retain old revisions and owned refs",
    tags = { "EFW-015", "M2" },
    run = function(ctx)
      with_cleanup(function(defer)
        local repo = repo_fixture.init("efw015-heads")
        defer(repo.cleanup)
        repo.write("a.txt", { "base" })
        repo.git({ "add", "--", "." })
        repo.git({ "commit", "-q", "-m", "base" })
        local base = repo.head()
        repo.git({ "checkout", "-q", "-b", "feature" })
        repo.write("a.txt", { "one" })
        repo.git({ "commit", "-q", "-am", "one" })
        local first_head = repo.head()

        local first = open_pr(ctx, {
          cwd = repo.dir,
          number = 1,
          hostname = "github.com",
          owner = "base",
          repo = "repo",
          transport = fake_transport(function()
            return metadata(repo, first_head, base)
          end),
        })
        ctx.truthy(first.ok, "first PR")
        local first_session = first.value.session
        local first_revision = vim.deepcopy(first_session.revisions[1])
        local first_refs = vim.deepcopy(first_session.owned_resources)

        repo.write("a.txt", { "two" })
        repo.git({ "commit", "-q", "-am", "two" })
        local second_head = repo.head()
        local second = open_pr(ctx, {
          cwd = repo.dir,
          number = 1,
          hostname = "github.com",
          owner = "base",
          repo = "repo",
          transport = fake_transport(function()
            return metadata(repo, second_head, base)
          end),
        })
        ctx.truthy(second.ok, "second head")
        ctx.eq(second.value.session.id, first_session.id, "stable session ID")
        ctx.eq(#second.value.session.revisions, 2)
        ctx.truthy(
          vim.deep_equal(second.value.session.revisions[1], first_revision),
          "old revision immutable"
        )
        ctx.eq(second.value.session.comparison.head_oid, second_head)
        for _, resource in ipairs(first_refs) do
          if resource.kind == "git_ref" then
            ctx.truthy(repo.git({ "rev-parse", resource.ref }).stdout ~= "", "old ref retained")
          end
        end

        repo.git({ "commit", "--amend", "-q", "-m", "force push" })
        local forced_head = repo.head()
        local forced = open_pr(ctx, {
          cwd = repo.dir,
          number = 1,
          hostname = "github.com",
          owner = "base",
          repo = "repo",
          transport = fake_transport(function()
            return metadata(repo, forced_head, base)
          end),
        })
        ctx.truthy(forced.ok, "force push")
        ctx.eq(forced.value.session.id, first_session.id, "force push keeps session")
        ctx.eq(#forced.value.session.revisions, 3)
        ctx.neq(forced_head, second_head, "heads differ")
      end)
    end,
  },

  {
    name = "metadata races and missing history are explained without guessed revisions",
    tags = { "EFW-015", "M2" },
    run = function(ctx)
      with_cleanup(function(defer)
        local repo = repo_fixture.init("efw015-race")
        defer(repo.cleanup)
        repo.write("a.txt", { "base" })
        repo.git({ "add", "--", "." })
        repo.git({ "commit", "-q", "-m", "base" })
        local base = repo.head()
        repo.git({ "checkout", "-q", "-b", "feature" })
        repo.write("a.txt", { "head" })
        repo.git({ "commit", "-q", "-am", "head" })
        local head = repo.head()
        repo.git({ "checkout", "-q", "main" })

        local racing = fake_transport(function(call)
          if call == 1 then
            return metadata(repo, head, base, "first")
          end
          local moved = vim.deepcopy(head)
          moved = moved:sub(1, 39) .. (moved:sub(40) == "a" and "b" or "a")
          return metadata(repo, moved, base, "moved")
        end)
        local raced = open_pr(ctx, {
          cwd = repo.dir,
          number = 1,
          hostname = "github.com",
          owner = "base",
          repo = "repo",
          transport = racing,
        })
        ctx.eq(raced.error.code, "provider_metadata_changed")
        local discovered = ctx.await(function(done)
          return require("review.git").discover({ cwd = repo.dir }, done)
        end, 15000).value
        local listed = session_store.list_sessions({ repository = discovered })
        ctx.eq(listed.value.count, 0, "race creates no session")

        local missing_base = fake_transport(function()
          return metadata(repo, head, string.rep("0", 40))
        end)
        local missing = open_pr(ctx, {
          cwd = repo.dir,
          number = 1,
          hostname = "github.com",
          owner = "base",
          repo = "repo",
          transport = missing_base,
        })
        ctx.truthy(missing.error.code == "fetch_failed" or missing.error.code == "missing_object")
      end)
    end,
  },
}
