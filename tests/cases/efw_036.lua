-- EFW-036 coverage: explicit migrations with backup, newer-schema read-only
-- behavior, offline health, configured limits, and cancellation.

local api = require("review.api")
local config = require("review.config")
local contracts = require("review.contracts")
local diff = require("review.diff")
local health = require("review.health")
local ids = require("review.id")
local review = require("review")
local schema = require("review.schema")
local session = require("review.session")
local snapshot = require("review.snapshot")
local store = require("review.store")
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

local function choose(ctx, fn, opts)
  return ctx.await(function(done)
    return fn(opts, done)
  end, 30000)
end

local function setup(ctx, prefix)
  local repo = repo_fixture.init(prefix)
  repo.write("a.txt", { "one", "two" })
  repo.git({ "add", "--", "." })
  repo.git({ "commit", "-q", "-m", "health" })
  local repository = ctx.await(function(done)
    return require("review.git").discover({ cwd = repo.dir }, done)
  end, 15000).value
  local root = store.resolve_root({ repository = repository }).value
  local revision = schema.new_revision({
    content_source = "worktree",
    base_ref = "base",
    base_oid = "base",
    head_oid = "head",
    policy = "direct",
    files = {},
  }).value
  local document = schema.new_session({
    name = "Migration",
    source = {
      kind = "local",
      content_source = "worktree",
      checkout_id = repository.checkout_id,
      root = repo.dir,
    },
    comparison = {
      content_source = "worktree",
      base_ref = "base",
      base_oid = "base",
      head_oid = "head",
      policy = "direct",
    },
    revisions = { revision },
    current_revision_id = revision.id,
  }).value
  local created = ctx.await(function(done)
    return store.transaction({
      storage_root = root,
      session_id = document.id,
      initial_document = document,
      mutate = function(value)
        return contracts.ok({ document = value })
      end,
    }, done)
  end, 20000)
  assert(created.ok, vim.inspect(created.error))
  return repo, repository, created.value.document, root
end

local function state_path(root, session_id)
  return root .. "/sessions/" .. session_id .. "/state.json"
end

local function write_raw(root, document)
  vim.fn.writefile({ vim.json.encode(document) }, state_path(root, document.id))
end

local function read_raw(root, session_id)
  return vim.json.decode(table.concat(vim.fn.readfile(state_path(root, session_id)), "\n"))
end

