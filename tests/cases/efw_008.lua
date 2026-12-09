-- EFW-008 coverage: command parsing, handler registration, activation
-- lifecycle, owned resources, option restoration, and teardown.

local commands = require("review.commands")
local contracts = require("review.contracts")
local git = require("review.git")
local lifecycle = require("review.lifecycle")
local session = require("review.session")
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

local function mapping_for(lhs)
  return vim.fn.maparg(lhs, "n")
end

return {
  {
    name = "range-aware parser handles flags, positionals, quoting, and malformed input",
    tags = { "EFW-008", "M1" },
    run = function(ctx)
      local parsed = commands.parse("comment --type issue --file")
      ctx.truthy(parsed.ok, "parse comment")
      ctx.eq(parsed.value.action, "comment")
      ctx.eq(parsed.value.flags.type, "issue")
      ctx.eq(parsed.value.flags.file, true)
      ctx.eq(parsed.value.positionals, {})

      local ranged = commands.parse("comment --name \"My review\"", {
        range = 2,
        line1 = 4,
        line2 = 2,
      })
      ctx.truthy(ranged.ok, "parse range")
      ctx.eq(ranged.value.flags.name, "My review")
      ctx.eq(ranged.value.range.start_line, 2)
      ctx.eq(ranged.value.range.end_line, 4)

      local target = commands.parse("target main --merge-base")
      ctx.truthy(target.ok, "parse target")
      ctx.eq(target.value.positionals[1], "main")
      ctx.eq(target.value.flags["merge-base"], true)

      local missing = commands.parse("comment --type")
      ctx.eq(missing.error.code, "invalid_flag")
      local unknown = commands.parse("comment --bogus")
      ctx.eq(unknown.error.code, "invalid_flag")
      ctx.eq(commands.parse("").error.code, "missing_action")
      ctx.eq(commands.parse("nope").error.code, "unknown_action")

      local captured = nil
      commands.register("comment", {
        run = function(value)
          captured = value
          return contracts.ok({})
        end,
      })
      local dispatched = commands.dispatch("comment --type praise", {
        range = 1,
        line1 = 3,
        line2 = 3,
      })
      ctx.truthy(dispatched.ok, "registered handler")
      ctx.eq(captured.flags.type, "praise")
      ctx.eq(captured.range.start_line, 3)
      commands.unregister("comment")
      ctx.eq(commands.dispatch("comment").error.code, "not_implemented")

      local actions = commands.complete("star", "Review star", #"Review star")
      ctx.truthy(vim.tbl_contains(actions, "start"), "action completion")
      local flags = commands.complete("--i", "Review thread --i", #"Review thread --i")
      ctx.truthy(vim.tbl_contains(flags, "--id"), "flag completion")
      ctx.truthy(commands.help():match("efiew"), "help text")
    end,
  },

  {
    name = "activation creates owned resources and repeated teardown does not accumulate",
    tags = { "EFW-008", "M1" },
    run = function(ctx)
      with_cleanup(function(defer)
        local repo = repo_fixture.init("efw008-lifecycle")
        defer(repo.cleanup)
        repo.write("a.txt", { "one", "two", "three" })
        repo.git({ "add", "--", "." })
        repo.git({ "commit", "-q", "-m", "fixture" })
        local repository = discover(ctx, repo.dir).value
        local created = start(ctx, { repository = repository })
        ctx.truthy(created.ok, "session")

        defer(function()
          lifecycle.disable()
        end)

        local opened = nil
        local closed = nil
        local opened_id = vim.api.nvim_create_autocmd("User", {
          pattern = "ReviewSessionOpened",
          callback = function(args)
            opened = args.data
          end,
        })
        local closed_id = vim.api.nvim_create_autocmd("User", {
          pattern = "ReviewSessionClosed",
          callback = function(args)
            closed = args.data
          end,
        })
        defer(function()
          pcall(vim.api.nvim_del_autocmd, opened_id)
          pcall(vim.api.nvim_del_autocmd, closed_id)
        end)

        local win = vim.api.nvim_get_current_win()
        local original_highlight = vim.wo[win].winhighlight
        local original_wrap = vim.wo[win].wrap

        vim.cmd.edit(repo.path("a.txt"))
        local source_buf = vim.api.nvim_get_current_buf()
        local source_lines = vim.api.nvim_buf_get_lines(source_buf, 0, -1, false)
        local source_mappings = #vim.api.nvim_buf_get_keymap(source_buf, "n")

        local activated = lifecycle.activate({
          repository = repository,
          plug_mappings = {
            ["<Plug>(review-comment)"] = function() end,
          },
        })
        ctx.truthy(activated.ok, "activate: " .. vim.inspect(activated.error))
        ctx.eq(activated.value.active, true)
        ctx.eq(activated.value.session_id, created.value.id)
        ctx.truthy(opened, "session opened event")
        ctx.eq(opened.session, created.value.id)
        ctx.neq(mapping_for("<Plug>(review-comment)"), "", "plug mapping installed")
        ctx.eq(#vim.api.nvim_buf_get_keymap(source_buf, "n"), source_mappings, "no source mappings")
        ctx.truthy(vim.api.nvim_get_namespaces().efiew_review, "owned namespace")

        local first_status = lifecycle.status()
        ctx.eq(first_status.owned.mappings, 1)
        local repeated = lifecycle.activate({ repository = repository })
        ctx.truthy(repeated.ok, "repeated activation")
        ctx.eq(lifecycle.status().namespace, first_status.namespace, "namespace reused")
        ctx.eq(lifecycle.status().owned.mappings, 1, "no mapping accumulation")

        lifecycle.own_option({
          scope = "window",
          win = win,
          name = "winhighlight",
          value = "Normal:Normal",
        })
        lifecycle.own_option({
          scope = "window",
          win = win,
          name = "wrap",
          value = not original_wrap,
        })
        vim.wo[win].winhighlight = "Normal:Error"
        ctx.eq(vim.wo[win].winhighlight, "Normal:Error", "user option change")

        local scratch = vim.api.nvim_create_buf(false, true)
        lifecycle.own_buffer(scratch, { scratch = true })
        local composer = vim.api.nvim_create_buf(false, true)
        vim.api.nvim_buf_set_lines(composer, 0, -1, false, { "draft" })
        vim.bo[composer].modified = true
        lifecycle.own_buffer(composer, { scratch = true, kind = "composer" })

        local job = {
          cancelled = false,
          cancel = function(self)
            self.cancelled = true
          end,
        }
        lifecycle.own_job(job)
        local timer = vim.uv.new_timer()
        lifecycle.own_timer(timer)

        local disabled = lifecycle.disable()
        ctx.truthy(disabled.ok, "disable")
        ctx.eq(disabled.value.active, false)
        ctx.truthy(closed, "session closed event")
        ctx.eq(closed.session, created.value.id)
        ctx.eq(mapping_for("<Plug>(review-comment)"), "", "plug mapping removed")
        ctx.eq(vim.wo[win].winhighlight, "Normal:Error", "user option preserved")
        ctx.eq(vim.wo[win].wrap, original_wrap, "untouched option restored")
        ctx.eq(vim.api.nvim_buf_is_valid(scratch), false, "unmodified scratch removed")
        ctx.eq(vim.api.nvim_buf_is_valid(composer), true, "composer preserved")
        ctx.eq(job.cancelled, true, "job cancelled")
        ctx.eq(timer:is_closing(), true, "timer closed")
        ctx.eq(vim.api.nvim_buf_is_valid(source_buf), true, "source buffer preserved")
        ctx.eq(vim.api.nvim_buf_get_lines(source_buf, 0, -1, false), source_lines, "source bytes untouched")

        local again = lifecycle.activate({ repository = repository })
        ctx.truthy(again.ok, "reactivate")
        ctx.eq(lifecycle.status().owned.mappings, 0)
        ctx.eq(lifecycle.status().owned.options, 0)
        ctx.eq(lifecycle.status().owned.jobs, 0)
        ctx.eq(lifecycle.status().namespace, first_status.namespace, "namespace reused after reactivation")
        lifecycle.disable()
        ctx.eq(lifecycle.status().active, false)
        lifecycle.disable()
        ctx.eq(lifecycle.status().active, false, "repeated disable idempotent")
        lifecycle.close()
        ctx.eq(lifecycle.status().active, false, "close idempotent")

        vim.wo[win].winhighlight = original_highlight
        vim.wo[win].wrap = original_wrap
        pcall(vim.api.nvim_buf_delete, composer, { force = true })
      end)
    end,
  },

  {
    name = "missing session context is actionable and built-in handlers never report unimplemented success",
    tags = { "EFW-008", "M1" },
    run = function(ctx)
      require("review").setup()
      with_cleanup(function(defer)
        local repo = repo_fixture.init("efw008-no-session")
        defer(repo.cleanup)
        local repository = discover(ctx, repo.dir).value
        defer(function()
          lifecycle.disable()
        end)

        local missing = lifecycle.activate({})
        ctx.eq(missing.error.code, "no_session")
        ctx.match(missing.error.message, "start or select")

        local no_binding = lifecycle.activate({ repository = repository })
        ctx.eq(no_binding.error.code, "no_session")
        ctx.match(no_binding.error.message, "no active review session")

        local status = commands.dispatch("status")
        ctx.truthy(status.ok, "status handler")
        ctx.eq(status.value.active, false)
        local disabled = commands.dispatch("disable")
        ctx.truthy(disabled.ok, "disable handler")
        local closed = commands.dispatch("close")
        ctx.truthy(closed.ok, "close handler")

        vim.cmd.edit(repo.path("README.md"))
        local attached = commands.dispatch("attach")
        ctx.truthy(attached.ok, "attach handler")
        local detached = commands.dispatch("detach")
        ctx.truthy(detached.ok, "detach handler")

        ctx.eq(commands.dispatch("pr-create").error.code, "not_implemented")
        ctx.eq(commands.dispatch("nope").error.code, "unknown_action")
        ctx.eq(commands.dispatch("pr-create").error.code, "not_implemented")
        ctx.truthy(commands.dispatch("help").ok, "help handler")
      end)
    end,
  },
}
