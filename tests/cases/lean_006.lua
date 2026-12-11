-- LP-06: shared journal transitions, review-only events, and sent-body evidence.

local api = require("review.api")
local contracts = require("review.contracts")
local lean = require("tests.fixtures.lean")
local publish = require("review.publish")
local store = require("review.store")

local function context(opts)
  opts = opts or {}
  return {
    hostname = "github.com",
    owner = "base",
    repo = "repo",
    number = 1,
    account = "me",
    head_oid = opts.head_oid or "head",
    base_oid = opts.base_oid or "base",
    capabilities = {
      can_review = true,
      can_reply = true,
      can_file_comments = true,
      can_resolve = true,
      can_edit = true,
    },
    diff_files = {
      ["a.txt"] = {
        path = "a.txt",
        new_lines = { [1] = true, [2] = true, [3] = true, [4] = true },
        old_lines = { [1] = true, [2] = true, [3] = true },
      },
    },
  }
end

local function add_thread(ctx, document, root, revision, file, body)
  local result = lean.await(ctx, function(opts, done)
    return api.add_thread(opts, done)
  end, lean.request(document, root, "lean06-thread", {
    anchor = lean.anchor(revision.id, file.id),
    body = body,
    snapshots = { [file.id] = file.bytes },
  }))
  assert(result.ok, vim.inspect(result.error))
  return result.value.entry
end

