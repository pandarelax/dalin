-- EFW-023 coverage: two-round human-agent review through the CLI, buffer-only
-- safety, reviewed invalidation, report applicability, and concurrent clients.

local api = require("review.api")
local git = require("review.git")
local overlay = require("review.overlay")
local session = require("review.session")
local store = require("review.store")
local thread_view = require("review.ui.thread")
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

local function body_file(content)
  local path = vim.fn.tempname() .. ".md"
  local fd = vim.uv.fs_open(path, "w", 420)
  vim.uv.fs_write(fd, content, 0)
  vim.uv.fs_close(fd)
  return path
end

local function run_cli(ctx, args, opts)
  opts = opts or {}
  local command = { ctx.plugin_root .. "/bin/review-notes" }
  vim.list_extend(command, args)
  return vim.system(command, {
    cwd = opts.cwd or "/tmp",
    text = true,
    timeout = 30000,
  }):wait()
end

local function decode(text)
  local value = text:match("(%b{})")
  return value and vim.json.decode(value) or nil
end

local function add_via_cli(ctx, repo, document, body, request_id)
  return run_cli(ctx, {
    "add",
    "--repo",
    repo.dir,
    "--session",
    document.id,
    "--file",
    "a.txt",
    "--start-line",
    "2",
    "--end-line",
    "2",
    "--request-id",
    request_id,
    "--body-file",
    body,
  })
end

