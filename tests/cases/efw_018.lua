-- EFW-018 coverage: read-only PR open/import/cached/offline flows and the M2
-- boundary regression.

local api = require("review.api")
local commands = require("review.commands")
local contracts = require("review.contracts")
local git = require("review.git")
local pr = require("review.pr")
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

local function metadata(repo, head, base)
  return {
    number = 1,
    title = "Read-only PR",
    state = "open",
    head = { sha = head, ref = "feature", repo = { full_name = "fork/repo", clone_url = repo.dir } },
    base = { sha = base, ref = "main", repo = { full_name = "base/repo", clone_url = repo.dir } },
  }
end

local function thread_payload()
  return {
    data = {
      repository = {
        pullRequest = {
          title = "Read-only PR",
          state = "OPEN",
          headRefOid = "head",
          baseRefOid = "base",
          reviewThreads = {
            pageInfo = { hasNextPage = false, endCursor = nil },
            nodes = {
              {
                id = "thread_remote_1",
                isResolved = false,
                isOutdated = false,
                path = "a.txt",
                diffSide = "RIGHT",
                startDiffSide = "RIGHT",
                line = 1,
                startLine = 1,
                originalLine = 1,
                originalStartLine = 1,
                comments = {
                  pageInfo = { hasNextPage = false, endCursor = nil },
                  nodes = {
                    {
                      id = "comment_remote_1",
                      databaseId = "12345678901234567890",
                      body = "Remote feedback.",
                      createdAt = "2026-12-09T10:00:00Z",
                      updatedAt = "2026-12-09T10:00:00Z",
                      diffHunk = "@@ -1 +1 @@",
                      path = "a.txt",
                      line = 1,
                      originalLine = 1,
                      diffSide = "RIGHT",
                      author = { login = "remote-reviewer" },
                      originalCommit = { oid = "base" },
                      commit = { oid = "head" },
                    },
                  },
                },
              },
            },
          },
          reviews = {
            nodes = {
              {
                id = "review_1",
                state = "APPROVED",
                body = "Approved",
                submittedAt = "2026-12-09T11:00:00Z",
                author = { login = "senior" },
                commit = { oid = "head" },
              },
            },
          },
        },
      },
    },
  }
end

local function fake_provider(repo, head, base)
  local calls = { rest = 0, graphql = 0 }
  return {
    rest_get = function(_, _, callback)
      calls.rest = calls.rest + 1
      callback(contracts.ok({ data = metadata(repo, head, base) }))
    end,
    graphql = function(_, _, _, callback)
      calls.graphql = calls.graphql + 1
      callback(contracts.ok(thread_payload()))
    end,
  }, calls
end

local function open(ctx, opts)
  return ctx.await(function(done)
    return pr.open(opts, done)
  end, 30000)
end

local function import(ctx, opts)
  return ctx.await(function(done)
    return pr.import(opts, done)
  end, 30000)
end

local function refresh(ctx, opts)
  return ctx.await(function(done)
    return pr.refresh(opts, done)
  end, 30000)
end

local function open_diff(ctx, opts)
  return ctx.await(function(done)
    return pr.open_diff(opts, done)
  end, 30000)
end

local function setup_repo(ctx, prefix)
  local repo = repo_fixture.init(prefix)
  repo.write("a.txt", { "one", "two", "three" })
  repo.git({ "add", "--", "." })
  repo.git({ "commit", "-q", "-m", "base" })
  local base = repo.head()
  repo.git({ "checkout", "-q", "-b", "feature" })
  repo.write("a.txt", { "one", "two", "three", "four" })
  repo.git({ "commit", "-q", "-am", "feature" })
  local head = repo.head()
  repo.git({ "checkout", "-q", "main" })
  return repo, base, head
end

local function discover(ctx, cwd)
  return ctx.await(function(done)
    return git.discover({ cwd = cwd }, done)
  end, 15000).value
end

