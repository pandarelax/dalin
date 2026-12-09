-- EFW-028 coverage: immutable publication plans, actual-diff eligibility,
-- off-diff summaries, suggestions, remote operation identities, and head races.

local api = require("review.api")
local contracts = require("review.contracts")
local git = require("review.git")
local publish = require("review.publish")
local schema = require("review.schema")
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

local function call(ctx, fn, request)
  return ctx.await(function(done)
    return fn(request, done)
  end, 20000)
end

local function request(document, root, request_id, extra)
  local value = {
    session = document.id,
    storage_root = root,
    actor = { name = "me", kind = "human" },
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
    name = "PR plan",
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
  return repo, stored.value.document, root, revision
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
      can_file_comments = opts.can_file_comments ~= false,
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

local function anchor_for(repo, revision_id, path, start_line, end_line, opts)
  opts = opts or {}
  local lines = vim.fn.readfile(repo.path(path))
  local file = snapshot.read_file(repo.path(path), { source = "worktree", path = path }).value
  local availability = opts.availability or "saved"
  local scope = start_line == nil and "file" or "line"
  local original = {
    revision_id = revision_id,
    path = path,
    source = opts.source or "worktree",
    snapshot_id = file.id,
    start_line = start_line,
    end_line = end_line,
    context_before = {},
    context_after = {},
    availability = availability,
  }
  local current = {
    revision_id = revision_id,
    path = path,
    snapshot_id = file.id,
    state = opts.state or "exact",
    start_line = start_line,
    end_line = end_line,
    availability = availability,
  }
  if scope ~= "file" then
    original.selected_lines = {}
    for line = start_line, end_line do
      original.selected_lines[#original.selected_lines + 1] = lines[line]
    end
  end
  return { scope = scope, side = opts.side or "content", original = original, current = current }
end

local function add_thread(ctx, document, root, id, anchor, extra)
  local value = {
    anchor = anchor,
    body = "feedback " .. id,
    type = "issue",
  }
  for key, item in pairs(extra or {}) do
    value[key] = item
  end
  local result = call(ctx, api.add_thread, request(document, root, id, value))
  assert(result.ok, vim.inspect(result.error))
  return result.value.entry
end

return {
  {
    name = "plans classify inline, file, off-diff summary, suggestions, and remote operations without mutations",
    tags = { "EFW-028", "M5" },
    run = function(ctx)
      with_cleanup(function(defer)
        local repo, document, root, revision = setup(ctx, "efw028-plan")
        defer(repo.cleanup)
        repo.write("a.txt", { "dirty one", "two", "three", "four" })

        local inline = add_thread(ctx, document, root, "inline",
          anchor_for(repo, revision.id, "a.txt", 3, 3), { body = "inline note" })
        local old = add_thread(ctx, document, root, "old",
          anchor_for(repo, revision.id, "a.txt", 2, 2, { side = "old" }), { body = "old side" })
        local file_thread = add_thread(ctx, document, root, "file",
          anchor_for(repo, revision.id, "a.txt", nil, nil), { body = "file note" })
        local offdiff = add_thread(ctx, document, root, "offdiff",
          anchor_for(repo, revision.id, "b.txt", 1, 1), { body = "offdiff note" })
        local buffer = add_thread(ctx, document, root, "buffer",
          anchor_for(repo, revision.id, "a.txt", 1, 1, { availability = "buffer_only", source = "buffer" }),
          { body = "buffer note" })
        local suggestion_thread = add_thread(ctx, document, root, "suggestion",
          anchor_for(repo, revision.id, "a.txt", 3, 3), {
            body = "suggestion",
            suggestion = {
              original_snapshot_id = snapshot.read_file(repo.path("a.txt"), { source = "worktree", path = "a.txt" }).value.id,
              start_line = 3,
              end_line = 3,
              original_lines = { "three" },
              original_hash = "sha256:three",
              replacement_lines = { "three improved" },
            },
          })
        local old_suggestion = add_thread(ctx, document, root, "old-suggestion",
          anchor_for(repo, revision.id, "a.txt", 2, 2, { side = "old" }), {
            body = "old suggestion",
            suggestion = {
              original_snapshot_id = "sha256:" .. string.rep("a", 64),
              start_line = 2,
              end_line = 2,
              original_lines = { "two" },
              original_hash = "sha256:two",
              replacement_lines = { "two new" },
            },
          })

        local remote = add_thread(ctx, document, root, "remote",
          anchor_for(repo, revision.id, "a.txt", 4, 4), {
            body = "remote reply",
            remote = {
              thread_node_id = "PRRT_thread_1",
              last_observed_resolution = false,
              resolved = false,
            },
          })
        local remote_edit = add_thread(ctx, document, root, "remote-edit",
          anchor_for(repo, revision.id, "a.txt", 2, 2), {
            body = "remote edit",
            remote = {
              thread_node_id = "PRRT_thread_2",
              last_observed_resolution = false,
              resolved = false,
            },
          })

        local prepared = ctx.await(function(done)
          return store.transaction({
            storage_root = root,
            session_id = document.id,
            mutate = function(value)
              for _, thread in ipairs(value.threads) do
                if thread.id == remote.id then
                  thread.resolution = "resolved"
                elseif thread.id == remote_edit.id then
                  thread.comments[1].remote = {
                    node_id = "PRRC_comment_1",
                    rest_id = "98765432109876543210",
                    author = "other",
                    last_observed_body = "old remote body",
                    body = "old remote body",
                    thread_node_id = "PRRT_thread_2",
                  }
                  thread.comments[1].body = "locally edited"
                  thread.remote = thread.remote or {}
                  thread.remote.thread_node_id = "PRRT_thread_2"
                end
              end
              return contracts.ok({ document = value })
            end,
          }, done)
        end, 20000)
        ctx.truthy(prepared.ok, "prepare remote threads")

        local selected = {
          inline.id, old.id, file_thread.id, offdiff.id, buffer.id,
          suggestion_thread.id, old_suggestion.id, remote.id, remote_edit.id,
        }
        local planned = publish.build_plan({
          session_id = document.id,
          storage_root = root,
          context = context(),
          selected_thread_ids = selected,
        })
        ctx.truthy(planned.ok, "plan: " .. vim.inspect(planned.error))
        local plan = planned.value
        ctx.eq(plan.schema, "efiew.publication-plan/1")
        ctx.eq(plan.destination.account, "me")
        ctx.eq(plan.revision.head_oid, "head")
        ctx.eq(plan.selects_all_by_default, false)

        local kinds = {}
        for _, op in ipairs(plan.operations) do
          kinds[#kinds + 1] = op.kind
        end
        table.sort(kinds)
        local function count(kind)
          local total = 0
          for _, item in ipairs(kinds) do
            if item == kind then
              total = total + 1
            end
          end
          return total
        end
        ctx.eq(count("inline_comment"), 3, "content, old-side, and suggestion inline")
        ctx.eq(count("file_comment"), 1)
        ctx.eq(count("reply"), 1)
        ctx.eq(count("resolve_thread"), 1)
        ctx.eq(count("summary"), 0, "offdiff blocked without summary")
        local reasons = {}
        for _, item in ipairs(plan.blocked) do
          reasons[#reasons + 1] = item.reason
        end
        ctx.truthy(vim.tbl_contains(reasons, "off_diff"))
        ctx.truthy(vim.tbl_contains(reasons, "buffer_only"))
        ctx.truthy(vim.tbl_contains(reasons, "old_side_suggestion"))
        ctx.truthy(vim.tbl_contains(reasons, "not_author"))

        local inline_op = nil
        for _, op in ipairs(plan.operations) do
          if op.kind == "inline_comment" and op.payload.body:find("inline note", 1, true) then
            inline_op = op
          end
        end
        ctx.eq(inline_op.payload.side, "RIGHT")
        ctx.eq(inline_op.payload.line, 3)
        ctx.eq(inline_op.payload.commit_id, "head")
        ctx.match(inline_op.payload_hash, "^sha256:")

        local suggestion_op = nil
        for _, op in ipairs(plan.operations) do
          if op.kind == "inline_comment" and op.payload.body:find("three improved", 1, true) then
            suggestion_op = op
          end
        end
        ctx.truthy(suggestion_op, "suggestion operation")
        ctx.match(suggestion_op.payload.body, "```suggestion")

        local summary_plan = publish.build_plan({
          session_id = document.id,
          storage_root = root,
          context = context(),
          selected_thread_ids = { offdiff.id, buffer.id },
          include_summary = true,
        })
        ctx.eq(#summary_plan.value.summary, 2)
        ctx.eq(#summary_plan.value.operations, 2)
        for _, op in ipairs(summary_plan.value.operations) do
          ctx.eq(op.kind, "summary")
        end

        local none = publish.build_plan({ session_id = document.id, storage_root = root, context = context() })
        ctx.eq(#none.value.operations, 0, "no drafts selected by default")
        ctx.eq(#none.value.blocked, 0)

        local stale = publish.validate_plan(plan, context({ head_oid = "moved" }))
        ctx.eq(stale.error.code, "plan_stale")
        ctx.eq(publish.validate_plan(plan, context()).ok, true)
        local _ = old_suggestion
      end)
    end,
  },
}
