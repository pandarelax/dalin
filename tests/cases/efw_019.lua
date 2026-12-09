-- EFW-019 coverage: agent addressed/clarification/declined reports, historical
-- applicability, verification queues, and reviewer-controlled resolution.

local api = require("review.api")
local explorer = require("review.ui.explorer")
local git = require("review.git")
local ids = require("review.id")
local overlay = require("review.overlay")
local session = require("review.session")
local snapshot = require("review.snapshot")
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
  end, 15000).value
end

local function start(ctx, opts)
  return ctx.await(function(done)
    return session.start(opts, done)
  end, 30000)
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

local function anchor_for(repo, revision_id, path, start_line, end_line, state)
  local lines = vim.fn.readfile(repo.path(path))
  local file = snapshot.read_file(repo.path(path), { source = "worktree", path = path }).value
  local current = {
    revision_id = revision_id,
    path = path,
    snapshot_id = file.id,
    state = state or "exact",
    start_line = start_line,
    end_line = end_line,
    availability = "saved",
  }
  if state == "outdated" then
    current.start_line = nil
    current.end_line = nil
  end
  return {
    scope = "line",
    side = "content",
    original = {
      revision_id = revision_id,
      path = path,
      source = "worktree",
      snapshot_id = file.id,
      start_line = start_line,
      end_line = end_line,
      selected_lines = { lines[start_line] },
      context_before = {},
      context_after = {},
      availability = "saved",
    },
    current = current,
  }, file.id
end

local function setup(ctx, prefix)
  local repo = repo_fixture.init(prefix)
  repo.write("a.txt", { "one", "two", "three" })
  repo.git({ "add", "--", "." })
  repo.git({ "commit", "-q", "-m", "fixture" })
  local repository = discover(ctx, repo.dir)
  local created = start(ctx, { repository = repository })
  local root = store.resolve_root({ repository = repository }).value
  return repo, repository, created.value, root
end

local function add_thread(ctx, document, root, repo, id, state)
  local anchor, snapshot_id = anchor_for(repo, document.current_revision_id, "a.txt", 1, 1, state)
  local created = call(ctx, api.add_thread, request(document, root, id, {
    anchor = anchor,
    body = "Agent feedback.",
  }))
  return created.value.entry, anchor, snapshot_id
end

local function report(ctx, document, root, id, thread_id, extra)
  return call(ctx, api.report, request(document, root, id, {
    actor = { name = "agent", kind = "agent" },
    thread_id = thread_id,
    state = "addressed",
    inspected_revision_id = document.current_revision_id,
    resulting_hashes = {},
    body = "Changes made.",
  }))
end

