-- EFW-007 coverage: conversation operations, normalized entries, filters,
-- reattachment, soft-delete/undo, and concurrent API mutations.

local api = require("review.api")
local git = require("review.git")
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
  end, 15000)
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

local function anchor_for(repo, revision_id, path, start_line, end_line, opts)
  opts = opts or {}
  local lines = vim.fn.readfile(repo.path(path))
  local file = snapshot.read_file(repo.path(path), { source = "worktree", path = path })
  assert(file.ok, vim.inspect(file.error))
  local scope = opts.scope or (start_line == nil and "file" or (start_line == end_line and "line" or "range"))
  local original = {
    revision_id = revision_id,
    path = path,
    source = "worktree",
    snapshot_id = file.value.id,
    start_line = start_line,
    end_line = end_line,
    context_before = {},
    context_after = {},
    availability = opts.availability or "saved",
  }
  local current = {
    revision_id = revision_id,
    path = path,
    snapshot_id = file.value.id,
    state = opts.state or "exact",
    start_line = start_line,
    end_line = end_line,
    availability = opts.availability or "saved",
    reason = opts.reason,
  }
  if scope ~= "file" then
    original.selected_lines = {}
    for line = start_line, end_line do
      original.selected_lines[#original.selected_lines + 1] = lines[line]
    end
  end
  if opts.current_nil then
    current.start_line = nil
    current.end_line = nil
  end
  return {
    scope = scope,
    side = "content",
    original = original,
    current = current,
  }, original, file.value
end

local function entries_by_id(result)
  local values = {}
  for _, entry in ipairs(result.value.entries) do
    values[entry.id] = entry
  end
  return values
end

local function new_fixture(ctx, prefix, files)
  local repo = repo_fixture.init(prefix)
  for path, lines in pairs(files) do
    repo.write(path, lines)
  end
  repo.git({ "add", "--", "." })
  repo.git({ "commit", "-q", "-m", "fixture" })
  local repository = discover(ctx, repo.dir).value
  local created = start(ctx, { repository = repository })
  assert(created.ok, vim.inspect(created.error))
  local document = created.value
  local root = store.resolve_root({ repository = repository }).value
  return repo, repository, document, root
end

return {
  {
    name = "threads, replies, edits, resolution, and duplicate requests preserve identity",
    tags = { "EFW-007", "M1" },
    run = function(ctx)
      with_cleanup(function(defer)
        local repo, _, document, root = new_fixture(ctx, "efw007-basic", {
          ["a.txt"] = { "one", "two", "three", "four", "five", "six" },
        })
        defer(repo.cleanup)

        local anchor, original, snap = anchor_for(repo, document.current_revision_id, "a.txt", 2, 3)
        local created = call(ctx, api.add_thread, request(document, root, "add-1", {
          anchor = anchor,
          body = "Reuse the parser.",
          type = "issue",
        }))
        ctx.truthy(created.ok, "add thread: " .. vim.inspect(created.error))
        local thread_id = created.value.entry.id
        local first_comment = created.value.entry.comments[1]
        ctx.eq(created.value.entry.path, "a.txt")
        ctx.eq(created.value.entry.start_line, 2)
        ctx.eq(created.value.entry.comment_count, 1)
        ctx.truthy(vim.deep_equal(created.value.entry.original, original), "original evidence")

        local replied = call(ctx, api.reply, request(document, root, "reply-1", {
          thread_id = thread_id,
          body = "I will extract the helper.",
        }))
        ctx.truthy(replied.ok, "reply")
        ctx.eq(replied.value.entry.comment_count, 2)
        ctx.eq(replied.value.entry.comments[1].id, first_comment.id)

        local edited = call(ctx, api.edit_comment, request(document, root, "edit-1", {
          comment_id = first_comment.id,
          body = "Reuse the existing parser instead.",
        }))
        ctx.truthy(edited.ok, "edit")
        local edited_comment = edited.value.entry.comments[1]
        ctx.eq(edited_comment.id, first_comment.id)
        ctx.eq(edited_comment.body, "Reuse the existing parser instead.")
        ctx.eq(edited_comment.edited, true)
        ctx.eq(edited_comment.history[1].body, "Reuse the parser.")

        local resolved = call(ctx, api.resolve, request(document, root, "resolve-1", {
          thread_id = thread_id,
        }))
        ctx.truthy(resolved.ok, "resolve")
        ctx.eq(resolved.value.entry.resolution, "resolved")
        ctx.eq(resolved.value.entry.anchor_state, "exact")
        ctx.eq(resolved.value.entry.current.start_line, 2)

        local reopened = call(ctx, api.reopen, request(document, root, "reopen-1", {
          thread_id = thread_id,
        }))
        ctx.truthy(reopened.ok, "reopen")
        ctx.eq(reopened.value.entry.resolution, "open")

        local duplicate = call(ctx, api.add_thread, request(document, root, "add-1", {
          anchor = anchor,
          body = "duplicate body",
        }))
        ctx.truthy(duplicate.ok, "duplicate add")
        ctx.eq(duplicate.value.duplicate, true)
        ctx.eq(duplicate.value.entry.id, thread_id)

        local all = api.entries({ session = document.id, storage_root = root })
        ctx.truthy(all.ok, "entries")
        ctx.eq(all.value.count, 1)
        ctx.eq(all.value.entries[1].comment_count, 2)

        local copy = api.thread({ session = document.id, storage_root = root, id = thread_id })
        copy.value.comments[1].body = "mutated copy"
        local reread = api.thread({ session = document.id, storage_root = root, id = thread_id })
        ctx.neq(reread.value.comments[1].body, "mutated copy")
        ctx.eq(snap.id, reread.value.original.snapshot_id)
      end)
    end,
  },

  {
    name = "twenty conversations across files support filters, reattachment, file anchors, and delete/undo",
    tags = { "EFW-007", "M1" },
    run = function(ctx)
      with_cleanup(function(defer)
        local files = {}
        for _, name in ipairs({ "a.txt", "b.txt", "c.txt" }) do
          local lines = {}
          for index = 1, 10 do
            lines[index] = name .. " line " .. index
          end
          files[name] = lines
        end
        local repo, _, document, root = new_fixture(ctx, "efw007-many", files)
        defer(repo.cleanup)

        local ids = {}
        local originals = {}
        local names = { "a.txt", "b.txt", "c.txt" }
        for index = 1, 20 do
          local path = names[(index % 3) + 1]
          local start_line = (index % 6) + 1
          local end_line = start_line + (index % 2)
          local anchor, original = anchor_for(
            repo,
            document.current_revision_id,
            path,
            start_line,
            end_line
          )
          local created = call(ctx, api.add_thread, request(document, root, "many-add-" .. index, {
            anchor = anchor,
            body = "conversation " .. index,
            type = index % 4 == 0 and "praise" or "issue",
          }))
          ctx.truthy(created.ok, "add many " .. index .. ": " .. vim.inspect(created.error))
          ids[#ids + 1] = created.value.entry.id
          originals[created.value.entry.id] = original
          if index % 3 == 0 then
            call(ctx, api.reply, request(document, root, "many-reply-" .. index, {
              thread_id = created.value.entry.id,
              body = "reply " .. index,
            }))
          end
          if index % 4 == 0 then
            local comment_id = created.value.entry.comments[1].id
            call(ctx, api.edit_comment, request(document, root, "many-edit-" .. index, {
              comment_id = comment_id,
              body = "edited conversation " .. index,
            }))
          end
          if index % 5 == 0 then
            call(ctx, api.resolve, request(document, root, "many-resolve-" .. index, {
              thread_id = created.value.entry.id,
            }))
          end
        end

        local all = api.entries({ session = document.id, storage_root = root })
        ctx.eq(all.value.count, 20)
        for _, id in ipairs(ids) do
          ctx.truthy(entries_by_id(all)[id], "entry " .. id)
        end
        for index = 2, #all.value.entries do
          local previous = all.value.entries[index - 1]
          local current = all.value.entries[index]
          if previous.path == current.path then
            ctx.truthy((previous.start_line or math.huge) <= (current.start_line or math.huge), "stable order")
          else
            ctx.truthy(previous.path < current.path, "stable path order")
          end
        end

        local open = api.entries({ session = document.id, storage_root = root, resolution = "open" })
        local resolved = api.entries({ session = document.id, storage_root = root, resolution = "resolved" })
        ctx.eq(open.value.count + resolved.value.count, 20)
        ctx.eq(resolved.value.count, 4)
        local path_filter = api.entries({ session = document.id, storage_root = root, path = "b.txt" })
        for _, entry in ipairs(path_filter.value.entries) do
          ctx.eq(entry.path, "b.txt")
        end

        local target_id = ids[1]
        local target_entry = api.thread({ session = document.id, storage_root = root, id = target_id }).value
        local target_original = vim.deepcopy(target_entry.original)
        local reanchored = call(ctx, api.reanchor, request(document, root, "many-reanchor", {
          thread_id = target_id,
          selection = {
            revision_id = document.current_revision_id,
            path = target_entry.path,
            side = "content",
            snapshot_id = target_entry.original.snapshot_id,
            start_line = 8,
            end_line = 9,
            selected_lines = { "new one", "new two" },
            actor = { name = "reviewer", kind = "human" },
            reason = "moved",
          },
        }))
        ctx.truthy(reanchored.ok, "reanchor: " .. vim.inspect(reanchored.error))
        ctx.eq(reanchored.value.entry.current.start_line, 8)
        ctx.eq(#reanchored.value.entry.amendments, 1)
        ctx.truthy(vim.deep_equal(reanchored.value.entry.original, target_original), "reanchor original preserved")

        local file_anchor = anchor_for(repo, document.current_revision_id, "a.txt", nil, nil, {
          scope = "file",
        })
        local file_thread = call(ctx, api.add_thread, request(document, root, "file-thread", {
          anchor = file_anchor,
          body = "Whole file note.",
          type = "note",
        }))
        ctx.truthy(file_thread.ok, "file anchor")
        ctx.eq(file_thread.value.entry.start_line, nil)
        ctx.eq(file_thread.value.entry.end_line, nil)
        ctx.eq(file_thread.value.entry.scope, "file")

        local ambiguous_anchor = anchor_for(repo, document.current_revision_id, "b.txt", 3, 4, {
          state = "ambiguous",
          current_nil = true,
        })
        local ambiguous = call(ctx, api.add_thread, request(document, root, "ambiguous-thread", {
          anchor = ambiguous_anchor,
          body = "Maybe here.",
        }))
        ctx.truthy(ambiguous.ok, "ambiguous anchor")
        ctx.eq(ambiguous.value.entry.anchor_state, "ambiguous")
        local apply_action = nil
        for _, act in ipairs(ambiguous.value.entry.actions) do
          if act.id == "apply" then
            apply_action = act
          end
        end
        ctx.eq(apply_action.enabled, false)
        ctx.eq(apply_action.disabled_reason, "anchor_not_confident")

        local duplicate_range = anchor_for(repo, document.current_revision_id, "a.txt", 2, 2)
        local overlap_one = call(ctx, api.add_thread, request(document, root, "overlap-1", {
          anchor = duplicate_range,
          body = "overlap one",
        }))
        local overlap_two = call(ctx, api.add_thread, request(document, root, "overlap-2", {
          anchor = duplicate_range,
          body = "overlap two",
        }))
        ctx.truthy(overlap_one.ok and overlap_two.ok, "overlapping threads")
        ctx.neq(overlap_one.value.entry.id, overlap_two.value.entry.id)

        local remote_anchor = anchor_for(repo, document.current_revision_id, "c.txt", 5, 5)
        local remote = call(ctx, api.add_thread, request(document, root, "remote-thread", {
          anchor = remote_anchor,
          body = "imported discussion",
          remote = { thread_node_id = "MDExOlB1bGxSZXF1ZXN0UmV2aWV3VGhyZWFk" },
        }))
        ctx.truthy(remote.ok, "remote-backed thread")
        local deleted = call(ctx, api.delete, request(document, root, "delete-remote", {
          id = remote.value.entry.id,
        }))
        ctx.truthy(deleted.ok, "delete remote thread")
        ctx.eq(deleted.value.entry.deleted, true)
        ctx.eq(api.entries({ session = document.id, storage_root = root }).value.count, 24)
        local included = api.entries({
          session = document.id,
          storage_root = root,
          include_deleted = true,
        })
        ctx.eq(included.value.count, 25)
        ctx.eq(entries_by_id(included)[remote.value.entry.id].deleted, true)
        ctx.truthy(entries_by_id(included)[remote.value.entry.id].remote, "remote identity retained")

        local undone = call(ctx, api.undo, request(document, root, "undo-remote", {}))
        ctx.truthy(undone.ok, "undo thread")
        ctx.eq(undone.value.entry.deleted, false)
        ctx.truthy(undone.value.entry.remote, "remote identity after undo")
        ctx.eq(api.entries({ session = document.id, storage_root = root }).value.count, 25)

        local read = store.read_session({ storage_root = root, session_id = document.id })
        ctx.truthy(read.ok, "reopen store")
        ctx.eq(#read.value.threads, 25)
        ctx.truthy(
          vim.deep_equal(read.value.threads[1].anchor.original, originals[read.value.threads[1].id]),
          "reopened original evidence"
        )
      end)
    end,
  },

  {
    name = "concurrent replies through the API preserve both writes and request IDs",
    tags = { "EFW-007", "M1" },
    run = function(ctx)
      with_cleanup(function(defer)
        local repo, _, document, root = new_fixture(ctx, "efw007-concurrent", {
          ["a.txt"] = { "one", "two", "three" },
        })
        defer(repo.cleanup)
        local anchor = anchor_for(repo, document.current_revision_id, "a.txt", 2, 2)
        local created = call(ctx, api.add_thread, request(document, root, "concurrent-add", {
          anchor = anchor,
          body = "initial",
        }))
        ctx.truthy(created.ok, "concurrent thread")
        local thread_id = created.value.entry.id

        local results = {}
        local first = api.reply(request(document, root, "concurrent-reply-1", {
          thread_id = thread_id,
          body = "first concurrent",
        }), function(result)
          results[1] = result
        end)
        local second = api.reply(request(document, root, "concurrent-reply-2", {
          thread_id = thread_id,
          body = "second concurrent",
        }), function(result)
          results[2] = result
        end)
        vim.wait(20000, function()
          return results[1] ~= nil and results[2] ~= nil
        end, 10)
        ctx.truthy(results[1].ok, "first reply")
        ctx.truthy(results[2].ok, "second reply")
        ctx.truthy(first and second, "handles retained")

        local entry = api.thread({ session = document.id, storage_root = root, id = thread_id }).value
        ctx.eq(entry.comment_count, 3)
        local bodies = {}
        for _, comment in ipairs(entry.comments) do
          bodies[comment.body] = true
        end
        ctx.truthy(bodies["first concurrent"], "first concurrent body")
        ctx.truthy(bodies["second concurrent"], "second concurrent body")

        local duplicate = call(ctx, api.reply, request(document, root, "concurrent-reply-1", {
          thread_id = thread_id,
          body = "should not duplicate",
        }))
        ctx.truthy(duplicate.ok, "duplicate reply")
        ctx.eq(duplicate.value.duplicate, true)
        ctx.eq(
          api.thread({ session = document.id, storage_root = root, id = thread_id }).value.comment_count,
          3
        )
      end)
    end,
  },

  {
    name = "resolution and soft-delete remain independent of anchor confidence and remote state",
    tags = { "EFW-007", "M1" },
    run = function(ctx)
      with_cleanup(function(defer)
        local repo, _, document, root = new_fixture(ctx, "efw007-independent", {
          ["a.txt"] = { "one", "two", "three", "four" },
        })
        defer(repo.cleanup)

        local anchor = anchor_for(repo, document.current_revision_id, "a.txt", 2, 3, {
          state = "outdated",
          current_nil = true,
          reason = "content changed",
        })
        local created = call(ctx, api.add_thread, request(document, root, "outdated-add", {
          anchor = anchor,
          body = "needs review",
          remote = { thread_node_id = "PRRT_outdated" },
        }))
        ctx.truthy(created.ok, "outdated thread")
        ctx.eq(created.value.entry.anchor_state, "outdated")
        local thread_id = created.value.entry.id
        local original = vim.deepcopy(created.value.entry.original)

        local resolved = call(ctx, api.resolve, request(document, root, "outdated-resolve", {
          thread_id = thread_id,
        }))
        ctx.truthy(resolved.ok, "resolve outdated")
        ctx.eq(resolved.value.entry.resolution, "resolved")
        ctx.eq(resolved.value.entry.anchor_state, "outdated")
        ctx.eq(resolved.value.entry.current.start_line, nil)
        ctx.truthy(vim.deep_equal(resolved.value.entry.original, original), "anchor unchanged by resolve")

        local deleted = call(ctx, api.delete, request(document, root, "outdated-delete", {
          id = thread_id,
        }))
        ctx.truthy(deleted.ok, "delete outdated remote thread")
        ctx.eq(deleted.value.entry.deleted, true)
        ctx.truthy(deleted.value.entry.remote, "remote identity preserved on tombstone")
        ctx.eq(api.entries({ session = document.id, storage_root = root }).value.count, 0)
        ctx.eq(
          api.entries({ session = document.id, storage_root = root, include_deleted = true }).value.count,
          1
        )

        local undone = call(ctx, api.undo, request(document, root, "outdated-undo", {}))
        ctx.truthy(undone.ok, "undo remote tombstone")
        ctx.eq(undone.value.entry.deleted, false)
        ctx.eq(undone.value.entry.resolution, "resolved")
        ctx.eq(undone.value.entry.anchor_state, "outdated")
        ctx.truthy(undone.value.entry.remote, "remote identity after undo")
        ctx.eq(api.entries({ session = document.id, storage_root = root }).value.count, 1)
      end)
    end,
  },
}
