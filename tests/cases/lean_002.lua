-- LP-02: shared byte I/O, short writes, and snapshot evidence committed with
-- the referencing feedback in one transaction.

local api = require("review.api")
local bundle = require("review.export.bundle")
local contracts = require("review.contracts")
local fs = require("review.fs")
local lean = require("tests.fixtures.lean")
local lifecycle = require("review.lifecycle")
local local_review = require("review.local")
local store = require("review.store")

local function add_comment(ctx, repo, document, root, request_id, body)
  local target = vim.fn.fnamemodify(repo.path("a.txt"), ":p")
  if vim.fn.fnamemodify(vim.api.nvim_buf_get_name(0), ":p") ~= target then
    vim.cmd.edit(vim.fn.fnameescape(target))
  end
  vim.api.nvim_win_set_cursor(0, { 2, 0 })
  return lean.await(ctx, function(opts, done)
    return local_review.comment(opts, done)
  end, {
    cwd = repo.dir,
    body = body,
    range = { start_line = 2, end_line = 2 },
    request_id = request_id,
  })
end

return {
  {
    name = "shared atomic writer consumes short writes at the correct offsets",
    tags = { "LP-02" },
    run = function(ctx)
      lean.with_cleanup(function(defer)
        local dir = ctx.temp_dir("lean002-write")
        defer(function()
          ctx.rmrf(dir)
        end)
        local path = dir .. "/short.txt"
        local original = vim.uv.fs_write
        local offsets = {}
        vim.uv.fs_write = function(fd, data, offset)
          local size = math.min(3, #data - offset)
          offsets[#offsets + 1] = offset
          local ok, written = original(fd, data:sub(offset + 1, offset + size), offset)
          if not ok then
            return ok, written
          end
          return size
        end
        local result = fs.write_atomic(path, "abcdefgh")
        vim.uv.fs_write = original
        ctx.truthy(result.ok, "short-write atomic write: " .. vim.inspect(result.error))
        ctx.eq(table.concat(vim.fn.readfile(path), "\n"), "abcdefgh")
        ctx.eq(offsets, { 0, 3, 6 }, "each write advanced by the actual short length")
      end)
    end,
  },
  {
    name = "unchanged and unsaved comments store hash-verified evidence objects in the same transaction",
    tags = { "LP-02" },
    run = function(ctx)
      lean.with_cleanup(function(defer)
        local repo = lean.repo("lean002-evidence")
        defer(repo.cleanup)
        defer(function()
          lifecycle.disable()
        end)
        local _, document, root, revision, file = lean.local_session(ctx, repo, { name = "LP-02 evidence" })

        local unchanged = add_comment(ctx, repo, document, root, "lean-unchanged", "unchanged comment")
        ctx.truthy(unchanged.ok, "unchanged comment: " .. vim.inspect(unchanged.error))
        local unchanged_entry = api.entries({ session = document.id, storage_root = root }).value.entries[1]
        local unchanged_id = unchanged_entry.original.snapshot_id
        ctx.eq(unchanged_id, file.id)
        ctx.truthy(store.read_object({ storage_root = root }, unchanged_id).ok, "unchanged snapshot stored")

        vim.api.nvim_buf_set_lines(0, 0, -1, false, { "one", "two changed", "three", "four" })
        vim.bo.modified = true
        local unsaved = add_comment(ctx, repo, document, root, "lean-unsaved", "unsaved comment")
        ctx.truthy(unsaved.ok, "unsaved comment: " .. vim.inspect(unsaved.error))
        local entries = api.entries({ session = document.id, storage_root = root }).value.entries
        local unsaved_entry = nil
        for _, entry in ipairs(entries) do
          if entry.comments[1].body == "unsaved comment" then
            unsaved_entry = entry
          end
        end
        ctx.truthy(unsaved_entry, "unsaved comment entry")
        ctx.eq(unsaved_entry.original.source, "buffer")
        ctx.truthy(
          store.read_object({ storage_root = root }, unsaved_entry.original.snapshot_id).ok,
          "unsaved buffer snapshot stored"
        )

        local built = bundle.build({ session = document.id, storage_root = root })
        ctx.truthy(built.ok, "bundle with captured evidence: " .. vim.inspect(built.error))
        ctx.truthy(built.value.objects[unchanged_id] ~= nil)
        ctx.truthy(built.value.objects[unsaved_entry.original.snapshot_id] ~= nil)
        ctx.eq(#built.value.session.threads, 2)
        ctx.eq(revision.id, document.current_revision_id)
      end)
    end,
  },
  {
    name = "object persistence failure leaves the previous complete state and retry succeeds",
    tags = { "LP-02" },
    run = function(ctx)
      lean.with_cleanup(function(defer)
        local repo = lean.repo("lean002-failure")
        defer(repo.cleanup)
        local _, document, root, revision, file = lean.local_session(ctx, repo, { name = "LP-02 failure" })
        local before = store.read_session({ storage_root = root, session_id = document.id }).value
        store.set_fault_hook(function(boundary)
          if boundary == "before_object_write" then
            return "object write interrupted"
          end
        end)
        local failed = lean.await(ctx, function(opts, done)
          return api.add_thread(opts, done)
        end, lean.request(document, root, "lean-failed-object", {
          anchor = lean.anchor(revision.id, file.id),
          body = "must not persist state",
          snapshots = { [file.id] = file.bytes },
        }))
        store.set_fault_hook(nil)
        ctx.eq(failed.error.code, "injected_fault")
        local after = store.read_session({ storage_root = root, session_id = document.id }).value
        ctx.eq(after.generation, before.generation, "state unchanged after object failure")
        ctx.eq(#after.threads, #before.threads)
        local retry = lean.await(ctx, function(opts, done)
          return api.add_thread(opts, done)
        end, lean.request(document, root, "lean-retry-object", {
          anchor = lean.anchor(revision.id, file.id),
          body = "retry persists",
          snapshots = { [file.id] = file.bytes },
        }))
        ctx.truthy(retry.ok, "retry after object failure: " .. vim.inspect(retry.error))
        ctx.truthy(store.read_object({ storage_root = root }, file.id).ok)
      end)
    end,
  },
}
