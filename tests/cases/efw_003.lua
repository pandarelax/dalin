-- EFW-003 coverage: schema v1, stable IDs, snapshots, and independent state
-- dimensions.

local H = require("tests.harness")
local ids = require("review.id")
local snapshot = require("review.snapshot")
local schema = require("review.schema")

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

local function source()
  return {
    kind = "local",
    content_source = "worktree",
    checkout_id = "co_test",
    comparison = { base_ref = "HEAD", policy = "direct" },
  }
end

local function comparison()
  return { content_source = "worktree", base_ref = "HEAD", policy = "direct" }
end

local function line_anchor(revision, snap, state)
  return {
    scope = "line",
    side = "content",
    original = {
      revision_id = revision.id,
      path = "a.txt",
      source = "worktree",
      snapshot_id = snap.id,
      start_line = 1,
      end_line = 1,
      selected_lines = { "line" },
      context_before = {},
      context_after = {},
      hunk = nil,
      availability = "saved",
    },
    current = {
      revision_id = revision.id,
      path = "a.txt",
      snapshot_id = snap.id,
      state = state or "exact",
      start_line = 1,
      end_line = 1,
      availability = "saved",
      reason = "fixture",
    },
  }
end

local function file_anchor(revision, snap)
  return {
    scope = "file",
    side = "content",
    original = {
      revision_id = revision.id,
      path = "a.txt",
      source = "worktree",
      snapshot_id = snap.id,
      selected_lines = nil,
      context_before = {},
      context_after = {},
      availability = "saved",
    },
    current = {
      revision_id = revision.id,
      path = "a.txt",
      snapshot_id = snap.id,
      state = "exact",
      availability = "saved",
    },
  }
end

local function base_fixture()
  local snap = snapshot.from_bytes("line\n").value
  local revision = schema.new_revision({
    content_source = "worktree",
    files = { { path = "a.txt", snapshot_id = snap.id } },
  }).value
  local comment = schema.new_comment({ body = "Reuse the existing parser." }).value
  local thread = schema.new_thread({
    resolution = "resolved",
    anchor = line_anchor(revision, snap, "outdated"),
    comments = { comment },
    remote = { thread_node_id = "MDExOlB1bGxSZXF1ZXN0UmV2aWV3VGhyZWFk" },
  }).value
  local file_thread = schema.new_thread({ anchor = file_anchor(revision, snap) }).value
  local session = schema.new_session({
    source = source(),
    comparison = comparison(),
    revisions = { revision },
    current_revision_id = revision.id,
    threads = { thread, file_thread },
  }).value
  return {
    snap = snap,
    revision = revision,
    comment = comment,
    thread = thread,
    file_thread = file_thread,
    session = session,
  }
end

