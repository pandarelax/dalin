local anchor = require("review.anchor")
local store = require("review.store")

return {
  {
    name = "capture_file extracts selected lines and surrounding context",
    run = function(t)
      local repo = t.make_git_repo({
        ["src/app.lua"] = table.concat({ "l1", "l2", "l3", "l4", "l5", "l6" }, "\n") .. "\n",
      })
      local a, bytes, err = anchor.capture_file(repo.dir, "src/app.lua", {
        start_line = 3, end_line = 4, context_lines = 2,
      })
      t.falsy(err)
      t.eq(bytes, "l1\nl2\nl3\nl4\nl5\nl6\n")
      t.eq(a.scope, "range")
      t.eq(a.original.selected_lines, { "l3", "l4" })
      t.eq(a.original.context_before, { "l1", "l2" })
      t.eq(a.original.context_after, { "l5", "l6" })
      t.eq(a.current.state, "exact")

      local first = anchor.capture_file(repo.dir, "src/app.lua", {
        start_line = 1, end_line = 1, context_lines = 1,
      })
      t.eq(first.scope, "line")
      t.eq(first.original.context_before, {})
      t.eq(first.original.context_after, { "l2" })

      local last = anchor.capture_file(repo.dir, "src/app.lua", {
        start_line = 6, end_line = 6, context_lines = 2,
      })
      t.eq(last.original.context_before, { "l4", "l5" })
      t.eq(last.original.context_after, {})

      local file_anchor = anchor.capture_file(repo.dir, "src/app.lua", { file = true })
      t.eq(file_anchor.scope, "file")
      t.eq(file_anchor.original.selected_lines, {})
      t.eq(file_anchor.original.context_before, {})
      t.eq(file_anchor.original.context_after, {})

      local bad, _, bad_err = anchor.capture_lines("one\n", {
        path = "one.txt", start_line = 1, end_line = 4,
      })
      t.falsy(bad)
      t.truthy(bad_err)
    end,
  },
  {
    name = "capture_buffer tracks modified state and context",
    run = function(t)
      local repo = t.make_git_repo({ ["buf.txt"] = "one\ntwo\nthree\nfour\n" })
      vim.cmd("edit " .. vim.fn.fnameescape(repo.path("buf.txt")))
      local bufnr = vim.api.nvim_get_current_buf()
      local clean, _, clean_err = anchor.capture_buffer(bufnr, repo.dir, {
        start_line = 2, end_line = 3, context_lines = 1,
      })
      t.falsy(clean_err)
      t.eq(clean.original.buffer_only, false)
      t.eq(clean.original.selected_lines, { "two", "three" })
      t.eq(clean.original.context_before, { "one" })
      t.eq(clean.original.context_after, { "four" })

      vim.api.nvim_buf_set_lines(bufnr, 1, 2, false, { "TWO" })
      local dirty, _, dirty_err = anchor.capture_buffer(bufnr, repo.dir, {
        start_line = 2, end_line = 2,
      })
      t.falsy(dirty_err)
      t.eq(dirty.original.buffer_only, true)
      t.eq(dirty.original.selected_lines, { "TWO" })
      vim.cmd("bwipeout!")
    end,
  },
  {
    name = "resolve handles exact, mapped, missing, and ambiguous anchors",
    run = function(t)
      local original = "a\nb\nc\nd\n"
      local a = anchor.capture_lines(original, { path = "f.txt", start_line = 3, end_line = 4, context_lines = 1 })
      local exact = anchor.resolve(a, original, original)
      t.eq(exact.state, "exact")
      t.eq(exact.start_line, 3)

      local inserted = "x\ny\na\nb\nc\nd\n"
      local mapped = anchor.resolve(a, inserted, original)
      t.eq(mapped.state, "mapped")
      t.eq(mapped.start_line, 5)
      t.eq(mapped.end_line, 6)

      local edited = "a\nb\nC\nd\n"
      local missing = anchor.resolve(a, edited, original)
      t.eq(missing.state, "missing")
      t.eq(missing.start_line, nil)
      t.truthy(missing.reason)

      local ambiguous_anchor = anchor.capture_lines("target\ntarget\n", {
        path = "dup.txt", start_line = 1, end_line = 1, context_lines = 1,
      })
      local ambiguous = anchor.resolve(ambiguous_anchor, "target\ntarget\ntarget\n", nil)
      t.eq(ambiguous.state, "ambiguous")
      t.eq(ambiguous.reason, "multiple matches")

      local context_anchor = anchor.capture_lines("head\ntarget\ntail\n", {
        path = "ctx.txt", start_line = 2, end_line = 2, context_lines = 1,
      })
      local disambiguated = anchor.resolve(
        context_anchor,
        "HEAD\ntarget\ntail\nextra\nhead\ntarget\ntail\n",
        nil
      )
      t.eq(disambiguated.state, "mapped")
      t.eq(disambiguated.start_line, 6)

      local file_anchor = anchor.capture_lines("x\n", { path = "gone.txt", file = true })
      local missing_file = anchor.resolve(file_anchor, nil, nil)
      t.eq(missing_file.state, "missing")
      t.eq(anchor.resolve(file_anchor, "changed\n", "x\n").state, "exact")
    end,
  },
  {
    name = "refresh_session updates current state without altering original snapshots",
    run = function(t)
      local repo = t.make_git_repo({ ["f.txt"] = "a\nb\nc\nd\n" })
      local store_root = store.resolve_root({ storage_root = t.temp_dir("store") })
      local a, _, err = anchor.capture_file(repo.dir, "f.txt", {
        start_line = 3, end_line = 3, store_root = store_root,
      })
      t.falsy(err)
      t.truthy(a.original.snapshot_id)
      local original_before = vim.deepcopy(a.original)
      local session = store.new_session({ root = repo.dir, branch = "main" })
      session.threads = {
        { id = "t_1", resolution = "open", anchor = a },
        { id = "t_2", resolution = "resolved", anchor = vim.deepcopy(a) },
      }
      repo.write("f.txt", "new1\nnew2\na\nb\nc\nd\n")
      local summary = anchor.refresh_session(session, store_root, repo.dir)
      t.eq(summary.updated, 1)
      t.eq(summary.mapped, 1)
      t.eq(summary.missing, 0)
      t.eq(session.threads[1].anchor.current.state, "mapped")
      t.eq(session.threads[1].anchor.current.start_line, 5)
      t.eq(session.threads[1].anchor.original, original_before)
      t.eq(session.threads[2].anchor.current.start_line, 3)

      vim.uv.fs_unlink(repo.path("f.txt"))
      local second = anchor.refresh_session(session, store_root, repo.dir)
      t.eq(second.missing, 1)
      t.eq(session.threads[1].anchor.current.state, "missing")
    end,
  },
}
