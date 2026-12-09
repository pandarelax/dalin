-- EFW-006 coverage: conservative anchor resolution, reattachment, and the M0
-- foundation walkthrough.

local H = require("tests.harness")
local anchor = require("review.anchor")
local git = require("review.git")
local ids = require("review.id")
local schema = require("review.schema")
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

local function text(lines)
  return table.concat(lines, "\n")
end

local function resolve(original, candidate, opts)
  return anchor.resolve({
    original = original,
    candidate = candidate,
    renames = opts and opts.renames,
    rename = opts and opts.rename,
  }, opts)
end

local function line_input(lines, start_line, end_line, extra)
  local input = {
    path = "f.lua",
    side = "content",
    scope = "range",
    start_line = start_line,
    end_line = end_line,
    selected_lines = {},
    context_before = {},
    context_after = {},
    snapshot_bytes = text(lines),
    availability = "saved",
  }
  for line = start_line, end_line do
    input.selected_lines[#input.selected_lines + 1] = lines[line]
  end
  if extra then
    for key, value in pairs(extra) do
      input[key] = value
    end
  end
  return input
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

local function refresh(ctx, opts)
  return ctx.await(function(done)
    return session.refresh(opts, done)
  end, 30000)
end

local function read_text(path)
  return table.concat(vim.fn.readfile(path), "\n")
end

return {
  {
    name = "untouched ranges map through insertions and deletions and keep evidence immutable",
    tags = { "EFW-006", "M0" },
    run = function(ctx)
      local original = {
        "local function one()",
        "  local x = 1",
        "  return x",
        "end",
      }
      local original_input = line_input(original, 2, 3)
      local original_copy = vim.deepcopy(original_input)

      local same = resolve(original_input, {
        path = "f.lua",
        side = "content",
        snapshot_bytes = text(original),
        availability = "saved",
      })
      ctx.truthy(same.ok, "same snapshot")
      ctx.eq(same.value.state, "exact")
      ctx.eq(same.value.start_line, 2)
      ctx.eq(same.value.end_line, 3)
      ctx.eq(same.value.apply_allowed, true)
      ctx.eq(same.value.publication_allowed, true)

      local inserted = {
        "-- header",
        "-- header",
        "local function one()",
        "  local x = 1",
        "  return x",
        "end",
        "-- trailing",
      }
      local mapped = resolve(original_input, {
        path = "f.lua",
        side = "content",
        snapshot_bytes = text(inserted),
        availability = "saved",
      })
      ctx.truthy(mapped.ok, "mapped insertion")
      ctx.eq(mapped.value.state, "mapped")
      ctx.eq(mapped.value.start_line, 4)
      ctx.eq(mapped.value.end_line, 5)
      ctx.eq(mapped.value.method, "range_diff")
      ctx.eq(mapped.value.apply_allowed, true)

      local deleted = {
        "  local x = 1",
        "  return x",
        "end",
      }
      local shifted = resolve(original_input, {
        path = "f.lua",
        side = "content",
        snapshot_bytes = text(deleted),
        availability = "saved",
      })
      ctx.truthy(shifted.ok, "mapped deletion")
      ctx.eq(shifted.value.state, "mapped")
      ctx.eq(shifted.value.start_line, 1)
      ctx.eq(shifted.value.end_line, 2)

      ctx.truthy(vim.deep_equal(original_input, original_copy), "original evidence unchanged")
    end,
  },

  {
    name = "random edits outside the range stay mapped, without touching original ranges",
    tags = { "EFW-006", "M0" },
    run = function(ctx)
      local seed = 12345
      local function random(limit)
        seed = (seed * 1103515245 + 12345) % 2147483648
        return (seed % limit) + 1
      end

      local original = {}
      for index = 1, 40 do
        original[index] = "line " .. index
      end
      local start_line = 15
      local end_line = 20
      local original_input = line_input(original, start_line, end_line)
      local original_copy = vim.deepcopy(original_input)

      for iteration = 1, 30 do
        local candidate = {}
        for index, line in ipairs(original) do
          candidate[index] = line
        end

        local operations = random(3)
        for _ = 1, operations do
          if random(2) == 1 then
            local position = random(start_line - 1)
            local count = random(3)
            local inserted = {}
            for index = 1, count do
              inserted[index] = "inserted " .. iteration .. " " .. index
            end
            for index = #inserted, 1, -1 do
              table.insert(candidate, position, inserted[index])
            end
          else
            local position = end_line + random(#candidate - end_line)
            if position <= #candidate then
              table.remove(candidate, position)
            end
          end
        end

        local expected_start = nil
        for index = 1, #candidate - (end_line - start_line) do
          local matches = true
          for offset = 0, end_line - start_line do
            if candidate[index + offset] ~= original[start_line + offset] then
              matches = false
              break
            end
          end
          if matches then
            expected_start = index
            break
          end
        end
        ctx.truthy(expected_start, "selected text remains present")

        local result = resolve(original_input, {
          path = "f.lua",
          side = "content",
          snapshot_bytes = text(candidate),
          availability = "saved",
        })
        ctx.truthy(result.ok, "property resolution")
        ctx.truthy(
          result.value.state == "mapped" or result.value.state == "exact",
          "property state iteration " .. iteration .. ": " .. result.value.state
        )
        ctx.eq(result.value.start_line, expected_start, "property mapped start " .. iteration)
        ctx.eq(
          result.value.end_line,
          expected_start + (end_line - start_line),
          "property mapped end " .. iteration
        )
        ctx.truthy(vim.deep_equal(original_input, original_copy), "property original evidence")
      end
    end,
  },

  {
    name = "repeated code and identical context produce ambiguity instead of nearest-line attachment",
    tags = { "EFW-006", "M0" },
    run = function(ctx)
      local original = {
        "function one()",
        "  local x = 1",
        "  return x",
        "end",
      }
      local original_input = line_input(original, 2, 3, {
        context_before = { "function one()" },
        context_after = { "end" },
      })
      local original_copy = vim.deepcopy(original_input)

      local disambiguated = {
        "function one()",
        "  local x = 1",
        "  return x",
        "end",
        "function two()",
        "  local x = 1",
        "  return x",
        "end",
      }
      local result = resolve(original_input, {
        path = "f.lua",
        side = "content",
        snapshot_bytes = text(disambiguated),
      })
      ctx.eq(result.value.state, "mapped")
      ctx.eq(result.value.start_line, 2)
      ctx.eq(result.value.end_line, 3)

      local duplicated = {
        "function one()",
        "  local x = 1",
        "  return x",
        "end",
        "function one()",
        "  local x = 1",
        "  return x",
        "end",
      }
      local ambiguous = resolve(original_input, {
        path = "f.lua",
        side = "content",
        snapshot_bytes = text(duplicated),
      })
      ctx.eq(ambiguous.value.state, "ambiguous")
      ctx.eq(ambiguous.value.start_line, nil)
      ctx.eq(ambiguous.value.end_line, nil)
      ctx.truthy(#ambiguous.value.matches >= 2, "ambiguous matches")
      ctx.truthy(ambiguous.value.navigation, "ambiguous navigation hint")
      ctx.eq(ambiguous.value.apply_allowed, false)
      ctx.eq(ambiguous.value.publication_allowed, false)

      local no_context_input = vim.deepcopy(original_input)
      no_context_input.context_before = {}
      no_context_input.context_after = {}
      local no_context = resolve(no_context_input, {
        path = "f.lua",
        side = "content",
        snapshot_bytes = text(duplicated),
      })
      ctx.eq(no_context.value.state, "ambiguous")
      ctx.eq(no_context.value.apply_allowed, false)
      ctx.truthy(vim.deep_equal(original_input, original_copy), "duplicate case original evidence")
    end,
  },

  {
    name = "range replacement and deletion never produce confident attachments",
    tags = { "EFW-006", "M0" },
    run = function(ctx)
      local original = {
        "function one()",
        "  local x = 1",
        "  return x",
        "end",
      }
      local original_input = line_input(original, 2, 3)

      local replaced = {
        "function one()",
        "  local y = 2",
        "  return y + 1",
        "end",
        "function other()",
        "  local x = 1",
        "  return x",
        "end",
      }
      local changed = resolve(original_input, {
        path = "f.lua",
        side = "content",
        snapshot_bytes = text(replaced),
      })
      ctx.truthy(changed.value.state == "outdated" or changed.value.state == "missing")
      ctx.eq(changed.value.apply_allowed, false)
      ctx.eq(changed.value.publication_allowed, false)

      local removed = {
        "function one()",
        "end",
      }
      local missing = resolve(original_input, {
        path = "f.lua",
        side = "content",
        snapshot_bytes = text(removed),
      })
      ctx.truthy(missing.value.state == "outdated" or missing.value.state == "missing")
      ctx.eq(missing.value.apply_allowed, false)

      local no_candidate = resolve(original_input, {
        path = nil,
        side = "content",
        availability = "unavailable",
      })
      ctx.eq(no_candidate.value.state, "missing")
      ctx.eq(no_candidate.value.apply_allowed, false)
      ctx.eq(no_candidate.value.navigation, nil)
    end,
  },

  {
    name = "old/new sides, unavailable originals, and unverified renames stay conservative",
    tags = { "EFW-006", "M0" },
    run = function(ctx)
      local original = {
        "a",
        "b",
        "c",
      }
      local input = line_input(original, 2, 2, { side = "old" })

      local side_changed = resolve(input, {
        path = "f.lua",
        side = "new",
        snapshot_bytes = text(original),
      })
      ctx.eq(side_changed.value.state, "outdated")
      ctx.eq(side_changed.value.apply_allowed, false)

      local renamed = resolve(input, {
        path = "renamed.lua",
        side = "old",
        snapshot_bytes = text(original),
      })
      ctx.eq(renamed.value.state, "outdated")

      local verified = resolve(input, {
        path = "renamed.lua",
        side = "old",
        snapshot_bytes = text(original),
      }, {
        renames = {
          ["f.lua"] = { from = "f.lua", to = "renamed.lua", verified = true },
        },
      })
      ctx.eq(verified.value.state, "exact")
      ctx.eq(verified.value.path, "renamed.lua")
      ctx.eq(verified.value.apply_allowed, true)

      local unavailable_input = line_input(original, 2, 2)
      unavailable_input.snapshot_bytes = nil
      unavailable_input.snapshot_id = nil
      unavailable_input.availability = "unavailable"
      unavailable_input.side = "old"
      local unavailable = resolve(unavailable_input, {
        path = "f.lua",
        side = "old",
        snapshot_bytes = text(original),
      })
      ctx.eq(unavailable.value.state, "missing")
      ctx.eq(unavailable.value.availability, "unavailable")
      ctx.eq(unavailable.value.navigation, nil)
      ctx.eq(unavailable.value.apply_allowed, false)

      local snapshot_only = resolve(input, {
        path = "f.lua",
        side = "old",
        snapshot_bytes = text(original),
        availability = "snapshot_only",
      })
      ctx.eq(snapshot_only.value.state, "exact")
      ctx.eq(snapshot_only.value.apply_allowed, false)
      ctx.eq(snapshot_only.value.publication_allowed, false)

      local buffer_only = resolve(input, {
        path = "f.lua",
        side = "old",
        snapshot_bytes = text(original),
        availability = "buffer_only",
      })
      ctx.eq(buffer_only.value.state, "exact")
      ctx.eq(buffer_only.value.apply_allowed, true)
      ctx.eq(buffer_only.value.publication_allowed, false)
    end,
  },

  {
    name = "explicit reattachment appends amendments and preserves prior evidence",
    tags = { "EFW-006", "M0" },
    run = function(ctx)
      local snap = snapshot.from_bytes("line\n").value
      local anchor_table = {
        scope = "line",
        side = "content",
        original = {
          revision_id = ids.new("r"),
          path = "f.lua",
          source = "worktree",
          snapshot_id = snap.id,
          start_line = 1,
          end_line = 1,
          selected_lines = { "line" },
          context_before = {},
          context_after = {},
          availability = "saved",
        },
        current = {
          revision_id = ids.new("r"),
          path = "f.lua",
          snapshot_id = snap.id,
          state = "exact",
          start_line = 1,
          end_line = 1,
          availability = "saved",
        },
      }
      local original_copy = vim.deepcopy(anchor_table.original)
      local amended = anchor.reattach(anchor_table, {
        revision_id = ids.new("r"),
        path = "f.lua",
        side = "content",
        snapshot_id = snap.id,
        start_line = 5,
        end_line = 6,
        selected_lines = { "new one", "new two" },
        context_before = { "before" },
        context_after = { "after" },
        actor = { name = "reviewer", kind = "human" },
        reason = "moved after refactor",
      })
      ctx.truthy(amended.ok, "reattach")
      ctx.truthy(vim.deep_equal(amended.value.original, original_copy), "original evidence preserved")
      ctx.eq(#amended.value.amendments, 1)
      ctx.eq(amended.value.current.start_line, 5)
      ctx.eq(amended.value.current.end_line, 6)
      ctx.eq(amended.value.current.state, "mapped")
      ctx.truthy(schema.validate_anchor(amended.value).ok, "amended anchor validates")

      local bad = anchor.reattach(anchor_table, {
        revision_id = ids.new("r"),
        path = "f.lua",
        start_line = 1,
        end_line = 3,
        selected_lines = { "one" },
      })
      ctx.eq(bad.error.code, "snapshot_mismatch")
    end,
  },

  {
    name = "M0 foundation walkthrough persists feedback, resolves after edits, and reopens independently",
    tags = { "EFW-006", "M0" },
    run = function(ctx)
      with_cleanup(function(defer)
        local repo = repo_fixture.init("efw006-foundation")
        defer(repo.cleanup)

        local original_lines = {
          "local M = {}",
          "function M.load(input)",
          "  local value = parse(input)",
          "  return value",
          "end",
          "return M",
        }
        repo.write("parser.lua", original_lines)
        repo.git({ "add", "--", "." })
        repo.git({ "commit", "-q", "-m", "parser" })

        local repository = discover(ctx, repo.dir).value
        local created = start(ctx, { repository = repository })
        ctx.truthy(created.ok, "session start")
        local document = created.value

        local original_file = snapshot.read_file(repo.path("parser.lua"), {
          source = "worktree",
          path = "parser.lua",
        })
        ctx.truthy(original_file.ok, "original snapshot")
        local original_anchor = {
          scope = "range",
          side = "content",
          original = {
            revision_id = document.current_revision_id,
            path = "parser.lua",
            source = "worktree",
            snapshot_id = original_file.value.id,
            start_line = 3,
            end_line = 4,
            selected_lines = { original_lines[3], original_lines[4] },
            context_before = { original_lines[2] },
            context_after = { original_lines[5] },
            availability = "saved",
          },
          current = {
            revision_id = document.current_revision_id,
            path = "parser.lua",
            snapshot_id = original_file.value.id,
            state = "exact",
            start_line = 3,
            end_line = 4,
            availability = "saved",
          },
        }
        local original_evidence = vim.deepcopy(original_anchor.original)

        local comment = schema.new_comment({ body = "Reuse the existing parser." })
        ctx.truthy(comment.ok, "comment")
        local thread = schema.new_thread({
          anchor = original_anchor,
          comments = { comment.value },
        })
        ctx.truthy(thread.ok, "thread: " .. vim.inspect(thread.error))

        local added = ctx.await(function(done)
          return store.transaction({
            storage_root = store.resolve_root({ repository = repository }).value,
            session_id = document.id,
            expected_generation = document.generation,
            request_id = "efw006-add-thread",
            mutate = function(doc)
              doc.threads[#doc.threads + 1] = thread.value
              return require("review.contracts").ok({
                document = doc,
                value = { thread_id = thread.value.id },
              })
            end,
          }, done)
        end, 15000)
        ctx.truthy(added.ok, "persist feedback: " .. vim.inspect(added.error))
        ctx.eq(added.value.value.thread_id, thread.value.id)

        local edited = {
          "-- inserted header",
          "-- second header",
          original_lines[1],
          original_lines[2],
          original_lines[3],
          original_lines[4],
          original_lines[5],
          original_lines[6],
        }
        repo.write("parser.lua", edited)

        local refreshed = refresh(ctx, {
          repository = repository,
          session_id = document.id,
        })
        ctx.truthy(refreshed.ok, "refresh after edit")
        ctx.eq(refreshed.value.id, document.id)
        ctx.eq(#refreshed.value.revisions, 2)

        local candidate_file = snapshot.read_file(repo.path("parser.lua"), {
          source = "worktree",
          path = "parser.lua",
        })
        ctx.truthy(candidate_file.ok, "candidate snapshot")

        local resolved = anchor.resolve({
          original = original_anchor.original,
          candidate = {
            path = "parser.lua",
            side = "content",
            snapshot_bytes = candidate_file.value.bytes,
            availability = "saved",
          },
        }, {
          snapshots = { [original_file.value.id] = original_file.value.bytes },
        })
        ctx.truthy(resolved.ok, "anchor resolution")
        ctx.eq(resolved.value.state, "mapped")
        ctx.eq(resolved.value.start_line, 5)
        ctx.eq(resolved.value.end_line, 6)
        ctx.eq(resolved.value.apply_allowed, true)
        ctx.truthy(
          vim.deep_equal(original_anchor.original, original_evidence),
          "walkthrough original evidence"
        )

        local new_revision_id = refreshed.value.current_revision_id
        local updated = ctx.await(function(done)
          return store.transaction({
            storage_root = store.resolve_root({ repository = repository }).value,
            session_id = document.id,
            expected_generation = refreshed.value.generation,
            request_id = "efw006-update-anchor",
            mutate = function(doc)
              for _, existing in ipairs(doc.threads) do
                if existing.id == thread.value.id then
                  existing.anchor.current = {
                    revision_id = new_revision_id,
                    path = "parser.lua",
                    snapshot_id = candidate_file.value.id,
                    state = resolved.value.state,
                    start_line = resolved.value.start_line,
                    end_line = resolved.value.end_line,
                    availability = "saved",
                    reason = resolved.value.reason,
                  }
                end
              end
              return require("review.contracts").ok({ document = doc })
            end,
          }, done)
        end, 15000)
        ctx.truthy(updated.ok, "persist resolved anchor")

        local reopened = store.read_session({
          storage_root = store.resolve_root({ repository = repository }).value,
          session_id = document.id,
        })
        ctx.truthy(reopened.ok, "reopen session")
        ctx.eq(reopened.value.threads[1].anchor.current.state, "mapped")
        ctx.eq(reopened.value.threads[1].anchor.current.start_line, 5)
        ctx.truthy(
          vim.deep_equal(reopened.value.threads[1].anchor.original, original_evidence),
          "reopened original evidence"
        )

        local independent = ctx.run_system({
          vim.v.progpath,
          "--clean",
          "--headless",
          "-l",
          ctx.plugin_root .. "/tests/fixtures/session_read_runner.lua",
          store.resolve_root({ repository = repository }).value,
          document.id,
        }, { cwd = repo.dir })
        ctx.eq(independent.code, 0, "independent reader: " .. independent.stderr)
        local reader_output = independent.stdout .. independent.stderr
        local reader_json = reader_output:match("(%b{})")
        ctx.truthy(reader_json, "independent reader JSON")
        local payload = vim.json.decode(reader_json)
        ctx.eq(payload.ok, true, "independent reader payload")
        ctx.eq(payload.session, document.id)
        ctx.eq(payload.thread.state, "mapped")
        ctx.eq(payload.thread.start_line, 5)
      end)
    end,
  },
}