return {
  {
    name = "IDs are collision-resistant and remote IDs stay lossless strings",
    tags = { "EFW-003", "M0" },
    run = function(ctx)
      local seen = {}
      for _ = 1, 500 do
        local id = ids.new("t")
        ctx.match(id, "^t_[0-9a-f]+$")
        ctx.falsy(seen[id], "duplicate generated ID: " .. id)
        seen[id] = true
      end
      ctx.truthy(ids.is_valid(ids.new("s"), "s"))
      ctx.falsy(ids.is_valid("nope", "s"))
      ctx.falsy(ids.is_valid("t_xyz", "t"))

      local large = "123456789012345678901234567890"
      local remote = schema.remote_id(large)
      ctx.truthy(remote.ok, "large remote ID string")
      ctx.eq(remote.value, large)
      ctx.eq(schema.remote_id(42).value, "42")
      ctx.falsy(schema.remote_id(9007199254740992).ok, "unsafe numeric remote ID")
      ctx.falsy(schema.remote_id(1.5).ok, "fractional remote ID")
      ctx.falsy(schema.remote_id("").ok, "empty remote ID")

      with_cleanup(function(defer)
        local temp = ctx.temp_dir("efw003-ids")
        defer(function()
          ctx.rmrf(temp)
        end)

        local function generate()
          local result = ctx.run_system({
            vim.v.progpath,
            "--clean",
            "--headless",
            "-l",
            ctx.plugin_root .. "/tests/fixtures/id_runner.lua",
            "t",
            "25",
          }, { cwd = temp })
          ctx.eq(result.code, 0, "ID subprocess exit")
          local generated = {}
          for line in (result.stdout .. result.stderr):gmatch("[^\n]+") do
            if line:match("^t_[0-9a-f]+$") then
              generated[#generated + 1] = line
            end
          end
          ctx.eq(#generated, 25, "ID subprocess count")
          return generated
        end

        local all = {}
        for _, id in ipairs(generate()) do
          all[#all + 1] = id
        end
        for _, id in ipairs(generate()) do
          all[#all + 1] = id
        end
        local unique = {}
        for _, id in ipairs(all) do
          ctx.falsy(unique[id], "duplicate independent ID: " .. id)
          unique[id] = true
        end
        ctx.eq(#all, 50)
      end)
    end,
  },

  {
    name = "snapshots round-trip bytes and distinguish empty, blank, CRLF, and final newlines",
    tags = { "EFW-003", "M0" },
    run = function(ctx)
      local cases = {
        { bytes = "", empty = true, eol = nil, final = false, lines = 0, binary = false },
        { bytes = "\n", empty = false, eol = "\n", final = true, lines = 1, binary = false },
        { bytes = "a", empty = false, eol = nil, final = false, lines = 1, binary = false },
        { bytes = "a\n", empty = false, eol = "\n", final = true, lines = 1, binary = false },
        { bytes = "a\n\n", empty = false, eol = "\n", final = true, lines = 2, binary = false },
        { bytes = "a\r\nb\r\n", empty = false, eol = "\r\n", final = true, lines = 2, binary = false },
        { bytes = "a\r\nb", empty = false, eol = "\r\n", final = false, lines = 2, binary = false },
        { bytes = "üñï\n", empty = false, eol = "\n", final = true, lines = 1, binary = false },
        { bytes = "a\0b", empty = false, eol = nil, final = false, lines = 1, binary = true },
      }

      for _, case in ipairs(cases) do
        local result = snapshot.from_bytes(case.bytes)
        ctx.truthy(result.ok, "snapshot from bytes")
        local descriptor = result.value
        ctx.eq(descriptor.text.empty, case.empty, "empty: " .. vim.inspect(case.bytes))
        ctx.eq(descriptor.text.eol, case.eol, "eol: " .. vim.inspect(case.bytes))
        ctx.eq(descriptor.text.final_newline, case.final, "final newline: " .. vim.inspect(case.bytes))
        ctx.eq(descriptor.text.line_count, case.lines, "line count: " .. vim.inspect(case.bytes))
        ctx.eq(descriptor.text.binary, case.binary, "binary: " .. vim.inspect(case.bytes))
        ctx.eq(snapshot.to_bytes(descriptor).value, case.bytes, "round trip: " .. vim.inspect(case.bytes))
      end

      ctx.eq(snapshot.lines(""), {})
      ctx.eq(snapshot.lines("\n"), { "" })
      ctx.eq(snapshot.lines("a\n\n"), { "a", "" })
      ctx.eq(snapshot.lines("a\r\nb\r\n"), { "a", "b" })

      local a = snapshot.from_bytes("same").value
      local b = snapshot.from_bytes("same").value
      ctx.eq(a.id, b.id, "content-addressed ID")
      local store = snapshot.memory_store()
      ctx.eq(store.put(a).value, a.id)
      ctx.eq(store.put(b).value, b.id)
      ctx.eq(store.count(), 1, "duplicate content deduplicates")
      ctx.eq(store.get(a.id).value.bytes, "same")
      ctx.eq(store.put(snapshot.from_bytes("other").value).ok, true)
      ctx.eq(store.count(), 2)

      local altered = vim.deepcopy(a)
      altered.bytes = "different"
      ctx.eq(snapshot.validate_descriptor(altered).error.code, "snapshot_mismatch")
      local altered_meta = vim.deepcopy(a)
      altered_meta.text.line_count = 99
      ctx.eq(snapshot.validate_descriptor(altered_meta).error.code, "snapshot_mismatch")

      with_cleanup(function(defer)
        local temp = ctx.temp_dir("efw003-snapshot")
        defer(function()
          ctx.rmrf(temp)
        end)
        local path = temp .. "/crlf.txt"
        local fd = vim.uv.fs_open(path, "w", 420)
        vim.uv.fs_write(fd, "x\r\ny", 0)
        vim.uv.fs_close(fd)

        local file = snapshot.read_file(path)
        ctx.truthy(file.ok, "file snapshot")
        ctx.eq(file.value.text.eol, "\r\n")
        ctx.eq(file.value.text.final_newline, false)
        ctx.eq(file.value.text.line_count, 2)
        ctx.eq(snapshot.to_bytes(file.value).value, "x\r\ny")
        ctx.eq(file.value.availability, "saved")
      end)

      local bufnr = vim.api.nvim_create_buf(false, true)
      vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, { "a", "b" })
      vim.bo[bufnr].fileformat = "unix"
      vim.bo[bufnr].endofline = true

      local buffer = snapshot.read_buffer(bufnr)
      ctx.truthy(buffer.ok, "buffer snapshot")
      ctx.eq(buffer.value.source, "buffer")
      ctx.eq(buffer.value.availability, "buffer_only")
      ctx.eq(snapshot.to_bytes(buffer.value).value, "a\nb\n")

      vim.bo[bufnr].endofline = false
      ctx.eq(snapshot.to_bytes(snapshot.read_buffer(bufnr).value).value, "a\nb")

      vim.bo[bufnr].fileformat = "dos"
      vim.bo[bufnr].endofline = true
      ctx.eq(snapshot.to_bytes(snapshot.read_buffer(bufnr).value).value, "a\r\nb\r\n")
      vim.api.nvim_buf_delete(bufnr, { force = true })

      local unavailable = snapshot.unavailable({
        path = "remote.txt",
        evidence = { diff = "@@ -1 +1 @@", selected_lines = { "old" } },
      })
      ctx.truthy(unavailable.ok, "unavailable snapshot")
      ctx.eq(unavailable.value.availability, "unavailable")
      ctx.eq(snapshot.to_bytes(unavailable.value).error.code, "unavailable_snapshot")
    end,
  },

  {
    name = "schema constructors keep resolution, anchor confidence, disposition, and publication independent",
    tags = { "EFW-003", "M0" },
    run = function(ctx)
      local fixture = base_fixture()
      local session = fixture.session

      ctx.eq(session.schema, 1)
      ctx.eq(session.threads[1].resolution, "resolved")
      ctx.eq(session.threads[1].anchor.current.state, "outdated")
      ctx.eq(session.threads[1].comments[1].visibility, "local")
      ctx.truthy(session.threads[1].remote, "remote thread identity")
      ctx.eq(session.threads[2].anchor.scope, "file")
      ctx.eq(session.threads[2].anchor.original.start_line, nil)
      ctx.eq(session.threads[2].anchor.original.end_line, nil)
      ctx.eq(session.threads[2].anchor.original.selected_lines, nil)

      local validated = schema.validate_session(session, { snapshots = { [fixture.snap.id] = "line\n" } })
      ctx.truthy(validated.ok, "valid session: " .. vim.inspect(validated.error))

      local missing_state = vim.deepcopy(fixture.thread)
      missing_state.anchor.current.state = "missing"
      missing_state.anchor.current.start_line = nil
      missing_state.anchor.current.end_line = nil
      ctx.truthy(schema.validate_thread(missing_state).ok, "missing anchor may omit coordinates")

      local report = schema.new_report({
        state = "addressed",
        inspected_revision_id = fixture.revision.id,
        body = "Edited the parser.",
        resulting_hashes = { ["a.txt"] = fixture.snap.id },
      })
      ctx.truthy(report.ok, "report constructor")
      ctx.eq(report.value.state, "addressed")

      local operation = {
        id = ids.new("o"),
        kind = "inline_comment",
        state = "planned",
        payload_hash = "sha256:abc",
      }
      local attempt = schema.new_publication_attempt({
        state = "planned",
        target_revision_id = fixture.revision.id,
        operations = { operation },
      })
      ctx.truthy(attempt.ok, "publication attempt constructor")

      local with_attempt = vim.deepcopy(session)
      with_attempt.publication_attempts = { attempt.value }
      ctx.truthy(schema.validate_session(with_attempt).ok, "session with publication attempt")

      local large = "123456789012345678901234567890"
      local remote_comment = schema.new_comment({
        body = "imported",
        remote = { rest_id = large, node_id = "PRRC_kwDO" },
      })
      ctx.truthy(remote_comment.ok, "remote comment")
      ctx.eq(remote_comment.value.remote.rest_id, large)

      local suggestion = schema.new_comment({
        kind = "suggestion",
        body = "",
        suggestion = {
          original_snapshot_id = fixture.snap.id,
          start_line = 1,
          end_line = 1,
          original_lines = { "line" },
          original_hash = "sha256:abc",
          replacement_lines = {},
        },
      })
      ctx.truthy(suggestion.ok, "deletion suggestion")

      local bad_suggestion = vim.deepcopy(suggestion.value)
      bad_suggestion.suggestion.original_lines = {}
      ctx.falsy(schema.validate_comment(bad_suggestion).ok, "suggestion range mismatch")
    end,
  },

  {
    name = "schema rejects malformed ranges, duplicate IDs, altered evidence, and unsupported versions",
    tags = { "EFW-003", "M0" },
    run = function(ctx)
      local fixture = base_fixture()
      local session = fixture.session

      local bad_range = vim.deepcopy(fixture.thread.anchor)
      bad_range.original.start_line = 5
      bad_range.original.end_line = 3
      ctx.eq(schema.validate_anchor(bad_range).error.code, "invalid_range")

      local file_with_line = vim.deepcopy(fixture.file_thread.anchor)
      file_with_line.original.start_line = 1
      ctx.eq(schema.validate_anchor(file_with_line).error.code, "invalid_schema")

      local newer = vim.deepcopy(session)
      newer.schema = 2
      ctx.eq(schema.validate_session(newer).error.code, "unsupported_schema")
      local older = vim.deepcopy(session)
      older.schema = 0
      ctx.eq(schema.validate_session(older).error.code, "unsupported_schema")

      local duplicate_revision = vim.deepcopy(session)
      duplicate_revision.revisions[2] = vim.deepcopy(duplicate_revision.revisions[1])
      ctx.eq(schema.validate_session(duplicate_revision).error.code, "duplicate_id")

      local duplicate_comment = schema.new_comment({ body = "first" })
      local duplicate_thread = vim.deepcopy(fixture.thread)
      duplicate_thread.comments = {
        duplicate_comment.value,
        vim.deepcopy(duplicate_comment.value),
      }
      ctx.eq(schema.validate_thread(duplicate_thread).error.code, "duplicate_id")

      local duplicate_thread_ids = vim.deepcopy(session)
      duplicate_thread_ids.threads[2] = vim.deepcopy(duplicate_thread_ids.threads[1])
      ctx.eq(schema.validate_session(duplicate_thread_ids).error.code, "duplicate_id")

      local duplicate_operations = schema.new_publication_attempt({
        target_revision_id = fixture.revision.id,
        operations = {
          { id = ids.new("o"), kind = "one", state = "planned", payload_hash = "h1" },
        },
      })
      duplicate_operations.value.operations[2] = vim.deepcopy(duplicate_operations.value.operations[1])
      ctx.eq(
        schema.validate_publication_attempt(duplicate_operations.value).error.code,
        "duplicate_id"
      )

      local wrong_hash = schema.validate_anchor(fixture.thread.anchor, {
        snapshots = { [fixture.snap.id] = "different\n" },
      })
      ctx.eq(wrong_hash.error.code, "snapshot_mismatch")

      local wrong_lines = vim.deepcopy(fixture.thread.anchor)
      wrong_lines.original.selected_lines = { "other" }
      ctx.eq(
        schema.validate_anchor(wrong_lines, { snapshots = { [fixture.snap.id] = "line\n" } }).error.code,
        "snapshot_mismatch"
      )

      local unknown_revision = vim.deepcopy(session)
      unknown_revision.threads[1].anchor.original.revision_id = ids.new("r")
      ctx.eq(schema.validate_session(unknown_revision).error.code, "invalid_schema")

      local bad_timestamp = schema.new_comment({ body = "x" })
      bad_timestamp.value.created_at = "not-a-timestamp"
      ctx.eq(schema.validate_comment(bad_timestamp.value).error.code, "invalid_schema")

      local bad_report = schema.new_report({ inspected_revision_id = fixture.revision.id })
      bad_report.value.inspected_revision_id = nil
      ctx.eq(schema.validate_report(bad_report.value).error.code, "invalid_schema")
    end,
  },
}
