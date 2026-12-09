-- EFW-001 bootstrap coverage: contracts, setup idempotence, fixtures, and the
-- headless runner itself.

local H = require("tests.harness")
local contracts = require("review.contracts")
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

return {
  {
    name = "require and setup are resource-free and idempotent",
    tags = { "EFW-001", "M0" },
    run = function(ctx)
      with_cleanup(function(defer)
        local temp = ctx.temp_dir("efw001-setup")
        defer(function()
          ctx.rmrf(temp)
        end)

        local previous_cwd = vim.fn.getcwd()
        vim.fn.chdir(temp)
        defer(function()
          vim.fn.chdir(previous_cwd)
        end)

        local storage = temp .. "/store"
        local before = ctx.editor_snapshot()
        local recorder = process_fixture.record()
        defer(recorder.restore)

        local review = require("review")
        local first = review.setup({ storage = { root = storage } })
        ctx.truthy(first.ok, "first setup")
        ctx.eq(first.value.storage.root, storage, "configured storage root")

        local second = review.setup()
        ctx.truthy(second.ok, "second setup")
        ctx.eq(second.value.storage.root, storage, "second setup preserves configuration")

        local third = review.setup({ storage = { root = storage } })
        ctx.truthy(third.ok, "third setup")
        ctx.eq(third.value.storage.root, storage, "third setup preserves configuration")

        recorder.restore()
        local after = ctx.editor_snapshot()
        ctx.assert_no_editor_resources(before, after, "setup")
        ctx.eq(#recorder.calls, 0, "process/network calls")
        ctx.eq(vim.fn.isdirectory(storage), 0, "storage root created")
        ctx.eq(vim.fn.exists(":Review"), 2, ":Review registration")
      end)
    end,
  },

  {
    name = "command dispatch returns explicit placeholder and parser errors",
    tags = { "EFW-001", "M0" },
    run = function(ctx)
      local commands = require("review.commands")

      local missing = commands.dispatch("")
      ctx.falsy(missing.ok, "empty action")
      ctx.eq(missing.error.code, contracts.ERROR_CODES.missing_action)

      local unknown = commands.dispatch("bogus")
      ctx.falsy(unknown.ok, "unknown action")
      ctx.eq(unknown.error.code, contracts.ERROR_CODES.unknown_action)
      ctx.eq(unknown.error.details.action, "bogus")

      local start = commands.dispatch("  pr-create  ")
      ctx.falsy(start.ok, "pr-create placeholder")
      ctx.eq(start.error.code, contracts.ERROR_CODES.not_implemented)
      ctx.eq(start.error.details.action, "pr-create")

      local thread = commands.dispatch("health")
      ctx.falsy(thread.ok, "health placeholder")
      ctx.eq(thread.error.code, contracts.ERROR_CODES.not_implemented)
      ctx.eq(thread.error.details.action, "health")

      local health = commands.dispatch("health")
      ctx.eq(health.error.code, contracts.ERROR_CODES.not_implemented, "health placeholder")

      local start_matches = commands.complete("star", "Review star", #"Review star")
      ctx.truthy(vim.tbl_contains(start_matches, "start"), "action completion")
      local all_matches = commands.complete("", "Review ", #"Review ")
      ctx.eq(#all_matches, #commands.actions(), "empty action completion")
      local flag_matches = commands.complete("--i", "Review thread --i", #"Review thread --i")
      ctx.truthy(vim.tbl_contains(flag_matches, "--id"), "flag completion")
      ctx.eq(commands.complete("st", "Review start ", #"Review start "), {}, "post-action completion")

      ctx.eq(vim.fn.exists(":Review"), 2, ":Review registration")
    end,
  },

  {
    name = "configuration validation rejects bad values and preserves the last good state",
    tags = { "EFW-001", "M0" },
    run = function(ctx)
      local config = require("review.config")
      local review = require("review")

      local defaults = config.resolve()
      ctx.truthy(defaults.ok, "default config")
      ctx.eq(defaults.value.ui.preview, "off")
      ctx.eq(defaults.value.actor.kind, "human")

      local bad_preview = config.resolve({ ui = { preview = "detached" } })
      ctx.falsy(bad_preview.ok, "bad preview")
      ctx.eq(bad_preview.error.code, contracts.ERROR_CODES.invalid_config)

      local bad_root = config.resolve({ storage = { root = 42 } })
      ctx.falsy(bad_root.ok, "bad storage root")

      local bad_actor = config.resolve({ actor = { kind = "robot" } })
      ctx.falsy(bad_actor.ok, "bad actor kind")
      ctx.eq(bad_actor.error.code, contracts.ERROR_CODES.invalid_config)

      local bad_type = config.resolve("not a table")
      ctx.falsy(bad_type.ok, "bad setup options type")

      local previous = review.config()
      local ok = pcall(review.setup, { ui = { preview = "detached" } })
      ctx.falsy(ok, "invalid setup raises")
      ctx.eq(review.config(), previous, "failed setup preserves configuration")
    end,
  },

  {
    name = "shared contracts validate results, requests, ranges, sources, and events",
    tags = { "EFW-001", "M0" },
    run = function(ctx)
      local ok = contracts.ok({ answer = 42 })
      ctx.truthy(contracts.is_result(ok), "ok result")
      ctx.eq(ok.value.answer, 42)

      local err = contracts.err("invalid_request", "bad input", { field = "x" })
      ctx.truthy(contracts.is_result(err), "error result")
      ctx.eq(err.error.details.field, "x")
      ctx.falsy(contracts.is_result({ ok = false }), "malformed error result")
      ctx.falsy(contracts.is_result(nil), "nil result")

      local request = contracts.request({
        session = "s_1",
        actor = { name = "reviewer", kind = "human" },
        request_id = "req_1",
        expected_generation = 3,
        expected_file_hash = "sha256:abc",
      })
      ctx.truthy(request.ok, "valid mutation request")
      ctx.eq(request.value.actor.name, "reviewer")

      local missing_actor = contracts.request({
        session = "s_1",
        request_id = "req_1",
      })
      ctx.falsy(missing_actor.ok, "missing actor")

      local bad_generation = contracts.request({
        session = "s_1",
        actor = { name = "agent", kind = "agent" },
        request_id = "req_1",
        expected_generation = 1.5,
      })
      ctx.falsy(bad_generation.ok, "fractional generation")

      local range = contracts.range(3, 5)
      ctx.truthy(range.ok, "valid range")
      ctx.eq(range.value, { start_line = 3, end_line = 5 })
      ctx.falsy(contracts.range(5, 3).ok, "inverted range")
      ctx.falsy(contracts.range(0).ok, "zero range")

      local local_source = contracts.source({
        kind = "local",
        content_source = "worktree",
        checkout_id = "co_1",
        comparison = { base_ref = "HEAD", policy = "direct" },
      })
      ctx.truthy(local_source.ok, "local source")
      ctx.eq(local_source.value.comparison.policy, "direct")

      local commit_source = contracts.source({
        kind = "commit",
        content_source = "commit",
        oid = "0123456789abcdef0123456789abcdef01234567",
      })
      ctx.truthy(commit_source.ok, "commit source")

      ctx.falsy(
        contracts.source({ kind = "commit", content_source = "commit" }).ok,
        "commit source without oid"
      )

      local pr_source = contracts.source({
        kind = "pr",
        content_source = "pr",
        provider = { hostname = "github.com", owner = "o", repo = "r", number = 7 },
      })
      ctx.truthy(pr_source.ok, "pr source")

      ctx.falsy(
        contracts.source({
          kind = "pr",
          content_source = "pr",
          provider = { hostname = "github.com", owner = "o", repo = "r", number = 0 },
        }).ok,
        "pr source without positive number"
      )

      ctx.falsy(
        contracts.source({
          kind = "local",
          content_source = "worktree",
          checkout_id = "co_1",
          comparison = { policy = "three-dot" },
        }).ok,
        "unsupported comparison policy"
      )

      ctx.falsy(
        contracts.source({
          kind = "local",
          content_source = "pr",
          checkout_id = "co_1",
        }).ok,
        "content source mismatched with source kind"
      )

      local event = contracts.event("ReviewThreadChanged", { session = "s_1", generation = 2 })
      ctx.truthy(event.ok, "valid event")
      ctx.eq(event.value.name, "ReviewThreadChanged")
      ctx.falsy(contracts.event("ThreadChanged").ok, "invalid event name")
      ctx.falsy(contracts.event("ReviewThing", "payload").ok, "non-table event payload")

      local calls = 0
      local once = contracts.once(function(value)
        calls = calls + 1
        return value
      end)
      ctx.eq(once("first"), "first")
      local duplicate_ok = pcall(once, "second")
      ctx.falsy(duplicate_ok, "second callback invocation raises")
      ctx.eq(calls, 1)

      local handle = contracts.cancel_handle()
      local cancelled_count = 0
      handle.on_cancel(function()
        cancelled_count = cancelled_count + 1
      end)
      ctx.truthy(handle.cancel(), "first cancel")
      ctx.falsy(handle.cancel(), "second cancel")
      ctx.truthy(handle.is_cancelled(), "cancel state")
      handle.on_cancel(function()
        cancelled_count = cancelled_count + 1
      end)
      ctx.eq(cancelled_count, 2, "post-cancel listener")
    end,
  },

  {
    name = "temporary Git and storage fixtures stay isolated",
    tags = { "EFW-001", "M0" },
    run = function(ctx)
      with_cleanup(function(defer)
        local repo = repo_fixture.init("efw001-repo")
        defer(repo.cleanup)
        local storage_parent = ctx.temp_dir("efw001-store")
        defer(function()
          ctx.rmrf(storage_parent)
        end)
        local storage = storage_parent .. "/store"

        ctx.eq(repo.status(), "", "fixture repository is clean")
        ctx.truthy(#repo.head() == 40, "fixture repository has a commit")
        ctx.eq(vim.fn.isdirectory(repo.path(".git/review")), 0, "fixture review store")

        local review = require("review")
        local result = review.setup({ storage = { root = storage } })
        ctx.truthy(result.ok, "setup with fixture storage")
        ctx.eq(vim.fn.isdirectory(storage), 0, "explicit storage created by setup")
        ctx.eq(vim.fn.isdirectory(repo.path(".git/review")), 0, "real review store created")

        repo.write("after.txt", { "untracked" })
        ctx.match(repo.status(), "after%.txt", "untracked fixture change")
        ctx.eq(vim.fn.isdirectory(repo.path(".git/review")), 0, "review store after edit")
      end)
    end,
  },

  {
    name = "process recorder intercepts and restores process entry points",
    tags = { "EFW-001", "M0" },
    run = function(ctx)
      local original_system = vim.system
      local original_fn_system = vim.fn.system
      local original_jobstart = vim.fn.jobstart

      local recorder = process_fixture.record()
      local response = vim.system({ "echo", "hello" }, { text = true }):wait()
      ctx.eq(response.code, 0, "fake process exit code")
      ctx.eq(#recorder.calls, 1, "recorded vim.system call")
      ctx.eq(recorder.calls[1].command, { "echo", "hello" })
      ctx.eq(vim.fn.system({ "uname" }), "", "fake vim.fn.system")
      ctx.eq(vim.fn.jobstart({ "false" }), 1, "fake jobstart")
      ctx.eq(#recorder.calls, 3, "all process calls recorded")

      recorder.restore()
      recorder.restore()
      ctx.eq(vim.system, original_system, "vim.system restored")
      ctx.eq(vim.fn.system, original_fn_system, "vim.fn.system restored")
      ctx.eq(vim.fn.jobstart, original_jobstart, "vim.fn.jobstart restored")
    end,
  },

  {
    name = "repeated command registration and plugin entry stay resource-free",
    tags = { "EFW-001", "M0" },
    run = function(ctx)
      with_cleanup(function(defer)
        local temp = ctx.temp_dir("efw001-entry")
        defer(function()
          ctx.rmrf(temp)
        end)
        local previous_cwd = vim.fn.getcwd()
        vim.fn.chdir(temp)
        defer(function()
          vim.fn.chdir(previous_cwd)
        end)

        local commands = require("review.commands")
        local before = ctx.editor_snapshot()
        commands.register_command()
        commands.register_command()
        local after = ctx.editor_snapshot()
        ctx.assert_no_editor_resources(before, after, "command registration")
        ctx.eq(vim.fn.exists(":Review"), 2, ":Review after repeated registration")

        vim.g.loaded_efiew_review = nil
        local before_entry = ctx.editor_snapshot()
        dofile(ctx.plugin_root .. "/plugin/review.lua")
        local after_first = ctx.editor_snapshot()
        dofile(ctx.plugin_root .. "/plugin/review.lua")
        local after_second = ctx.editor_snapshot()
        ctx.assert_no_editor_resources(before_entry, after_first, "plugin entry")
        ctx.assert_no_editor_resources(after_first, after_second, "plugin entry repeat")
        ctx.eq(vim.g.loaded_efiew_review, 1, "plugin guard")
      end)
    end,
  },

  {
    name = "runner selects tickets and phases and rejects empty selections",
    tags = { "EFW-001", "M0" },
    run = function(ctx)
      local runner = require("tests.runner")
      local cases = {
        { name = "one", tags = { "EFW-001", "M0" }, run = function() end, source = "fixture" },
        { name = "two", tags = { "EFW-002", "M0" }, run = function() end, source = "fixture" },
        { name = "three", tags = { "EFW-002", "M1" }, run = function() end, source = "fixture" },
      }

      local by_ticket, ticket_err = runner.filter_cases(cases, { ticket = "EFW-001" })
      ctx.falsy(ticket_err, "ticket selector error")
      ctx.eq(#by_ticket, 1)
      ctx.eq(by_ticket[1].name, "one")

      local by_phase, phase_err = runner.filter_cases(cases, { phase = "M0" })
      ctx.falsy(phase_err, "phase selector error")
      ctx.eq(#by_phase, 2)

      local by_both, both_err = runner.filter_cases(cases, { ticket = "EFW-002", phase = "M1" })
      ctx.falsy(both_err, "combined selector error")
      ctx.eq(#by_both, 1)
      ctx.eq(by_both[1].name, "three")

      local missing, missing_err = runner.filter_cases(cases, {})
      ctx.falsy(missing, "missing selector")
      ctx.match(missing_err, "no selector")

      local unknown, unknown_err = runner.filter_cases(cases, { ticket = "EFW-999" })
      ctx.falsy(unknown, "unknown ticket")
      ctx.match(unknown_err, "no cases matched")

      local opts, parse_err = runner.parse_args({ "--ticket", "EFW-001" })
      ctx.falsy(parse_err, "parse ticket")
      ctx.eq(opts.ticket, "EFW-001")

      local bad_opts, bad_err = runner.parse_args({ "--nope" })
      ctx.falsy(bad_opts, "unknown argument")
      ctx.match(bad_err, "unknown argument")

      local no_value, no_value_err = runner.parse_args({ "--phase" })
      ctx.falsy(no_value, "missing selector value")
      ctx.match(no_value_err, "requires a value")

      ctx.eq(runner.run_cases({}), 2, "empty case list exit status")
    end,
  },

  {
    name = "subprocess checks prove the runner exits nonzero on failures and timeouts",
    tags = { "EFW-001", "M0" },
    run = function(ctx)
      with_cleanup(function(defer)
        local temp = ctx.temp_dir("efw001-subprocess")
        defer(function()
          ctx.rmrf(temp)
        end)

        local nvim = vim.v.progpath
        local run_lua = ctx.plugin_root .. "/tests/run.lua"

        local list = ctx.run_system({
          nvim,
          "--clean",
          "--headless",
          "-l",
          run_lua,
          "--list",
        }, { cwd = temp })
        ctx.eq(list.code, 0, "--list exit status")
        ctx.match(list.stdout .. list.stderr, "EFW%-001", "--list ticket output")

        local unknown = ctx.run_system({
          nvim,
          "--clean",
          "--headless",
          "-l",
          run_lua,
          "--ticket",
          "EFW-999",
        }, { cwd = temp })
        ctx.neq(unknown.code, 0, "unknown ticket exit status")
        ctx.match(unknown.stdout .. unknown.stderr, "no cases matched", "unknown ticket message")

        local missing = ctx.run_system({
          nvim,
          "--clean",
          "--headless",
          "-l",
          run_lua,
        }, { cwd = temp })
        ctx.neq(missing.code, 0, "missing selector exit status")
        ctx.match(missing.stdout .. missing.stderr, "no selector", "missing selector message")

        local failing = ctx.run_system({
          nvim,
          "--clean",
          "--headless",
          "-l",
          ctx.plugin_root .. "/tests/fixtures/failing_runner.lua",
        }, { cwd = temp })
        ctx.neq(failing.code, 0, "failing fixture exit status")
        ctx.match(failing.stdout .. failing.stderr, "intentional failure", "failing fixture message")

        local timeout = ctx.run_system({
          nvim,
          "--clean",
          "--headless",
          "-l",
          ctx.plugin_root .. "/tests/fixtures/timeout_runner.lua",
        }, { cwd = temp })
        ctx.neq(timeout.code, 0, "timeout fixture exit status")
        ctx.match(timeout.stdout .. timeout.stderr, "timed out", "timeout fixture message")
      end)
    end,
  },

  {
    name = "bootstrap documentation and manual entry point exist",
    tags = { "EFW-001", "M0" },
    run = function(ctx)
      local root = ctx.plugin_root
      ctx.eq(vim.fn.filereadable(root .. "/docs/contracts.md"), 1, "contracts document")
      ctx.eq(vim.fn.filereadable(root .. "/docs/design/efiew.md"), 1, "design document")
      ctx.eq(vim.fn.filereadable(root .. "/tests/manual/init.lua"), 1, "manual entry point")
      ctx.eq(
        vim.fn.filereadable(root .. "/docs/design/efiew-implementation/tickets/EFW-001.md"),
        1,
        "copied ticket pack"
      )

      local design = table.concat(vim.fn.readfile(root .. "/docs/design/efiew.md"), "\n")
      ctx.match(design, "efiew%.nvim", "design content")
      local ticket = table.concat(
        vim.fn.readfile(root .. "/docs/design/efiew-implementation/tickets/EFW-001.md"),
        "\n"
      )
      ctx.match(ticket, "%(%.%./%.%./efiew%.md", "ticket relative link")
    end,
  },
}
