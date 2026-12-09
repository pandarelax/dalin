-- EFW-021 coverage: deterministic JSON/Markdown feedback exports, filters,
-- buffer-only/uncertain labels, reports, reviewed state, and offline behavior.

local api = require("review.api")
local git = require("review.git")
local ids = require("review.id")
local overlay = require("review.overlay")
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

local function anchor_for(repo, revision_id, path, start_line, end_line, state, availability)
  local lines = vim.fn.readfile(repo.path(path))
  local file = snapshot.read_file(repo.path(path), { source = "worktree", path = path }).value
  local current = {
    revision_id = revision_id,
    path = path,
    snapshot_id = file.id,
    state = state or "exact",
    start_line = start_line,
    end_line = end_line,
    availability = availability or "saved",
    reason = state == "ambiguous" and "two possible locations" or nil,
  }
  if state == "ambiguous" or state == "missing" or state == "outdated" then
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
      context_before = { "context before" },
      context_after = { "context after" },
      availability = "saved",
    },
    current = current,
  }, file.id
end

local function setup(ctx, prefix)
  local repo = repo_fixture.init(prefix)
  repo.write("a.txt", { "one", "two", "three", "four" })
  repo.write("b.txt", { "b one", "b two" })
  repo.git({ "add", "--", "." })
  repo.git({ "commit", "-q", "-m", "fixture" })
  local repository = discover(ctx, repo.dir)
  local created = ctx.await(function(done)
    return session.start({ repository = repository }, done)
  end, 30000)
  local root = store.resolve_root({ repository = repository }).value
  return repo, repository, created.value, root
end

local function find_thread(threads, id)
  for _, thread in ipairs(threads) do
    if thread.id == id then
      return thread
    end
  end
  return nil
end

