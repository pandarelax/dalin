-- EFW-035 coverage: explicit clear scopes, dry-run fingerprints, reachability
-- protection, dirty/foreign resources, GC deletion, refs, and stale candidates.

local api = require("review.api")
local contracts = require("review.contracts")
local git = require("review.git")
local ids = require("review.id")
local maintenance = require("review.maintenance")
local publish = require("review.publish")
local schema = require("review.schema")
local snapshot = require("review.snapshot")
local store = require("review.store")
local worktree = require("review.worktree")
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

local function setup_local(ctx, prefix)
  local repo = repo_fixture.init(prefix)
  repo.write("a.txt", { "one", "two", "three" })
  repo.git({ "add", "--", "." })
  repo.git({ "commit", "-q", "-m", "maintenance" })
  local repository = discover(ctx, repo.dir)
  local file = snapshot.read_file(repo.path("a.txt"), { source = "worktree", path = "a.txt" }).value
  local root = store.resolve_root({ repository = repository }).value
  assert(store.put_object({ storage_root = root }, file).ok)
  local revision = schema.new_revision({
    content_source = "worktree",
    base_ref = "base",
    base_oid = "base",
    head_oid = "head",
    policy = "direct",
    files = { { path = "a.txt", side = "content", snapshot_id = file.id } },
  }).value
  local document = schema.new_session({
    name = "Maintenance",
    source = {
      kind = "local",
      content_source = "worktree",
      checkout_id = repository.checkout_id,
      root = repo.dir,
    },
    comparison = {
      content_source = "worktree",
      base_ref = "base",
      base_oid = revision.base_oid,
      head_oid = revision.head_oid,
      policy = "direct",
    },
    revisions = { revision },
    current_revision_id = revision.id,
  }).value
  local created = ctx.await(function(done)
    return store.transaction({
      storage_root = root,
      session_id = document.id,
      initial_document = document,
      mutate = function(value)
        return contracts.ok({ document = value })
      end,
    }, done)
  end, 20000)
  assert(created.ok, vim.inspect(created.error))
  return repo, repository, created.value.document, root, revision, file
end

local function anchor(revision, file, line)
  return {
    scope = "line",
    side = "content",
    original = {
      revision_id = revision.id,
      path = "a.txt",
      source = "worktree",
      snapshot_id = file.id,
      start_line = line,
      end_line = line,
      selected_lines = { "line" },
      context_before = {},
      context_after = {},
      availability = "saved",
    },
    current = {
      revision_id = revision.id,
      path = "a.txt",
      snapshot_id = file.id,
      state = "exact",
      start_line = line,
      end_line = line,
      availability = "saved",
    },
  }
end

