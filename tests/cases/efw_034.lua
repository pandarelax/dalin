-- EFW-034 coverage: portable bundle build/restore identity mapping, evidence
-- preservation, and validation failures without replacing destination state.

local api = require("review.api")
local bundle = require("review.export.bundle")
local contracts = require("review.contracts")
local git = require("review.git")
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

local function setup_session(ctx, repo, repository)
  local file = snapshot.read_file(repo.path("a.txt"), { source = "worktree", path = "a.txt" }).value
  local root = store.resolve_root({ repository = repository }).value
  local stored = store.put_object({ storage_root = root }, file)
  assert(stored.ok, vim.inspect(stored.error))
  local revision = schema.new_revision({
    content_source = "worktree",
    base_ref = "base",
    base_oid = repo._base or "base",
    head_oid = repo._head or "head",
    policy = "direct",
    files = { { path = "a.txt", side = "content", snapshot_id = file.id } },
  }).value
  local document = schema.new_session({
    name = "Bundle source",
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
  return created.value.document, root, revision, file
end

local function anchor(document, revision, file, path, start_line, end_line)
  return {
    scope = "line",
    side = "content",
    original = {
      revision_id = revision.id,
      path = path,
      source = "worktree",
      snapshot_id = file.id,
      start_line = start_line,
      end_line = end_line,
      selected_lines = { "two" },
      context_before = {},
      context_after = {},
      availability = "saved",
    },
    current = {
      revision_id = revision.id,
      path = path,
      snapshot_id = file.id,
      state = "exact",
      start_line = start_line,
      end_line = end_line,
      availability = "saved",
    },
  }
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

local function build_bundle(ctx, document, root, repository)
  return bundle.build({
    session = document.id,
    storage_root = root,
    repository = repository,
  })
end

local function target_id(value)
  return "s_" .. value.content_hash:gsub("^sha256:", ""):sub(1, 24)
end

return {
  {
    name = "a local session round-trips into another clone with evidence and identity mapping",
    tags = { "EFW-034", "M6" },
    run = function(ctx)
      with_cleanup(function(defer)
        local repo = repo_fixture.init("efw034-source")
        defer(repo.cleanup)
        repo.write("a.txt", { "one", "two", "three" })
        repo.git({ "add", "--", "." })
        repo.git({ "commit", "-q", "-m", "source" })
        local repository = discover(ctx, repo.dir)
        local document, root, revision, file = setup_session(ctx, repo, repository)
        local thread = choose(ctx, api.add_thread, request(document, root, "bundle-thread", {
          anchor = anchor(document, revision, file, "a.txt", 2, 2),
          body = "bundle feedback",
          type = "issue",
        })).value.entry
        local replied = choose(ctx, api.reply, request(document, root, "bundle-reply", {
          thread_id = thread.id,
          body = "bundle reply",
        }))
        ctx.truthy(replied.ok)
        local suggestion = choose(ctx, api.add_thread, request(document, root, "bundle-suggestion", {
          anchor = anchor(document, revision, file, "a.txt", 3, 3),
          body = "bundle suggestion",
          suggestion = {
            original_snapshot_id = file.id,
            start_line = 3,
            end_line = 3,
            original_lines = { "three" },
            original_hash = "sha256:three",
            replacement_lines = { "three improved" },
          },
        }))
        ctx.truthy(suggestion.ok, vim.inspect(suggestion.error))
        local report = choose(ctx, api.report, request(document, root, "bundle-report", {
          thread_id = thread.id,
          state = "addressed",
          body = "agent looked",
          inspected_revision_id = revision.id,
          resulting_hashes = { ["a.txt"] = file.id },
        }))
        ctx.truthy(report.ok, vim.inspect(report.error))
        mutate(ctx, document, root, function(value)
          local comparison_id = "comparison"
          value.reviewed[comparison_id .. "\0a.txt"] = {
            path = "a.txt",
            comparison_id = comparison_id,
            fingerprint = {
              scope = "file",
              path = "a.txt",
              version = file.id,
              hash = "fingerprint",
            },
            fingerprint_hash = "fingerprint",
            scope = "file",
            reviewed_at = schema.now(),
            actor = { name = "reviewer", kind = "human" },
          }
        end)
        local plan = {
          id = "p_bundle",
          revision = { head_oid = revision.head_oid, base_oid = revision.base_oid },
          event = "COMMENT",
          payload_hash = "sha256:plan",
          selection = { thread_ids = { thread.id }, comment_ids = {}, include_summary = false },
          operations = {},
        }
        local began = ctx.await(function(done)
          return publish.begin_attempt(plan, {
            session_id = document.id,
            storage_root = root,
            request_id = "bundle-attempt",
          }, done)
        end, 20000)
        ctx.truthy(began.ok, "publication attempt: " .. vim.inspect(began.error))

        local built = build_bundle(ctx, document, root, repository)
        ctx.truthy(built.ok, "bundle build: " .. vim.inspect(built.error))
        ctx.eq(built.value.schema, "efiew.bundle/1")
        ctx.eq(built.value.session.source.root, nil, "absolute source root is not portable")
        ctx.eq(next(built.value.objects) ~= nil, true, "objects included")
        ctx.match(built.value.content_hash, "^sha256:")
        local bundle_dir = ctx.temp_dir("efw034-bundle")
        defer(function()
          ctx.rmrf(bundle_dir)
        end)
        local bundle_path = bundle_dir .. "/session.bundle.json"
        local written = bundle.write({
          session = document.id,
          storage_root = root,
          repository = repository,
          out = bundle_path,
        })
        ctx.truthy(written.ok, "bundle write: " .. vim.inspect(written.error))
        ctx.eq(vim.fn.filereadable(bundle_path), 1)
        local raw = table.concat(vim.fn.readfile(bundle_path), "\n")
        ctx.falsy(raw:find(repo.dir, 1, true), "bundle file omits the absolute checkout path")

        local target_repo = repo_fixture.init("efw034-target")
        defer(target_repo.cleanup)
        target_repo.write("a.txt", { "one", "two", "three" })
        target_repo.git({ "add", "--", "." })
        target_repo.git({ "commit", "-q", "-m", "target" })
        local target_repository = discover(ctx, target_repo.dir)
        local target_root = store.resolve_root({ repository = target_repository }).value
        local restored = ctx.await(function(done)
          return bundle.restore({
            path = bundle_path,
            repository = target_repository,
            storage_root = target_root,
          }, done)
        end, 30000)
        ctx.truthy(restored.ok, "restore: " .. vim.inspect(restored.error))
        ctx.eq(restored.value.mapping.target_session_id, target_id(built.value))
        ctx.neq(restored.value.session.id, document.id, "distinct destination identity")
        ctx.eq(restored.value.session.source.checkout_id, target_repository.checkout_id)
        ctx.eq(restored.value.session.source.root, target_repo.dir)
        ctx.eq(restored.value.session.source.imported_from_session, document.id)
        ctx.eq(#restored.value.session.threads, #document.threads + 2)
        ctx.eq(#restored.value.session.publication_attempts, 1)
        ctx.truthy(restored.value.session.reviewed[next(restored.value.session.reviewed)] ~= nil)
        local bodies = {}
        for _, item in ipairs(restored.value.session.threads) do
          for _, comment in ipairs(item.comments) do
            bodies[comment.body] = true
          end
        end
        ctx.truthy(bodies["bundle feedback"])
        ctx.truthy(bodies["bundle reply"])
        ctx.truthy(bodies["bundle suggestion"])
        local suggestion_thread = nil
        for _, item in ipairs(restored.value.session.threads) do
          if item.comments[1] and item.comments[1].body == "bundle suggestion" then
            suggestion_thread = item
          end
        end
        ctx.truthy(suggestion_thread.comments[1].suggestion ~= nil, "suggestion payload preserved")
        local report_preserved = false
        for _, item in ipairs(restored.value.session.threads) do
          if #item.addressed_reports > 0 then
            report_preserved = true
          end
        end
        ctx.truthy(report_preserved, "reports preserved")

        for id in pairs(built.value.objects) do
          ctx.truthy(store.read_object({ storage_root = target_root }, id).ok, "target object " .. id)
        end
        local selected = ctx.await(function(done)
          return session.select({ repository = target_repository, session_id = restored.value.session.id }, done)
        end, 20000)
        ctx.truthy(selected.ok, "restored local session binds to the target checkout: " .. vim.inspect(selected.error))
      end)
    end,
  },

  {
    name = "corrupt, missing, unsafe, unsupported, or hash-mismatched bundles never replace destination state",
    tags = { "EFW-034", "M6" },
    run = function(ctx)
      with_cleanup(function(defer)
        local repo = repo_fixture.init("efw034-invalid")
        defer(repo.cleanup)
        repo.write("a.txt", { "one", "two", "three" })
        repo.git({ "add", "--", "." })
        repo.git({ "commit", "-q", "-m", "invalid" })
        local repository = discover(ctx, repo.dir)
        local document, root, revision, file = setup_session(ctx, repo, repository)
        choose(ctx, api.add_thread, request(document, root, "invalid-thread", {
          anchor = anchor(document, revision, file, "a.txt", 2, 2),
          body = "preserve me",
        }))
        local built = build_bundle(ctx, document, root, repository)
        ctx.truthy(built.ok, "base bundle")
        local valid = built.value
        local object_id = next(valid.objects)
        ctx.truthy(object_id)

        local function restore(value, extra)
          local opts = {
            bundle = value,
            repository = repository,
            storage_root = root,
          }
          for key, item in pairs(extra or {}) do
            opts[key] = item
          end
          return ctx.await(function(done)
            return bundle.restore(opts, done)
          end, 30000)
        end

        local corrupt = vim.deepcopy(valid)
        corrupt.objects[object_id].bytes = vim.base64.encode("tampered")
        local corrupt_result = restore(corrupt)
        ctx.eq(corrupt_result.error.code, "snapshot_mismatch")
        ctx.eq(store.read_session({ storage_root = root, session_id = target_id(valid) }).ok, false)

        local missing = vim.deepcopy(valid)
        missing.objects[object_id] = nil
        local missing_result = restore(missing)
        ctx.eq(missing_result.error.code, "missing_object")

        local unsafe = vim.deepcopy(valid)
        unsafe.session.threads[1].anchor.original.path = "../escape.txt"
        local unsafe_result = restore(unsafe)
        ctx.eq(unsafe_result.error.code, "invalid_bundle")

        local unsupported = vim.deepcopy(valid)
        unsupported.schema = "efiew.bundle/2"
        local unsupported_result = restore(unsupported)
        ctx.eq(unsupported_result.error.code, "unsupported_schema")

        local mismatch = vim.deepcopy(valid)
        mismatch.created_at = "2026-12-09T00:00:00Z"
        local mismatch_result = restore(mismatch)
        ctx.eq(mismatch_result.error.code, "bundle_hash_mismatch")

        local ok_result = restore(valid)
        ctx.truthy(ok_result.ok, "valid restore")
        local before = store.read_session({ storage_root = root, session_id = ok_result.value.session.id }).value
        local collision = restore(valid)
        ctx.eq(collision.error.code, "conflict")
        local after = store.read_session({ storage_root = root, session_id = before.id }).value
        ctx.eq(after.generation, before.generation, "collision preserves destination")
      end)
    end,
  },

  {
    name = "merge refuses conflicting history and interrupted restore leaves no partial session",
    tags = { "EFW-034", "M6" },
    run = function(ctx)
      with_cleanup(function(defer)
        local repo = repo_fixture.init("efw034-merge")
        defer(repo.cleanup)
        repo.write("a.txt", { "one", "two", "three" })
        repo.git({ "add", "--", "." })
        repo.git({ "commit", "-q", "-m", "merge" })
        local repository = discover(ctx, repo.dir)
        local document, root, revision, file = setup_session(ctx, repo, repository)
        choose(ctx, api.add_thread, request(document, root, "merge-thread", {
          anchor = anchor(document, revision, file, "a.txt", 2, 2),
          body = "merge feedback",
        }))
        local built = build_bundle(ctx, document, root, repository)
        ctx.truthy(built.ok, "merge bundle")
        local target = target_id(built.value)
        local first = ctx.await(function(done)
          return bundle.restore({
            bundle = built.value,
            repository = repository,
            storage_root = root,
            session_id = target,
          }, done)
        end, 30000)
        ctx.truthy(first.ok, "initial merge target")
        local existing = store.read_session({ storage_root = root, session_id = target }).value

        local conflicting = vim.deepcopy(built.value)
        conflicting.session.threads[1].comments[1].body = "different history"
        bundle.seal(conflicting)
        local refused = ctx.await(function(done)
          return bundle.restore({
            bundle = conflicting,
            repository = repository,
            storage_root = root,
            session_id = target,
            merge = true,
          }, done)
        end, 30000)
        ctx.eq(refused.error.code, "conflict")
        local unchanged = store.read_session({ storage_root = root, session_id = target }).value
        ctx.eq(unchanged.generation, existing.generation)
        ctx.eq(unchanged.threads[1].comments[1].body, "merge feedback")

        local fault_root = ctx.temp_dir("efw034-fault")
        defer(function()
          ctx.rmrf(fault_root)
        end)
        store.set_fault_hook(function(boundary)
          if boundary == "before_state_write" then
            return "interrupted restore"
          end
        end)
        local interrupted = ctx.await(function(done)
          return bundle.restore({
            bundle = built.value,
            repository = repository,
            storage_root = fault_root,
            session_id = "s_1234567890abcdef1234567890abcdef",
          }, done)
        end, 30000)
        store.set_fault_hook(nil)
        ctx.neq(interrupted.ok, true)
        ctx.eq(interrupted.error.code, "injected_fault")
        ctx.eq(store.read_session({ storage_root = fault_root, session_id = "s_1234567890abcdef1234567890abcdef" }).ok, false)
        local retried = ctx.await(function(done)
          return bundle.restore({
            bundle = built.value,
            repository = repository,
            storage_root = fault_root,
            session_id = "s_1234567890abcdef1234567890abcdef",
          }, done)
        end, 30000)
        ctx.truthy(retried.ok, "retry after interrupted restore: " .. vim.inspect(retried.error))
        ctx.eq(#retried.value.session.threads, #built.value.session.threads)
      end)
    end,
  },
}
