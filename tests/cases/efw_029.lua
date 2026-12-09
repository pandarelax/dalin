-- EFW-029 coverage: durable publication journal, in-flight recovery,
-- reconciliation, partial success, ack-write failure, and concurrency.

local api = require("review.api")
local contracts = require("review.contracts")
local git = require("review.git")
local ids = require("review.id")
local publish = require("review.publish")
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
  end, 15000).value
end

local function call(ctx, fn, opts)
  return ctx.await(function(done)
    return fn(opts, done)
  end, 20000)
end

local function setup(ctx, prefix)
  local repo = repo_fixture.init(prefix)
  repo.write("a.txt", { "one", "two", "three" })
  repo.git({ "add", "--", "." })
  repo.git({ "commit", "-q", "-m", "fixture" })
  local repository = discover(ctx, repo.dir)
  local created = ctx.await(function(done)
    return session.start({ repository = repository }, done)
  end, 30000)
  local root = store.resolve_root({ repository = repository }).value
  return repo, repository, created.value, root
end

local function plan_with(count)
  local operations = {}
  for index = 1, count do
    operations[index] = {
      id = ids.new("o"),
      kind = "inline_comment",
      payload_hash = "sha256:payload-" .. index,
      visibility = "batch_review",
      payload = { body = "body " .. index },
    }
  end
  return {
    id = ids.new("p"),
    revision = { head_oid = "head", base_oid = "base" },
    event = "COMMENT",
    payload_hash = "sha256:plan",
    operations = operations,
  }
end

local function attempt_opts(document, root, extra)
  local value = {
    session_id = document.id,
    storage_root = root,
  }
  for key, item in pairs(extra or {}) do
    value[key] = item
  end
  return value
end