local function add_thread(ctx, document, root, id, body, revision, file, line)
  local result = choose(ctx, api.add_thread, request(document, root, id, {
    anchor = anchor(revision, file, line),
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

local function session_fingerprint(document)
  return vim.fn.sha256(vim.json.encode(document))
end

local function object_ids(root)
  local directory = root .. "/objects/sha256"
  local values = {}
  if vim.fn.isdirectory(directory) ~= 1 then
    return values
  end
  for _, name in ipairs(vim.fn.readdir(directory)) do
    if name:match("^[0-9a-f]+$") then
      values["sha256:" .. name] = true
    end
  end
  return values
end

local function setup_pr(ctx, repo, repository, name, head)
  local revision = schema.new_revision({
    content_source = "pr",
    source_head_oid = head,
    base_ref = head,
    base_oid = head,
    head_oid = head,
    policy = "merge-base",
    files = {},
  }).value
  local document = schema.new_session({
    name = name,
    source = {
      kind = "pr",
      content_source = "pr",
      provider = { hostname = "github.com", owner = "base", repo = name, number = 1 },
      root = repo.dir,
    },
    comparison = {
      content_source = "pr",
      base_ref = head,
      base_oid = head,
      head_oid = head,
      policy = "merge-base",
    },
    revisions = { revision },
    current_revision_id = revision.id,
  }).value
  local root = store.resolve_root({ repository = repository }).value
  local created = ctx.await(function(done)
    return store.transaction({
      storage_root = root,
      session_id = document.id,
      initial_document = document,
      mutate = function(value)
        return contracts.ok({ document = value })
      end,
    }, done)
  end, 20000)
  assert(created.ok, vim.inspect(created.error))
  return created.value.document, root
end

return {
  {
    name = "clear removes explicitly selected tombstones/resolved feedback and protects drafts and uncertainty",
    tags = { "EFW-035", "M6" },
    run = function(ctx)
      with_cleanup(function(defer)
        local repo, repository, document, root, revision, file = setup_local(ctx, "efw035-clear")
        defer(repo.cleanup)
        local deleted = add_thread(ctx, document, root, "deleted-thread", "deleted thread", revision, file, 1)
        local live = add_thread(ctx, document, root, "live-thread", "live thread", revision, file, 2)
        local live_comment = choose(ctx, api.reply, request(document, root, "live-reply", {
          thread_id = live.id,
          body = "keep this reply",
        })).value.entry.comments[2]
        local doomed_comment = choose(ctx, api.reply, request(document, root, "doomed-reply", {
          thread_id = live.id,
          body = "delete this reply",
        })).value.entry.comments[3]
        choose(ctx, api.delete, request(document, root, "delete-thread", { id = deleted.id }))
        choose(ctx, api.delete, request(document, root, "delete-comment", { id = doomed_comment.id }))
        local resolved = add_thread(ctx, document, root, "resolved-thread", "resolved clean", revision, file, 1)
        choose(ctx, api.resolve, request(document, root, "resolve-clean", { thread_id = resolved.id }))
        mutate(ctx, document, root, function(value)
          for _, thread in ipairs(value.threads) do
            if thread.id == resolved.id then
              for _, comment in ipairs(thread.comments) do
                comment.visibility = "remote"
              end
            end
          end
        end)
        local draft_resolved = add_thread(ctx, document, root, "draft-resolved", "resolved draft", revision, file, 2)
        choose(ctx, api.resolve, request(document, root, "resolve-draft", { thread_id = draft_resolved.id }))
        local uncertain = add_thread(ctx, document, root, "uncertain-thread", "resolved uncertain", revision, file, 3)
        choose(ctx, api.resolve, request(document, root, "resolve-uncertain", { thread_id = uncertain.id }))
        mutate(ctx, document, root, function(value)
          value.publication_attempts[#value.publication_attempts + 1] = {
            id = ids.new("p"),
            state = "uncertain",
            mode = "immediate",
            submitted = true,
            target_revision_id = revision.id,
            operations = {
              {
                id = ids.new("o"),
                kind = "inline_comment",
                state = "uncertain",
                payload_hash = "sha256:uncertain",
                thread_id = uncertain.id,
              },
            },
            created_at = schema.now(),
            updated_at = schema.now(),
          }
          for _, thread in ipairs(value.threads) do
            if thread.id == uncertain.id then
              for _, comment in ipairs(thread.comments) do
                comment.visibility = "remote"
              end
            end
          end
        end)

        local before = session_fingerprint(store.read_session({ storage_root = root, session_id = document.id }).value)
        local planned = maintenance.plan_clear({ session_id = document.id, storage_root = root, scope = "tombstones", dry_run = true })
        ctx.truthy(planned.ok, "clear plan: " .. vim.inspect(planned.error))
        ctx.eq(planned.value.dry_run, true)
        ctx.eq(#planned.value.candidates, 2, "deleted thread and deleted comment")
        local after_plan = session_fingerprint(store.read_session({ storage_root = root, session_id = document.id }).value)
        ctx.eq(after_plan, before, "dry-run mutates nothing")

        local cleared = choose(ctx, maintenance.clear, {
          session_id = document.id,
          storage_root = root,
          scope = "tombstones",
        })
        ctx.truthy(cleared.ok, "clear tombstones: " .. vim.inspect(cleared.error))
        ctx.eq(#cleared.value.removed, 2)
        local latest = store.read_session({ storage_root = root, session_id = document.id }).value
        local ids_in_session = {}
        for _, thread in ipairs(latest.threads) do
          ids_in_session[thread.id] = true
          for _, comment in ipairs(thread.comments) do
            ids_in_session[comment.id] = true
          end
        end
        ctx.falsy(ids_in_session[deleted.id], "deleted thread removed")
        ctx.truthy(ids_in_session[live.id], "live thread retained")
        ctx.truthy(ids_in_session[live_comment.id], "live reply retained")
        ctx.falsy(ids_in_session[doomed_comment.id], "deleted comment removed")

        local resolved_plan = maintenance.plan_clear({
          session_id = document.id, storage_root = root, scope = "resolved", dry_run = true,
        })
        ctx.eq(#resolved_plan.value.candidates, 1, "only the clean resolved thread")
        ctx.eq(resolved_plan.value.candidates[1].id, resolved.id)
        local reasons = {}
        for _, item in ipairs(resolved_plan.value.protected) do
          reasons[item.reason] = true
        end
        ctx.truthy(reasons.local_draft)
        ctx.truthy(reasons.uncertain_publication)
        local resolved_cleared = choose(ctx, maintenance.clear, {
          session_id = document.id, storage_root = root, scope = "resolved",
        })
        ctx.truthy(resolved_cleared.ok)
        local final = store.read_session({ storage_root = root, session_id = document.id }).value
        ctx.eq(#final.threads, 3, "live, draft-resolved, and uncertain-resolved remain")
        ctx.truthy(store.read_object({ storage_root = root }, file.id).ok, "session objects retained until GC")
      end)
    end,
  },

  {
    name = "GC protects referenced evidence and dirty resources, removes unreachable objects/refs, and is race-safe",
    tags = { "EFW-035", "M6" },
    run = function(ctx)
      with_cleanup(function(defer)
        local repo, repository, document, root, revision, file = setup_local(ctx, "efw035-gc")
        defer(repo.cleanup)
        repo.git({ "checkout", "-q", "-b", "feature" })
        repo.write("a.txt", { "one", "two", "feature" })
        repo.git({ "commit", "-q", "-am", "feature" })
        local head = repo.head()
        repo.git({ "checkout", "-q", "main" })
        local clean_doc = setup_pr(ctx, repo, repository, "clean", head)
        local dirty_doc = setup_pr(ctx, repo, repository, "dirty", head)
        local clean_wt = ctx.await(function(done)
          return worktree.open_or_create(clean_doc, { worktree = true, repository = repository }, done)
        end, 30000)
        local dirty_wt = ctx.await(function(done)
          return worktree.open_or_create(dirty_doc, { worktree = true, repository = repository }, done)
        end, 30000)
        ctx.truthy(clean_wt.ok, vim.inspect(clean_wt.error))
        ctx.truthy(dirty_wt.ok, vim.inspect(dirty_wt.error))
        vim.fn.writefile({ "dirty user edit" }, dirty_wt.value.path .. "/a.txt")

        local orphan = snapshot.from_bytes("orphan bytes", { source = "other" }).value
        ctx.truthy(store.put_object({ storage_root = root }, orphan).ok)
        local referenced_ids = object_ids(root)
        ctx.truthy(referenced_ids[file.id])
        ctx.truthy(referenced_ids[orphan.id])

        local dead_session = "s_ffffffffffffffffffffffffffffffff"
        local dead_ref = ("refs/review/%s/head/%s"):format(dead_session, head)
        local live_ref = ("refs/review/%s/head/%s"):format(clean_doc.id, head)
        repo.git({ "update-ref", dead_ref, head })
        repo.git({ "update-ref", live_ref, head })

        local objects_before = object_ids(root)
        local planned = maintenance.plan_gc({ storage_root = root, dry_run = true })
        ctx.truthy(planned.ok, "gc plan: " .. vim.inspect(planned.error))
        ctx.eq(planned.value.dry_run, true)
        local object_candidates = {}
        for _, item in ipairs(planned.value.objects) do
          object_candidates[item.id] = true
        end
        ctx.truthy(object_candidates[orphan.id], "orphan object candidate")
        ctx.falsy(object_candidates[file.id], "referenced object protected")
        local worktree_candidates = {}
        local worktree_reasons = {}
        for _, item in ipairs(planned.value.worktrees) do
          worktree_candidates[item.path] = item
        end
        for _, item in ipairs(planned.value.protected) do
          if item.kind == "worktree" then
            worktree_reasons[item.reason] = true
          end
        end
        ctx.truthy(worktree_candidates[clean_wt.value.path], "clean worktree candidate")
        ctx.falsy(worktree_candidates[dirty_wt.value.path], "dirty worktree not a candidate")
        ctx.truthy(worktree_reasons.dirty_worktree or worktree_reasons.modified_buffer)
        local ref_candidates = {}
        for _, item in ipairs(planned.value.refs) do
          ref_candidates[item.ref] = true
        end
        ctx.truthy(ref_candidates[dead_ref], "dead session ref candidate")
        ctx.falsy(ref_candidates[live_ref], "live ref protected")
        ctx.eq(vim.fn.isdirectory(dirty_wt.value.path), 1, "dry-run retains worktrees")
        ctx.truthy(store.read_object({ storage_root = root }, orphan.id).ok, "dry-run retains object")

        local cleaned = choose(ctx, maintenance.gc, { storage_root = root })
        ctx.truthy(cleaned.ok, "gc: " .. vim.inspect(cleaned.error))
        ctx.falsy(store.read_object({ storage_root = root }, orphan.id).ok, "orphan object removed")
        ctx.truthy(store.read_object({ storage_root = root }, file.id).ok, "referenced object retained")
        ctx.falsy(vim.fn.isdirectory(clean_wt.value.path) == 1, "clean worktree removed")
        ctx.eq(vim.fn.isdirectory(dirty_wt.value.path), 1, "dirty worktree retained")
        local refs = repo.git({ "for-each-ref", "--format=%(refname)", "refs/review" }).stdout
        ctx.falsy(refs:find(dead_ref, 1, true), "dead ref removed")
        ctx.truthy(refs:find(live_ref, 1, true), "live ref retained")

        local race_object = snapshot.from_bytes("race candidate", { source = "other" }).value
        ctx.truthy(store.put_object({ storage_root = root }, race_object).ok)
        local stale = maintenance.plan_gc({ storage_root = root })
        ctx.truthy(stale.ok)
        mutate(ctx, document, root, function(value)
          value.revisions[1].files[#value.revisions[1].files + 1] = {
            path = "race.txt",
            side = "content",
            snapshot_id = race_object.id,
          }
        end)
        local race = choose(ctx, maintenance.gc, { storage_root = root })
        ctx.truthy(race.ok, "race gc")
        ctx.truthy(store.read_object({ storage_root = root }, race_object.id).ok, "new reference survives stale plan")
        local sessions = store.list_sessions({ storage_root = root })
        ctx.truthy(sessions.ok)
        ctx.eq(sessions.value.count, 3, "GC never deletes sessions")
      end)
    end,
  },

  {
    name = "explicit session clear removes session and binding but leaves objects for GC",
    tags = { "EFW-035", "M6" },
    run = function(ctx)
      with_cleanup(function(defer)
        local repo, repository, document, root, revision, file = setup_local(ctx, "efw035-session")
        defer(repo.cleanup)
        local selected = ctx.await(function(done)
          return require("review.session").select({ repository = repository, session_id = document.id }, done)
        end, 20000)
        ctx.truthy(selected.ok, "binding created")
        local planned = maintenance.plan_clear({
          session_id = document.id, storage_root = root, scope = "session", dry_run = true,
        })
        ctx.eq(planned.value.candidates[1].kind, "session")
        ctx.truthy(store.read_session({ storage_root = root, session_id = document.id }).ok)
        local cleared = choose(ctx, maintenance.clear, {
          session_id = document.id, storage_root = root, scope = "session",
        })
        ctx.truthy(cleared.ok, "clear session: " .. vim.inspect(cleared.error))
        ctx.eq(store.read_session({ storage_root = root, session_id = document.id }).ok, false)
        ctx.truthy(store.read_object({ storage_root = root }, file.id).ok, "object remains for GC")
        ctx.eq(require("review.session").current({ repository = repository }).error.code, "no_binding")
        local gc = choose(ctx, maintenance.gc, { storage_root = root })
        ctx.truthy(gc.ok)
        ctx.falsy(store.read_object({ storage_root = root }, file.id).ok, "unreferenced object collected")
      end)
    end,
  },
}
