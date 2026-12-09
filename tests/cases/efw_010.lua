-- EFW-010 coverage: unified diff rendering, row-map conversion, hunk
-- navigation, metadata states, and immutable snapshot buffers.

local contracts = require("review.contracts")
local diff_ui = require("review.ui.diff")
local git = require("review.git")
local lifecycle = require("review.lifecycle")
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

local function find_row(row_map, path, kind)
  for index, row in ipairs(row_map) do
    if row.kind == kind and (row.path_new == path or row.path_old == path) then
      return index, row
    end
  end
  return nil, nil
end

local function rendered_contains(lines, needle)
  for _, line in ipairs(lines) do
    if line:find(needle, 1, true) then
      return true
    end
  end
  return false
end

local function compare(ctx, request)
  return ctx.await(function(done)
    return git.compare(request, done)
  end, 20000)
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
    name = "diff rows map to correct old/new coordinates and reject unsafe selections",
    tags = { "EFW-010", "M1" },
    run = function(ctx)
      with_cleanup(function(defer)
        local repo = repo_fixture.init("efw010-rows")
        defer(repo.cleanup)
        local original = {}
        for index = 1, 20 do
          original[index] = "line " .. index
        end
        repo.write("multi.txt", original)
        repo.write("del.txt", { "delete one", "delete two" })
        repo.write("rename-old.txt", { "rename me" })
        repo.write("eof.txt", { "first", "last" })
        repo.write("mode.sh", { "echo hi" })
        repo.write_bytes("bin.dat", "bin\0one")
        repo.git({ "add", "--", "." })
        repo.git({ "commit", "-q", "-m", "initial" })

        local changed = vim.deepcopy(original)
        changed[3] = "changed three"
        changed[15] = "changed fifteen"
        repo.write("multi.txt", changed)
        vim.uv.fs_unlink(repo.path("del.txt"))
        repo.git({ "mv", "rename-old.txt", "rename-new.txt" })
        repo.write("eof.txt", { "first" })
        repo.chmod("mode.sh", 493)
        repo.write_bytes("bin.dat", "bin\0two")
        repo.write_bytes("empty.txt", "")
        repo.git({ "add", "--", "empty.txt" })

        local compared = compare(ctx, { cwd = repo.dir, content_source = "worktree" })
        ctx.truthy(compared.ok, "comparison")

        local lines, row_map, hunks = diff_ui.render(compared.value)
        ctx.truthy(#lines > 0, "rendered lines")
        ctx.eq(#lines, #row_map, "row map aligns with lines")
        ctx.truthy(#hunks >= 2, "multiple hunks")

        local addition_row, addition = find_row(row_map, "multi.txt", "addition")
        ctx.truthy(addition_row, "addition row")
        ctx.eq(addition.new_line, 3)
        ctx.eq(addition.old_line, nil)
        local converted_new = diff_ui.convert(row_map, addition_row, addition_row, "new")
        ctx.truthy(converted_new.ok, "addition new conversion")
        ctx.eq(converted_new.value.start_line, 3)
        ctx.eq(converted_new.value.side, "new")

        local deletion_row, deletion = find_row(row_map, "del.txt", "deletion")
        ctx.truthy(deletion_row, "deletion row")
        ctx.eq(deletion.old_line, 1)
        ctx.eq(deletion.new_line, nil)
        local converted_old = diff_ui.convert(row_map, deletion_row, deletion_row, "old")
        ctx.truthy(converted_old.ok, "deletion old conversion")
        ctx.eq(converted_old.value.start_line, 1)
        ctx.eq(converted_old.value.path, "del.txt")

        local context_row, context = find_row(row_map, "multi.txt", "context")
        ctx.truthy(context_row, "context row")
        local context_new = diff_ui.convert(row_map, context_row, context_row, "content")
        local context_old = diff_ui.convert(row_map, context_row, context_row, "old")
        ctx.truthy(context_new.ok and context_old.ok, "context maps both sides")
        ctx.eq(context_new.value.start_line, context.new_line)
        ctx.eq(context_old.value.start_line, context.old_line)

        local mixed = diff_ui.convert(
          row_map,
          math.min(deletion_row, addition_row),
          math.max(deletion_row, addition_row),
          "content"
        )
        ctx.eq(mixed.error.code, "invalid_range")

        local header_row = nil
        for index, row in ipairs(row_map) do
          if row.kind == "header" then
            header_row = index
            break
          end
        end
        ctx.truthy(header_row, "header row")
        ctx.eq(diff_ui.convert(row_map, header_row, header_row, "content").error.code, "invalid_range")

        local rename = find_entry(compared.value, "rename-new.txt")
        ctx.truthy(rename, "rename entry")
        local rename_row = nil
        for index, row in ipairs(row_map) do
          if row.kind == "metadata" and row.path_new == "rename-new.txt" then
            rename_row = index
            break
          end
        end
        ctx.truthy(rename_row, "rename metadata row")
      end)
    end,
  },

  {
    name = "diff viewer navigates hunks, refreshes stably, and opens immutable full snapshots",
    tags = { "EFW-010", "M1" },
    run = function(ctx)
      with_cleanup(function(defer)
        local repo = repo_fixture.init("efw010-viewer")
        defer(repo.cleanup)
        local original = {}
        for index = 1, 30 do
          original[index] = "line " .. index
        end
        repo.write("multi.txt", original)
        repo.write("del.txt", { "one", "two", "three" })
        repo.write("eof.txt", { "first", "last" })
        repo.write("mode.sh", { "echo" })
        repo.write_bytes("bin.dat", "bin\0one")
        repo.git({ "add", "--", "." })
        repo.git({ "commit", "-q", "-m", "initial" })

        local changed = vim.deepcopy(original)
        changed[4] = "four changed"
        changed[24] = "twenty-four changed"
        repo.write("multi.txt", changed)
        repo.write("eof.txt", { "first" })
        repo.chmod("mode.sh", 493)
        repo.write_bytes("bin.dat", "bin\0two")

        local compared = compare(ctx, { cwd = repo.dir, content_source = "worktree" })
        ctx.truthy(compared.ok, "comparison")

        local viewer = diff_ui.open(compared.value, {
          split = false,
          session_id = "s_test",
          revision_id = "r_test",
        })
        ctx.truthy(viewer.ok, "viewer")
        local bufnr = viewer.value.bufnr
        defer(function()
          pcall(diff_ui.close, bufnr)
        end)
        ctx.eq(vim.bo[bufnr].modifiable, false, "viewer read-only")
        ctx.truthy(vim.b[bufnr].efiew_diff, "viewer marker")
        local rendered = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
        ctx.truthy(rendered_contains(rendered, "unsupported: binary"), "binary metadata")
        ctx.truthy(rendered_contains(rendered, "mode-only change"), "mode metadata")

        local first_hunk = diff_ui.next_hunk(bufnr)
        ctx.truthy(first_hunk.ok, "next hunk")
        local first_id = first_hunk.value.id
        local second_hunk = diff_ui.next_hunk(bufnr)
        ctx.truthy(second_hunk.ok, "second hunk")
        ctx.neq(second_hunk.value.id, first_id, "hunk navigation advances")
        local previous_hunk = diff_ui.prev_hunk(bufnr)
        ctx.eq(previous_hunk.value.id, first_id, "hunk navigation returns")

        local before_rows = diff_ui.selection(bufnr, 1, 1, "content")
        ctx.falsy(before_rows.ok, "header selection rejected")
        local refreshed = diff_ui.refresh(bufnr, compared.value)
        ctx.truthy(refreshed.ok, "refresh")
        local after_rows = diff_ui.selection(bufnr, 1, 1, "content")
        ctx.falsy(after_rows.ok, "row mapping remains explicit after refresh")

        local status_before = repo.git({ "status", "--porcelain=v2", "-z" }).stdout
        local del_bytes = repo.read_bytes("del.txt")
        local snap = diff_ui.open_snapshot({
          split = false,
          path = "del.txt",
          version = "sha256:old",
          bytes = del_bytes,
          session_id = "s_test",
        })
        ctx.truthy(snap.ok, "snapshot viewer")
        local snap_buf = snap.value.bufnr
        defer(function()
          pcall(diff_ui.close, snap_buf)
        end)
        ctx.eq(vim.bo[snap_buf].modifiable, false, "snapshot immutable")
        ctx.eq(vim.bo[snap_buf].buftype, "nofile", "snapshot buffer type")
        ctx.truthy(vim.b[snap_buf].efiew_snapshot, "snapshot marker")
        ctx.truthy(vim.api.nvim_buf_get_name(snap_buf):match("^efiew://snapshot/"), "unique snapshot name")
        local snap_lines = vim.api.nvim_buf_get_lines(snap_buf, 0, -1, false)
        ctx.eq(snap_lines[1], "one")
        ctx.eq(snap_lines[3], "three")
        ctx.eq(#vim.lsp.get_clients({ bufnr = snap_buf }), 0, "no automatic LSP attachment")
        ctx.eq(repo.git({ "status", "--porcelain=v2", "-z" }).stdout, status_before, "worktree unchanged")

        local selection = diff_ui.selection(bufnr, 1, 1, "content")
        ctx.falsy(selection.ok, "no fake source row")
        local jump = diff_ui.jump_local({
          root = repo.dir,
          path = "multi.txt",
          start_line = 4,
        })
        ctx.truthy(jump.ok, "local jump")
        ctx.truthy(vim.api.nvim_buf_get_name(0):match("multi.txt$"), "ordinary local buffer")
        ctx.eq(vim.api.nvim_win_get_cursor(0)[1], 4, "local cursor line")
      end)
    end,
  },
}