return {
  {
    name = "addressed reports stay open, drive verification queues, and never resolve the thread",
    tags = { "EFW-019", "M3" },
    run = function(ctx)
      with_cleanup(function(defer)
        local repo, repository, document, root = setup(ctx, "efw019-addressed")
        defer(repo.cleanup)
        local thread = add_thread(ctx, document, root, repo, "addressed-thread")

        local reported = report(ctx, document, root, "report-1", thread.id)
        ctx.truthy(reported.ok, "report: " .. vim.inspect(reported.error))
        ctx.eq(reported.value.entry.disposition, "addressed")
        ctx.eq(reported.value.entry.resolution, "open", "report does not resolve")
        ctx.eq(reported.value.entry.reports[1].verified, true)
        ctx.eq(reported.value.entry.reports[1].applicable_to_current, true)
        ctx.eq(reported.value.entry.historical_report_count, 0)

        local queues = explorer.queues({ reported.value.entry })
        ctx.eq(#queues.awaiting_verification, 1)
        ctx.eq(#queues.needs_action, 0)

        local duplicate = report(ctx, document, root, "report-1", thread.id)
        ctx.truthy(duplicate.ok, "duplicate report")
        ctx.eq(duplicate.value.duplicate, true)
        ctx.eq(#duplicate.value.entry.reports, 1, "request ID deduplicated")

        local resolved = call(ctx, api.resolve, request(document, root, "resolve-after-report", {
          thread_id = thread.id,
        }))
        ctx.truthy(resolved.ok, "reviewer resolve")
        ctx.eq(resolved.value.entry.resolution, "resolved")
        ctx.eq(resolved.value.entry.disposition, "addressed", "disposition independent")
        local resolved_queues = explorer.queues({ resolved.value.entry })
        ctx.eq(#resolved_queues.resolved, 1)
        ctx.eq(#resolved_queues.awaiting_verification, 0)
      end)
    end,
  },

  {
    name = "old-revision reports are historical and cannot certify later code",
    tags = { "EFW-019", "M3" },
    run = function(ctx)
      with_cleanup(function(defer)
        local repo, repository, document, root = setup(ctx, "efw019-historical")
        defer(repo.cleanup)
        local thread = add_thread(ctx, document, root, repo, "historical-thread")
        local old_revision = document.current_revision_id

        repo.write("a.txt", { "one", "two", "changed" })
        repo.git({ "commit", "-q", "-am", "change" })
        local refreshed = ctx.await(function(done)
          return session.refresh({ repository = repository, session_id = document.id }, done)
        end, 30000)
        ctx.truthy(refreshed.ok, "refresh")
        local new_revision = refreshed.value.current_revision_id
        ctx.neq(new_revision, old_revision)

        local historical = call(ctx, api.report, request(refreshed.value, root, "historical-report", {
          actor = { name = "agent", kind = "agent" },
          thread_id = thread.id,
          state = "addressed",
          inspected_revision_id = old_revision,
          resulting_hashes = {},
          body = "Reported against old code.",
        }))
        ctx.truthy(historical.ok, "historical report")
        ctx.eq(historical.value.entry.historical_report_count, 1)
        ctx.eq(historical.value.entry.disposition, nil, "historical report does not certify current")
        ctx.eq(historical.value.entry.reports[1].applicable_to_current, false)
        ctx.eq(historical.value.entry.reports[1].historical, true)

        local current = call(ctx, api.report, request(refreshed.value, root, "current-report", {
          actor = { name = "agent", kind = "agent" },
          thread_id = thread.id,
          state = "addressed",
          inspected_revision_id = new_revision,
          resulting_hashes = {},
          body = "Reported against current code.",
        }))
        ctx.truthy(current.ok, "current report")
        ctx.eq(current.value.entry.disposition, "addressed")
        ctx.eq(current.value.entry.historical_report_count, 1)

        local unknown = call(ctx, api.report, request(refreshed.value, root, "unknown-report", {
          actor = { name = "agent", kind = "agent" },
          thread_id = thread.id,
          state = "addressed",
          inspected_revision_id = ids.new("r"),
          resulting_hashes = {},
          body = "unknown",
        }))
        ctx.eq(unknown.error.code, "invalid_report_revision")

        local hash_mismatch = call(ctx, api.report, request(refreshed.value, root, "hash-report", {
          actor = { name = "agent", kind = "agent" },
          thread_id = thread.id,
          state = "addressed",
          inspected_revision_id = new_revision,
          resulting_hashes = { ["a.txt"] = "sha256:claimed" },
          current_hashes = { ["a.txt"] = "sha256:actual" },
          body = "stale",
        }))
        ctx.eq(hash_mismatch.error.code, "source_modified")
      end)
    end,
  },

  {
    name = "buffer-only overlays and remote threads cannot be falsely certified",
    tags = { "EFW-019", "M3" },
    run = function(ctx)
      with_cleanup(function(defer)
        local repo, repository, document, root = setup(ctx, "efw019-buffer")
        defer(repo.cleanup)
        vim.cmd.edit(repo.path("a.txt"))
        local bufnr = vim.api.nvim_get_current_buf()
        vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, { "unsaved", "two", "three" })
        overlay.attach(bufnr, {
          root = repo.dir,
          relative_path = "a.txt",
          session_id = document.id,
        })
        local captured = overlay.capture(bufnr, { start_line = 1, end_line = 1 }, {
          revision_id = document.current_revision_id,
        })
        ctx.truthy(captured.ok, "buffer capture")
        local buffer_thread = call(ctx, api.add_thread, request(document, root, "buffer-thread", {
          anchor = captured.value.anchor,
          body = "Buffer feedback.",
        }))
        ctx.truthy(buffer_thread.ok, "buffer thread")
        local addressed = report(ctx, document, root, "buffer-report", buffer_thread.value.entry.id)
        ctx.eq(addressed.error.code, "unsaved_overlay")
        local clarification = call(ctx, api.report, request(document, root, "buffer-clarify", {
          actor = { name = "agent", kind = "agent" },
          thread_id = buffer_thread.value.entry.id,
          state = "needs_clarification",
          inspected_revision_id = document.current_revision_id,
          resulting_hashes = {},
          body = "Please clarify.",
        }))
        ctx.truthy(clarification.ok, "clarification allowed")
        ctx.eq(clarification.value.entry.disposition, "needs_clarification")

        local remote_anchor = anchor_for(repo, document.current_revision_id, "a.txt", 2, 2, "outdated")
        local remote_thread = call(ctx, api.add_thread, request(document, root, "remote-thread", {
          anchor = remote_anchor,
          body = "Imported.",
          remote = {
            thread_node_id = "remote_thread_1",
            resolved = false,
            outdated = true,
            last_observed_resolution = false,
          },
        }))
        ctx.truthy(remote_thread.ok, "remote thread")
        local remote_report = call(ctx, api.report, request(document, root, "remote-report", {
          actor = { name = "agent", kind = "agent" },
          thread_id = remote_thread.value.entry.id,
          state = "addressed",
          inspected_revision_id = document.current_revision_id,
          resulting_hashes = {},
          body = "Remote-compatible local report.",
        }))
        ctx.truthy(remote_report.ok, "remote report")
        ctx.eq(remote_report.value.entry.resolution, "open")
        ctx.eq(remote_report.value.entry.anchor_state, "outdated")
        ctx.eq(remote_report.value.entry.remote.thread_node_id, "remote_thread_1")
        ctx.eq(remote_report.value.entry.remote.resolved, false, "no remote mutation")

        local declined = call(ctx, api.report, request(document, root, "declined-report", {
          actor = { name = "agent", kind = "agent" },
          thread_id = remote_thread.value.entry.id,
          state = "declined",
          inspected_revision_id = document.current_revision_id,
          resulting_hashes = {},
          body = "Won't change.",
        }))
        ctx.truthy(declined.ok, "declined report")
        ctx.eq(declined.value.entry.disposition, "declined")
      end)
    end,
  },
}