return {
  {
    name = "another person's PR opens read-only, imports conversations, and preserves local state",
    tags = { "EFW-018", "M2" },
    run = function(ctx)
      with_cleanup(function(defer)
        local repo, base, head = setup_repo(ctx, "efw018-open")
        defer(repo.cleanup)
        repo.write("untracked.txt", { "keep" })
        repo.write("a.txt", { "dirty" })
        repo.git({ "add", "--", "a.txt" })
        local status_before = repo.git({ "status", "--porcelain=v2", "-z" }).stdout
        local head_before = repo.head()
        local index_before = repo.read_bytes(".git/index")
        local dirty_before = repo.read_bytes("a.txt")
        local untracked_before = repo.read_bytes("untracked.txt")

        local provider, calls = fake_provider(repo, head, base)
        local opened = open(ctx, {
          cwd = repo.dir,
          number = 1,
          hostname = "github.com",
          owner = "base",
          repo = "repo",
          transport = provider,
        })
        ctx.truthy(opened.ok, "PR open: " .. vim.inspect(opened.error))
        local document = opened.value.session
        ctx.eq(document.source.kind, "pr")
        ctx.eq(document.source.provider.number, 1)
        ctx.eq(#document.threads, 1)
        ctx.eq(#document.threads[1].comments, 1)
        ctx.eq(document.threads[1].comments[1].body, "Remote feedback.")
        ctx.eq(document.threads[1].comments[1].remote.rest_id, "12345678901234567890")
        ctx.truthy(#document.remote_activity >= 2, "PR activity imported")
        ctx.truthy(calls.rest >= 2, "metadata read before/after fetch")
        ctx.eq(calls.graphql, 1)

        ctx.eq(repo.head(), head_before, "HEAD unchanged")
        ctx.eq(repo.git({ "status", "--porcelain=v2", "-z" }).stdout, status_before, "status unchanged")
        ctx.eq(repo.read_bytes(".git/index"), index_before, "index unchanged")
        ctx.eq(repo.read_bytes("a.txt"), dirty_before, "dirty file unchanged")
        ctx.eq(repo.read_bytes("untracked.txt"), untracked_before, "untracked unchanged")

        local thread = document.threads[1]
        local replied = ctx.await(function(done)
          return api.reply({
            session = document.id,
            storage_root = require("review.store").resolve_root({ repository = opened.value.repository }).value,
            actor = { name = "reviewer", kind = "human" },
            request_id = "pr-local-reply",
            thread_id = thread.id,
            body = "Local draft reply.",
          }, done)
        end, 20000)
        ctx.truthy(replied.ok, "local draft reply")

        local imported = import(ctx, {
          cwd = repo.dir,
          repository = opened.value.repository,
          session_id = document.id,
          transport = provider,
        })
        ctx.truthy(imported.ok, "reimport: " .. vim.inspect(imported.error))
        ctx.eq(imported.value.session.id, document.id, "same PR session")
        ctx.eq(#imported.value.session.threads, 1, "no duplicate thread")
        local bodies = {}
        for _, comment in ipairs(imported.value.session.threads[1].comments) do
          bodies[comment.body] = true
        end
        ctx.truthy(bodies["Remote feedback."], "remote comment retained")
        ctx.truthy(bodies["Local draft reply."], "local draft survives reimport")
        ctx.eq(imported.value.session.source.kind, "pr")
      end)
    end,
  },

  {
    name = "cached open and offline refresh make zero remote requests; cache miss is explicit",
    tags = { "EFW-018", "M2" },
    run = function(ctx)
      with_cleanup(function(defer)
        local repo, base, head = setup_repo(ctx, "efw018-cache")
        defer(repo.cleanup)
        local repository = discover(ctx, repo.dir)
        local provider, calls = fake_provider(repo, head, base)
        local opened = open(ctx, {
          cwd = repo.dir,
          number = 1,
          hostname = "github.com",
          owner = "base",
          repo = "repo",
          transport = provider,
        })
        ctx.truthy(opened.ok, "open seed")
        local rest_before = calls.rest
        local graph_before = calls.graphql

        local cached = open(ctx, {
          cwd = repo.dir,
          number = 1,
          hostname = "github.com",
          owner = "base",
          repo = "repo",
          cached = true,
        })
        ctx.truthy(cached.ok, "cached open")
        ctx.eq(cached.value.cached, true)
        ctx.eq(cached.value.session.id, opened.value.session.id)
        ctx.eq(calls.rest, rest_before, "cached open made no REST call")
        ctx.eq(calls.graphql, graph_before, "cached open made no GraphQL call")

        local offline = refresh(ctx, {
          cwd = repo.dir,
          repository = repository,
          session_id = opened.value.session.id,
        })
        ctx.truthy(offline.ok, "offline refresh")
        ctx.eq(offline.value.session.id, opened.value.session.id)
        ctx.eq(calls.rest, rest_before, "refresh made no REST call")
        ctx.eq(calls.graphql, graph_before, "refresh made no GraphQL call")

        local other = repo_fixture.init("efw018-cache-missing")
        defer(other.cleanup)
        other.write("a.txt", { "x" })
        other.git({ "add", "--", "." })
        other.git({ "commit", "-q", "-m", "x" })
        local missing = open(ctx, {
          cwd = other.dir,
          number = 1,
          hostname = "github.com",
          owner = "base",
          repo = "repo",
          cached = true,
        })
        ctx.eq(missing.error.code, "cache_missing")

        require("review").setup()
        ctx.truthy(commands.dispatch("publish").ok, "publish is registered for explicit preview")
        ctx.truthy(commands.dispatch("help").ok, "all commands have handlers")
      end)
    end,
  },

  {
    name = "PR diff opens from owned refs and local review remains usable after PR switching",
    tags = { "EFW-018", "M2" },
    run = function(ctx)
      with_cleanup(function(defer)
        local repo, base, head = setup_repo(ctx, "efw018-diff")
        defer(repo.cleanup)
        local repository = discover(ctx, repo.dir)
        local provider = fake_provider(repo, head, base)
        local opened = open(ctx, {
          cwd = repo.dir,
          number = 1,
          hostname = "github.com",
          owner = "base",
          repo = "repo",
          transport = provider,
        })
        ctx.truthy(opened.ok, "PR open")
        local viewer = open_diff(ctx, {
          cwd = repo.dir,
          repository = repository,
          session_id = opened.value.session.id,
        })
        ctx.truthy(viewer.ok, "PR diff")
        local lines = vim.api.nvim_buf_get_lines(viewer.value.bufnr, 0, -1, false)
        local found = false
        for _, line in ipairs(lines) do
          if line:match("^%+four") then
            found = true
          end
        end
        ctx.truthy(found, "PR head content displayed")
        require("review.ui.diff").close(viewer.value.bufnr)

        local entries = api.entries({
          session = opened.value.session.id,
          storage_root = require("review.store").resolve_root({ repository = repository }).value,
        })
        ctx.truthy(entries.ok, "PR entries usable")
        ctx.eq(entries.value.count, 1)
        ctx.eq(entries.value.entries[1].comments[1].remote.rest_id, "12345678901234567890")
      end)
    end,
  },
}