local function capture_io(fn)
  local stdout, stderr = {}, {}
  local original_out, original_err = io.stdout, io.stderr
  io.stdout = { write = function(_, value) stdout[#stdout + 1] = value end }
  io.stderr = { write = function(_, value) stderr[#stderr + 1] = value end }
  local ok, code = pcall(fn)
  io.stdout, io.stderr = original_out, original_err
  if not ok then
    error(code, 0)
  end
  return code, table.concat(stdout), table.concat(stderr)
end

return {
  {
    name = "explicit migration backs up the previous document and preserves recovery on failure",
    tags = { "EFW-036", "M6" },
    run = function(ctx)
      with_cleanup(function(defer)
        local repo, _, document, root = setup(ctx, "efw036-migrate")
        defer(repo.cleanup)
        defer(function()
          schema.MIGRATIONS[0] = nil
          store.set_fault_hook(nil)
        end)
        local old = read_raw(root, document.id)
        old.schema = 0
        write_raw(root, old)
        ctx.eq(store.read_session({ storage_root = root, session_id = document.id }).error.code, "unsupported_schema")
        ctx.eq(store.read_session_raw({ storage_root = root, session_id = document.id }).value.schema, 0)

        schema.MIGRATIONS[0] = function(value)
          value.schema = 1
          value.name = value.name .. " migrated"
          return value
        end
        local migrated = choose(ctx, store.migrate_session, {
          storage_root = root,
          session_id = document.id,
        })
        ctx.truthy(migrated.ok, "migration: " .. vim.inspect(migrated.error))
        ctx.eq(migrated.value.migrated, true)
        ctx.eq(migrated.value.from, 0)
        ctx.eq(vim.fn.filereadable(migrated.value.backup), 1, "backup exists")
        ctx.eq(read_raw(root, document.id).schema, 1)
        ctx.match(store.read_session({ storage_root = root, session_id = document.id }).value.name, "migrated")
        local backup = vim.json.decode(table.concat(vim.fn.readfile(migrated.value.backup), "\n"))
        ctx.eq(backup.schema, 0, "backup preserves previous schema")
        local noop = choose(ctx, store.migrate_session, { storage_root = root, session_id = document.id })
        ctx.eq(noop.value.migrated, false)

        local failed = read_raw(root, document.id)
        failed.schema = 0
        write_raw(root, failed)
        schema.MIGRATIONS[0] = function()
          return contracts.err("migration_failed", "synthetic step failed")
        end
        local failure = choose(ctx, store.migrate_session, { storage_root = root, session_id = document.id })
        ctx.eq(failure.error.code, "migration_failed")
        ctx.eq(read_raw(root, document.id).schema, 0, "failed migration preserves previous document")
        ctx.eq(store.read_session_raw({ storage_root = root, session_id = document.id }).ok, true)

        schema.MIGRATIONS[0] = nil
        local missing = choose(ctx, store.migrate_session, { storage_root = root, session_id = document.id })
        ctx.eq(missing.error.code, "unsupported_schema")
        ctx.eq(missing.error.details.missing_migration, true)

        schema.MIGRATIONS[0] = function(value)
          value.schema = 1
          return value
        end
        store.set_fault_hook(function(boundary)
          if boundary == "before_state_write" then
            return "migration write interrupted"
          end
        end)
        local interrupted = choose(ctx, store.migrate_session, { storage_root = root, session_id = document.id })
        store.set_fault_hook(nil)
        ctx.neq(interrupted.ok, true)
        ctx.eq(interrupted.error.code, "injected_fault")
        ctx.eq(read_raw(root, document.id).schema, 0, "write failure keeps previous document")
        local retry = choose(ctx, store.migrate_session, { storage_root = root, session_id = document.id })
        ctx.truthy(retry.ok, "retry after interrupted migration: " .. vim.inspect(retry.error))
      end)
    end,
  },

  {
    name = "newer schemas are inspectable read-only in editor and CLI and reject mutation",
    tags = { "EFW-036", "M6" },
    run = function(ctx)
      with_cleanup(function(defer)
        local repo, _, document, root = setup(ctx, "efw036-newer")
        defer(repo.cleanup)
        local newer = read_raw(root, document.id)
        newer.schema = 2
        newer.name = "future"
        write_raw(root, newer)
        local read = store.read_session({ storage_root = root, session_id = document.id })
        ctx.eq(read.error.code, "unsupported_schema")
        ctx.eq(read.error.details.read_only, true)
        local inspected = store.inspect_session({ storage_root = root, session_id = document.id })
        ctx.truthy(inspected.ok, "safe inspect")
        ctx.eq(inspected.value.read_only, true)
        ctx.eq(inspected.value.document.schema, 2)
        ctx.eq(inspected.value.document.name, "future")
        local generation_before = inspected.value.document.generation
        local mutated = choose(ctx, store.transaction, {
          storage_root = root,
          session_id = document.id,
          mutate = function(value)
            value.name = "should not write"
            return contracts.ok({ document = value })
          end,
        })
        ctx.eq(mutated.error.code, "unsupported_schema")
        ctx.eq(read_raw(root, document.id).name, "future", "no write to newer schema")
        ctx.eq(read_raw(root, document.id).generation, generation_before)
        local migration = choose(ctx, store.migrate_session, { storage_root = root, session_id = document.id })
        ctx.eq(migration.error.code, "unsupported_schema")
        ctx.eq(migration.error.details.read_only, true)
        local entries = api.entries({ session = document.id, storage_root = root })
        ctx.eq(entries.error.code, "unsupported_schema")

        local cli = require("review.cli")
        local code, _, stderr = capture_io(function()
          return cli.main({
            "show",
            "--session",
            document.id,
            "--storage-root",
            root,
            "--id",
            "t_missing",
          })
        end)
        ctx.eq(code, 1)
        local decoded = vim.json.decode(stderr)
        ctx.eq(decoded.error.code, "unsupported_schema")
        ctx.eq(decoded.error.details.read_only, true)
      end)
    end,
  },

  {
    name = "health is offline, reports versions/config/store/schema issues, and never exposes tokens",
    tags = { "EFW-036", "M6" },
    run = function(ctx)
      with_cleanup(function(defer)
        local repo, repository, document, root = setup(ctx, "efw036-health")
        defer(repo.cleanup)
        local newer = read_raw(root, document.id)
        newer.schema = 2
        write_raw(root, newer)
        local resolved = config.resolve({
          limits = { threads = 2, files = 3, snapshot_bytes = 4, diff_bytes = 5, render_lines = 6 },
        })
        ctx.truthy(resolved.ok, "low limits config")
        local recorder = process_fixture.record()
        local report = health.report({
          repository = repository,
          config = resolved.value,
        })
        recorder.restore()
        ctx.truthy(report.ok, "health report")
        ctx.eq(report.value.schema, "efiew.health/1")
        ctx.truthy(report.value.neovim.version)
        ctx.eq(report.value.git.available, type(report.value.git.available) == "boolean")
        ctx.eq(report.value.gh.available, type(report.value.gh.available) == "boolean")
        ctx.eq(report.value.config.limits.threads, 2)
        ctx.eq(report.value.store.root, root)
        ctx.eq(report.value.store.exists, true)
        ctx.truthy(report.value.sessions.count >= 1)
        ctx.eq(#report.value.sessions.invalid, 1)
        ctx.eq(report.value.sessions.invalid[1].code, "unsupported_schema")
        for _, call in ipairs(recorder.calls) do
          local command = type(call.command) == "table" and table.concat(call.command, " ") or tostring(call.command)
          ctx.falsy(command:find("api", 1, true), "health makes no provider request")
          ctx.falsy(command:find("auth", 1, true), "health does not probe auth")
        end
        local encoded = vim.json.encode(report.value)
        ctx.falsy(encoded:find("GH_TOKEN", 1, true))
        ctx.falsy(encoded:find("Authorization", 1, true))
      end)
    end,
  },

  {
    name = "configured limits fail explicitly, snapshot/diff limits bound content, and cancellation leaves no partial write",
    tags = { "EFW-036", "M6" },
    run = function(ctx)
      with_cleanup(function(defer)
        local repo, repository, document, root = setup(ctx, "efw036-limits")
        defer(repo.cleanup)
        local previous = review.is_configured() and review.config() or config.defaults()
        defer(function()
          review.setup({ limits = previous.limits, ui = previous.ui, actor = previous.actor, storage = previous.storage })
        end)
        review.setup({
          limits = { threads = 1, files = 1, snapshot_bytes = 4, diff_bytes = 4, render_lines = 2 },
        })
        local file = snapshot.read_file(repo.path("a.txt"), { source = "worktree", path = "a.txt" }).value
        local revision = document.revisions[1]
        local first = choose(ctx, api.add_thread, {
          session = document.id,
          storage_root = root,
          actor = { name = "reviewer", kind = "human" },
          request_id = "limit-one",
          anchor = {
            scope = "line",
            side = "content",
            original = {
              revision_id = revision.id,
              path = "a.txt",
              source = "worktree",
              snapshot_id = file.id,
              start_line = 1,
              end_line = 1,
              selected_lines = { "one" },
              context_before = {},
              context_after = {},
              availability = "saved",
            },
            current = {
              revision_id = revision.id,
              path = "a.txt",
              snapshot_id = file.id,
              state = "exact",
              start_line = 1,
              end_line = 1,
              availability = "saved",
            },
          },
          body = "first",
        })
        ctx.truthy(first.ok, vim.inspect(first.error))
        local second = choose(ctx, api.add_thread, {
          session = document.id,
          storage_root = root,
          actor = { name = "reviewer", kind = "human" },
          request_id = "limit-two",
          anchor = {
            scope = "line",
            side = "content",
            original = first.value.entry.original,
            current = first.value.entry.current,
          },
          body = "second",
        })
        ctx.truthy(second.ok, vim.inspect(second.error))
        local entries = api.entries({ session = document.id, storage_root = root })
        ctx.eq(entries.error.code, "limit_exceeded")
        ctx.eq(entries.error.details.kind, "threads")
        ctx.eq(entries.error.details.limit, 1)

        local big_snapshot = snapshot.from_bytes("12345", { source = "other", max_bytes = 4 })
        ctx.eq(big_snapshot.error.code, "limit_exceeded")
        ctx.eq(big_snapshot.error.details.kind, "snapshot_bytes")
        local big_patch = diff.parse_patch("a\nb\nc", { max_lines = 2 })
        ctx.eq(big_patch.error.code, "limit_exceeded")
        ctx.eq(big_patch.error.details.kind, "render_lines")
        local bad_config = config.resolve({
          limits = { threads = 0, files = 1, snapshot_bytes = 1, diff_bytes = 1, render_lines = 1 },
        })
        ctx.eq(bad_config.error.code, "invalid_config")

        local lock = root .. "/lock"
        vim.fn.mkdir(lock, "p")
        vim.fn.writefile({ vim.json.encode({ token = "other", pid = 1, hostname = "test" }) }, lock .. "/owner.json")
        defer(function()
          vim.fn.delete(lock, "rf")
        end)
        local generation_before = store.read_session({ storage_root = root, session_id = document.id }).value.generation
        local called = false
        local finished = false
        local result = nil
        local handle = store.transaction({
          storage_root = root,
          session_id = document.id,
          mutate = function(value)
            called = true
            return contracts.ok({ document = value })
          end,
        }, function(value)
          result = value
          finished = true
        end)
        ctx.truthy(handle.cancel(), "cancel pending transaction")
        ctx.wait_for(function()
          return finished
        end, 5000, "cancelled transaction callback")
        ctx.eq(result.error.code, "cancelled")
        ctx.eq(called, false, "mutation never ran")
        ctx.eq(store.read_session({ storage_root = root, session_id = document.id }).value.generation, generation_before)
      end)
    end,
  },
}
