-- EFW-020 coverage: reviewed fingerprints, invalidation reasons, comparison
-- changes, unchanged-file marks, persistence, and explorer badges.

local api = require("review.api")
local explorer = require("review.ui.explorer")
local git = require("review.git")
local reviewed = require("review.reviewed")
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
  repo.write("a.txt", { "one", "two", "three" })
  repo.git({ "add", "--", "." })
  repo.git({ "commit", "-q", "-m", "fixture" })
  local repository = discover(ctx, repo.dir)
  local created = ctx.await(function(done)
    return session.start({ repository = repository }, done)
  end, 30000)
  local root = store.resolve_root({ repository = repository }).value
  return repo, repository, created.value, root
end

local function mark(ctx, document, root, id, extra)
  return call(ctx, api.set_reviewed, request(document, root, id, extra))
end

local function query(ctx, document, root, path, entry)
  return api.reviewed({
    session = document.id,
    storage_root = root,
    path = path,
    entry = entry,
  })
end

local function compare(ctx, repo)
  return ctx.await(function(done)
    return git.compare({ cwd = repo.dir, content_source = "worktree" }, done)
  end, 20000).value
end

local function find_entry(comparison, path)
  for _, entry in ipairs(comparison.files) do
    if entry.display_path == path then
      return entry
    end
  end
  return nil
end

return {
  {
    name = "unchanged files can be reviewed without a hunk and resolution does not mark reviewed",
    tags = { "EFW-020", "M3" },
    run = function(ctx)
      with_cleanup(function(defer)
        local repo, _, document, root = setup(ctx, "efw020-unchanged")
        defer(repo.cleanup)

        local marked = mark(ctx, document, root, "mark-file", { path = "a.txt" })
        ctx.truthy(marked.ok, "mark file: " .. vim.inspect(marked.error))
        ctx.eq(marked.value.value.reviewed, true)
        local valid = query(ctx, document, root, "a.txt")
        ctx.eq(valid.value.reviewed, true)
        ctx.eq(valid.value.valid, true, "unchanged file valid")

        local anchor_file = snapshot.read_file(repo.path("a.txt"), { source = "worktree", path = "a.txt" }).value
        local anchor = {
          scope = "line",
          side = "content",
          original = {
            revision_id = document.current_revision_id,
            path = "a.txt",
            source = "worktree",
            snapshot_id = anchor_file.id,
            start_line = 1,
            end_line = 1,
            selected_lines = { "one" },
            context_before = {},
            context_after = {},
            availability = "saved",
          },
          current = {
            revision_id = document.current_revision_id,
            path = "a.txt",
            snapshot_id = anchor_file.id,
            state = "exact",
            start_line = 1,
            end_line = 1,
            availability = "saved",
          },
        }
        local thread = call(ctx, api.add_thread, request(document, root, "thread", {
          anchor = anchor,
          body = "resolve me",
        }))
        call(ctx, api.resolve, request(document, root, "resolve", { thread_id = thread.value.entry.id }))
        local after_resolve = query(ctx, document, root, "a.txt")
        ctx.eq(after_resolve.value.valid, true, "thread resolution independent")

        local reloaded = store.read_session({ storage_root = root, session_id = document.id })
        ctx.truthy(next(reloaded.value.reviewed), "mark persisted")
      end)
    end,
  },

  {
    name = "content, mode, and comparison changes invalidate marks with domain reasons",
    tags = { "EFW-020", "M3" },
    run = function(ctx)
      with_cleanup(function(defer)
        local repo, repository, document, root = setup(ctx, "efw020-invalidate")
        defer(repo.cleanup)
        mark(ctx, document, root, "mark-file", { path = "a.txt" })
        ctx.eq(query(ctx, document, root, "a.txt").value.valid, true)

        repo.write("a.txt", { "one", "changed", "three" })
        local content = query(ctx, document, root, "a.txt")
        ctx.eq(content.value.valid, false)
        ctx.eq(content.value.reason, "content_changed")

        repo.write("a.txt", { "one", "two", "three" })
        repo.chmod("a.txt", 493)
        local mode = query(ctx, document, root, "a.txt")
        ctx.eq(mode.value.valid, false)
        ctx.eq(mode.value.reason, "mode_changed")
        repo.chmod("a.txt", 420)
        ctx.eq(query(ctx, document, root, "a.txt").value.valid, true)

        repo.write("a.txt", { "one", "two", "committed" })
        repo.git({ "commit", "-q", "-am", "change" })
        local refreshed = ctx.await(function(done)
          return session.refresh({ repository = repository, session_id = document.id }, done)
        end, 30000)
        ctx.truthy(refreshed.ok, "refresh")
        local comparison = query(ctx, document, root, "a.txt")
        ctx.eq(comparison.value.valid, false)
        ctx.eq(comparison.value.reason, "comparison_changed")

        local ids = {}
        for _, candidate in ipairs(refreshed.value.revisions) do
          ids[#ids + 1] = reviewed.comparison_id({
            source = { kind = "local" },
            comparison = candidate,
          })
        end
        ctx.neq(ids[1], ids[#ids], "comparison identity changes")
      end)
    end,
  },

  {
    name = "diff fingerprints cover versions, modes, additions, deletions, and rename safety",
    tags = { "EFW-020", "M3" },
    run = function(ctx)
      with_cleanup(function(defer)
        local repo, _, document, root = setup(ctx, "efw020-diff")
        defer(repo.cleanup)
        repo.write("a.txt", { "one", "two", "three", "four" })
        repo.write_bytes("new.txt", "added\n")
        repo.chmod("a.txt", 493)
        local comparison = compare(ctx, repo)
        local entry = find_entry(comparison, "a.txt")
        ctx.truthy(entry, "diff entry")

        local marked = mark(ctx, document, root, "mark-diff", { entry = entry })
        ctx.truthy(marked.ok, "mark diff")
        ctx.eq(query(ctx, document, root, "a.txt", entry).value.valid, true)

        local changed_version = vim.deepcopy(entry)
        changed_version.new_version = "sha256:different"
        local version_result = query(ctx, document, root, "a.txt", changed_version)
        ctx.eq(version_result.value.valid, false)
        ctx.eq(version_result.value.reason, "content_changed")

        local changed_mode = vim.deepcopy(entry)
        changed_mode.new_mode = "100644"
        local mode_result = query(ctx, document, root, "a.txt", changed_mode)
        ctx.eq(mode_result.value.valid, false)
        ctx.eq(mode_result.value.reason, "mode_changed")

        local added = find_entry(comparison, "new.txt")
        ctx.truthy(added, "added entry")
        mark(ctx, document, root, "mark-added", { entry = added })
        ctx.eq(query(ctx, document, root, "new.txt", added).value.valid, true)

        local renamed = vim.deepcopy(entry)
        renamed.path_old = "old.txt"
        renamed.path_new = "renamed.txt"
        renamed.display_path = "renamed.txt"
        renamed.id = "f_renamed"
        local rename_result = query(ctx, document, root, "renamed.txt", renamed)
        ctx.eq(rename_result.value.reviewed, false, "rename cannot reuse unrelated mark")

        local lines = explorer.render({
          { id = "t1", path = "a.txt", start_line = 1, end_line = 1, type = "issue", resolution = "open", anchor_state = "exact", deleted = false },
        }, {
          reviewed = { ["a.txt"] = { valid = true } },
        })
        local badge = false
        for _, line in ipairs(lines) do
          if line:find("[reviewed]", 1, true) then
            badge = true
          end
        end
        ctx.truthy(badge, "explorer reviewed badge")
      end)
    end,
  },
}
