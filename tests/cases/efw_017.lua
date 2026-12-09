-- EFW-017 coverage: idempotent remote merges, preserved local intent,
-- conflicts, tombstones, deletion only after complete observation, and
-- concurrent transaction safety.

local api = require("review.api")
local contracts = require("review.contracts")
local ids = require("review.id")
local merge = require("review.providers.github_merge")
local schema = require("review.schema")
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

local function comment(id, body, extra)
  local value = {
    remote_id = "comment_" .. id,
    rest_id = tostring(1000 + tonumber(id:match("%d+"))),
    body = body,
    author = { name = "reviewer", kind = "human" },
    created_at = "2026-12-09T10:00:00Z",
    updated_at = "2026-12-09T10:00:00Z",
    path = "a.txt",
    side = "new",
    line = 1,
    original_line = 1,
    original_commit_oid = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
    current_commit_oid = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb",
    availability = "snapshot_only",
  }
  for key, entry in pairs(extra or {}) do
    value[key] = entry
  end
  return value
end

local function thread(id, comments, extra)
  local value = {
    remote_id = "thread_" .. id,
    path = "a.txt",
    scope = "range",
    side = "new",
    start_line = 1,
    end_line = 1,
    original_start_line = 1,
    original_end_line = 1,
    resolved = false,
    outdated = false,
    original_availability = "snapshot_only",
    comments = comments,
    complete = true,
  }
  for key, entry in pairs(extra or {}) do
    value[key] = entry
  end
  return value
end

local function observation(threads, complete, activity)
  return {
    complete = complete ~= false,
    threads = threads,
    activity = activity or {
      { kind = "pr_metadata", title = "PR", state = "OPEN", head_oid = "head", base_oid = "base" },
    },
  }
end

local function create_pr_session(ctx, repo)
  local revision = schema.new_revision({
    content_source = "pr",
    source_head_oid = "head",
    base_ref = "base",
    base_oid = "base",
    head_oid = "head",
    policy = "merge-base",
    files = {},
  })
  ctx.truthy(revision.ok, "revision")
  local session = schema.new_session({
    name = "PR #1",
    source = {
      kind = "pr",
      content_source = "pr",
      provider = { hostname = "github.com", owner = "base", repo = "repo", number = 1 },
    },
    comparison = {
      content_source = "pr",
      base_ref = "base",
      base_oid = "base",
      head_oid = "head",
      policy = "merge-base",
    },
    revisions = { revision.value },
    current_revision_id = revision.value.id,
  })
  ctx.truthy(session.ok, "session: " .. vim.inspect(session.error))
  local repository = ctx.await(function(done)
    return require("review.git").discover({ cwd = repo.dir }, done)
  end, 15000).value
  local root = store.resolve_root({ repository = repository }).value
  local stored = ctx.await(function(done)
    return store.transaction({
      storage_root = root,
      session_id = session.value.id,
      initial_document = session.value,
      mutate = function(document)
        return contracts.ok({ document = document })
      end,
    }, done)
  end, 15000)
  ctx.truthy(stored.ok, "store session")
  return stored.value.document, root, repository
end

local function merge_observation(ctx, document, root, obs, extra)
  local request = {
    storage_root = root,
    session_id = document.id,
    request_id = (extra and extra.request_id) or ids.new("o"),
    observation = obs,
  }
  return ctx.await(function(done)
    return merge.merge(request, done)
  end, 20000)
end

local function reload(root, document)
  return store.read_session({ storage_root = root, session_id = document.id }).value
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

local function thread_by_remote(document, remote_id)
  for _, thread in ipairs(document.threads) do
    if thread.remote and thread.remote.thread_node_id == remote_id then
      return thread
    end
  end
  return nil
end