return {
  {
    name = "JSON export carries evidence, suggestions, reports, reviewed state, and filters",
    tags = { "EFW-021", "M3" },
    run = function(ctx)
      with_cleanup(function(defer)
        local repo, _, document, root = setup(ctx, "efw021-json")
        defer(repo.cleanup)

        local anchor_a, snapshot_a = anchor_for(repo, document.current_revision_id, "a.txt", 1, 1)
        local suggestion = call(ctx, api.add_thread, request(document, root, "suggestion-thread", {
          anchor = anchor_a,
          body = "Try this replacement with `code` and\nmultiple lines.",
          suggestion = {
            original_snapshot_id = snapshot_a,
            start_line = 1,
            end_line = 1,
            original_lines = { "one" },
            original_hash = snapshot_a,
            replacement_lines = { "one changed", "with second line" },
          },
        }))
        ctx.truthy(suggestion.ok, "suggestion thread")
        local suggestion_id = suggestion.value.entry.id
        local suggestion_comment = suggestion.value.entry.comments[1].id

        call(ctx, api.reply, request(document, root, "reply", {
          thread_id = suggestion_id,
          body = "Reply with ```\nbackticks",
        }))
        call(ctx, api.report, request(document, root, "report", {
          actor = { name = "agent", kind = "agent" },
          thread_id = suggestion_id,
          state = "addressed",
          inspected_revision_id = document.current_revision_id,
          resulting_hashes = {},
          body = "Done.",
        }))
        call(ctx, api.set_reviewed, request(document, root, "reviewed", { path = "a.txt" }))

        local anchor_b = anchor_for(repo, document.current_revision_id, "b.txt", 2, 2, "ambiguous")
        local ambiguous = call(ctx, api.add_thread, request(document, root, "ambiguous", {
          anchor = anchor_b,
          body = "Maybe here.",
        }))
        ctx.truthy(ambiguous.ok, "ambiguous thread")

        vim.cmd.edit(repo.path("b.txt"))
        local bufnr = vim.api.nvim_get_current_buf()
        vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, { "unsaved b", "b two" })
        overlay.attach(bufnr, { root = repo.dir, relative_path = "b.txt", session_id = document.id })
        local captured = overlay.capture(bufnr, { start_line = 1, end_line = 1 }, {
          revision_id = document.current_revision_id,
        })
        local buffer_thread = call(ctx, api.add_thread, request(document, root, "buffer", {
          anchor = captured.value.anchor,
          body = "Buffer only feedback.",
        }))
        ctx.truthy(buffer_thread.ok, "buffer thread")

        local resolved_anchor = anchor_for(repo, document.current_revision_id, "a.txt", 2, 2)
        local resolved = call(ctx, api.add_thread, request(document, root, "resolved", {
          anchor = resolved_anchor,
          body = "Resolved later.",
        }))
        call(ctx, api.resolve, request(document, root, "resolve", { thread_id = resolved.value.entry.id }))

        repo.write("a.txt", { "one", "changed", "three", "four" })

        local exported = api.export({ session = document.id, storage_root = root })
        ctx.truthy(exported.ok, "export: " .. vim.inspect(exported.error))
        local decoded = vim.json.decode(exported.value.json)
        ctx.eq(decoded.schema, "efiew.feedback/1")
        ctx.eq(decoded.session.id, document.id)
        local latest = store.read_session({ storage_root = root, session_id = document.id }).value
        ctx.eq(decoded.feedback_generation, latest.generation)
        ctx.eq(decoded.filters.resolution, "open")
        local by_id = {}
        for _, thread in ipairs(decoded.threads) do
          by_id[thread.id] = thread
        end
        ctx.truthy(by_id[suggestion_id], "suggestion thread exported")
        ctx.falsy(by_id[resolved.value.entry.id], "resolved thread excluded by default")
        ctx.truthy(by_id[ambiguous.value.entry.id], "ambiguous thread exported")
        ctx.truthy(by_id[buffer_thread.value.entry.id], "buffer thread exported")
        ctx.eq(by_id[suggestion_id].comments[1].suggestion.replacement_lines[2], "with second line")
        ctx.truthy(by_id[suggestion_id].reports[1], "report exported")
        ctx.eq(by_id[suggestion_id].reports[1].applicable_to_current, true)
        ctx.eq(by_id[ambiguous.value.entry.id].anchor_state, "ambiguous")
        ctx.eq(by_id[buffer_thread.value.entry.id].original.availability, "buffer_only")
        ctx.eq(decoded.reviewed["a.txt"].valid, false, "reviewed invalidated")
        ctx.eq(decoded.reviewed["a.txt"].reason, "content_changed")

        local resolved_export = api.export({
          session = document.id,
          storage_root = root,
          resolution = "resolved",
        })
        local resolved_decoded = vim.json.decode(resolved_export.value.json)
        ctx.eq(#resolved_decoded.threads, 1)
        ctx.eq(resolved_decoded.threads[1].id, resolved.value.entry.id)

        local again = api.export({ session = document.id, storage_root = root })
        ctx.eq(again.value.json, exported.value.json, "deterministic JSON")
      end)
    end,
  },

  {
    name = "Markdown export is readable, fenced safely, labelled, explicit, and offline",
    tags = { "EFW-021", "M3" },
    run = function(ctx)
      with_cleanup(function(defer)
        local repo, _, document, root = setup(ctx, "efw021-md")
        defer(repo.cleanup)
        local anchor, snap = anchor_for(repo, document.current_revision_id, "a.txt", 1, 1)
        local created = call(ctx, api.add_thread, request(document, root, "md-thread", {
          anchor = anchor,
          body = "What does this do?",
          suggestion = {
            original_snapshot_id = snap,
            start_line = 1,
            end_line = 1,
            original_lines = { "one" },
            original_hash = snap,
            replacement_lines = { "one ``` fenced", "second" },
          },
        }))
        ctx.truthy(created.ok, "thread")
        local missing_anchor = anchor_for(repo, document.current_revision_id, "a.txt", 2, 2, "missing")
        call(ctx, api.add_thread, request(document, root, "missing-thread", {
          anchor = missing_anchor,
          body = "Missing now.",
        }))

        local recorder = process_fixture.record()
        local exported = api.export({ session = document.id, storage_root = root })
        recorder.restore()
        ctx.truthy(exported.ok, "markdown export")
        ctx.eq(#recorder.calls, 0, "export is offline")
        local md = exported.value.markdown
        ctx.match(md, "# efiew feedback export")
        ctx.match(md, "a.txt")
        ctx.match(md, "ANCHOR UNCERTAIN")
        ctx.match(md, "suggestion")
        ctx.match(md, "one ``` fenced")
        ctx.match(md, "What does this do%?")
        ctx.match(md, "revision:")

        local parent = ctx.temp_dir("efw021-out")
        defer(function()
          ctx.rmrf(parent)
        end)
        local before = vim.fn.readdir(parent)
        local no_out = api.export({ session = document.id, storage_root = root })
        ctx.eq(vim.fn.readdir(parent), before, "no hidden files without --out")

        local json_path = parent .. "/feedback.json"
        local json_written = api.export({
          session = document.id,
          storage_root = root,
          out = json_path,
          format = "json",
        })
        ctx.truthy(json_written.ok, "json out")
        ctx.truthy(vim.uv.fs_stat(json_path), "json file written")
        local md_path = parent .. "/feedback.md"
        local md_written = api.export({
          session = document.id,
          storage_root = root,
          out = md_path,
          format = "markdown",
        })
        ctx.truthy(md_written.ok, "markdown out")
        ctx.truthy(vim.uv.fs_stat(md_path), "markdown file written")
        local invalid = api.export({
          session = document.id,
          storage_root = root,
          out = parent .. "/x.txt",
        })
        ctx.eq(invalid.error.code, "invalid_request")
      end)
    end,
  },
}