return {
  {
    name = "agent subprocess addresses two review rounds while the reviewer keeps final resolution",
    tags = { "EFW-023", "M3" },
    run = function(ctx)
      with_cleanup(function(defer)
        local repo, _, document, root = setup(ctx, "efw023-rounds")
        defer(repo.cleanup)
        local reviewer_body = body_file("Please handle this.")
        local agent_body = body_file("Implemented and tested.")
        defer(function()
          vim.uv.fs_unlink(reviewer_body)
          vim.uv.fs_unlink(agent_body)
        end)

        local added = add_via_cli(ctx, repo, document, reviewer_body, "round-one-add")
        ctx.eq(added.code, 0, "reviewer add: " .. added.stderr)
        local thread_id = decode(added.stdout).value.entry.id
        local original = vim.deepcopy(decode(added.stdout).value.entry.original)

        call(ctx, api.set_reviewed, request(document, root, "reviewed-one", { path = "a.txt" }))
        ctx.eq(api.reviewed({ session = document.id, storage_root = root, path = "a.txt" }).value.valid, true)

        local agent = vim.system({
          ctx.plugin_root .. "/tests/fixtures/agent_round.sh",
          ctx.plugin_root .. "/bin/review-notes",
          repo.dir,
          document.id,
          thread_id,
          document.current_revision_id,
          agent_body,
          "agent round one",
        }, { cwd = "/tmp", text = true, timeout = 30000 }):wait()
        ctx.eq(agent.code, 0, "agent fixture: " .. agent.stderr)
        local exported = decode(agent.stdout)
        ctx.truthy(exported, "agent export JSON")
        ctx.eq(exported.schema, "efiew.feedback/1")

        local current = store.read_session({ storage_root = root, session_id = document.id }).value
        local thread = nil
        for _, candidate in ipairs(current.threads) do
          if candidate.id == thread_id then
            thread = candidate
          end
        end
        ctx.truthy(thread, "thread after agent")
        ctx.eq(thread.resolution, "open", "agent did not resolve")
        ctx.eq(#thread.comments, 2, "agent reply persisted")
        ctx.eq(#thread.addressed_reports, 1, "agent report persisted")
        ctx.eq(thread.addressed_reports[1].applicable_to_current, true)
        ctx.eq(thread.addressed_reports[1].state, "addressed")
        ctx.truthy(vim.deep_equal(thread.anchor.original, original), "original evidence immutable")
        ctx.eq(api.reviewed({ session = document.id, storage_root = root, path = "a.txt" }).value.valid, false, "review invalidated")
        ctx.eq(
          api.reviewed({ session = document.id, storage_root = root, path = "a.txt" }).value.reason,
          "content_changed"
        )

        local entry = api.thread({ session = document.id, storage_root = root, id = thread_id }).value
        local rendered = thread_view.render_lines(entry)
        local saw_report = false
        for _, line in ipairs(rendered) do
          if line:find("Agent reports", 1, true) or line:find("addressed", 1, true) then
            saw_report = true
          end
        end
        ctx.truthy(saw_report, "report context in conversation view")
        ctx.eq(entry.disposition, "addressed")

        local resolved = call(ctx, api.resolve, request(current, root, "reviewer-resolve", {
          thread_id = thread_id,
        }))
        ctx.truthy(resolved.ok, "reviewer resolves")
        ctx.eq(resolved.value.entry.resolution, "resolved")

        local second_add = add_via_cli(ctx, repo, document, reviewer_body, "round-two-add")
        ctx.eq(second_add.code, 0, "second reviewer add")
        local second_id = decode(second_add.stdout).value.entry.id
        local second_agent = vim.system({
          ctx.plugin_root .. "/tests/fixtures/agent_round.sh",
          ctx.plugin_root .. "/bin/review-notes",
          repo.dir,
          document.id,
          second_id,
          current.current_revision_id,
          agent_body,
          "agent round two",
        }, { cwd = "/tmp", text = true, timeout = 30000 }):wait()
        ctx.eq(second_agent.code, 0, "second agent round")
        local second_export = decode(second_agent.stdout)
        local second_thread = nil
        for _, candidate in ipairs(second_export.threads) do
          if candidate.id == second_id then
            second_thread = candidate
          end
        end
        ctx.truthy(second_thread, "second thread export")
        ctx.eq(second_thread.disposition, "addressed")
        ctx.eq(second_thread.resolution, "open")

        local final = store.read_session({ storage_root = root, session_id = document.id }).value
        for _, candidate in ipairs(final.threads) do
          if candidate.id == thread_id then
            ctx.eq(candidate.resolution, "resolved", "first round stays resolved")
          end
        end
      end)
    end,
  },

  {
    name = "buffer-only feedback stays explicit and cannot be certified by the CLI",
    tags = { "EFW-023", "M3" },
    run = function(ctx)
      with_cleanup(function(defer)
        local repo, _, document, root = setup(ctx, "efw023-buffer")
        defer(repo.cleanup)
        vim.cmd.edit(repo.path("a.txt"))
        local bufnr = vim.api.nvim_get_current_buf()
        vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, { "unsaved one", "two", "three", "four" })
        overlay.attach(bufnr, { root = repo.dir, relative_path = "a.txt", session_id = document.id })
        local captured = overlay.capture(bufnr, { start_line = 1, end_line = 1 }, {
          revision_id = document.current_revision_id,
        })
        local thread = call(ctx, api.add_thread, request(document, root, "buffer-thread", {
          anchor = captured.value.anchor,
          body = "Unsaved feedback.",
        }))
        ctx.truthy(thread.ok, "buffer thread")

        local exported = api.export({ session = document.id, storage_root = root })
        local payload = vim.json.decode(exported.value.json)
        ctx.eq(payload.threads[1].original.availability, "buffer_only")
        ctx.match(exported.value.markdown, "BUFFER ONLY")

        local agent_body = body_file("I edited the saved file.")
        defer(function()
          vim.uv.fs_unlink(agent_body)
        end)
        local report = run_cli(ctx, {
          "report",
          "--repo",
          repo.dir,
          "--session",
          document.id,
          "--id",
          thread.value.entry.id,
          "--state",
          "addressed",
          "--revision",
          document.current_revision_id,
          "--body-file",
          agent_body,
        })
        ctx.neq(report.code, 0, "buffer-only certification rejected")
        ctx.match(report.stderr, "unsaved_overlay")
        ctx.eq(#api.entries({ session = document.id, storage_root = root }).value.entries[1].reports, 0)
      end)
    end,
  },

  {
    name = "concurrent CLI and editor replies both survive",
    tags = { "EFW-023", "M3" },
    run = function(ctx)
      with_cleanup(function(defer)
        local repo, _, document, root = setup(ctx, "efw023-concurrent")
        defer(repo.cleanup)
        local body = body_file("Please improve this.")
        local agent_body = body_file("CLI reply.")
        defer(function()
          vim.uv.fs_unlink(body)
          vim.uv.fs_unlink(agent_body)
        end)
        local added = add_via_cli(ctx, repo, document, body, "concurrent-add")
        local thread_id = decode(added.stdout).value.entry.id

        local process = vim.system({
          ctx.plugin_root .. "/bin/review-notes",
          "reply",
          "--repo",
          repo.dir,
          "--session",
          document.id,
          "--id",
          thread_id,
          "--request-id",
          "concurrent-cli",
          "--body-file",
          agent_body,
        }, { cwd = "/tmp", text = true, timeout = 30000 })
        local editor = call(ctx, api.reply, request(document, root, "concurrent-editor", {
          thread_id = thread_id,
          body = "Editor reply.",
        }))
        local cli_result = process:wait()
        ctx.truthy(editor.ok, "editor reply")
        ctx.eq(cli_result.code, 0, "CLI reply: " .. (cli_result.stderr or ""))
        local final = api.thread({ session = document.id, storage_root = root, id = thread_id }).value
        local bodies = {}
        for _, comment in ipairs(final.comments) do
          bodies[comment.body] = true
        end
        ctx.truthy(bodies["CLI reply."], "CLI reply survived")
        ctx.truthy(bodies["Editor reply."], "editor reply survived")
        ctx.eq(final.comment_count, 3, "initial + both concurrent replies")
      end)
    end,
  },
}
