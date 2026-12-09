-- EFW-033 M5 gate: lost-response recovery, immediate mixed publication,
-- new review rounds, pending submission without --session, and command surface.

local api = require("review.api")
local commands = require("review.commands")
local contracts = require("review.contracts")
local git = require("review.git")
local lifecycle = require("review.lifecycle")
local publication = require("review.publication")
local publish = require("review.publish")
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
    name = "M5 gate",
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

local function file_anchor(repo, revision_id, path)
  local file = snapshot.read_file(repo.path(path), { source = "worktree", path = path }).value
  return {
    scope = "file",
    side = "content",
    original = {
      revision_id = revision_id,
      path = path,
      source = "worktree",
      snapshot_id = file.id,
      availability = "saved",
    },
    current = {
      revision_id = revision_id,
      path = path,
      snapshot_id = file.id,
      state = "exact",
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

local function mutate(ctx, document, root, fn)
  local result = ctx.await(function(done)
    return store.transaction({
      storage_root = root,
      session_id = document.id,
      mutate = function(value)
        fn(value)
        return contracts.ok({ document = value })
      end,
    }, done)
  end, 20000)
  assert(result.ok, vim.inspect(result.error))
  return result.value.document
end

local function remote_root_comment(document, thread_id, opts)
  for _, thread in ipairs(document.threads) do
    if thread.id == thread_id then
      thread.remote = {
        thread_node_id = opts.thread_node_id,
        last_observed_resolution = opts.last_resolved == true,
      }
      thread.comments[1].remote = {
        node_id = opts.node_id,
        rest_id = opts.rest_id,
        author = opts.author or "other",
        body = opts.body or "remote body",
        last_observed_body = opts.body or "remote body",
        thread_node_id = opts.thread_node_id,
      }
      if opts.resolution ~= nil then
        thread.resolution = opts.resolution
      end
      if opts.local_body ~= nil then
        thread.comments[1].body = opts.local_body
      end
    end
  end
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
    callback(handler("read", "GET", path, nil, nil))
    return { cancel = function() return true end }
  end
  function transport.rest_write(method, path, body, opts, callback)
    calls.writes[#calls.writes + 1] = { method = method, path = path, body = body, opts = opts }
    callback(handler("write", method, path, body, nil))
    return { cancel = function() return true end }
  end
  function transport.graphql(query, variables, opts, callback)
    calls.graphql[#calls.graphql + 1] = { query = query, variables = variables, opts = opts }
    callback(handler("graphql", "POST", nil, variables, query))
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

return {
  {
    name = "a lost successful response blocks retry until reconciliation and never duplicates feedback",
    tags = { "EFW-033", "M5" },
    run = function(ctx)
      with_cleanup(function(defer)
        local repo, _, document, root, revision = setup(ctx, "efw033-lost")
        defer(repo.cleanup)
        defer(function()
          lifecycle.disable()
        end)
        add_thread(ctx, document, root, "lost-first", anchor_for(repo, revision.id, "a.txt", 2, 2), "lost first")
        add_thread(ctx, document, root, "lost-second", anchor_for(repo, revision.id, "a.txt", 3, 3), "lost second")
        local preview = choose(ctx, publish.preview, {
          session_id = document.id,
          storage_root = root,
          context = context(),
        })
        local selected = selection_for(preview.value.plan, function(operation)
          return operation.payload.body == "lost first"
        end)
        local accepted = { id = 8001, node = "PRRC_lost" }
        local writes = 0
        local transport, calls = fake_transport(function(kind, _, path, body)
          if kind == "write" and path == "/repos/base/repo/pulls/1/reviews" then
            writes = writes + 1
            if writes == 1 then
              return contracts.err("network_error", "response was lost", { uncertain = true, in_flight = true })
            end
            return contracts.ok({
              data = {
                id = 8100,
                node_id = "PRR_new",
                state = "COMMENTED",
                comments = {
                  { id = 8010, node_id = "PRRC_new", path = "a.txt", body = "lost second" },
                },
              },
            })
          end
          return contracts.err("invalid_request", "unexpected write")
        end)

        local first = choose(ctx, publish.submit, {
          session_id = document.id,
          storage_root = root,
          plan = preview.value.plan,
          selection = selected,
          context = context(),
          transport = transport,
          request_id = "lost-first-submit",
        })
        ctx.truthy(first.ok, "first submission returns uncertain state")
        ctx.eq(#first.value.uncertain, 1)
        ctx.eq(first.value.attempt.state, "uncertain")
        local uncertain_id = first.value.uncertain[1].operation_id

        local blocked = choose(ctx, publish.submit, {
          session_id = document.id,
          storage_root = root,
          plan = preview.value.plan,
          selection = selection_for(preview.value.plan, function(operation)
            return operation.payload.body == "lost first"
          end),
          context = context(),
          transport = transport,
          request_id = "blind-retry",
        })
        ctx.eq(blocked.error.code, "reconciliation_required")
        ctx.eq(#calls.writes, 1, "blind retry sends nothing")

        local claim = choose(ctx, publish.claim_operation, {
          session_id = document.id,
          storage_root = root,
          attempt_id = first.value.attempt.id,
          operation_id = uncertain_id,
        })
        ctx.eq(claim.value.value.send, false)
        ctx.eq(claim.value.value.reconciliation_required, true)

        local recovered = choose(ctx, publication.reconcile, {
          session_id = document.id,
          storage_root = root,
          attempt_id = first.value.attempt.id,
          operation_id = uncertain_id,
          match = {
            unambiguous = true,
            node_id = accepted.node,
            remote_id = tostring(accepted.id),
            evidence = "matching review comment body",
          },
        })
        ctx.truthy(recovered.ok, "reconcile: " .. vim.inspect(recovered.error))
        ctx.eq(recovered.value.reconciled, true)
        local after = reload(document, root)
        ctx.eq(comment_in(after, "lost first").visibility, "remote")
        ctx.eq(comment_in(after, "lost first").remote.node_id, accepted.node)

        local second_preview = choose(ctx, publish.preview, {
          session_id = document.id,
          storage_root = root,
          context = context(),
        })
        ctx.eq(#second_preview.value.plan.operations, 1, "only the remaining local draft is a candidate")
        local second = choose(ctx, publish.submit, {
          session_id = document.id,
          storage_root = root,
          plan = second_preview.value.plan,
          selection = selection_for(second_preview.value.plan),
          context = context(),
          transport = transport,
          request_id = "lost-second-submit",
        })
        ctx.truthy(second.ok, "second submission: " .. vim.inspect(second.error))
        ctx.eq(#calls.writes, 2, "reconciled feedback is not recreated")
        ctx.eq(#calls.writes[2].body.comments, 1)
        ctx.eq(calls.writes[2].body.comments[1].body, "lost second")
        local final = reload(document, root)
        ctx.eq(comment_in(final, "lost first").visibility, "remote")
        ctx.eq(comment_in(final, "lost second").visibility, "remote")
      end)
    end,
  },

  {
    name = "immediate mixed publication spans inline, file, summary, reply, edit, resolution, and a new round",
    tags = { "EFW-033", "M5" },
    run = function(ctx)
      with_cleanup(function(defer)
        local repo, _, document, root, revision = setup(ctx, "efw033-mixed")
        defer(repo.cleanup)
        defer(function()
          lifecycle.disable()
        end)
        local inline = add_thread(ctx, document, root, "mixed-inline",
          anchor_for(repo, revision.id, "a.txt", 2, 2), "mixed inline")
        local file_thread = add_thread(ctx, document, root, "mixed-file",
          file_anchor(repo, revision.id, "a.txt"), "mixed file")
        local offdiff = add_thread(ctx, document, root, "mixed-offdiff",
          anchor_for(repo, revision.id, "b.txt", 1, 1), "mixed summary")
        local unselected = add_thread(ctx, document, root, "mixed-unselected",
          anchor_for(repo, revision.id, "a.txt", 4, 4), "never publish")
        local reply_root = add_thread(ctx, document, root, "mixed-reply",
          anchor_for(repo, revision.id, "a.txt", 1, 1), "reply root")
        local edit_thread = add_thread(ctx, document, root, "mixed-edit",
          anchor_for(repo, revision.id, "a.txt", 3, 3), "old edited body")
        local resolve_thread = add_thread(ctx, document, root, "mixed-resolve",
          anchor_for(repo, revision.id, "a.txt", 1, 1), "resolve root")
        mutate(ctx, document, root, function(value)
          remote_root_comment(value, reply_root.id, {
            thread_node_id = "PRRT_reply", node_id = "PRRC_reply_root", rest_id = "900", body = "reply root",
          })
          remote_root_comment(value, edit_thread.id, {
            thread_node_id = "PRRT_edit", node_id = "PRRC_edit", rest_id = "901",
            author = "me", body = "old edited body", local_body = "edited body",
          })
          remote_root_comment(value, resolve_thread.id, {
            thread_node_id = "PRRT_resolve", node_id = "PRRC_resolve", rest_id = "902",
            body = "resolve root", last_resolved = false, resolution = "resolved",
          })
        end)
        local reply = choose(ctx, api.reply, request(document, root, "mixed-reply-local", {
          thread_id = reply_root.id,
          body = "mixed reply",
        }))
        ctx.truthy(reply.ok, "local reply")

        local preview = choose(ctx, publish.preview, {
          session_id = document.id,
          storage_root = root,
          context = context(),
        })
        local plan = preview.value.summary_plan
        local operations = plan.operations
        local selected = selection_for(plan, function(operation)
          return operation.payload.body ~= "never publish"
        end)
        ctx.eq(#selected.keys, #operations - 1, "unselected draft excluded from selection")
        local kinds = {}
        for _, operation in ipairs(operations) do
          kinds[operation.kind] = (kinds[operation.kind] or 0) + 1
        end
        ctx.eq(kinds.inline_comment, 2, "two inline comments (inline plus reply root)")
        ctx.eq(kinds.file_comment, 1)
        ctx.eq(kinds.summary, 1)
        ctx.eq(kinds.reply, 1)
        ctx.eq(kinds.edit_comment, 1)
        ctx.eq(kinds.resolve_thread, 1)

        local transport, calls = fake_transport(function(kind, method, path, body, query)
          if kind == "graphql" then
            return contracts.ok({
              data = { resolveReviewThread = { thread = { id = "PRRT_resolve", isResolved = true } } },
            })
          end
          if method == "POST" and path == "/repos/base/repo/pulls/1/reviews" then
            if body.comments ~= nil then
              local comments = {}
              for index, comment in ipairs(body.comments) do
                comments[#comments + 1] = {
                  id = 7000 + index,
                  node_id = "PRRC_" .. index,
                  path = comment.path,
                  body = comment.body,
                  html_url = "url",
                }
              end
              return contracts.ok({
                data = { id = 700, node_id = "PRR_mixed", state = "COMMENTED", comments = comments },
              })
            end
            return contracts.ok({ data = { id = 701, node_id = "PRR_summary", state = "COMMENTED" } })
          elseif method == "POST" and path == "/repos/base/repo/pulls/1/comments" then
            return contracts.ok({ data = { id = 710, node_id = "PRRC_file", html_url = "url" } })
          elseif method == "POST" and path == "/repos/base/repo/pulls/1/comments/900/replies" then
            return contracts.ok({ data = { id = 720, node_id = "PRRC_reply", html_url = "url" } })
          elseif method == "PATCH" and path == "/repos/base/repo/pulls/comments/901" then
            return contracts.ok({ data = { id = 901, node_id = "PRRC_edit", html_url = "url" } })
          end
          return contracts.err("invalid_request", "unexpected mixed write " .. tostring(path))
        end)

        local submitted = choose(ctx, publish.submit, {
          session_id = document.id,
          storage_root = root,
          plan = plan,
          selection = selected,
          context = context(),
          transport = transport,
          request_id = "mixed",
        })
        ctx.truthy(submitted.ok, "mixed submit: " .. vim.inspect(submitted.error))
        ctx.eq(#submitted.value.failed, 0)
        ctx.eq(#submitted.value.uncertain, 0)
        ctx.eq(submitted.value.attempt.state, "acknowledged")
        local latest = reload(document, root)
        ctx.eq(comment_in(latest, "mixed inline").visibility, "remote")
        ctx.eq(comment_in(latest, "mixed file").visibility, "remote")
        ctx.eq(comment_in(latest, "mixed summary").visibility, "remote")
        ctx.eq(comment_in(latest, "mixed reply").visibility, "remote")
        ctx.eq(comment_in(latest, "edited body").remote.last_observed_body, "edited body")
        ctx.eq(comment_in(latest, "never publish").visibility, "local")
        local _, resolved = comment_in(latest, "resolve root")
        ctx.eq(resolved.remote.last_observed_resolution, true)
        local paths = {}
        for _, call in ipairs(calls.writes) do
          paths[#paths + 1] = call.path
        end
        ctx.truthy(vim.tbl_contains(paths, "/repos/base/repo/pulls/1/comments"))
        ctx.truthy(vim.tbl_contains(paths, "/repos/base/repo/pulls/1/comments/900/replies"))
        ctx.truthy(vim.tbl_contains(paths, "/repos/base/repo/pulls/comments/901"))
        ctx.eq(#calls.graphql, 1)

        add_thread(ctx, document, root, "mixed-round-two",
          anchor_for(repo, revision.id, "a.txt", 1, 1), "new round inline")
        local round_two = choose(ctx, publish.preview, {
          session_id = document.id,
          storage_root = root,
          context = context(),
        })
        ctx.eq(#round_two.value.plan.operations, 2, "new draft and still-unselected draft remain")
        local round_selected = selection_for(round_two.value.plan, function(operation)
          return operation.payload.body == "new round inline"
        end)
        local before = #calls.writes
        local second_round = choose(ctx, publish.submit, {
          session_id = document.id,
          storage_root = root,
          plan = round_two.value.plan,
          selection = round_selected,
          context = context(),
          transport = transport,
          request_id = "round-two",
        })
        ctx.truthy(second_round.ok, "second round: " .. vim.inspect(second_round.error))
        ctx.eq(#calls.writes, before + 1, "one new review batch")
        ctx.eq(#calls.writes[#calls.writes].body.comments, 1)
        ctx.eq(calls.writes[#calls.writes].body.comments[1].body, "new round inline")
        ctx.eq(comment_in(reload(document, root), "never publish").visibility, "local")
        ctx.eq(#reload(document, root).publication_attempts, 2)
        local _ = { inline, file_thread, offdiff, unselected, edit_thread, resolve_thread }
      end)
    end,
  },

  {
    name = "pending submission resolves the current session, keeps dirty files untouched, and exposes reconcile flags",
    tags = { "EFW-033", "M5" },
    run = function(ctx)
      with_cleanup(function(defer)
        local repo, _, document, root, revision = setup(ctx, "efw033-pending")
        defer(repo.cleanup)
        defer(function()
          lifecycle.disable()
        end)
        repo.write("dirty.txt", { "uncommitted user work" })
        local head_before = repo.git({ "rev-parse", "HEAD" }).stdout
        add_thread(ctx, document, root, "pending-inline",
          anchor_for(repo, revision.id, "a.txt", 2, 2), "pending gate inline")
        local pending_root = add_thread(ctx, document, root, "pending-reply",
          anchor_for(repo, revision.id, "a.txt", 1, 1), "pending reply root")
        mutate(ctx, document, root, function(value)
          remote_root_comment(value, pending_root.id, {
            thread_node_id = "PRRT_pending_reply", node_id = "PRRC_pending_root", rest_id = "990",
            body = "pending reply root",
          })
        end)
        local reply = choose(ctx, api.reply, request(document, root, "pending-local-reply", {
          thread_id = pending_root.id,
          body = "pending gate reply",
        }))
        ctx.truthy(reply.ok)
        local preview = choose(ctx, publish.preview, {
          session_id = document.id,
          storage_root = root,
          context = context(),
        })
        local transport, calls = fake_transport(function(kind, method, path, body)
          if kind == "read" then
            return contracts.ok({ data = {} })
          elseif path == "/repos/base/repo/pulls/1/reviews" then
            return contracts.ok({
              data = {
                id = 9900,
                node_id = "PRR_pending_gate",
                state = "PENDING",
                comments = {
                  { id = 9910, node_id = "PRRC_pending_gate", path = "a.txt", body = "pending gate inline" },
                },
              },
            })
          elseif path == "/repos/base/repo/pulls/1/reviews/9900/events" then
            return contracts.ok({ data = { id = 9900, state = "COMMENTED" } })
          elseif path == "/repos/base/repo/pulls/1/comments/990/replies" then
            return contracts.ok({ data = { id = 9920, node_id = "PRRC_pending_reply" } })
          end
          return contracts.err("invalid_request", "unexpected pending gate write " .. tostring(path))
        end)
        local created = choose(ctx, publish.create_pending, {
          session_id = document.id,
          storage_root = root,
          plan = preview.value.plan,
          selection = selection_for(preview.value.plan),
          context = context(),
          transport = transport,
          request_id = "pending-gate-create",
        })
        ctx.truthy(created.ok, "pending gate create: " .. vim.inspect(created.error))

        local submitted = choose(ctx, publication.submit_pending, {
          cwd = repo.dir,
          attempt_id = created.value.attempt.id,
          context = context(),
          transport = transport,
          request_id = "pending-gate-submit",
        })
        ctx.truthy(submitted.ok, "pending gate submit without --session: " .. vim.inspect(submitted.error))
        ctx.eq(submitted.value.attempt.submitted, true)
        ctx.eq(comment_in(reload(document, root), "pending gate inline").visibility, "remote")
        ctx.eq(comment_in(reload(document, root), "pending gate reply").visibility, "remote")
        ctx.eq(table.concat(vim.fn.readfile(repo.path("dirty.txt")), "\n"), "uncommitted user work")
        ctx.eq(repo.git({ "rev-parse", "HEAD" }).stdout, head_before, "no commit created")
        local status = repo.git({ "status", "--porcelain" }).stdout
        ctx.match(status, "dirty%.txt")
        ctx.eq(#calls.writes, 3, "pending batch + submit event + dependent reply")

        local parsed = commands.parse(
          "publish --pending --dry-run --submit p_1 --reconcile p_2 --operation o_1 --node-id PRRC_1 --evidence match"
        )
        ctx.truthy(parsed.ok, "command parser accepts publication gate flags")
        ctx.eq(parsed.value.flags.pending, true)
        ctx.eq(parsed.value.flags["dry-run"], true)
        ctx.eq(parsed.value.flags.submit, "p_1")
        ctx.eq(parsed.value.flags.reconcile, "p_2")
        ctx.eq(parsed.value.flags.operation, "o_1")
        ctx.eq(parsed.value.flags["node-id"], "PRRC_1")
        ctx.eq(parsed.value.flags.evidence, "match")
        ctx.truthy(vim.tbl_contains(commands.actions(), "publish"))
      end)
    end,
  },
}
