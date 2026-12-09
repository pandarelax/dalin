-- LP-03: one refresh path over vim.text.diff, conservative ambiguity, large-file
-- mapping, and read-model ownership boundaries.

local anchor = require("review.anchor")
local api = require("review.api")
local contracts = require("review.contracts")
local git = require("review.git")
local lean = require("tests.fixtures.lean")
local session = require("review.session")
local store = require("review.store")

local function text(lines)
  return table.concat(lines, "\n")
end

local function add_comment(ctx, document, root, revision, file, id, body)
  return lean.await(ctx, function(opts, done)
    return api.add_thread(opts, done)
  end, lean.request(document, root, id, {
    anchor = lean.anchor(revision.id, file.id),
    body = body,
    snapshots = { [file.id] = file.bytes },
  }))
end

return {
  {
    name = "refresh maps an inserted line above an unchanged comment and keeps original evidence",
    tags = { "LP-03" },
    run = function(ctx)
      lean.with_cleanup(function(defer)
        local repo = lean.repo("lean003-refresh")
        defer(repo.cleanup)
        local repository, document, root, revision, file = lean.local_session(ctx, repo, { name = "LP-03 refresh" })
        local added = add_comment(ctx, document, root, revision, file, "lean-refresh-comment", "line two")
        ctx.truthy(added.ok, vim.inspect(added.error))
        repo.write("a.txt", { "inserted above", "one", "two", "three", "four" })
        local refreshed = lean.await(ctx, function(opts, done)
          return session.refresh(opts, done)
        end, { repository = repository, session_id = document.id, cwd = repo.dir })
        ctx.truthy(refreshed.ok, "refresh: " .. vim.inspect(refreshed.error))
        local latest = store.read_session({ storage_root = root, session_id = document.id }).value
        local thread = latest.threads[1]
        ctx.eq(thread.anchor.original.start_line, 2, "original coordinate remains")
        ctx.eq(thread.anchor.original.selected_lines[1], "two")
        ctx.eq(thread.anchor.current.state, "mapped")
        ctx.eq(thread.anchor.current.start_line, 3)
        ctx.eq(thread.anchor.current.end_line, 3)
      end)
    end,
  },
  {
    name = "deletion and repeated selected text become uncertain rather than confident",
    tags = { "LP-03" },
    run = function(ctx)
      lean.with_cleanup(function(defer)
        local repo = lean.repo("lean003-uncertain")
        defer(repo.cleanup)
        local repository, document, root, revision, file = lean.local_session(ctx, repo, { name = "LP-03 uncertain" })
        add_comment(ctx, document, root, revision, file, "lean-uncertain-comment", "line two")
        repo.write("a.txt", { "one", "two", "three", "four", "two" })
        lean.await(ctx, function(opts, done)
          return session.refresh(opts, done)
        end, { repository = repository, session_id = document.id, cwd = repo.dir })
        local duplicated = store.read_session({ storage_root = root, session_id = document.id }).value.threads[1]
        ctx.eq(duplicated.anchor.current.state, "ambiguous")
        ctx.eq(duplicated.anchor.current.start_line, nil)
        ctx.eq(duplicated.anchor.current.end_line, nil)

        repo.write("a.txt", { "one", "three", "four", "two" })
        lean.await(ctx, function(opts, done)
          return session.refresh(opts, done)
        end, { repository = repository, session_id = document.id, cwd = repo.dir })
        local removed = store.read_session({ storage_root = root, session_id = document.id }).value.threads[1]
        ctx.truthy(removed.anchor.current.state ~= "exact", "removed line is not exact")
        ctx.truthy(removed.anchor.current.state ~= "mapped", "removed line is not mapped")
        ctx.eq(removed.anchor.original.start_line, 2)
      end)
    end,
  },
  {
    name = "large files map through builtin diff indices without a Lua quadratic matrix",
    tags = { "LP-03" },
    run = function(ctx)
      lean.with_cleanup(function()
        local original = {}
        for index = 1, 50000 do
          original[index] = "line " .. index
        end
        local candidate = { "inserted" }
        for index = 1, #original do
          candidate[#candidate + 1] = original[index]
        end
        local selected = { original[25000] }
        local result = anchor.resolve({
          original = {
            path = "large.txt",
            side = "content",
            snapshot_bytes = text(original),
            start_line = 25000,
            end_line = 25000,
            selected_lines = selected,
            context_before = {},
            context_after = {},
            availability = "saved",
            scope = "line",
          },
          candidate = {
            path = "large.txt",
            side = "content",
            snapshot_bytes = text(candidate),
            availability = "saved",
          },
        })
        ctx.truthy(result.ok, vim.inspect(result.error))
        ctx.eq(result.value.state, "mapped")
        ctx.eq(result.value.start_line, 25001)
        ctx.eq(result.value.end_line, 25001)
      end)
    end,
  },
  {
    name = "normalized entries cannot mutate persisted comments or original evidence",
    tags = { "LP-03" },
    run = function(ctx)
      lean.with_cleanup(function(defer)
        local repo = lean.repo("lean003-alias")
        defer(repo.cleanup)
        local _, document, root, revision, file = lean.local_session(ctx, repo, { name = "LP-03 alias" })
        add_comment(ctx, document, root, revision, file, "lean-alias-comment", "original body")
        local entry = api.entries({ session = document.id, storage_root = root }).value.entries[1]
        entry.comments[1].body = "mutated body"
        entry.original.selected_lines[1] = "mutated evidence"
        entry.anchor_state = "outdated"
        local stored = store.read_session({ storage_root = root, session_id = document.id }).value
        ctx.eq(stored.threads[1].comments[1].body, "original body")
        ctx.eq(stored.threads[1].anchor.original.selected_lines[1], "two")
        ctx.eq(stored.threads[1].anchor.current.state, "exact")
      end)
    end,
  },
}
