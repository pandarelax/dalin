-- EFW-031 coverage: explicit publication selection/preview, summary fallback,
-- dry-run privacy, changed payload/head/base invalidation, partial success,
-- ambiguous bindings, cancellation, and disable behavior.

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
    name = "Publication",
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

local function selection_for(plan, predicate, opts)
  opts = opts or {}
  local keys = {}
  for _, operation in ipairs(plan.operations or {}) do
    if predicate == nil or predicate(operation) then
      keys[#keys + 1] = publish.operation_key(operation)
    end
  end
  return {
    keys = keys,
    include_summary = opts.include_summary == true,
  }
end

local function fake_transport(handler)
  local calls = { reads = {}, writes = {}, graphql = {} }
  local transport = {}
  function transport.rest_get(path, opts, callback)
    calls.reads[#calls.reads + 1] = { path = path, opts = opts }
    callback(handler("read", path, opts))
    return { cancel = function() return true end }
  end
  function transport.rest_write(method, path, body, opts, callback)
    calls.writes[#calls.writes + 1] = { method = method, path = path, body = body, opts = opts }
    callback(handler("write", method, path, body))
    return { cancel = function() return true end }
  end
  function transport.graphql(query, variables, opts, callback)
    calls.graphql[#calls.graphql + 1] = { query = query, variables = variables, opts = opts }
    callback(handler("graphql", query, variables))
    return { cancel = function() return true end }
  end
  return transport, calls
end

local function submit(ctx, opts)
  return ctx.await(function(done)
    return publish.submit(opts, done)
  end, 30000)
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
    name = "preview selects nothing; an explicit subset sends only chosen feedback",
    tags = { "EFW-031", "M5" },
    run = function(ctx)
      with_cleanup(function(defer)
        local repo, _, document, root, revision = setup(ctx, "efw031-subset")
        defer(repo.cleanup)
        defer(function()
          lifecycle.disable()
        end)
        add_thread(ctx, document, root, "first", anchor_for(repo, revision.id, "a.txt", 2, 2), "first feedback")
        add_thread(ctx, document, root, "second", anchor_for(repo, revision.id, "a.txt", 3, 3), "second feedback")
        add_thread(ctx, document, root, "offdiff", anchor_for(repo, revision.id, "b.txt", 1, 1), "offdiff feedback")

        local preview = choose(ctx, publish.preview, {
          session_id = document.id,
          storage_root = root,
          context = context(),
        })
        ctx.truthy(preview.ok, "preview: " .. vim.inspect(preview.error))
        ctx.eq(#preview.value.plan.operations, 2, "two inline candidates")
        ctx.eq(#preview.value.plan.blocked, 1, "one off-diff candidate")

        local opened = publication_ui.open(preview.value.plan, {
          summary_plan = preview.value.summary_plan,
        })
        ctx.truthy(opened.ok, "publication buffer")
        defer(function()
          if vim.api.nvim_buf_is_valid(opened.value.bufnr) then
            publication_ui.close(opened.value.bufnr)
          end
        end)
        local lines = vim.api.nvim_buf_get_lines(opened.value.bufnr, 0, -1, false)
        local text = table.concat(lines, "\n")
        ctx.match(text, "github.com base/repo#1")
        ctx.match(text, "account: me")
        ctx.match(text, "head: head")
        ctx.match(text, "event: COMMENT")
        ctx.match(text, "%[ %] inline_comment")
        ctx.eq(#publication_ui.selection(opened.value.bufnr).value.keys, 0, "nothing preselected")

        local selection = selection_for(preview.value.plan, function(operation)
          return operation.payload.body == "first feedback"
        end)
        ctx.eq(#selection.keys, 1)
        publication_ui.select(opened.value.bufnr, selection.keys)
        ctx.eq(#publication_ui.selection(opened.value.bufnr).value.keys, 1)

        local transport, calls = fake_transport(function(kind)
          if kind == "write" then
            return contracts.ok({
              data = {
                id = 111,
                node_id = "PRR_review_1",
                state = "COMMENTED",
                comments = {
                  { id = 1001, node_id = "PRRC_first", path = "a.txt", body = "first feedback", html_url = "url" },
                },
              },
            })
          end
          return contracts.ok({ data = {} })
        end)

        local submitted = submit(ctx, {
          session_id = document.id,
          storage_root = root,
          plan = preview.value.plan,
          selection = selection,
          context = context(),
          transport = transport,
          request_id = "subset",
        })
        ctx.truthy(submitted.ok, "submit: " .. vim.inspect(submitted.error))
        ctx.eq(#calls.writes, 1, "one batch write")
        ctx.eq(calls.writes[1].path, "/repos/base/repo/pulls/1/reviews")
        ctx.eq(#calls.writes[1].body.comments, 1, "only selected comment sent")
        ctx.eq(calls.writes[1].body.comments[1].body, "first feedback")
        ctx.eq(#submitted.value.uncertain, 0)
        ctx.eq(submitted.value.attempt.state, "acknowledged")

        local latest = reload(document, root)
        local first, first_thread = comment_in(latest, "first feedback")
        local second, second_thread = comment_in(latest, "second feedback")
        local offdiff, offdiff_thread = comment_in(latest, "offdiff feedback")
        ctx.eq(first.visibility, "remote", "acknowledged feedback becomes remote")
        ctx.eq(first.remote.node_id, "PRRC_first")
        ctx.eq(first_thread.resolution, "open", "acknowledgement does not resolve")
        ctx.eq(second.visibility, "local", "unselected feedback stays private")
        ctx.eq(offdiff.visibility, "local", "off-diff feedback stays private")
        ctx.eq(second_thread.resolution, "open")
        ctx.eq(offdiff_thread.resolution, "open")
        ctx.eq(publication_ui.is_publication(opened.value.bufnr), true)
      end)
    end,
  },

  {
    name = "dry-run reads provider data but sends zero mutations and export stays offline",
    tags = { "EFW-031", "M5" },
    run = function(ctx)
      with_cleanup(function(defer)
        local repo, _, document, root, revision = setup(ctx, "efw031-dry")
        defer(repo.cleanup)
        add_thread(ctx, document, root, "inline", anchor_for(repo, revision.id, "a.txt", 2, 2), "dry inline")

        local transport, calls = fake_transport(function(kind, path)
          if kind == "read" then
            if path:find("/files", 1, true) then
              return contracts.ok({
                data = {
                  { filename = "a.txt", status = "modified", patch = "@@ -1,3 +1,4 @@\n one\n two\n three\n+four" },
                },
              })
            elseif path == "/user" then
              return contracts.ok({ data = { login = "me" } })
            end
            return contracts.ok({
              data = {
                number = 1,
                head = { sha = "head" },
                base = { sha = "base" },
              },
            })
          end
          return contracts.err("invalid_request", "dry-run must not write")
        end)

        local dry = choose(ctx, publication.dry_run, {
          cwd = repo.dir,
          session_id = document.id,
          transport = transport,
        })
        ctx.truthy(dry.ok, "dry run: " .. vim.inspect(dry.error))
        ctx.eq(dry.value.dry_run, true)
        ctx.eq(dry.value.eligible, 1)
        ctx.eq(dry.value.blocked, 0)
        ctx.eq(#calls.writes, 0, "no writes during dry-run")

        local selection = selection_for(dry.value.plan)
        local submitted = submit(ctx, {
          session_id = document.id,
          storage_root = root,
          plan = dry.value.plan,
          selection = selection,
          context = context(),
          transport = transport,
          dry_run = true,
          request_id = "dry-submit",
        })
        ctx.truthy(submitted.ok, "dry submit")
        ctx.eq(submitted.value.dry_run, true)
        ctx.eq(#calls.writes, 0, "dry submit sends no mutation")
        ctx.eq(#reload(document, root).publication_attempts, 0, "dry-run creates no attempt")

        local exported = api.export({ session = document.id, storage_root = root })
        ctx.truthy(exported.ok, "offline export remains available")
        ctx.match(exported.value.json, "dry inline")
      end)
    end,
  },

  {
    name = "changed payload, head, or base invalidates the prepared plan before any write",
    tags = { "EFW-031", "M5" },
    run = function(ctx)
      with_cleanup(function(defer)
        local repo, _, document, root, revision = setup(ctx, "efw031-stale")
        defer(repo.cleanup)
        local entry = add_thread(ctx, document, root, "stale", anchor_for(repo, revision.id, "a.txt", 2, 2), "original body")
        local preview = choose(ctx, publish.preview, {
          session_id = document.id,
          storage_root = root,
          context = context(),
        })
        local plan = preview.value.plan
        local selection = selection_for(plan)
        ctx.eq(#selection.keys, 1)

        local edited = choose(ctx, api.edit_comment, request(document, root, "edit", {
          thread_id = entry.id,
          comment_id = entry.comments[1].id,
          body = "changed body",
        }))
        ctx.truthy(edited.ok, "edit local payload")

        local transport, calls = fake_transport(function()
          return contracts.ok({ data = { id = 1, node_id = "PRR", comments = {} } })
        end)
        local stale = submit(ctx, {
          session_id = document.id,
          storage_root = root,
          plan = plan,
          selection = selection,
          context = context(),
          transport = transport,
          request_id = "stale-payload",
        })
        ctx.eq(stale.error.code, "plan_stale")
        ctx.eq(stale.error.details.reason, "payload_changed")
        ctx.eq(#calls.writes, 0, "no write for changed payload")
        ctx.eq(#reload(document, root).publication_attempts, 0)

        local reproved = choose(ctx, publish.preview, {
          session_id = document.id,
          storage_root = root,
          context = context(),
        })
        local moved_head = submit(ctx, {
          session_id = document.id,
          storage_root = root,
          plan = reproved.value.plan,
          selection = selection_for(reproved.value.plan),
          context = context({ head_oid = "moved-head" }),
          transport = transport,
          request_id = "stale-head",
        })
        ctx.eq(moved_head.error.code, "plan_stale")
        ctx.eq(#calls.writes, 0, "no write for changed head")

        local moved_base = submit(ctx, {
          session_id = document.id,
          storage_root = root,
          plan = reproved.value.plan,
          selection = selection_for(reproved.value.plan),
          context = context({ base_oid = "moved-base" }),
          transport = transport,
          request_id = "stale-base",
        })
        ctx.eq(moved_base.error.code, "plan_stale")
        ctx.eq(#calls.writes, 0, "no write for changed base")

        local none = submit(ctx, {
          session_id = document.id,
          storage_root = root,
          plan = reproved.value.plan,
          selection = { keys = {} },
          context = context(),
          transport = transport,
          request_id = "no-selection",
        })
        ctx.eq(none.error.code, "selection_required")
        ctx.eq(#calls.writes, 0, "no default selection")
      end)
    end,
  },

  {
    name = "partial success and ambiguous response bindings leave uncertain feedback recoverable",
    tags = { "EFW-031", "M5" },
    run = function(ctx)
      with_cleanup(function(defer)
        local repo, _, document, root, revision = setup(ctx, "efw031-partial")
        defer(repo.cleanup)
        local first_entry = add_thread(ctx, document, root, "p1", anchor_for(repo, revision.id, "a.txt", 2, 2), "partial one")
        add_thread(ctx, document, root, "p2", anchor_for(repo, revision.id, "a.txt", 3, 3), "partial two")
        local preview = choose(ctx, publish.preview, {
          session_id = document.id,
          storage_root = root,
          context = context(),
        })
        local selection = selection_for(preview.value.plan)
        ctx.eq(#selection.keys, 2)

        local transport, calls = fake_transport(function(kind)
          if kind == "write" then
            return contracts.ok({
              data = {
                id = 300,
                node_id = "PRR_partial",
                state = "COMMENTED",
                comments = {
                  { id = 3001, node_id = "PRRC_partial_one", path = "a.txt", body = "partial one" },
                },
              },
            })
          end
          return contracts.ok({ data = {} })
        end)

        local submitted = submit(ctx, {
          session_id = document.id,
          storage_root = root,
          plan = preview.value.plan,
          selection = selection,
          context = context(),
          transport = transport,
          request_id = "partial",
        })
        ctx.truthy(submitted.ok, "partial submit: " .. vim.inspect(submitted.error))
        ctx.eq(#calls.writes, 1)
        ctx.eq(#submitted.value.acknowledged, 1)
        ctx.eq(#submitted.value.uncertain, 1)
        ctx.eq(submitted.value.attempt.state, "uncertain")
        local latest = reload(document, root)
        local first = comment_in(latest, "partial one")
        local second = comment_in(latest, "partial two")
        ctx.eq(first.visibility, "remote")
        ctx.eq(second.visibility, "local", "ambiguous response is not marked remote")
        local uncertain_op = submitted.value.uncertain[1].operation_id

        local reconciled = choose(ctx, publish.reconcile, {
          session_id = document.id,
          storage_root = root,
          attempt_id = submitted.value.attempt.id,
          operation_id = uncertain_op,
          match = {
            unambiguous = true,
            node_id = "PRRC_partial_two",
            remote_id = "3002",
            evidence = "remote lookup",
          },
        })
        ctx.truthy(reconciled.ok, "reconcile")
        local applied = choose(ctx, publish.apply_acknowledgements, {
          session_id = document.id,
          storage_root = root,
          attempt_id = submitted.value.attempt.id,
        })
        ctx.truthy(applied.ok, "apply reconciliation")
        local after = reload(document, root)
        ctx.eq(comment_in(after, "partial two").visibility, "remote")
        ctx.eq(comment_in(after, "partial one").remote.node_id, "PRRC_partial_one", "earlier success retained")
        ctx.eq(first_entry.comments[1].id ~= nil, true)
      end)
    end,
  },

  {
    name = "cancelled writes become uncertain, retain local drafts, and disable removes only owned preview",
    tags = { "EFW-031", "M5" },
    run = function(ctx)
      with_cleanup(function(defer)
        local repo, _, document, root, revision = setup(ctx, "efw031-cancel")
        defer(repo.cleanup)
        defer(function()
          lifecycle.disable()
        end)
        add_thread(ctx, document, root, "cancel", anchor_for(repo, revision.id, "a.txt", 2, 2), "keep me local")
        local preview = choose(ctx, publish.preview, {
          session_id = document.id,
          storage_root = root,
          context = context(),
        })
        local transport, calls = fake_transport(function(kind)
          if kind == "write" then
            return contracts.err("cancelled", "request was cancelled", {
              uncertain = true,
              in_flight = true,
            })
          end
          return contracts.ok({ data = {} })
        end)
        local submitted = submit(ctx, {
          session_id = document.id,
          storage_root = root,
          plan = preview.value.plan,
          selection = selection_for(preview.value.plan),
          context = context(),
          transport = transport,
          request_id = "cancel-submit",
        })
        ctx.truthy(submitted.ok, "submit completes with uncertainty")
        ctx.eq(#calls.writes, 1)
        ctx.eq(#submitted.value.uncertain, 1)
        ctx.eq(submitted.value.attempt.state, "uncertain")
        ctx.eq(comment_in(reload(document, root), "keep me local").visibility, "local")

        local opened = publication_ui.open(preview.value.plan, {
          summary_plan = preview.value.summary_plan,
        })
        ctx.truthy(opened.ok)
        ctx.eq(publication_ui.is_publication(opened.value.bufnr), true)
        local disabled = lifecycle.disable()
        ctx.truthy(disabled.ok)
        ctx.eq(publication_ui.is_publication(opened.value.bufnr), false, "owned preview closes")
        ctx.falsy(vim.api.nvim_buf_is_valid(opened.value.bufnr), "preview buffer removed")
        ctx.eq(comment_in(reload(document, root), "keep me local").visibility, "local", "draft survives disable")
        ctx.eq(#reload(document, root).publication_attempts, 1, "uncertain journal survives disable")
      end)
    end,
  },

  {
    name = "summary fallback is explicit and only selected summary feedback becomes visible",
    tags = { "EFW-031", "M5" },
    run = function(ctx)
      with_cleanup(function(defer)
        local repo, _, document, root, revision = setup(ctx, "efw031-summary")
        defer(repo.cleanup)
        defer(function()
          lifecycle.disable()
        end)
        add_thread(ctx, document, root, "summary", anchor_for(repo, revision.id, "b.txt", 1, 1), "outside diff summary")
        local preview = choose(ctx, publish.preview, {
          session_id = document.id,
          storage_root = root,
          context = context(),
        })
        ctx.eq(#preview.value.plan.operations, 0)
        ctx.eq(#preview.value.plan.blocked, 1)
        ctx.eq(preview.value.plan.blocked[1].reason, "off_diff")
        ctx.eq(#preview.value.summary_plan.operations, 1)
        ctx.eq(preview.value.summary_plan.operations[1].kind, "summary")

        local opened = publication_ui.open(preview.value.plan, {
          summary_plan = preview.value.summary_plan,
        })
        ctx.truthy(opened.ok)
        local enabled = publication_ui.set_include_summary(opened.value.bufnr, true)
        ctx.truthy(enabled.ok, "enable summary fallback")
        local summary_selection = selection_for(preview.value.summary_plan, nil, { include_summary = true })
        publication_ui.select(opened.value.bufnr, summary_selection.keys)
        local selection = publication_ui.selection(opened.value.bufnr).value
        ctx.eq(selection.include_summary, true)
        ctx.eq(#selection.keys, 1)
        local text = table.concat(vim.api.nvim_buf_get_lines(opened.value.bufnr, 0, -1, false), "\n")
        ctx.match(text, "summary fallback: enabled")
        ctx.match(text, "summary %(independent%) b%.txt:1")

        local transport, calls = fake_transport(function(kind)
          if kind == "write" then
            return contracts.ok({ data = { id = 700, node_id = "PRR_summary", state = "COMMENTED" } })
          end
          return contracts.ok({ data = {} })
        end)
        local submitted = submit(ctx, {
          session_id = document.id,
          storage_root = root,
          plan = preview.value.summary_plan,
          selection = summary_selection,
          context = context(),
          transport = transport,
          request_id = "summary-submit",
        })
        ctx.truthy(submitted.ok, "summary submit: " .. vim.inspect(submitted.error))
        ctx.eq(#calls.writes, 1)
        ctx.eq(calls.writes[1].path, "/repos/base/repo/pulls/1/reviews")
        ctx.match(calls.writes[1].body.body, "outside diff summary")
        ctx.eq(calls.writes[1].body.comments, nil, "summary is not an inline comment")
        ctx.eq(comment_in(reload(document, root), "outside diff summary").visibility, "remote")
        ctx.eq(submitted.value.attempt.state, "acknowledged")
      end)
    end,
  },
}
