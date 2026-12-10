-- EFW-014 coverage: GitHub destination resolution, injectable gh transport,
-- error mapping, cancellation, and offline allowlist.

local commands = require("review.commands")
local github = require("review.providers.github")
local transport_mod = require("review.providers.github_transport")
local repo_fixture = require("tests.fixtures.repo")
local process_fixture = require("tests.fixtures.process")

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

local function resolve(ctx, opts)
  return ctx.await(function(done)
    return github.resolve(opts, done)
  end, 15000)
end

local function fake_exec(handler)
  local calls = {}
  local pending = nil
  local killed = false
  local function exec(command, opts, on_exit)
    calls[#calls + 1] = {
      command = vim.deepcopy(command),
      opts = vim.deepcopy(opts),
    }
    local response = handler(command, opts, calls[#calls])
    if response and response.defer then
      pending = on_exit
      return {
        kill = function(_, signal)
          killed = true
          response.signal = signal
        end,
      }
    end
    on_exit(response or { code = 0, stdout = "{}", stderr = "" })
    return { kill = function() end }
  end
  return exec, calls, function()
    return pending, killed
  end
end

return {
  {
    name = "PR URLs and fork/upstream remotes resolve the intended destination",
    tags = { "EFW-014", "M2" },
    run = function(ctx)
      with_cleanup(function(defer)
        local repo = repo_fixture.init("efw014-remotes")
        defer(repo.cleanup)
        repo.git({ "remote", "add", "origin", "https://github.com/fork/repo.git" })
        repo.git({ "remote", "add", "upstream", "https://github.com/base/repo.git" })

        local inferred = resolve(ctx, { cwd = repo.dir, number = 42 })
        ctx.truthy(inferred.ok, "inferred resolve: " .. vim.inspect(inferred.error))
        ctx.eq(inferred.value.hostname, "github.com")
        ctx.eq(inferred.value.owner, "base")
        ctx.eq(inferred.value.repo, "repo")
        ctx.eq(inferred.value.number, 42)
        ctx.eq(inferred.value.source, "upstream")

        local explicit_url = resolve(ctx, {
          cwd = repo.dir,
          url = "https://github.com/other/project/pull/7",
        })
        ctx.truthy(explicit_url.ok, "explicit URL")
        ctx.eq(explicit_url.value.owner, "other")
        ctx.eq(explicit_url.value.repo, "project")
        ctx.eq(explicit_url.value.number, 7)
        ctx.eq(explicit_url.value.source, "explicit_url")

        local override = resolve(ctx, {
          cwd = repo.dir,
          number = 9,
          hostname = "ghe.example.com",
          owner = "team",
          repo = "service",
        })
        ctx.truthy(override.ok, "explicit override")
        ctx.eq(override.value.hostname, "ghe.example.com")
        ctx.eq(override.value.source, "explicit")

        local only_origin = repo_fixture.init("efw014-origin")
        defer(only_origin.cleanup)
        only_origin.git({ "remote", "add", "origin", "git@ghe.example.com:team/service.git" })
        local origin = resolve(ctx, { cwd = only_origin.dir, pr = "#12" })
        ctx.truthy(origin.ok, "ssh origin")
        ctx.eq(origin.value.hostname, "ghe.example.com")
        ctx.eq(origin.value.owner, "team")
        ctx.eq(origin.value.number, 12)
        ctx.eq(origin.value.source, "origin")

        local ambiguous = repo_fixture.init("efw014-ambiguous")
        defer(ambiguous.cleanup)
        ambiguous.git({ "remote", "add", "one", "https://github.com/one/repo.git" })
        ambiguous.git({ "remote", "add", "two", "https://github.com/two/repo.git" })
        local ambiguous_result = resolve(ctx, { cwd = ambiguous.dir, number = 3 })
        ctx.eq(ambiguous_result.error.code, "repository_ambiguous")
        ctx.eq(#ambiguous_result.error.details.candidates, 2)

        local missing = repo_fixture.init("efw014-missing")
        defer(missing.cleanup)
        local unresolved = resolve(ctx, { cwd = missing.dir, number = 1 })
        ctx.eq(unresolved.error.code, "repository_unresolved")

        ctx.eq(github.parse_url("not a url").error.code, "invalid_url")
        local parsed = github.parse_remote("ssh://git@github.com/org/repo.git")
        ctx.eq(parsed.hostname, "github.com")
        ctx.eq(parsed.owner, "org")
        ctx.eq(parsed.repo, "repo")
      end)
    end,
  },

  {
    name = "transport builds argument arrays, pins the API version, and maps remote errors",
    tags = { "EFW-014", "M2" },
    run = function(ctx)
      local exec, calls = fake_exec(function()
        return { code = 0, stdout = '{"ok":true}', stderr = "" }
      end)
      local transport = transport_mod.new({ exec = exec, cwd = "/tmp", timeout = 1000 })
      local response = ctx.await(function(done)
        return transport.rest_get("/repos/base/repo/pulls/1", {
          hostname = "ghe.example.com",
          paginate = true,
        }, done)
      end, 5000)
      ctx.truthy(response.ok, "transport response")
      ctx.eq(response.value.data.ok, true)
      local call = calls[1]
      ctx.eq(call.command[1], "gh")
      ctx.eq(call.command[2], "api")
      ctx.truthy(vim.tbl_contains(call.command, "/repos/base/repo/pulls/1"))
      ctx.truthy(vim.tbl_contains(call.command, "X-GitHub-Api-Version: 2022-11-28"))
      ctx.truthy(vim.tbl_contains(call.command, "--paginate"))
      ctx.eq(call.opts.env.GH_HOST, "ghe.example.com")
      ctx.eq(call.opts.env.GH_PROMPT_DISABLED, "1")

      local graph_exec, graph_calls = fake_exec(function()
        return { code = 0, stdout = '{"data":{}}', stderr = "" }
      end)
      local graph = transport_mod.new({ exec = graph_exec })
      local graph_response = ctx.await(function(done)
        return graph.graphql("query { viewer { login } }", { first = 5 }, { hostname = "github.com" }, done)
      end, 5000)
      ctx.truthy(graph_response.ok, "graphql response")
      ctx.truthy(vim.tbl_contains(graph_calls[1].command, "graphql"))
      ctx.truthy(vim.tbl_contains(graph_calls[1].command, "--input"))
      local graph_body = vim.json.decode(graph_calls[1].opts.stdin)
      ctx.eq(graph_body.query, "query { viewer { login } }")
      ctx.eq(graph_body.variables.first, 5)

      local cases = {
        { stderr = "gh auth login required", code = "auth_required" },
        { stderr = "API rate limit exceeded", code = "rate_limited" },
        { stderr = "HTTP 404: Not Found", code = "not_found" },
        { stderr = "HTTP 422: Validation Failed", code = "validation" },
        { stderr = "HTTP 403: Forbidden", code = "permission_denied" },
        { stderr = "Could not resolve host: github.com", code = "network_error" },
        { stderr = "boom", code = "provider_error" },
      }
      for _, case in ipairs(cases) do
        local error_exec = fake_exec(function()
          return { code = 1, stdout = "", stderr = case.stderr }
        end)
        local error_transport = transport_mod.new({ exec = error_exec })
        local result = ctx.await(function(done)
          return error_transport.rest_get("/x", {}, done)
        end, 5000)
        ctx.eq(result.error.code, case.code, case.stderr)
        ctx.truthy(result.error.details.request, "request metadata")
      end

      local invalid_exec = fake_exec(function()
        return { code = 0, stdout = "not json", stderr = "" }
      end)
      local invalid = transport_mod.new({ exec = invalid_exec })
      local invalid_result = ctx.await(function(done)
        return invalid.rest_get("/x", {}, done)
      end, 5000)
      ctx.eq(invalid_result.error.code, "provider_invalid_response")

      local missing_exec = function()
        error("gh: command not found")
      end
      local missing_transport = transport_mod.new({ exec = missing_exec })
      local missing_result = ctx.await(function(done)
        return missing_transport.rest_get("/x", {}, done)
      end, 5000)
      ctx.eq(missing_result.error.code, "gh_missing")
    end,
  },

  {
    name = "transport cancellation completes once with in-flight uncertainty",
    tags = { "EFW-014", "M2" },
    run = function(ctx)
      local exec, _, pending = fake_exec(function()
        return { defer = true }
      end)
      local transport = transport_mod.new({ exec = exec })
      local results = {}
      local handle = transport.rest_get("/repos/o/r/pulls/1", {}, function(result)
        results[#results + 1] = result
      end)
      ctx.eq(#results, 0, "deferred response")
      ctx.truthy(handle.cancel(), "cancel")
      ctx.eq(#results, 1, "cancel callback once")
      ctx.eq(results[1].error.code, "cancelled")
      ctx.eq(results[1].error.details.in_flight, true)
      ctx.eq(results[1].error.details.uncertain, true)
      local on_exit, killed = pending()
      ctx.truthy(killed, "process killed")
      ctx.truthy(on_exit, "pending completion captured")
      on_exit({ code = 0, stdout = "{}", stderr = "" })
      ctx.eq(#results, 1, "late completion ignored")
      ctx.falsy(handle.cancel(), "second cancel")
    end,
  },

  {
    name = "setup, status, and local parsing invoke no network transport",
    tags = { "EFW-014", "M2" },
    run = function(ctx)
      local recorder = process_fixture.record()
      require("review").setup()
      commands.dispatch("status")
      commands.parse("start --name local")
      github.parse_url("https://github.com/base/repo/pull/1")
      transport_mod.is_network_action("publish")
      ctx.eq(transport_mod.is_network_action("start"), false)
      ctx.eq(transport_mod.is_network_action("refresh"), false)
      ctx.eq(transport_mod.is_network_action("pr"), true)
      recorder.restore()
      ctx.eq(#recorder.calls, 0, "no process/network call")
    end,
  },
}
