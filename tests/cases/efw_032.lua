-- EFW-032 coverage: tracked pending reviews, explicit reuse/new choices,
-- deferred independent operations, fresh submission validation, and repeated
-- submission/partial failure behavior.

local api = require("review.api")
local contracts = require("review.contracts")
local git = require("review.git")
local lifecycle = require("review.lifecycle")
local publication = require("review.publication")
local publish = require("review.publish")
local schema = require("review.schema")
local session = require("review.session")
local snapshot = require("review.snapshot")
local store = require("review.store")
local publication_ui = require("review.ui.publication")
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

local function choose(ctx, fn, opts)
  return ctx.await(function(done)
    return fn(opts, done)
  end, 30000)
end

local function request(document, root, request_id, extra)
  local value = {
    session = document.id,
    storage_root = root,
    actor = { name = "reviewer", kind = "human" },
    request_id = request_id,
  }
  for key, item in pairs(extra or {}) do
    value[key] = item
  end
  return value
end

local function setup(ctx, prefix)
  local repo = repo_fixture.init(prefix)
  repo.write("a.txt", { "one", "two", "three", "four" })
  repo.write("b.txt", { "b one", "b two" })
  repo.git({ "add", "--", "." })
  repo.git({ "commit", "-q", "-m", "fixture" })
  local repository = discover(ctx, repo.dir)
  local revision = schema.new_revision({
    content_source = "pr",
    source_head_oid = "head",
    base_ref = "base",
    base_oid = "base",
    head_oid = "head",
    policy = "merge-base",
    files = {},
  }).value
  local document = schema.new_session({
    name = "Pending publication",
    source = {
      kind = "pr",
      content_source = "pr",
      provider = { hostname = "github.com", owner = "base", repo = "repo", number = 1 },
      root = repo.dir,
    },
    comparison = {
      content_source = "pr",
      base_ref = "base",
      base_oid = "base",
      head_oid = "head",
      policy = "merge-base",
    },
    revisions = { revision },
    current_revision_id = revision.id,
  }).value
  local root = store.resolve_root({ repository = repository }).value
  local stored = ctx.await(function(done)
    return store.transaction({
      storage_root = root,
      session_id = document.id,
      initial_document = document,
      mutate = function(value)
        return contracts.ok({ document = value })
      end,
    }, done)
  end, 20000)
  document = stored.value.document
  local selected = ctx.await(function(done)
    return session.select({ repository = repository, session_id = document.id }, done)
  end, 20000)
  assert(selected.ok, vim.inspect(selected.error))
  return repo, repository, document, root, revision
end