return {
  {
    name = "journal claims once, recovers in-flight as uncertain, and reconciles explicitly",
    tags = { "EFW-029", "M5" },
    run = function(ctx)
      with_cleanup(function(defer)
        local repo, _, document, root = setup(ctx, "efw029-journal")
        defer(repo.cleanup)
        local plan = plan_with(2)
        local began = ctx.await(function(done)
          return publish.begin_attempt(plan, attempt_opts(document, root), done)
        end, 20000)
        ctx.truthy(began and began.ok, "begin attempt")
        local attempt = began.attempt or (began.value and began.value.attempt)
        ctx.truthy(attempt, "attempt payload")
        ctx.eq(attempt.state, "planned")
        ctx.eq(#attempt.operations, 2)
        local op1 = attempt.operations[1].id
        local op2 = attempt.operations[2].id

        local claimed = call(ctx, publish.claim_operation, attempt_opts(document, root, {
          attempt_id = attempt.id,
          operation_id = op1,
        }))
        ctx.truthy(claimed.ok, "claim op1")
        ctx.eq(claimed.value.value.send, true)
        local again = call(ctx, publish.claim_operation, attempt_opts(document, root, {
          attempt_id = attempt.id,
          operation_id = op1,
        }))
        ctx.eq(again.value.value.send, false)
        ctx.eq(again.value.value.in_flight, true)

        local recovered = call(ctx, publish.recover_in_flight, attempt_opts(document, root))
        ctx.truthy(recovered.ok, "recover")
        ctx.eq(#recovered.value.recovered, 1)
        local after_recover = call(ctx, publish.get_attempt, attempt_opts(document, root, {
          attempt_id = attempt.id,
        }))
        ctx.eq(after_recover.value.state, "uncertain")
        ctx.eq(after_recover.value.operations[1].state, "uncertain")

        local blocked = call(ctx, publish.claim_operation, attempt_opts(document, root, {
          attempt_id = attempt.id,
          operation_id = op1,
        }))
        ctx.eq(blocked.value.value.send, false)
        ctx.eq(blocked.value.value.reconciliation_required, true)

        local ambiguous = call(ctx, publish.reconcile, attempt_opts(document, root, {
          attempt_id = attempt.id,
          operation_id = op1,
          match = { ambiguous = true, candidates = { "a", "b" } },
        }))
        ctx.eq(ambiguous.value.reconciled, false)
        local still = call(ctx, publish.get_attempt, attempt_opts(document, root, { attempt_id = attempt.id }))
        ctx.eq(still.value.operations[1].state, "uncertain")

        local reconciled = call(ctx, publish.reconcile, attempt_opts(document, root, {
          attempt_id = attempt.id,
          operation_id = op1,
          match = {
            unambiguous = true,
            node_id = "PRRC_node_1",
            remote_id = "12345678901234567890",
            evidence = "matched by node id",
          },
        }))
        ctx.truthy(reconciled.ok, "reconcile unambiguous")
        ctx.eq(reconciled.value.reconciled, true)
        ctx.eq(reconciled.value.operation.remote.node_id, "PRRC_node_1")
        ctx.eq(reconciled.value.operation.remote.remote_id, "12345678901234567890")

        local acknowledge_noop = call(ctx, publish.claim_operation, attempt_opts(document, root, {
          attempt_id = attempt.id,
          operation_id = op1,
        }))
        ctx.eq(acknowledge_noop.value.value.acknowledged, true)
        ctx.eq(acknowledge_noop.value.value.send, false)

        local failed = call(ctx, publish.mark_failed, attempt_opts(document, root, {
          attempt_id = attempt.id,
          operation_id = op2,
          error = { code = "provider_error", message = "boom" },
        }))
        ctx.truthy(failed.ok, "mark op2 failed")
        local retry_op2 = call(ctx, publish.claim_operation, attempt_opts(document, root, {
          attempt_id = attempt.id,
          operation_id = op2,
        }))
        ctx.eq(retry_op2.value.value.send, true, "failed operation can retry")
        local ack2 = call(ctx, publish.acknowledge, attempt_opts(document, root, {
          attempt_id = attempt.id,
          operation_id = op2,
          remote = { node_id = "PRRC_node_2", remote_id = "222" },
          body_hash = "sha256:body2",
        }))
        ctx.truthy(ack2.ok, "ack op2")
        local final = call(ctx, publish.get_attempt, attempt_opts(document, root, { attempt_id = attempt.id }))
        ctx.eq(final.value.state, "acknowledged")
        ctx.eq(final.value.operations[1].state, "acknowledged")
        ctx.eq(final.value.operations[2].state, "acknowledged")

        local new_plan = plan_with(1)
        local new_attempt = ctx.await(function(done)
          return publish.begin_attempt(new_plan, attempt_opts(document, root), done)
        end, 20000)
        local fresh = new_attempt.attempt or (new_attempt.value and new_attempt.value.attempt)
        ctx.neq(fresh.id, attempt.id, "new batch has a new attempt")
        local attempts = call(ctx, publish.list_attempts, attempt_opts(document, root))
        ctx.eq(#attempts.value, 2)
      end)
    end,
  },

  {
    name = "ack-write failure and concurrent local comments preserve journal truth",
    tags = { "EFW-029", "M5" },
    run = function(ctx)
      with_cleanup(function(defer)
        local repo, _, document, root = setup(ctx, "efw029-ack")
        defer(repo.cleanup)
        local plan = plan_with(1)
        local began = ctx.await(function(done)
          return publish.begin_attempt(plan, attempt_opts(document, root), done)
        end, 20000)
        local attempt = began.attempt or (began.value and began.value.attempt)
        local op = attempt.operations[1].id
        local claimed = call(ctx, publish.claim_operation, attempt_opts(document, root, {
          attempt_id = attempt.id,
          operation_id = op,
        }))
        ctx.eq(claimed.value.value.send, true)

        local anchor_file = snapshot.read_file(repo.path("a.txt"), { source = "worktree", path = "a.txt" }).value
        local anchor = {
          scope = "line",
          side = "content",
          original = {
            revision_id = document.current_revision_id,
            path = "a.txt",
            source = "worktree",
            snapshot_id = anchor_file.id,
            start_line = 2,
            end_line = 2,
            selected_lines = { "two" },
            context_before = {},
            context_after = {},
            availability = "saved",
          },
          current = {
            revision_id = document.current_revision_id,
            path = "a.txt",
            snapshot_id = anchor_file.id,
            state = "exact",
            start_line = 2,
            end_line = 2,
            availability = "saved",
          },
        }
        local local_comment = ctx.await(function(done)
          return api.add_thread({
            session = document.id,
            storage_root = root,
            actor = { name = "reviewer", kind = "human" },
            request_id = "concurrent-local",
            anchor = anchor,
            body = "local comment during publication",
          }, done)
        end, 20000)
        ctx.truthy(local_comment.ok, "local comment during in-flight publication")

        store.set_fault_hook(function(boundary)
          if boundary == "before_state_write" then
            return "ack write failure"
          end
        end)
        local ack_failed = call(ctx, publish.acknowledge, attempt_opts(document, root, {
          attempt_id = attempt.id,
          operation_id = op,
          remote = { node_id = "PRRC_fail" },
        }))
        store.set_fault_hook(nil)
        ctx.neq(ack_failed.ok, true)
        ctx.eq(ack_failed.error.code, "injected_fault")
        local still = call(ctx, publish.get_attempt, attempt_opts(document, root, { attempt_id = attempt.id }))
        ctx.eq(still.value.operations[1].state, "in_flight")

        local recovered = call(ctx, publish.recover_in_flight, attempt_opts(document, root))
        ctx.eq(recovered.value.recovered[1].operation_id, op)
        local reconciled = call(ctx, publish.reconcile, attempt_opts(document, root, {
          attempt_id = attempt.id,
          operation_id = op,
          match = { unambiguous = true, node_id = "PRRC_recovered", evidence = "remote lookup" },
        }))
        ctx.truthy(reconciled.ok, "recover reconcile")

        local final = store.read_session({ storage_root = root, session_id = document.id }).value
        local bodies = {}
        for _, thread in ipairs(final.threads) do
          for _, comment in ipairs(thread.comments) do
            bodies[comment.body] = true
          end
        end
        ctx.truthy(bodies["local comment during publication"], "concurrent local comment preserved")
        ctx.eq(final.publication_attempts[1].state, "acknowledged")
        ctx.eq(final.threads[1].comments[1].visibility, "local", "journal ack does not publish local comment")
      end)
    end,
  },
}
