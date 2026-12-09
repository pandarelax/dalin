-- EFW-024 coverage: structured suggestion payloads, previews, remote parsing,
-- deletion/blank distinctions, replies, and export.

local api = require("review.api")
local git = require("review.git")
local schema = require("review.schema")
local session = require("review.session")
local snapshot = require("review.snapshot")
local store = require("review.store")
local suggestion = require("review.suggestion")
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
  repo.write("a.txt", { "one", "two", "three", "four" })
  repo.git({ "add", "--", "." })
  repo.git({ "commit", "-q", "-m", "fixture" })
  local repository = discover(ctx, repo.dir)
  local created = ctx.await(function(done)
    return session.start({ repository = repository }, done)
  end, 30000)
  local root = store.resolve_root({ repository = repository }).value
  return repo, created.value, root
end

local function anchor_for(repo, revision_id, path, start_line, end_line)
  local lines = vim.fn.readfile(repo.path(path))
  local file = snapshot.read_file(repo.path(path), { source = "worktree", path = path }).value
  return {
    scope = "range",
    side = "content",
    original = {
      revision_id = revision_id,
      path = path,
      source = "worktree",
      snapshot_id = file.id,
      start_line = start_line,
      end_line = end_line,
      selected_lines = (function()
        local selected = {}
        for line = start_line, end_line do
          selected[#selected + 1] = lines[line]
        end
        return selected
      end)(),
      context_before = {},
      context_after = {},
      availability = "saved",
    },
    current = {
      revision_id = revision_id,
      path = path,
      snapshot_id = file.id,
      state = "exact",
      start_line = start_line,
      end_line = end_line,
      availability = "saved",
    },
  }
end

return {
  {
    name = "single and multiline suggestions preserve exact originals through storage, preview, and export",
    tags = { "EFW-024", "M4" },
    run = function(ctx)
      with_cleanup(function(defer)
        local repo, document, root = setup(ctx, "efw024-payload")
        defer(repo.cleanup)
        local before = repo.read_bytes("a.txt")
        local payload = suggestion.capture({
          root = repo.dir,
          path = "a.txt",
          start_line = 2,
          end_line = 3,
          replacement_lines = { "replacement two", "replacement three", "extra" },
        })
        ctx.truthy(payload.ok, "capture: " .. vim.inspect(payload.error))
        ctx.eq(payload.value.original_lines[1], "two")
        ctx.eq(payload.value.original_lines[2], "three")
        ctx.match(payload.value.original_hash, "^sha256:")
        ctx.eq(payload.value.availability, "saved")

        local anchor = anchor_for(repo, document.current_revision_id, "a.txt", 2, 3)
        local thread = call(ctx, api.add_thread, request(document, root, "suggestion-add", {
          anchor = anchor,
          body = "Use this replacement.",
          suggestion = {
            original_snapshot_id = payload.value.original_snapshot_id,
            start_line = payload.value.start_line,
            end_line = payload.value.end_line,
            original_lines = payload.value.original_lines,
            original_hash = payload.value.original_hash,
            replacement_lines = payload.value.replacement_lines,
          },
        }))
        ctx.truthy(thread.ok, "thread: " .. vim.inspect(thread.error))
        local thread_id = thread.value.entry.id
        local comment_id = thread.value.entry.comments[1].id

        local reply = call(ctx, api.reply, request(document, root, "suggestion-reply", {
          thread_id = thread_id,
          body = "Reply with its own replacement.",
          suggestion = {
            original_snapshot_id = payload.value.original_snapshot_id,
            start_line = 2,
            end_line = 2,
            original_lines = { "two" },
            original_hash = "sha256:reply",
            replacement_lines = { "reply replacement" },
          },
        }))
        ctx.truthy(reply.ok, "suggestion in reply")
        ctx.eq(reply.value.entry.comments[2].suggestion.replacement_lines[1], "reply replacement")

        local reopened = store.read_session({ storage_root = root, session_id = document.id }).value
        local stored = reopened.threads[1].comments[1].suggestion
        ctx.eq(stored.replacement_lines[3], "extra")
        ctx.eq(stored.original_lines[2], "three")
        ctx.truthy(schema.validate_comment(reopened.threads[1].comments[1]).ok, "stored suggestion valid")

        local preview = suggestion.preview(payload.value.original_lines, payload.value.replacement_lines)
        local preview_text = table.concat(preview, "\n")
        ctx.match(preview_text, "%- two")
        ctx.match(preview_text, "%+ replacement two")
        ctx.eq(repo.read_bytes("a.txt"), before, "capture/preview does not edit source")

        local exported = api.export({ session = document.id, storage_root = root })
        local decoded = vim.json.decode(exported.value.json)
        ctx.eq(decoded.threads[1].comments[1].suggestion.replacement_lines[3], "extra")
        ctx.match(exported.value.markdown, "suggestion")

        local opened = suggestion.open_preview({
          original_lines = payload.value.original_lines,
          replacement_lines = payload.value.replacement_lines,
          split = false,
        })
        ctx.eq(vim.bo[opened.value.bufnr].modifiable, false)
        ctx.eq(repo.read_bytes("a.txt"), before, "preview leaves source untouched")
        pcall(vim.api.nvim_buf_delete, opened.value.bufnr, { force = true })
        ctx.truthy(comment_id, "comment identity")
      end)
    end,
  },

  {
    name = "empty deletion and one blank line stay distinct, and unsupported sides are rejected",
    tags = { "EFW-024", "M4" },
    run = function(ctx)
      with_cleanup(function(defer)
        local repo, document, root = setup(ctx, "efw024-blank")
        defer(repo.cleanup)
        local deletion = suggestion.capture({
          root = repo.dir,
          path = "a.txt",
          start_line = 2,
          end_line = 2,
          replacement_lines = {},
        })
        local blank = suggestion.capture({
          root = repo.dir,
          path = "a.txt",
          start_line = 2,
          end_line = 2,
          replacement_lines = { "" },
        })
        ctx.eq(#deletion.value.replacement_lines, 0)
        ctx.eq(#blank.value.replacement_lines, 1)
        ctx.eq(blank.value.replacement_lines[1], "")
        ctx.eq(suggestion.encode({}), "```suggestion\n```")
        ctx.eq(suggestion.encode({ "" }), "```suggestion\n\n```")

        local anchor = anchor_for(repo, document.current_revision_id, "a.txt", 2, 2)
        local deletion_thread = call(ctx, api.add_thread, request(document, root, "delete-suggestion", {
          anchor = anchor,
          body = "Delete it.",
          suggestion = {
            original_snapshot_id = deletion.value.original_snapshot_id,
            start_line = 2,
            end_line = 2,
            original_lines = deletion.value.original_lines,
            original_hash = deletion.value.original_hash,
            replacement_lines = {},
          },
        }))
        local blank_thread = call(ctx, api.add_thread, request(document, root, "blank-suggestion", {
          anchor = anchor,
          body = "Blank it.",
          suggestion = {
            original_snapshot_id = blank.value.original_snapshot_id,
            start_line = 2,
            end_line = 2,
            original_lines = blank.value.original_lines,
            original_hash = blank.value.original_hash,
            replacement_lines = { "" },
          },
        }))
        ctx.truthy(deletion_thread.ok and blank_thread.ok, "both suggestions")
        local reopened = store.read_session({ storage_root = root, session_id = document.id }).value
        local by_id = {}
        for _, thread in ipairs(reopened.threads) do
          by_id[thread.id] = thread.comments[1].suggestion.replacement_lines
        end
        ctx.eq(#by_id[deletion_thread.value.entry.id], 0)
        ctx.eq(#by_id[blank_thread.value.entry.id], 1)
        ctx.eq(by_id[blank_thread.value.entry.id][1], "")

        local old_side = suggestion.capture({
          root = repo.dir,
          path = "a.txt",
          start_line = 1,
          end_line = 1,
          side = "old",
          replacement_lines = { "x" },
        })
        ctx.eq(old_side.error.code, "unsupported_side")
      end)
    end,
  },

  {
    name = "remote suggestion Markdown is parsed conservatively and only becomes executable with verified originals",
    tags = { "EFW-024", "M4" },
    run = function(ctx)
      local body = "Before\n```suggestion\n" .. "local x = 1\nlocal y = 2\n" .. "```\nAfter"
      local parsed = suggestion.parse_markdown(body)
      ctx.eq(parsed.matched, true)
      ctx.eq(parsed.replacement_lines[1], "local x = 1")
      ctx.eq(parsed.replacement_lines[2], "local y = 2")
      ctx.eq(parsed.executable, false)
      ctx.eq(parsed.raw, body)

      local nested = "````suggestion\n```\ninside\n```\n````"
      local nested_parsed = suggestion.parse_markdown(nested)
      ctx.eq(nested_parsed.matched, true)
      ctx.eq(nested_parsed.replacement_lines[1], "```")

      local malformed = "```suggestion\nunclosed"
      local malformed_parsed = suggestion.parse_markdown(malformed)
      ctx.eq(malformed_parsed.matched, true)
      ctx.eq(malformed_parsed.executable, false)
      ctx.eq(malformed_parsed.raw, malformed)

      local no_fence = suggestion.parse_markdown("plain comment")
      ctx.eq(no_fence.matched, false)
      ctx.eq(no_fence.raw, "plain comment")

      local remote = suggestion.from_remote({
        id = "c1",
        body = "```suggestion\nnew\n```",
        path = "a.txt",
        line = 1,
        side = "content",
      })
      ctx.eq(remote.executable, false, "unverified remote suggestion")
      local verified = suggestion.from_remote({
        id = "c2",
        body = "```suggestion\nnew\n```",
        path = "a.txt",
        line = 1,
        side = "content",
      }, "old\n")
      ctx.eq(verified.executable, true)
      ctx.eq(verified.original_lines[1], "old")
      local old_side = suggestion.from_remote({
        id = "c3",
        body = "```suggestion\nnew\n```",
        path = "a.txt",
        line = 1,
        side = "old",
      }, "old\n")
      ctx.eq(old_side.executable, false)
    end,
  },
}
