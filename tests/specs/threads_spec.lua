local export = require("review.export")
local store = require("review.store")
local threads = require("review.threads")

local function anchor(path, start_line, end_line, selected, file)
  local original = {
    path = path,
    start_line = start_line,
    end_line = end_line or start_line,
    selected_lines = selected or {},
    context_before = {},
    context_after = {},
    buffer_only = false,
  }
  return {
    scope = file and "file" or (start_line == (end_line or start_line) and "line" or "range"),
    side = "content",
    original = original,
    current = {
      path = path,
      start_line = start_line,
      end_line = end_line or start_line,
      state = "exact",
      reason = nil,
    },
  }
end

local function session()
  return store.new_session({ name = "test", root = "/repo", branch = "main" })
end

return {
  {
    name = "thread lifecycle: add, reply, edit, resolve, reopen, delete, and undo",
    run = function(t)
      local s = session()
      local thread, comment = threads.add(s, {
        anchor = anchor("src/app.lua", 5, 5, { "line five" }),
        body = "first comment",
        type = "question",
        actor = { name = "alice", kind = "human" },
      })
      t.truthy(thread)
      t.truthy(comment)
      t.eq(thread.resolution, "open")
      t.eq(thread.type, "question")
      t.eq(thread.comments[1].author.name, "alice")

      local _, add_err = threads.add(s, { anchor = anchor("a.lua", 1, 1), body = "  " })
      t.truthy(add_err)

      local reply, reply_err = threads.reply(s, thread.id, {
        body = "a reply",
        actor = { name = "bob", kind = "human" },
      })
      t.falsy(reply_err)
      t.eq(#thread.comments, 2)
      t.eq(reply.author.name, "bob")

      local edited, edit_err = threads.edit_comment(s, reply.id, "edited reply")
      t.falsy(edit_err)
      t.eq(edited.body, "edited reply")
      t.truthy(edited.edited_at)
      local _, empty_err = threads.edit_comment(s, reply.id, "")
      t.truthy(empty_err)

      local resolved = threads.set_resolution(s, thread.id, "resolved")
      t.eq(resolved.resolution, "resolved")
      t.eq(threads.set_resolution(s, thread.id, "open").resolution, "open")
      local _, bad_res = threads.set_resolution(s, thread.id, "bogus")
      t.truthy(bad_res)

      local deleted = threads.delete(s, thread.id)
      t.truthy(deleted.deleted_at)
      t.eq(#threads.list(s, { resolution = "all" }), 0)
      t.eq(#threads.list(s, { resolution = "all", include_deleted = true }), 1)

      local undone, undo_err = threads.undo(s)
      t.falsy(undo_err)
      t.eq(undone.id, thread.id)
      t.eq(undone.deleted_at, nil)
      local _, empty_undo = threads.undo(s)
      t.truthy(empty_undo)
    end,
  },
  {
    name = "list sorting and at_location overlapping lookup",
    run = function(t)
      local s = session()
      local function add(path, start_line, id, file)
        local thread = threads.add(s, {
          anchor = anchor(path, start_line, start_line, {}, file),
          body = id,
        })
        thread.id = id
        return thread
      end
      add("b.lua", 1, "t_3")
      add("a.lua", 5, "t_2")
      add("a.lua", 2, "t_b")
      add("a.lua", 2, "t_a")
      add("a.lua", nil, "t_file", true)
      local listed = threads.list(s, { resolution = "all" })
      local ids = vim.tbl_map(function(thread) return thread.id end, listed)
      t.eq(ids, { "t_a", "t_b", "t_2", "t_file", "t_3" })

      local first = threads.add(s, {
        anchor = anchor("a.lua", 2, 4, {}),
        body = "range one",
      })
      local second = threads.add(s, {
        anchor = anchor("a.lua", 4, 5, {}),
        body = "range two",
      })
      local file_thread = threads.add(s, {
        anchor = anchor("a.lua", nil, nil, {}, true),
        body = "file level",
      })
      local resolved = threads.add(s, { anchor = anchor("a.lua", 4, 4, {}), body = "resolved" })
      threads.set_resolution(s, resolved.id, "resolved")
      local deleted = threads.add(s, { anchor = anchor("a.lua", 4, 4, {}), body = "deleted" })
      threads.delete(s, deleted.id)
      local at_four = threads.at_location(s, "a.lua", 4)
      local at_ids = vim.tbl_map(function(thread) return thread.id end, at_four)
      t.truthy(vim.tbl_contains(at_ids, first.id))
      t.truthy(vim.tbl_contains(at_ids, second.id))
      t.truthy(vim.tbl_contains(at_ids, file_thread.id))
      t.falsy(vim.tbl_contains(at_ids, resolved.id))
      t.falsy(vim.tbl_contains(at_ids, deleted.id))
      local at_one = threads.at_location(s, "a.lua", 1)
      local one_ids = vim.tbl_map(function(thread) return thread.id end, at_one)
      t.truthy(vim.tbl_contains(one_ids, file_thread.id))
      t.truthy(vim.tbl_contains(one_ids, "t_file"))
    end,
  },
  {
    name = "agent reports record evidence and never resolve threads",
    run = function(t)
      local s = session()
      local thread = threads.add(s, { anchor = anchor("a.lua", 1, 1), body = "fix this" })
      local report, err = threads.add_report(s, thread.id, {
        state = "addressed", body = "done", actor = { name = "agent", kind = "agent" },
      })
      t.falsy(err)
      t.eq(report.state, "addressed")
      t.eq(thread.resolution, "open")
      t.eq(threads.counts(s).addressed, 1)
      local second = threads.add_report(s, thread.id, { state = "needs_clarification" })
      t.eq(second.state, "needs_clarification")
      t.eq(thread.resolution, "open")
      threads.add_report(s, thread.id, { state = "declined" })
      t.eq(thread.resolution, "open")
      t.eq(threads.latest_report(thread).state, "declined")
      t.eq(threads.counts(s).addressed, 0)
      local _, bad = threads.add_report(s, thread.id, { state = "invalid" })
      t.truthy(bad)
      t.eq(#threads.list(s, { resolution = "open", addressed_only = true }), 0)
    end,
  },
  {
    name = "suggestions encode fences and apply with native undo guards",
    run = function(t)
      local suggestion = threads.make_suggestion({ "old1", "old2" }, { "new1" })
      t.match(suggestion.original_hash, "^sha256:")
      local markdown = threads.encode_suggestion_markdown({ "a", "```lua", "b" })
      t.match(markdown, "^````suggestion\n")
      t.match(markdown, "\n````$")

      local repo = t.make_git_repo({ ["app.lua"] = "top\nold1\nold2\nbottom\n" })
      vim.cmd("edit " .. vim.fn.fnameescape(repo.path("app.lua")))
      local bufnr = vim.api.nvim_get_current_buf()
      local s = session()
      local thread = threads.add(s, {
        anchor = anchor("app.lua", 2, 3, { "old1", "old2" }),
        body = "replace",
        suggestion = suggestion,
      })
      local applied, apply_err = threads.apply_suggestion(s, thread.id, bufnr, {})
      t.falsy(apply_err)
      t.eq(applied.start_line, 2)
      t.eq(applied.end_line, 2)
      t.eq(vim.api.nvim_buf_get_lines(bufnr, 0, -1, false), { "top", "new1", "bottom" })
      t.eq(thread.resolution, "open")
      t.truthy(thread.comments[1].suggestion.applied_at)
      t.eq(threads.latest_report(thread).state, "addressed")
      vim.cmd("silent undo")
      t.eq(vim.api.nvim_buf_get_lines(bufnr, 0, -1, false), { "top", "old1", "old2", "bottom" })

      local stale = threads.add(s, {
        anchor = anchor("app.lua", 2, 2, { "stale" }),
        body = "",
        suggestion = threads.make_suggestion({ "stale" }, { "replacement" }),
      })
      vim.api.nvim_buf_set_lines(bufnr, 1, 2, false, { "changed" })
      local rejected, reject_err = threads.apply_suggestion(s, stale.id, bufnr, {})
      t.falsy(rejected)
      t.match(reject_err, "changed")
      t.eq(vim.api.nvim_buf_get_lines(bufnr, 1, 2, false), { "changed" })
      vim.cmd("silent undo")
    end,
  },
  {
    name = "reviewed marks invalidate when file content changes",
    run = function(t)
      local s = session()
      local marked, err = threads.toggle_reviewed(s, "a.lua", "one\n")
      t.falsy(err)
      t.eq(marked.reviewed, true)
      t.eq(threads.reviewed_status(s, "a.lua", "one\n").valid, true)
      t.eq(threads.reviewed_status(s, "a.lua", "two\n").valid, false)
      t.eq(threads.reviewed_status(s, "b.lua", "one\n").marked, false)
      threads.toggle_reviewed(s, "a.lua", "one\n")
      t.eq(threads.reviewed_status(s, "a.lua", "one\n").marked, false)
    end,
  },
  {
    name = "export builds JSON and Markdown and writes atoms",
    run = function(t)
      local s = session()
      s.source.branch = "feature"
      local thread = threads.add(s, {
        anchor = anchor("src/app.lua", 5, 7, { "first line", "second line" }),
        body = "please fix",
        type = "issue",
        actor = { name = "alice", kind = "human" },
        suggestion = threads.make_suggestion({ "old" }, { "new" }),
      })
      threads.add_report(s, thread.id, {
        state = "addressed", body = "done", actor = { name = "agent", kind = "agent" },
      })
      local envelope = export.build(s, { resolution = "all" })
      t.eq(envelope.schema, "efiew.feedback/2")
      t.eq(envelope.count, 1)
      t.eq(envelope.threads[1].id, thread.id)
      local json = export.to_json(envelope)
      local decoded = vim.json.decode(json)
      t.eq(decoded.schema, "efiew.feedback/2")
      t.eq(decoded.threads[1].comments[1].body, "please fix")
      local markdown = export.to_markdown(envelope)
      t.match(markdown, "# Review feedback: test")
      t.match(markdown, "src/app%.lua:5%-7")
      t.match(markdown, "%*%*alice%*%*")
      t.match(markdown, "please fix")
      t.match(markdown, "Report: addressed")
      t.match(markdown, "```diff")
      t.match(markdown, "> second line")

      local dir = t.temp_dir("export")
      local result, run_err = export.run(s, { resolution = "all", out = dir .. "/feedback.json" })
      t.falsy(run_err)
      t.eq(result.out, dir .. "/feedback.json")
      local bytes = require("review.store").read_bytes(dir .. "/feedback.json")
      t.eq(vim.json.decode(bytes).count, 1)
      local md_result, md_err = export.run(s, { resolution = "all", out = dir .. "/feedback.md" })
      t.falsy(md_err)
      t.match(md_result.markdown, "Review feedback")
      t.match(require("review.store").read_bytes(dir .. "/feedback.md"), "Review feedback")
    end,
  },
  {
    name = "list filters by ids, preserves order, and includes requested resolved threads",
    run = function(t)
      local s = session()
      local first = threads.add(s, { anchor = anchor("a.lua", 1, 1, {}), body = "first" })
      local second = threads.add(s, { anchor = anchor("b.lua", 2, 2, {}), body = "second" })
      local third = threads.add(s, { anchor = anchor("c.lua", 3, 3, {}), body = "third" })
      threads.set_resolution(s, first.id, "resolved")

      local listed = threads.list(s, { ids = { second.id, first.id } })
      local ids = vim.tbl_map(function(thread) return thread.id end, listed)
      t.eq(ids, { first.id, second.id })
      t.eq(#threads.list(s, { ids = { third.id } }), 1)
      local lookup = threads.list(s, { ids = { [second.id] = true, [third.id] = false } })
      t.eq(#lookup, 1)
      t.eq(lookup[1].id, second.id)
      local open_only = threads.list(s, { ids = { second.id, first.id }, resolution = "open" })
      t.eq(#open_only, 1)
      t.eq(open_only[1].id, second.id)
    end,
  },
  {
    name = "prompt export is token-efficient, grouped by file, and replacement-only",
    run = function(t)
      local s = session()
      local single = threads.add(s, {
        anchor = anchor("src/a.lua", 10, 10, { "local x = 1" }),
        body = "fix this",
        type = "issue",
        actor = { name = "alice", kind = "human" },
      })
      threads.add_report(s, single.id, { state = "addressed", body = "done" })
      threads.set_resolution(s, single.id, "resolved")
      local range = threads.add(s, {
        anchor = anchor("src/r.lua", 10, 12, { "line ten", "line eleven", "line twelve" }),
        body = "range note",
      })
      local file = threads.add(s, {
        anchor = anchor("src/f.lua", nil, nil, {}, true),
        body = "file note",
      })
      local grouped_line = threads.add(s, {
        anchor = anchor("src/group.lua", 10, 10, {}),
        body = "first group",
        actor = { name = "alice", kind = "human" },
      })
      local grouped_range = threads.add(s, {
        anchor = anchor("src/group.lua", 20, 22, {}),
        body = "second group",
        actor = { name = "bob", kind = "human" },
      })
      local grouped_file = threads.add(s, {
        anchor = anchor("src/group.lua", nil, nil, {}, true),
        body = "file group",
      })
      local replied = threads.add(s, {
        anchor = anchor("src/m.lua", 3, 3, {}),
        body = "first comment",
        actor = { name = "alice", kind = "human" },
      })
      threads.reply(s, replied.id, { body = "second comment", actor = { name = "bob", kind = "human" } })
      local suggestion = threads.add(s, {
        anchor = anchor("src/s.lua", 5, 5, {}),
        body = "replace this",
        suggestion = threads.make_suggestion({ "old line" }, { "new1", "new2" }),
      })
      local wide = threads.add(s, {
        anchor = anchor("src/w.lua", 8, 8, {}),
        body = "",
        suggestion = threads.make_suggestion({ "old" }, { "a", "```lua", "b" }),
      })

      local single_prompt = export.to_prompt(export.build(s, { ids = { single.id } }))
      t.eq(single_prompt, "@src/a.lua:10\nfix this")
      t.falsy(single_prompt:find(":10%-10", 1, true), "single-line ranges have no -10")

      local range_prompt = export.to_prompt(export.build(s, { ids = { range.id } }))
      t.eq(range_prompt, "@src/r.lua:10-12\nrange note")
      local file_prompt = export.to_prompt(export.build(s, { ids = { file.id } }))
      t.eq(file_prompt, "@src/f.lua\nfile note")

      local group_prompt = export.to_prompt(export.build(s, {
        ids = { grouped_range.id, grouped_file.id, grouped_line.id },
      }))
      t.eq(group_prompt, "@src/group.lua\nL10: first group\nL20-22: second group\nfile group")

      local replied_prompt = export.to_prompt(export.build(s, { ids = { replied.id } }))
      t.eq(replied_prompt, "@src/m.lua:3\nfirst comment\nsecond comment")

      local suggestion_prompt = export.to_prompt(export.build(s, { ids = { suggestion.id } }))
      t.eq(suggestion_prompt, "@src/s.lua:5\nreplace this\nReplace with:\n```\nnew1\nnew2\n```")
      t.falsy(suggestion_prompt:find("old line", 1, true), "replacement-only suggestion omits original lines")
      local wide_prompt = export.to_prompt(export.build(s, { ids = { wide.id } }))
      t.eq(wide_prompt, "@src/w.lua:8\nReplace with:\n````\na\n```lua\nb\n````")

      for _, prompt in ipairs({ single_prompt, range_prompt, file_prompt, group_prompt, replied_prompt }) do
        for _, noise in ipairs({
          "[issue]", "(id:", "> ", "**alice**", "**bob**", "alice", "bob",
          "Report", "done", "[edited]", "[resolved]",
        }) do
          t.falsy(prompt:find(noise, 1, true), "prompt must not contain " .. noise)
        end
      end

      local all_prompt = export.to_prompt(export.build(s, { resolution = "all" }))
      t.truthy(all_prompt:find("\n\n@src/", 1, true), "file groups separated by one blank line")
      t.eq(export.to_prompt({ threads = {} }), "")
    end,
  },
  {
    name = "set_resolution_many and delete_many batch updates with single undo",
    run = function(t)
      local s = session()
      local first = threads.add(s, { anchor = anchor("a.lua", 1, 1, {}), body = "first" })
      local second = threads.add(s, { anchor = anchor("b.lua", 2, 2, {}), body = "second" })
      local third = threads.add(s, { anchor = anchor("c.lua", 3, 3, {}), body = "third" })

      local revision = s.revision
      local updated, update_err = threads.set_resolution_many(s, { first.id, second.id, first.id }, "resolved")
      t.falsy(update_err)
      t.eq(#updated, 2)
      t.eq(first.resolution, "resolved")
      t.eq(second.resolution, "resolved")
      t.eq(s.revision, revision + 1)
      local _, bad_res = threads.set_resolution_many(s, { first.id }, "bogus")
      t.truthy(bad_res)
      local _, empty_ids = threads.set_resolution_many(s, {}, "resolved")
      t.truthy(empty_ids)
      local _, no_match = threads.set_resolution_many(s, { "t_missing" }, "resolved")
      t.truthy(no_match)

      local deleted, delete_err = threads.delete_many(s, { first.id, second.id, first.id })
      t.falsy(delete_err)
      t.eq(#deleted, 2)
      t.truthy(first.deleted_at)
      t.truthy(second.deleted_at)
      t.falsy(third.deleted_at)
      t.eq(#s.undo, 1)
      t.eq(s.undo[1].kind, "delete_threads")
      local remaining = threads.list(s, { resolution = "all" })
      t.eq(#remaining, 1)
      t.eq(remaining[1].id, third.id)

      local restored, undo_err = threads.undo(s)
      t.falsy(undo_err)
      t.eq(#restored, 2)
      t.falsy(first.deleted_at)
      t.falsy(second.deleted_at)
      t.eq(#threads.list(s, { resolution = "all" }), 3)
    end,
  },
}
