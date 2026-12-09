-- EFW-022 coverage: installed-path launcher, clean-headless JSON CLI,
-- anchored add/reply/report/export, stale inputs, stdin, and deduplication.

local api = require("review.api")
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
    return require("review.git").discover({ cwd = cwd }, done)
  end, 15000).value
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

local function run_cli(ctx, args, opts)
  opts = opts or {}
  local command = { ctx.plugin_root .. "/bin/review-notes" }
  for _, value in ipairs(args) do
    command[#command + 1] = value
  end
  local result = vim.system(command, {
    cwd = opts.cwd or "/tmp",
    text = true,
    timeout = 30000,
  }):wait()
  local stdout = result.stdout or ""
  local stderr = result.stderr or ""
  return result.code, stdout, stderr
end

local function decode(text)
  local value = text:match("(%b{})") or text:match("(%b[][])")
  if value == nil then
    return nil
  end
  return vim.json.decode(value)
end

local function body_file(ctx, content)
  local path = vim.fn.tempname() .. ".md"
  local fd = vim.uv.fs_open(path, "w", 420)
  vim.uv.fs_write(fd, content, 0)
  vim.uv.fs_close(fd)
  return path
end

return {
  {
    name = "launcher works outside the plugin directory and supports the read/add/reply/report/export loop",
    tags = { "EFW-022", "M3" },
    run = function(ctx)
      with_cleanup(function(defer)
        local repo, _, document, root = setup(ctx, "efw022-cli")
        defer(repo.cleanup)
        local body = body_file(ctx, "Üñï feedback\nwith `code`")
        defer(function()
          vim.uv.fs_unlink(body)
        end)

        local code, stdout = run_cli(ctx, { "sessions", "--repo", repo.dir })
        ctx.eq(code, 0, "sessions exit")
        local sessions = decode(stdout)
        ctx.truthy(sessions.sessions, "sessions JSON")
        ctx.truthy(#sessions.sessions >= 1)

        code, stdout = run_cli(ctx, {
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
          "--type",
          "issue",
          "--actor",
          "agent",
          "--request-id",
          "cli-add",
          "--body-file",
          body,
        })
        ctx.eq(code, 0, "add exit: " .. stdout)
        local added = decode(stdout)
        ctx.eq(added.ok, true)
        local thread_id = added.value.entry.id
        ctx.eq(added.value.entry.comments[1].body, "Üñï feedback\nwith `code`")
        ctx.eq(added.value.entry.start_line, 2)

        code, stdout = run_cli(ctx, {
          "list",
          "--repo",
          repo.dir,
        })
        ctx.eq(code, 0, "default binding list")
        local listed = decode(stdout)
        ctx.eq(listed.count, 1)
        ctx.eq(listed.entries[1].id, thread_id)

        code, stdout = run_cli(ctx, {
          "show",
          "--repo",
          repo.dir,
          "--session",
          document.id,
          "--id",
          thread_id,
        })
        ctx.eq(code, 0, "show exit")
        ctx.eq(decode(stdout).id, thread_id)

        code, stdout = run_cli(ctx, {
          "reply",
          "--repo",
          repo.dir,
          "--session",
          document.id,
          "--id",
          thread_id,
          "--request-id",
          "cli-reply",
          "--body-file",
          body,
        })
        ctx.eq(code, 0, "reply exit")
        local replied = decode(stdout)
        ctx.eq(replied.value.entry.comment_count, 2)

        code, stdout = run_cli(ctx, {
          "report",
          "--repo",
          repo.dir,
          "--session",
          document.id,
          "--id",
          thread_id,
          "--state",
          "addressed",
          "--revision",
          document.current_revision_id,
          "--hash",
          "a.txt=sha256:result",
          "--request-id",
          "cli-report",
          "--body-file",
          body,
        })
        ctx.eq(code, 0, "report exit: " .. stdout)
        local reported = decode(stdout)
        ctx.eq(reported.value.entry.disposition, "addressed")
        ctx.eq(reported.value.entry.resolution, "open")

        code, stdout = run_cli(ctx, {
          "export",
          "--repo",
          repo.dir,
          "--session",
          document.id,
          "--json",
        })
        ctx.eq(code, 0, "export json exit")
        local exported = decode(stdout)
        ctx.eq(exported.schema, "efiew.feedback/1")
        ctx.eq(exported.threads[1].id, thread_id)
        ctx.eq(exported.threads[1].disposition, "addressed")

        code, stdout = run_cli(ctx, {
          "export",
          "--repo",
          repo.dir,
          "--session",
          document.id,
          "--md",
        })
        ctx.eq(code, 0, "export markdown exit")
        ctx.match(stdout, "# efiew feedback export")
        ctx.match(stdout, "Üñï feedback")

        local duplicate_code, duplicate_stdout = run_cli(ctx, {
          "add",
          "--repo",
          repo.dir,
          "--session",
          document.id,
          "--file",
          "a.txt",
          "--start-line",
          "3",
          "--end-line",
          "3",
          "--request-id",
          "cli-add",
          "--body-file",
          body,
        })
        ctx.eq(duplicate_code, 0, "duplicate add")
        ctx.eq(decode(duplicate_stdout).value.duplicate, true)
        local after = api.entries({ session = document.id, storage_root = root }).value
        ctx.eq(after.count, 1, "duplicate add did not create a thread")
      end)
    end,
  },

  {
    name = "stdin bodies work and stale generation/hash plus malformed input fail without partial writes",
    tags = { "EFW-022", "M3" },
    run = function(ctx)
      with_cleanup(function(defer)
        local repo, _, document, root = setup(ctx, "efw022-errors")
        defer(repo.cleanup)
        local cli = ctx.plugin_root .. "/bin/review-notes"

        local shell = table.concat({
          "printf '%s' 'stdin body ✓' | ",
          vim.fn.shellescape(cli),
          " add --repo ",
          vim.fn.shellescape(repo.dir),
          " --session ",
          document.id,
          " --file a.txt --start-line 1 --end-line 1 --request-id cli-stdin",
        }, "")
        local stdin_result = vim.system({ "sh", "-c", shell }, {
          cwd = "/tmp",
          text = true,
          timeout = 30000,
        }):wait()
        ctx.eq(stdin_result.code, 0, "stdin add: " .. (stdin_result.stderr or ""))
        local stdin_payload = decode(stdin_result.stdout)
        ctx.eq(stdin_payload.value.entry.comments[1].body, "stdin body ✓")

        local body = body_file(ctx, "body")
        defer(function()
          vim.uv.fs_unlink(body)
        end)
        local current = store.read_session({ storage_root = root, session_id = document.id }).value
        local code, _, stderr = run_cli(ctx, {
          "add",
          "--repo",
          repo.dir,
          "--session",
          document.id,
          "--file",
          "a.txt",
          "--start-line",
          "4",
          "--end-line",
          "4",
          "--expected-generation",
          tostring(current.generation - 1),
          "--body-file",
          body,
        })
        ctx.neq(code, 0, "stale generation fails")
        ctx.match(stderr, "conflict")

        code, _, stderr = run_cli(ctx, {
          "add",
          "--repo",
          repo.dir,
          "--session",
          document.id,
          "--file",
          "a.txt",
          "--start-line",
          "4",
          "--end-line",
          "4",
          "--expected-file-hash",
          "sha256:wrong",
          "--body-file",
          body,
        })
        ctx.neq(code, 0, "stale file hash fails")
        ctx.match(stderr, "source_modified")

        local before = api.entries({ session = document.id, storage_root = root }).value.count
        code, _, stderr = run_cli(ctx, { "list", "--nope" })
        ctx.neq(code, 0, "unknown flag fails")
        ctx.match(stderr, "unknown flag")
        code, _, stderr = run_cli(ctx, {
          "list",
          "--session",
          require("review.id").new("s"),
          "--repo",
          repo.dir,
        })
        ctx.neq(code, 0, "missing session fails")
        ctx.match(stderr, "not_found")
        local after = api.entries({ session = document.id, storage_root = root }).value.count
        ctx.eq(after, before, "failed commands wrote nothing")
      end)
    end,
  },
}