local function context(opts)
  opts = opts or {}
  return {
    hostname = "github.com",
    owner = "base",
    repo = "repo",
    number = 1,
    account = opts.account or "me",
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

local function anchor_for(repo, revision_id, path, start_line, end_line)
  local lines = vim.fn.readfile(repo.path(path))
  local file = snapshot.read_file(repo.path(path), { source = "worktree", path = path }).value
  local selected = {}
  for line = start_line, end_line do
    selected[#selected + 1] = lines[line]
  end
  return {
    scope = start_line == end_line and "line" or "range",
    side = "content",
    original = {
      revision_id = revision_id,
      path = path,
      source = "worktree",
      snapshot_id = file.id,
      start_line = start_line,
      end_line = end_line,
      selected_lines = selected,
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

local function add_thread(ctx, document, root, id, anchor, body)
  local result = choose(ctx, api.add_thread, request(document, root, id, {
    anchor = anchor,
    body = body,
    type = "issue",
  }))
  assert(result.ok, vim.inspect(result.error))
  return result.value.entry
end

local function add_remote_thread_with_reply(ctx, document, root, repo, revision)
  local entry = add_thread(ctx, document, root, "remote-root",
    anchor_for(repo, revision.id, "a.txt", 4, 4), "remote root body")
  local prepared = ctx.await(function(done)
    return store.transaction({
      storage_root = root,
      session_id = document.id,
      mutate = function(value)
        for _, thread in ipairs(value.threads) do
          if thread.id == entry.id then
            thread.remote = { thread_node_id = "PRRT_1", last_observed_resolution = false }
            thread.comments[1].remote = {
              node_id = "PRRC_root",
              rest_id = "900",
              author = "other",
              body = "remote root body",
              last_observed_body = "remote root body",
              thread_node_id = "PRRT_1",
            }
          end
        end
        return contracts.ok({ document = value })
      end,
    }, done)
  end, 20000)
  assert(prepared.ok, vim.inspect(prepared.error))
  local reply = choose(ctx, api.reply, request(document, root, "deferred-reply", {
    thread_id = entry.id,
    body = "deferred reply",
  }))
  assert(reply.ok, vim.inspect(reply.error))
  return entry
end

local function selection_for(plan, predicate, opts)
  opts = opts or {}
  local keys = {}
  for _, operation in ipairs(plan.operations or {}) do
    if predicate == nil or predicate(operation) then
      keys[#keys + 1] = publish.operation_key(operation)
    end
  end
  return { keys = keys, include_summary = opts.include_summary == true }
end

local function fake_transport(handler)
  local calls = { reads = {}, writes = {}, graphql = {} }
  local transport = {}
  function transport.rest_get(path, opts, callback)
    calls.reads[#calls.reads + 1] = { path = path, opts = opts }
    callback(handler("read", "GET", path, nil))
    return { cancel = function() return true end }
  end
  function transport.rest_write(method, path, body, opts, callback)
    calls.writes[#calls.writes + 1] = { method = method, path = path, body = body, opts = opts }
    callback(handler("write", method, path, body))
    return { cancel = function() return true end }
  end
  function transport.graphql(query, variables, opts, callback)
    calls.graphql[#calls.graphql + 1] = { query = query, variables = variables, opts = opts }
    callback(handler("graphql", "POST", nil, variables))
    return { cancel = function() return true end }
  end
  return transport, calls
end

local function reload(document, root)
  return store.read_session({ storage_root = root, session_id = document.id }).value
end

local function comment_in(document, body)
  for _, thread in ipairs(document.threads or {}) do
    for _, comment in ipairs(thread.comments or {}) do
      if comment.body == body then
        return comment, thread
      end
    end
  end
  return nil, nil
end

local function pending_review(id, node_id, comment)
  return {
    data = {
      id = id,
      node_id = node_id or ("PRR_" .. tostring(id)),
      state = "PENDING",
      comments = comment and { comment } or {},
    },
  }
end

local function inline_comment(id, body)
  return { id = id, node_id = "PRRC_inline", path = "a.txt", body = body, html_url = "url" }
end

local function find_operation(attempt, kind)
  for _, operation in ipairs(attempt.operations or {}) do
    if operation.kind == kind then
      return operation
    end
  end
  return nil
end

return {
  {
    name = "pending creation tracks inline feedback, defers independents, and survives restart",
    tags = { "EFW-032", "M5" },
    run = function(ctx)
      with_cleanup(function(defer)
        local repo, _, document, root, revision = setup(ctx, "efw032-pending")
        defer(repo.cleanup)
        add_thread(ctx, document, root, "inline", anchor_for(repo, revision.id, "a.txt", 2, 2), "pending inline")
        add_remote_thread_with_reply(ctx, document, root, repo, revision)
        local preview = choose(ctx, publish.preview, {
          session_id = document.id,
          storage_root = root,
          context = context(),
        })
        local plan = preview.value.plan
        ctx.eq(#plan.operations, 2, "inline plus deferred reply")
        local selection = selection_for(plan)
        local created_body = nil
        local transport, calls = fake_transport(function(kind, method, path, body)
          if kind == "read" then
            return contracts.ok({ data = {} })
          elseif path == "/repos/base/repo/pulls/1/reviews" then
            created_body = body
            return contracts.ok(pending_review(9001, "PRR_pending", inline_comment(9101, "pending inline")))
          end
          return contracts.err("invalid_request", "unexpected pending write " .. tostring(path))
        end)

        local created = choose(ctx, publish.create_pending, {
          session_id = document.id,
          storage_root = root,
          plan = plan,
          selection = selection,
          context = context(),
          transport = transport,
          review_body = "pending summary body",
          request_id = "pending-create",
        })
        ctx.truthy(created.ok, "create pending: " .. vim.inspect(created.error))
        ctx.eq(created.value.pending, true)
        ctx.eq(#calls.writes, 1, "only the pending review batch is written")
        ctx.eq(calls.writes[1].path, "/repos/base/repo/pulls/1/reviews")
        ctx.eq(calls.writes[1].body.event, nil, "pending review omits its submission event")
        ctx.eq(#calls.writes[1].body.comments, 1, "independent reply is not sent")
        ctx.eq(calls.writes[1].body.comments[1].body, "pending inline")

        local attempt = created.value.attempt
        ctx.eq(attempt.mode, "pending")
        ctx.eq(attempt.state, "pending")
        ctx.eq(attempt.submitted, false)
        ctx.eq(attempt.intended_event, "COMMENT")
        ctx.eq(attempt.pending_review.rest_id, "9001")
        local inline = find_operation(attempt, "inline_comment")
        local reply = find_operation(attempt, "reply")
        ctx.eq(inline.state, "acknowledged")
        ctx.eq(inline.remote.pending_review_id, "9001")
        ctx.eq(reply.state, "planned")
        ctx.eq(reply.deferred, true)

        local latest = reload(document, root)
        ctx.eq(comment_in(latest, "pending inline").visibility, "local", "pending review stays private")
        ctx.eq(comment_in(latest, "deferred reply").visibility, "local", "deferred reply stays private")

        local restarted = choose(ctx, publish.get_attempt, {
          session_id = document.id,
          storage_root = root,
          attempt_id = attempt.id,
        })
        ctx.truthy(restarted.ok, "reopen attempt")
        ctx.eq(restarted.value.mode, "pending")
        ctx.eq(restarted.value.pending_review.rest_id, "9001")
        ctx.eq(#restarted.value.selection.thread_ids, 2)
        ctx.eq(find_operation(restarted.value, "reply").payload_hash, reply.payload_hash, "exact payload retained")
        ctx.eq(find_operation(restarted.value, "inline_comment").payload_hash, inline.payload_hash)
      end)
    end,
  },

  {
    name = "existing pending reviews require explicit reuse or explicit new creation",
    tags = { "EFW-032", "M5" },
    run = function(ctx)
      with_cleanup(function(defer)
        local repo, _, document, root, revision = setup(ctx, "efw032-reuse")
        defer(repo.cleanup)
        add_thread(ctx, document, root, "inline", anchor_for(repo, revision.id, "a.txt", 2, 2), "reuse inline")
        local preview = choose(ctx, publish.preview, {
          session_id = document.id,
          storage_root = root,
          context = context(),
        })
        local selection = selection_for(preview.value.plan)
        local reviews = {
          {
            id = "501",
            node_id = "PRR_old",
            state = "PENDING",
            body = "existing pending",
            commit_id = "head",
            user = { login = "me" },
          },
          {
            id = "502",
            node_id = "PRR_other",
            state = "PENDING",
            body = "someone else's",
            commit_id = "head",
            user = { login = "other" },
          },
          {
            id = "503",
            node_id = "PRR_done",
            state = "COMMENTED",
            body = "already submitted",
            commit_id = "head",
            user = { login = "me" },
          },
        }

        local detect_transport, detect_calls = fake_transport(function(kind)
          if kind == "read" then
            return contracts.ok({ data = reviews })
          end
          return contracts.err("invalid_request", "detection must not write")
        end)
        local refused = choose(ctx, publish.create_pending, {
          session_id = document.id,
          storage_root = root,
          plan = preview.value.plan,
          selection = selection,
          context = context(),
          transport = detect_transport,
          request_id = "detect",
        })
        ctx.eq(refused.error.code, "pending_review_exists")
        ctx.eq(#refused.error.details.reviews, 1, "only the authenticated user's pending review is offered")
        ctx.eq(refused.error.details.reviews[1].id, "501")
        ctx.eq(#detect_calls.writes, 0, "no mutation before an explicit choice")
        ctx.eq(#reload(document, root).publication_attempts, 0)

        local reused_transport, reused_calls = fake_transport(function(kind, _, path, body)
          if kind == "read" then
            return contracts.ok({ data = reviews })
          end
          if path == "/repos/base/repo/pulls/1/reviews/501/comments" then
            return contracts.ok({ data = inline_comment(9501, body.body) })
          end
          return contracts.err("invalid_request", "unexpected reuse write " .. tostring(path))
        end)
        local reused = choose(ctx, publish.create_pending, {
          session_id = document.id,
          storage_root = root,
          plan = preview.value.plan,
          selection = selection,
          context = context(),
          transport = reused_transport,
          reuse_review_id = "501",
          request_id = "reuse",
        })
        ctx.truthy(reused.ok, "explicit reuse: " .. vim.inspect(reused.error))
        ctx.eq(#reused_calls.writes, 1)
        ctx.eq(reused_calls.writes[1].path, "/repos/base/repo/pulls/1/reviews/501/comments")
        ctx.eq(reused.value.attempt.pending_review.id, "501")
        ctx.eq(#reused_calls.writes, 1, "reuse does not create another review")

        local new_preview = choose(ctx, publish.preview, {
          session_id = document.id,
          storage_root = root,
          context = context(),
        })
        local new_transport, new_calls = fake_transport(function(kind, _, path, body)
          if kind == "read" then
            return contracts.ok({ data = reviews })
          end
          if path == "/repos/base/repo/pulls/1/reviews" then
            return contracts.ok(pending_review(600, "PRR_new", inline_comment(9600, body.comments[1].body)))
          end
          return contracts.err("invalid_request", "unexpected new write")
        end)
        local created = choose(ctx, publish.create_pending, {
          session_id = document.id,
          storage_root = root,
          plan = new_preview.value.plan,
          selection = selection_for(new_preview.value.plan),
          context = context(),
          transport = new_transport,
          create_new = true,
          request_id = "new",
        })
        ctx.truthy(created.ok, "explicit new pending review: " .. vim.inspect(created))
        ctx.eq(created.value.attempt.pending_review.rest_id, "600")
        ctx.eq(new_calls.writes[1].path, "/repos/base/repo/pulls/1/reviews")
        ctx.eq(new_calls.writes[1].body.event, nil)
        ctx.eq(#new_calls.writes, 1)
      end)
    end,
  },

  {
    name = "pending submission validates fresh head/payloads, submits once, then executes deferred work",
    tags = { "EFW-032", "M5" },
    run = function(ctx)
      with_cleanup(function(defer)
        local repo, _, document, root, revision = setup(ctx, "efw032-submit")
        defer(repo.cleanup)
        add_thread(ctx, document, root, "inline", anchor_for(repo, revision.id, "a.txt", 2, 2), "submit inline")
        add_remote_thread_with_reply(ctx, document, root, repo, revision)
        local preview = choose(ctx, publish.preview, {
          session_id = document.id,
          storage_root = root,
          context = context(),
        })
        local plans = {
          create = nil,
          submit = nil,
        }
        local transport, calls = fake_transport(function(kind, method, path, body)
          if kind == "read" then
            return contracts.ok({ data = {} })
          elseif path == "/repos/base/repo/pulls/1/reviews" then
            plans.create = body
            return contracts.ok(pending_review(9001, "PRR_pending", inline_comment(9101, "submit inline")))
          elseif path == "/repos/base/repo/pulls/1/reviews/9001/events" then
            plans.submit = body
            return contracts.ok({ data = { id = 9001, node_id = "PRR_pending", state = "COMMENTED" } })
          elseif path == "/repos/base/repo/pulls/1/comments/900/replies" then
            return contracts.ok({ data = { id = 7001, node_id = "PRRC_reply", html_url = "reply-url" } })
          end
          return contracts.err("invalid_request", "unexpected submit write " .. tostring(path))
        end)
        local created = choose(ctx, publish.create_pending, {
          session_id = document.id,
          storage_root = root,
          plan = preview.value.plan,
          selection = selection_for(preview.value.plan),
          context = context(),
          transport = transport,
          review_body = "pending body",
          request_id = "submit-create",
        })
        ctx.truthy(created.ok, "create pending: " .. vim.inspect(created.error))
        ctx.eq(comment_in(reload(document, root), "submit inline").visibility, "local")
        local writes_before = #calls.writes

        local submitted = choose(ctx, publish.submit_pending, {
          session_id = document.id,
          storage_root = root,
          attempt_id = created.value.attempt.id,
          context = context(),
          transport = transport,
          request_id = "submit-pending",
        })
        ctx.truthy(submitted.ok, "submit pending: " .. vim.inspect(submitted.error))
        ctx.eq(plans.submit.event, "COMMENT")
        ctx.eq(plans.submit.body, "pending body")
        ctx.eq(calls.writes[writes_before + 1].path, "/repos/base/repo/pulls/1/reviews/9001/events")
        ctx.eq(calls.writes[writes_before + 2].path, "/repos/base/repo/pulls/1/comments/900/replies")
        ctx.eq(submitted.value.attempt.submitted, true)
        ctx.eq(submitted.value.attempt.state, "acknowledged")
        ctx.eq(#submitted.value.failed, 0)
        ctx.eq(#submitted.value.uncertain, 0)
        local latest = reload(document, root)
        ctx.eq(comment_in(latest, "submit inline").visibility, "remote")
        ctx.eq(comment_in(latest, "deferred reply").visibility, "remote")
        ctx.eq(comment_in(latest, "deferred reply").remote.node_id, "PRRC_reply")

        local writes_after = #calls.writes
        local repeated = choose(ctx, publish.submit_pending, {
          session_id = document.id,
          storage_root = root,
          attempt_id = created.value.attempt.id,
          context = context(),
          transport = transport,
          request_id = "submit-again",
        })
        ctx.eq(repeated.error.code, "invalid_state")
        ctx.eq(#calls.writes, writes_after, "repeated submission sends nothing")
      end)
    end,
  },

  {
    name = "changed head or payload blocks pending submission and partial deferred failure preserves success",
    tags = { "EFW-032", "M5" },
    run = function(ctx)
      with_cleanup(function(defer)
        local repo, _, document, root, revision = setup(ctx, "efw032-stale")
        defer(repo.cleanup)
        local inline = add_thread(ctx, document, root, "inline", anchor_for(repo, revision.id, "a.txt", 2, 2), "stale inline")
        add_remote_thread_with_reply(ctx, document, root, repo, revision)
        local preview = choose(ctx, publish.preview, {
          session_id = document.id,
          storage_root = root,
          context = context(),
        })
        local transport, calls = fake_transport(function(kind, _, path)
          if kind == "read" then
            return contracts.ok({ data = {} })
          elseif path == "/repos/base/repo/pulls/1/reviews" then
            return contracts.ok(pending_review(9001, "PRR_pending", inline_comment(9101, "stale inline")))
          end
          return contracts.err("invalid_request", "unexpected write " .. tostring(path))
        end)
        local created = choose(ctx, publish.create_pending, {
          session_id = document.id,
          storage_root = root,
          plan = preview.value.plan,
          selection = selection_for(preview.value.plan),
          context = context(),
          transport = transport,
          request_id = "stale-create",
        })
        ctx.truthy(created.ok, "create pending")
        local before = #calls.writes
        local moved = choose(ctx, publish.submit_pending, {
          session_id = document.id,
          storage_root = root,
          attempt_id = created.value.attempt.id,
          context = context({ head_oid = "moved" }),
          transport = transport,
          request_id = "moved-head",
        })
        ctx.eq(moved.error.code, "plan_stale")
        ctx.eq(#calls.writes, before, "changed head sends nothing")

        local edited = choose(ctx, api.edit_comment, request(document, root, "edit-stale", {
          thread_id = inline.id,
          comment_id = inline.comments[1].id,
          body = "stale inline changed",
        }))
        ctx.truthy(edited.ok, "edit local payload")
        local payload = choose(ctx, publish.submit_pending, {
          session_id = document.id,
          storage_root = root,
          attempt_id = created.value.attempt.id,
          context = context(),
          transport = transport,
          request_id = "moved-payload",
        })
        ctx.eq(payload.error.code, "plan_stale")
        ctx.eq(payload.error.details.reason, "payload_changed")
        ctx.eq(#calls.writes, before, "changed payload sends nothing")

        local second_preview = choose(ctx, publish.preview, {
          session_id = document.id,
          storage_root = root,
          context = context(),
        })
        local partial_transport, partial_calls = fake_transport(function(kind, _, path)
          if kind == "read" then
            return contracts.ok({ data = {} })
          elseif path == "/repos/base/repo/pulls/1/reviews" then
            return contracts.ok(pending_review(9100, "PRR_second", inline_comment(9200, "stale inline changed")))
          elseif path == "/repos/base/repo/pulls/1/reviews/9100/events" then
            return contracts.ok({ data = { id = 9100, state = "COMMENTED" } })
          elseif path == "/repos/base/repo/pulls/1/comments/900/replies" then
            return contracts.err("permission_denied", "cannot reply", { status = 403 })
          end
          return contracts.err("invalid_request", "unexpected partial write " .. tostring(path))
        end)
        local second = choose(ctx, publish.create_pending, {
          session_id = document.id,
          storage_root = root,
          plan = second_preview.value.plan,
          selection = selection_for(second_preview.value.plan),
          context = context(),
          transport = partial_transport,
          request_id = "partial-create",
        })
        ctx.truthy(second.ok, "second pending")
        local partial = choose(ctx, publish.submit_pending, {
          session_id = document.id,
          storage_root = root,
          attempt_id = second.value.attempt.id,
          context = context(),
          transport = partial_transport,
          request_id = "partial-submit",
        })
        ctx.truthy(partial.ok, "partial submission completes: " .. vim.inspect(partial.error))
        ctx.eq(#partial.value.failed, 1)
        ctx.eq(partial.value.attempt.state, "failed")
        local latest = reload(document, root)
        ctx.eq(comment_in(latest, "stale inline changed").visibility, "remote", "submitted review remains acknowledged")
        ctx.eq(comment_in(latest, "deferred reply").visibility, "local", "failed deferred reply remains local")
        ctx.eq(#partial_calls.writes, 3, "review create + submit + attempted reply")
      end)
    end,
  },

  {
    name = "pending preview UI marks its mode and an explicit submit tracks the review",
    tags = { "EFW-032", "M5" },
    run = function(ctx)
      with_cleanup(function(defer)
        local repo, _, document, root, revision = setup(ctx, "efw032-ui")
        defer(repo.cleanup)
        defer(function()
          lifecycle.disable()
        end)
        add_thread(ctx, document, root, "inline", anchor_for(repo, revision.id, "a.txt", 2, 2), "ui pending")
        local transport, calls = fake_transport(function(kind, _, path, body)
          if kind == "read" then
            return contracts.ok({ data = {} })
          elseif path == "/repos/base/repo/pulls/1/reviews" then
            return contracts.ok(pending_review(9300, "PRR_ui", inline_comment(9301, "ui pending")))
          end
          return contracts.err("invalid_request", "unexpected UI write")
        end)
        local opened = choose(ctx, publication.open, {
          cwd = repo.dir,
          session_id = document.id,
          context = context(),
          transport = transport,
          pending = true,
          request_id = "ui-pending",
        })
        ctx.truthy(opened.ok, "pending UI: " .. vim.inspect(opened.error))
        ctx.eq(opened.value.mode, "pending")
        local text = table.concat(vim.api.nvim_buf_get_lines(opened.value.bufnr, 0, -1, false), "\n")
        ctx.match(text, "mode: pending review")
        ctx.match(text, "track pending review")
        local selection = selection_for(opened.value.plan)
        publication_ui.select(opened.value.bufnr, selection.keys)
        local submitted = publication_ui.submit(opened.value.bufnr)
        ctx.truthy(submitted.ok, "UI submit")
        ctx.wait_for(function()
          return #reload(document, root).publication_attempts == 1
        end, 5000, "pending attempt created from UI")
        local attempt = reload(document, root).publication_attempts[1]
        ctx.eq(attempt.mode, "pending")
        ctx.eq(attempt.submitted, false)
        ctx.eq(attempt.pending_review.rest_id, "9300")
        ctx.eq(#calls.writes, 1)
        ctx.eq(calls.writes[1].body.event, nil)
      end)
    end,
  },
}
