-- LP-04: one async completion/cancellation scope and boundary validation.

local api = require("review.api")
local async = require("review.async")
local config = require("review.config")
local context = require("review.context")
local contracts = require("review.contracts")
local lean = require("tests.fixtures.lean")
local review = require("review")
local schema = require("review.schema")
local store = require("review.store")

local function state_path(root, session_id)
  return root .. "/sessions/" .. session_id .. "/state.json"
end

local function write_raw(root, document)
  vim.fn.writefile({ vim.json.encode(document) }, state_path(root, document.id))
end

local function read_raw(root, session_id)
  return vim.json.decode(table.concat(vim.fn.readfile(state_path(root, session_id)), "\n"))
end

return {
  {
    name = "async scope completes once, propagates cancellation, and closes late inner handles",
    tags = { "LP-04" },
    run = function(ctx)
      lean.with_cleanup(function()
        local callbacks = 0
        local last = nil
        local scope = async.scope(function(result)
          callbacks = callbacks + 1
          last = result
        end)
        scope.finish(contracts.ok(1))
        scope.finish(contracts.ok(2))
        ctx.eq(callbacks, 1, "finish is once")
        ctx.eq(last.value, 1)

        local inner_cancelled = false
        local cancelled_scope = async.scope(function(result)
          last = result
        end)
        cancelled_scope.set({
          cancel = function()
            inner_cancelled = true
          end,
        })
        ctx.truthy(cancelled_scope.cancel(), "cancel reports first cancellation")
        ctx.eq(inner_cancelled, true, "inner work cancelled")
        ctx.eq(last.error.code, "cancelled")
        ctx.falsy(cancelled_scope.cancel(), "second cancel is a no-op")

        local late_cancelled = false
        local late = async.scope(function() end)
        late.finish(contracts.ok(true))
        late.set({
          cancel = function()
            late_cancelled = true
          end,
        })
        ctx.eq(late_cancelled, true, "late inner work is cancelled immediately")
      end)
    end,
  },
  {
    name = "duplicate IDs and newer schemas are rejected before state becomes authoritative",
    tags = { "LP-04" },
    run = function(ctx)
      lean.with_cleanup(function(defer)
        local repo = lean.repo("lean004-validation")
        defer(repo.cleanup)
        local _, document, root, revision, file = lean.local_session(ctx, repo, { name = "LP-04 validation" })
        local added = lean.await(ctx, function(opts, done)
          return api.add_thread(opts, done)
        end, lean.request(document, root, "lean-validation-thread", {
          anchor = lean.anchor(revision.id, file.id),
          body = "validation thread",
          snapshots = { [file.id] = file.bytes },
        }))
        ctx.truthy(added.ok)
        local raw = read_raw(root, document.id)
        raw.threads[2] = vim.deepcopy(raw.threads[1])
        write_raw(root, raw)
        local duplicate = store.read_session({ storage_root = root, session_id = document.id })
        ctx.eq(duplicate.error.code, "duplicate_id")
        ctx.truthy(duplicate.error.details.field == nil or duplicate.error.details.id ~= nil)

        raw = read_raw(root, document.id)
        raw.threads[2] = nil
        raw.schema = 2
        write_raw(root, raw)
        local newer = store.read_session({ storage_root = root, session_id = document.id })
        ctx.eq(newer.error.code, "unsupported_schema")
        ctx.eq(newer.error.details.read_only, true)
        local inspected = store.inspect_session({ storage_root = root, session_id = document.id })
        ctx.truthy(inspected.ok)
        ctx.eq(inspected.value.read_only, true)
        local mutation = lean.await(ctx, function(opts, done)
          return store.transaction(opts, done)
        end, {
          storage_root = root,
          session_id = document.id,
          mutate = function(value)
            value.name = "must not write"
            return contracts.ok({ document = value })
          end,
        })
        ctx.eq(mutation.error.code, "unsupported_schema")
        ctx.eq(read_raw(root, document.id).name, document.name)
      end)
    end,
  },
  {
    name = "configured actor and storage are normalized at the operation boundary",
    tags = { "LP-04" },
    run = function(ctx)
      lean.with_cleanup(function(defer)
        local repo = lean.repo("lean004-config")
        defer(repo.cleanup)
        local previous = review.is_configured() and review.config() or config.defaults()
        defer(function()
          review.setup({
            storage = previous.storage,
            ui = previous.ui,
            actor = previous.actor,
            limits = previous.limits,
          })
        end)
        review.setup({
          storage = { root = ctx.temp_dir("lean004-store") },
          actor = { name = "review-bot", kind = "agent" },
        })
        local repository = lean.await(ctx, function(cwd, done)
          return require("review.git").discover({ cwd = cwd }, done)
        end, repo.dir).value
        local resolved = ctx.await(function(done)
          return context.resolve({
            repository = repository,
            require_session = false,
          }, done)
        end, 10000)
        ctx.truthy(resolved.ok, vim.inspect(resolved.error))
        ctx.eq(resolved.value.actor.name, "review-bot")
        ctx.eq(resolved.value.actor.kind, "agent")
        local invalid = config.resolve({ actor = { name = "x", kind = "robot" } })
        ctx.eq(invalid.error.code, "invalid_config")
      end)
    end,
  },
  {
    name = "schema-v1 compatibility fixture still validates and files/jump use the read model",
    tags = { "LP-04" },
    run = function(ctx)
      lean.with_cleanup(function(defer)
        local source = debug.getinfo(1, "S").source:sub(2)
        local fixture = vim.fn.fnamemodify(source, ":p:h:h:h") .. "/tests/fixtures/lean/compat-local.json"
        local document = vim.json.decode(table.concat(vim.fn.readfile(fixture), "\n"))
        ctx.truthy(schema.validate_session(document).ok, "compatibility fixture validates")

        local repo = lean.repo("lean004-read-model")
        defer(repo.cleanup)
        local _, stored, root, revision, file = lean.local_session(ctx, repo, { name = "LP-04 read model" })
        lean.await(ctx, function(opts, done)
          return api.add_thread(opts, done)
        end, lean.request(stored, root, "lean-read-model", {
          anchor = lean.anchor(revision.id, file.id),
          body = "read model",
          snapshots = { [file.id] = file.bytes },
        }))
        local files = api.files({ session = stored.id, storage_root = root })
        ctx.truthy(files.ok, vim.inspect(files.error))
        ctx.eq(files.value.files[1].path, "a.txt")
        local entry = api.entries({ session = stored.id, storage_root = root }).value.entries[1]
        ctx.eq(entry.root, repo.dir)
        local jumped = api.jump(entry)
        ctx.truthy(jumped.ok, vim.inspect(jumped.error))
        ctx.eq(vim.fn.fnamemodify(vim.api.nvim_buf_get_name(0), ":p"), vim.fn.fnamemodify(repo.path("a.txt"), ":p"))
        ctx.eq(vim.api.nvim_win_get_cursor(0)[1], 2, "jump uses current coordinates")
      end)
    end,
  },
}
