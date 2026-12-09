-- EFW-037 coverage: explicit PR creation, pushed-branch verification, preview
-- cancellation, draft semantics, lost-response reconciliation, and no leaks.

local contracts = require("review.contracts")
local lifecycle = require("review.lifecycle")
local pr_create = require("review.pr_create")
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

local function choose(ctx, fn, opts)
  return ctx.await(function(done)
    return fn(opts, done)
  end, 30000)
end

local function setup(ctx, prefix)
  local repo = repo_fixture.init(prefix)
  repo.write("a.txt", { "one", "two" })
  repo.git({ "add", "--", "." })
  repo.git({ "commit", "-q", "-m", "base" })
  local base = repo.head()
  repo.git({ "checkout", "-q", "-b", "feature" })
  repo.write("a.txt", { "one", "two", "feature" })
  repo.git({ "commit", "-q", "-am", "feature" })
  local head = repo.head()
  local repository = ctx.await(function(done)
    return require("review.git").discover({ cwd = repo.dir }, done)
  end, 15000).value
  local root = store.resolve_root({ repository = repository }).value
  return repo, repository, root, base, head
end

local function create(ctx, preview, opts)
  return ctx.await(function(done)
    return pr_create.create(preview, opts, done)
  end, 30000)
end

local function fake_transport(handler)
  local calls = { reads = {}, writes = {}, graphql = {} }
  local transport = {}
  function transport.rest_get(path, opts, callback)
    calls.reads[#calls.reads + 1] = { path = path, opts = opts }
    callback(handler("read", "GET", path, nil))
    return { cancel = function() return true end }
  end
  function transport.rest_write(method, path, body, opts, callback)
    calls.writes[#calls.writes + 1] = { method = method, path = path, body = body, opts = opts }
    callback(handler("write", method, path, body))
    return { cancel = function() return true end }
  end
  function transport.graphql(query, variables, opts, callback)
    calls.graphql[#calls.graphql + 1] = { query = query, variables = variables }
    callback(contracts.err("invalid_request", "unexpected GraphQL"))
    return { cancel = function() return true end }
  end
  return transport, calls
end

local function prepare_opts(repo, root, extra)
  local value = {
    cwd = repo.dir,
    storage_root = root,
    hostname = "github.com",
    owner = "base",
    repo = "repo",
    base = "main",
    head = "feature",
    title = "Explicit title",
    body = "User-composed body",
    draft_pr = true,
    request_id = "create-one",
  }
  for key, item in pairs(extra or {}) do
    value[key] = item
  end
  return value
end

local function branch_response(sha)
  return contracts.ok({ data = { name = "feature", commit = { sha = sha } } })
end

local function pr_response(number, url)
  return contracts.ok({
    data = {
      number = number,
      html_url = url,
      state = "open",
      title = "Explicit title",
      body = "User-composed body",
      head = { ref = "feature" },
      base = { ref = "main" },
    },
  })
end

return {
  {
    name = "pushed branches create exactly the user-composed draft PR and cancel sends nothing",
    tags = { "EFW-037", "M6" },
    run = function(ctx)
      with_cleanup(function(defer)
        local repo, _, root, _, head = setup(ctx, "efw037-create")
        defer(repo.cleanup)
        defer(function()
          lifecycle.disable()
        end)
        local transport, calls = fake_transport(function(kind, method, path, body)
          if kind == "read" then
            return branch_response(head)
          elseif method == "POST" and path == "/repos/base/repo/pulls" then
            return pr_response(42, "https://github.com/base/repo/pull/42")
          end
          return contracts.err("invalid_request", "unexpected call")
        end)
        local prepared = choose(ctx, pr_create.prepare, prepare_opts(repo, root, { transport = transport }))
        ctx.truthy(prepared.ok, "prepare: " .. vim.inspect(prepared.error))
        ctx.eq(prepared.value.draft, true)
        ctx.eq(prepared.value.title, "Explicit title")
        ctx.eq(prepared.value.body, "User-composed body")
        ctx.eq(prepared.value.remote_head_sha, head)
        ctx.eq(prepared.value.local_head_sha, head)
        local payload = prepared.value.payload
        ctx.eq(payload.title, "Explicit title")
        ctx.eq(payload.body, "User-composed body")
        ctx.eq(payload.head, "feature")
        ctx.eq(payload.base, "main")
        ctx.eq(payload.draft, true)
        ctx.eq(transport ~= nil, true)

        local preview = pr_create.render_preview(prepared.value)
        local text = table.concat(preview, "\n")
        ctx.match(text, "draft: yes")
        ctx.match(text, "User%-composed body")

        local opened = pr_create.open_preview(prepared.value, {
          on_create = function(_, done)
            done(contracts.err("invalid_request", "must not create on cancel"))
          end,
        })
        ctx.truthy(opened.ok)
        lifecycle.disable()
        ctx.eq(#calls.writes, 0, "cancel preview creates no PR")

        local created = create(ctx, prepared.value, { transport = transport })
        ctx.truthy(created.ok, "create: " .. vim.inspect(created.error))
        ctx.eq(created.value.locator.number, 42)
        ctx.eq(created.value.locator.url, "https://github.com/base/repo/pull/42")
        ctx.eq(created.value.creation.state, "acknowledged")
        ctx.eq(#calls.writes, 1)
        ctx.eq(calls.writes[1].path, "/repos/base/repo/pulls")
        ctx.eq(calls.writes[1].body.title, "Explicit title")
        ctx.eq(calls.writes[1].body.body, "User-composed body")
        ctx.eq(calls.writes[1].body.head, "feature")
        ctx.eq(calls.writes[1].body.base, "main")
        ctx.eq(calls.writes[1].body.draft, true)
        ctx.eq(#calls.graphql, 0, "creation does not publish review operations")
        local duplicate = create(ctx, prepared.value, { transport = transport })
        ctx.truthy(duplicate.ok)
        ctx.eq(duplicate.value.duplicate, true)
        ctx.eq(#calls.writes, 1, "acknowledged creation is idempotent")
      end)
    end,
  },

  {
    name = "unpushed or diverged branches fail with actionable Git steps and no mutation",
    tags = { "EFW-037", "M6" },
    run = function(ctx)
      with_cleanup(function(defer)
        local repo, _, root, _, head = setup(ctx, "efw037-unpushed")
        defer(repo.cleanup)
        local missing_transport, missing_calls = fake_transport(function()
          return contracts.err("not_found", "branch not found", { status = 404 })
        end)
        local missing = choose(ctx, pr_create.prepare, prepare_opts(repo, root, {
          transport = missing_transport,
          request_id = "missing",
        }))
        ctx.eq(missing.error.code, "branch_not_pushed")
        ctx.match(missing.error.details.command, "git push")
        ctx.eq(#missing_calls.writes, 0, "no push or creation mutation")

        local old_head = "0000000000000000000000000000000000000000"
        local diverged_transport, diverged_calls = fake_transport(function()
          return branch_response(old_head)
        end)
        local diverged = choose(ctx, pr_create.prepare, prepare_opts(repo, root, {
          transport = diverged_transport,
          request_id = "diverged",
        }))
        ctx.eq(diverged.error.code, "branch_not_pushed")
        ctx.eq(diverged.error.details.remote_sha, old_head)
        ctx.eq(diverged.error.details.local_sha, head)
        ctx.eq(#diverged_calls.writes, 0)

        local missing_base_opts = prepare_opts(repo, root, {
          transport = missing_transport,
          request_id = "missing-base",
        })
        missing_base_opts.base = nil
        local missing_base = choose(ctx, pr_create.prepare, missing_base_opts)
        ctx.eq(missing_base.error.code, "invalid_request")
        ctx.eq(#missing_calls.reads, 1, "missing base fails before provider reads")
      end)
    end,
  },

  {
    name = "lost creation responses reconcile before retry and ambiguous matches stay unresolved",
    tags = { "EFW-037", "M6" },
    run = function(ctx)
      with_cleanup(function(defer)
        local repo, _, root, _, head = setup(ctx, "efw037-lost")
        defer(repo.cleanup)
        local writes = 0
        local transport, calls = fake_transport(function(kind, method, path)
          if kind == "read" and path:find("/branches/", 1, true) then
            return branch_response(head)
          elseif kind == "read" and path:find("/pulls?", 1, true) then
            return contracts.ok({
              data = {
                {
                  number = 77,
                  html_url = "https://github.com/base/repo/pull/77",
                  title = "Explicit title",
                  head = { ref = "feature" },
                  base = { ref = "main" },
                },
              },
            })
          elseif method == "POST" and path == "/repos/base/repo/pulls" then
            writes = writes + 1
            return contracts.err("network_error", "lost response", { uncertain = true, in_flight = true })
          end
          return contracts.err("invalid_request", "unexpected")
        end)
        local prepared = choose(ctx, pr_create.prepare, prepare_opts(repo, root, {
          transport = transport,
          request_id = "lost-create",
        }))
        ctx.truthy(prepared.ok, "prepare lost")
        local first = create(ctx, prepared.value, { transport = transport })
        ctx.eq(first.error.code, "reconciliation_required")
        ctx.eq(first.error.details.creation.state, "uncertain")
        local retry = create(ctx, prepared.value, { transport = transport })
        ctx.eq(retry.error.code, "reconciliation_required")
        ctx.eq(writes, 1, "retry before reconciliation sends nothing")

        local reconciled = choose(ctx, pr_create.reconcile_creation, {
          storage_root = root,
          request_id = "lost-create",
          transport = transport,
        })
        ctx.truthy(reconciled.ok, "reconcile creation: " .. vim.inspect(reconciled.error))
        ctx.eq(reconciled.value.reconciled, true)
        ctx.eq(reconciled.value.locator.number, 77)
        ctx.eq(reconciled.value.creation.state, "acknowledged")
        local duplicate = create(ctx, prepared.value, { transport = transport })
        ctx.truthy(duplicate.ok)
        ctx.eq(duplicate.value.duplicate, true)
        ctx.eq(writes, 1, "reconciled creation is not recreated")

        local ambiguous_transport = fake_transport(function(kind, _, path)
          if kind == "read" and path:find("/branches/", 1, true) then
            return branch_response(head)
          elseif kind == "read" and path:find("/pulls?", 1, true) then
            return contracts.ok({
              data = {
                { number = 1, title = "Explicit title", head = { ref = "feature" }, base = { ref = "main" } },
                { number = 2, title = "Explicit title", head = { ref = "feature" }, base = { ref = "main" } },
              },
            })
          elseif path == "/repos/base/repo/pulls" then
            return contracts.err("network_error", "lost", { uncertain = true })
          end
          return contracts.err("invalid_request", "unexpected")
        end)
        local other_prepared = choose(ctx, pr_create.prepare, prepare_opts(repo, root, {
          transport = ambiguous_transport,
          request_id = "ambiguous-create",
        }))
        ctx.truthy(other_prepared.ok)
        local lost = create(ctx, other_prepared.value, { transport = ambiguous_transport })
        ctx.eq(lost.error.code, "reconciliation_required")
        local ambiguous = choose(ctx, pr_create.reconcile_creation, {
          storage_root = root,
          request_id = "ambiguous-create",
          transport = ambiguous_transport,
        })
        ctx.eq(ambiguous.value.reconciled, false)
        ctx.eq(ambiguous.value.reason, "ambiguous")
      end)
    end,
  },

  {
    name = "ambiguous destinations and provider permission failures send no PR mutation",
    tags = { "EFW-037", "M6" },
    run = function(ctx)
      with_cleanup(function(defer)
        local repo, _, root, _, head = setup(ctx, "efw037-errors")
        defer(repo.cleanup)
        repo.git({ "remote", "add", "one", "https://github.com/one/repo.git" })
        repo.git({ "remote", "add", "two", "https://github.com/two/repo.git" })
        local ambiguous_transport, ambiguous_calls = fake_transport(function()
          return contracts.err("invalid_request", "destination should resolve first")
        end)
        local ambiguous = choose(ctx, pr_create.prepare, {
          cwd = repo.dir,
          storage_root = root,
          base = "main",
          head = "feature",
          title = "Explicit title",
          body = "User-composed body",
          transport = ambiguous_transport,
          request_id = "ambiguous-dest",
        })
        ctx.eq(ambiguous.error.code, "repository_ambiguous")
        ctx.eq(#ambiguous_calls.reads, 0)
        ctx.eq(#ambiguous_calls.writes, 0)

        local denied_transport, denied_calls = fake_transport(function(kind, method, path)
          if kind == "read" then
            return branch_response(head)
          elseif method == "POST" then
            return contracts.err("permission_denied", "cannot create", { status = 403 })
          end
          return contracts.err("invalid_request", "unexpected")
        end)
        local prepared = choose(ctx, pr_create.prepare, prepare_opts(repo, root, {
          transport = denied_transport,
          request_id = "denied",
        }))
        ctx.truthy(prepared.ok)
        local denied = create(ctx, prepared.value, { transport = denied_transport })
        ctx.eq(denied.error.code, "permission_denied")
        ctx.eq(#denied_calls.writes, 1)
        ctx.eq(denied_calls.writes[1].path, "/repos/base/repo/pulls")
        ctx.eq(denied_calls.writes[1].body.body, "User-composed body")
        local record = choose(ctx, pr_create.reconcile_creation, {
          storage_root = root,
          request_id = "denied",
          locator = { number = 999 },
        })
        ctx.truthy(record.ok, "explicit reconciliation locator")
      end)
    end,
  },
}