return {
  {
    name = "repeated identical import is idempotent and creates no duplicates",
    tags = { "EFW-017", "M2" },
    run = function(ctx)
      with_cleanup(function(defer)
        local repo = repo_fixture.init("efw017-idempotent")
        defer(repo.cleanup)
        local document, root = create_pr_session(ctx, repo)
        local obs = observation({
          thread("one", { comment("1", "remote one"), comment("2", "remote two") }),
          thread("two", { comment("3", "remote three") }, { resolved = true }),
        }, true, {
          { kind = "pr_metadata", title = "PR", state = "OPEN", head_oid = "head", base_oid = "base" },
          { kind = "review", remote_id = "review_1", state = "APPROVED", body = "ok", author = { name = "senior", kind = "human" } },
        })

        local first = merge_observation(ctx, document, root, obs)
        ctx.truthy(first.ok, "first merge: " .. vim.inspect(first.error))
        ctx.eq(first.value.counts.created, 2)
        local first_session = reload(root, document)
        ctx.eq(#first_session.threads, 2)
        local remote_one = thread_by_remote(first_session, "thread_one")
        ctx.eq(#remote_one.comments, 2)
        ctx.eq(remote_one.comments[1].visibility, "remote")
        ctx.eq(remote_one.comments[1].remote.node_id, "comment_1")
        ctx.eq(#first_session.remote_activity, 2)

        local second = merge_observation(ctx, document, root, obs)
        ctx.truthy(second.ok, "second merge")
        ctx.eq(second.value.counts.created, 0)
        local second_session = reload(root, document)
        ctx.eq(#second_session.threads, 2)
        ctx.eq(#thread_by_remote(second_session, "thread_one").comments, 2)
        ctx.eq(#second_session.remote_activity, 2, "activity deduplicated")
        ctx.eq(thread_by_remote(second_session, "thread_two").resolution, "resolved")
        ctx.eq(second_session.source.kind, "pr", "source unchanged")
      end)
    end,
  },

  {
    name = "local replies, edits, resolution overrides, and tombstones survive merges",
    tags = { "EFW-017", "M2" },
    run = function(ctx)
      with_cleanup(function(defer)
        local repo = repo_fixture.init("efw017-local")
        defer(repo.cleanup)
        local document, root = create_pr_session(ctx, repo)
        local initial = merge_observation(ctx, document, root, observation({
          thread("one", { comment("1", "remote v1") }),
        }, true))
        ctx.truthy(initial.ok, "seed import")
        local seeded = reload(root, document)
        local existing_thread = thread_by_remote(seeded, "thread_one")
        local remote_comment = existing_thread.comments[1]

        local reply = call(ctx, api.reply, request(seeded, root, "local-reply", {
          thread_id = existing_thread.id,
          body = "local reply",
        }))
        ctx.truthy(reply.ok, "local reply")

        local edited = call(ctx, api.edit_comment, request(seeded, root, "local-edit", {
          comment_id = remote_comment.id,
          body = "local edit",
        }))
        ctx.truthy(edited.ok, "local edit")

        local resolved = call(ctx, api.resolve, request(seeded, root, "local-resolve", {
          thread_id = existing_thread.id,
        }))
        ctx.truthy(resolved.ok, "local resolve")

        local update = merge_observation(ctx, document, root, observation({
          thread("one", { comment("1", "remote v2") }, { resolved = false, outdated = true }),
        }, true))
        ctx.truthy(update.ok, "merge update")
        local merged = reload(root, document)
        local merged_thread = thread_by_remote(merged, "thread_one")
        ctx.eq(merged_thread.resolution, "resolved", "local resolution override kept")
        ctx.eq(merged_thread.remote.pending_resolution, "resolved")
        ctx.eq(merged_thread.anchor.current.state, "outdated", "remote uncertainty exposed")
        local merged_comment = merged_thread.comments[1]
        ctx.eq(merged_comment.body, "local edit", "local edit preserved")
        ctx.truthy(merged_comment.remote.conflict, "conflict visible")
        ctx.eq(merged_comment.remote.conflict.remote_body, "remote v2")
        local local_reply = nil
        for _, candidate in ipairs(merged_thread.comments) do
          if candidate.body == "local reply" then
            local_reply = candidate
          end
        end
        ctx.truthy(local_reply, "local reply preserved")
        ctx.eq(local_reply.visibility, "local")
        ctx.eq(local_reply.remote, nil)

        local deleted = call(ctx, api.delete, request(merged, root, "local-delete", {
          id = merged_thread.id,
        }))
        ctx.truthy(deleted.ok, "local tombstone")
        merge_observation(ctx, document, root, observation({
          thread("one", { comment("1", "remote v3") }),
        }, true))
        local after_delete = reload(root, document)
        ctx.truthy(thread_by_remote(after_delete, "thread_one").deleted_at, "tombstone survives import")
      end)
    end,
  },

  {
    name = "deletion is marked only after complete observation, including remote threads and comments",
    tags = { "EFW-017", "M2" },
    run = function(ctx)
      with_cleanup(function(defer)
        local repo = repo_fixture.init("efw017-delete")
        defer(repo.cleanup)
        local document, root = create_pr_session(ctx, repo)
        merge_observation(ctx, document, root, observation({
          thread("one", { comment("1", "one"), comment("2", "two") }),
          thread("two", { comment("3", "three") }),
        }, true))

        local incomplete = merge_observation(ctx, document, root, observation({
          thread("one", { comment("1", "one") }, { complete = false }),
          thread("two", { comment("3", "three") }),
        }, false))
        ctx.truthy(incomplete.ok, "incomplete import")
        local partial = reload(root, document)
        ctx.falsy(thread_by_remote(partial, "thread_one").comments[2].remote.deleted_remotely)
        ctx.falsy(thread_by_remote(partial, "thread_two").remote.deleted_remotely)

        local complete = merge_observation(ctx, document, root, observation({
          thread("one", { comment("1", "one") }),
        }, true))
        ctx.truthy(complete.ok, "complete import")
        local complete_session = reload(root, document)
        local thread_one = thread_by_remote(complete_session, "thread_one")
        ctx.eq(thread_one.comments[2].remote.deleted_remotely, true, "unseen comment marked")
        ctx.truthy(thread_one.comments[2].body, "comment history retained")
        local thread_two = thread_by_remote(complete_session, "thread_two")
        ctx.eq(thread_two.remote.deleted_remotely, true, "unseen thread marked")
        ctx.truthy(thread_two.comments[1].body, "thread history retained")
        ctx.eq(thread_two.deleted_at, nil, "not locally deleted")
      end)
    end,
  },

  {
    name = "concurrent local reply and remote merge preserve both transactions",
    tags = { "EFW-017", "M2" },
    run = function(ctx)
      with_cleanup(function(defer)
        local repo = repo_fixture.init("efw017-concurrent")
        defer(repo.cleanup)
        local document, root = create_pr_session(ctx, repo)
        merge_observation(ctx, document, root, observation({
          thread("one", { comment("1", "initial") }),
        }, true))
        local seeded = reload(root, document)
        local existing_thread = thread_by_remote(seeded, "thread_one")

        local results = {}
        local reply_handle = api.reply(request(seeded, root, "concurrent-reply", {
          thread_id = existing_thread.id,
          body = "local concurrent reply",
        }), function(result)
          results.reply = result
        end)
        local merge_handle = merge.merge({
          storage_root = root,
          session_id = document.id,
          request_id = "concurrent-merge",
          observation = observation({
            thread("one", { comment("1", "initial"), comment("2", "remote concurrent") }),
          }, true),
        }, function(result)
          results.merge = result
        end)
        vim.wait(20000, function()
          return results.reply ~= nil and results.merge ~= nil
        end, 10)
        ctx.truthy(results.reply.ok, "reply result")
        ctx.truthy(results.merge.ok, "merge result")
        ctx.truthy(reply_handle and merge_handle, "handles retained")

        local final = reload(root, document)
        local final_thread = thread_by_remote(final, "thread_one")
        local bodies = {}
        for _, comment in ipairs(final_thread.comments) do
          bodies[comment.body] = true
        end
        ctx.truthy(bodies["local concurrent reply"], "concurrent local reply preserved")
        ctx.truthy(bodies["remote concurrent"], "concurrent remote comment merged")
        ctx.eq(final.generation, seeded.generation + 2, "both mutations committed")
      end)
    end,
  },
}