local function selection_for(plan)
  local keys = {}
  for _, operation in ipairs(plan.operations or {}) do
    keys[#keys + 1] = publish.operation_key(operation)
  end
  return { keys = keys }
end

return {
  {
    name = "a local edit during a sent request keeps sent evidence and does not mark the new body remote",
    tags = { "LP-06" },
    run = function(ctx)
      lean.with_cleanup(function(defer)
        local repo = lean.repo("lean006-sent")
        defer(repo.cleanup)
        local _, document, root, revision = lean.pr_session(ctx, repo, { name = "LP-06 sent body" })
        local file = lean.file_snapshot(repo).value
        local thread = add_thread(ctx, document, root, revision, file, "sent body")
        local preview = lean.await(ctx, function(opts, done)
          return publish.preview(opts, done)
        end, {
          session_id = document.id,
          storage_root = root,
          context = context(),
        })
        ctx.truthy(preview.ok, vim.inspect(preview.error))
        ctx.eq(#preview.value.plan.operations, 1)
        local edited = false
        local transport = {
          rest_write = function(_, _, body, _, callback)
            local done = false
            api.edit_comment({
              session = document.id,
              storage_root = root,
              actor = { name = "reviewer", kind = "human" },
              request_id = "edit-during-request",
              thread_id = thread.id,
              comment_id = thread.comments[1].id,
              body = "new local body",
            }, function(result)
              edited = result.ok
              done = true
            end)
            vim.wait(5000, function()
              return done
            end, 10)
            callback(contracts.ok({
              data = {
                id = 55,
                node_id = "PRR_55",
                state = "COMMENTED",
                comments = {
                  { id = 501, node_id = "PRRC_501", path = "a.txt", body = "sent body", line = 2, side = "RIGHT" },
                },
              },
            }))
          end,
        }
        local submitted = lean.await(ctx, function(opts, done)
          return publish.submit(opts, done)
        end, {
          session_id = document.id,
          storage_root = root,
          plan = preview.value.plan,
          selection = selection_for(preview.value.plan),
          context = context(),
          transport = transport,
          request_id = "lean06-sent-submit",
        })
        ctx.truthy(submitted.ok, vim.inspect(submitted.error))
        ctx.eq(edited, true, "comment edited while request was in flight")
        local latest = store.read_session({ storage_root = root, session_id = document.id }).value
        local comment = latest.threads[1].comments[1]
        ctx.eq(comment.body, "new local body")
        ctx.eq(comment.visibility, "local", "new body is not falsely marked published")
        ctx.eq(comment.remote.last_observed_body, "sent body")
        ctx.eq(comment.remote.pending_edit, true)
        ctx.eq(submitted.value.attempt.state, "acknowledged")
      end)
    end,
  },
  {
    name = "review-only approval with zero inline comments still creates the intended review event",
    tags = { "LP-06" },
    run = function(ctx)
      lean.with_cleanup(function(defer)
        local repo = lean.repo("lean006-approval")
        defer(repo.cleanup)
        local _, document, root = lean.pr_session(ctx, repo, { name = "LP-06 approval" })
        local built = publish.build_plan({
          session_id = document.id,
          storage_root = root,
          context = context(),
          event = "APPROVE",
          selected_thread_ids = {},
        })
        ctx.truthy(built.ok, vim.inspect(built.error))
        ctx.eq(#built.value.operations, 0)
        local writes = {}
        local transport = {
          rest_write = function(method, path, body, _, callback)
            writes[#writes + 1] = { method = method, path = path, body = body }
            callback(contracts.ok({ data = { id = 77, node_id = "PRR_77", state = "APPROVED" } }))
          end,
          rest_get = function(_, _, callback)
            callback(contracts.ok({ data = {} }))
          end,
        }
        local submitted = lean.await(ctx, function(opts, done)
          return publish.submit(opts, done)
        end, {
          session_id = document.id,
          storage_root = root,
          plan = built.value,
          selection = { keys = {} },
          context = context(),
          transport = transport,
          request_id = "lean06-approval-submit",
        })
        ctx.truthy(submitted.ok, vim.inspect(submitted.error))
        ctx.eq(#writes, 1, "one review event request")
        ctx.eq(writes[1].body.event, "APPROVE")
        ctx.eq(writes[1].body.comments, {})
        ctx.eq(#submitted.value.attempt.operations, 0)
      end)
    end,
  },
  {
    name = "journal public transitions stay consistent across claim, acknowledge, failure, and uncertainty",
    tags = { "LP-06" },
    run = function(ctx)
      lean.with_cleanup(function(defer)
        local repo = lean.repo("lean006-journal")
        defer(repo.cleanup)
        local _, document, root = lean.pr_session(ctx, repo, { name = "LP-06 journal" })
        local plan = {
          id = "p_lean06",
          revision = { head_oid = "head", base_oid = "base" },
          event = "COMMENT",
          payload_hash = "sha256:plan",
          operations = {
            {
              id = "o_00000000000000000000000000000010",
              kind = "inline_comment",
              payload_hash = "sha256:one",
              visibility = "batch_review",
              payload = { body = "one" },
            },
            {
              id = "o_00000000000000000000000000000011",
              kind = "inline_comment",
              payload_hash = "sha256:two",
              visibility = "batch_review",
              payload = { body = "two" },
            },
          },
        }
        local began = lean.await(ctx, function(opts, done)
          return publish.begin_attempt(plan, opts, done)
        end, {
          session_id = document.id,
          storage_root = root,
          request_id = "lean06-journal-begin",
        })
        ctx.truthy(began.ok, vim.inspect(began.error))
        local attempt = began.value.attempt
        local first = attempt.operations[1].id
        local second = attempt.operations[2].id
        local base = { session_id = document.id, storage_root = root, attempt_id = attempt.id }
        local claimed = lean.await(ctx, function(opts, done)
          return publish.transition(vim.tbl_extend("force", base, {
            action = "claim",
            operation_id = first,
          }), done)
        end)
        ctx.eq(claimed.value.value.send, true)
        local ack = lean.await(ctx, function(opts, done)
          return publish.transition(vim.tbl_extend("force", base, {
            action = "acknowledge",
            operation_id = first,
            remote = { node_id = "PRRC_1" },
          }), done)
        end)
        ctx.eq(ack.value.value.operation.state, "acknowledged")
        local failed = lean.await(ctx, function(opts, done)
          return publish.transition(vim.tbl_extend("force", base, {
            action = "fail",
            operation_id = second,
            error = { code = "provider_error" },
          }), done)
        end)
        ctx.eq(failed.value.value.operation.state, "failed")
        local retried = lean.await(ctx, function(opts, done)
          return publish.transition(vim.tbl_extend("force", base, {
            action = "claim",
            operation_id = second,
          }), done)
        end)
        ctx.eq(retried.value.value.send, true)
        local uncertain = lean.await(ctx, function(opts, done)
          return publish.transition(vim.tbl_extend("force", base, {
            action = "uncertain",
            operation_id = second,
            error = { code = "network_error" },
          }), done)
        end)
        ctx.eq(uncertain.value.value.operation.state, "uncertain")
        local blocked = lean.await(ctx, function(opts, done)
          return publish.transition(vim.tbl_extend("force", base, {
            action = "claim",
            operation_id = second,
          }), done)
        end)
        ctx.eq(blocked.value.value.send, false)
        ctx.eq(blocked.value.value.reconciliation_required, true)
      end)
    end,
  },
}
