-- LP-00: schema-v1 compatibility fixtures and shared baseline harness.
-- The detailed red regressions live in docs/lean-regressions.md until their
-- owning patches land.

local bundle = require("review.export.bundle")
local contracts = require("review.contracts")
local git = require("review.git")
local lean = require("tests.fixtures.lean")
local lean_compat = require("tests.fixtures.lean_compat")
local schema = require("review.schema")
local snapshot = require("review.snapshot")
local store = require("review.store")

local function fixture_path(name)
  local source = debug.getinfo(1, "S").source:sub(2)
  return vim.fn.fnamemodify(source, ":p:h:h:h") .. "/tests/fixtures/lean/" .. name .. ".json"
end

local function read_fixture(name)
  local path = fixture_path(name)
  local ok, value = pcall(vim.json.decode, table.concat(vim.fn.readfile(path), "\n"))
  assert(ok and type(value) == "table", "fixture must be JSON: " .. path)
  return value
end

local function classify(document)
  local classes = {
    drafts = 0,
    replies = 0,
    reports = 0,
    suggestions = 0,
    reviewed = 0,
    tombstones = 0,
    applications = 0,
    attempts = 0,
  }
  for _, thread in ipairs(document.threads or {}) do
    if thread.deleted_at ~= nil then
      classes.tombstones = classes.tombstones + 1
    end
    classes.reports = classes.reports + #(thread.addressed_reports or {})
    classes.applications = classes.applications + #(thread.applications or {})
    for index, comment in ipairs(thread.comments or {}) do
      if comment.deleted_at ~= nil then
        classes.tombstones = classes.tombstones + 1
      end
      if comment.visibility == "local" and comment.deleted_at == nil then
        classes.drafts = classes.drafts + 1
        if index > 1 or thread.origin == "imported" or (comment.remote ~= nil) then
          classes.replies = classes.replies + 1
        end
      end
      if comment.suggestion ~= nil then
        classes.suggestions = classes.suggestions + 1
      end
    end
  end
  for _ in pairs(document.reviewed or {}) do
    classes.reviewed = classes.reviewed + 1
  end
  classes.attempts = #(document.publication_attempts or {})
  return classes
end

return {
  {
    name = "schema-v1 local and PR compatibility fixtures validate, round-trip, and bundle/restore",
    tags = { "LP-00" },
    run = function(ctx)
      lean.with_cleanup(function(defer)
        local local_value = read_fixture("compat-local")
        local pr_value = read_fixture("compat-pr")
        for name, value in pairs({ ["local"] = local_value, pr = pr_value }) do
          local valid = schema.validate_session(value)
          ctx.truthy(valid.ok, name .. " fixture schema: " .. vim.inspect(valid.error))
          local classes = classify(value)
          ctx.truthy(classes.drafts >= 1, name .. " has drafts")
          ctx.truthy(classes.reports >= 1, name .. " has reports")
          ctx.truthy(classes.suggestions >= 1, name .. " has suggestions")
          ctx.truthy(classes.reviewed >= 1, name .. " has reviewed marks")
          ctx.truthy(classes.tombstones >= 1, name .. " has tombstones")
          ctx.truthy(classes.attempts >= 1, name .. " has publication attempts")
        end
        ctx.truthy(classify(local_value).applications >= 1, "local fixture has applications")
        ctx.truthy(classify(local_value).replies >= 1, "local fixture has reply history")
        ctx.truthy(classify(pr_value).replies >= 1, "PR fixture has unpublished replies")

        local root = ctx.temp_dir("lean000-store")
        defer(function()
          ctx.rmrf(root)
        end)
        local builder = lean_compat.local_session()
        for id, bytes in pairs(builder.objects) do
          local descriptor = snapshot.from_bytes(bytes, { source = "other", path = "src/a.lua" }).value
          ctx.eq(descriptor.id, id)
          ctx.truthy(store.put_object({ storage_root = root }, descriptor).ok, "store compatibility object")
        end
        local stored = ctx.await(function(done)
          return store.transaction({
            storage_root = root,
            session_id = local_value.id,
            initial_document = local_value,
            mutate = function(document)
              return contracts.ok({ document = document })
            end,
          }, done)
        end, 20000)
        ctx.truthy(stored.ok, "store compatibility fixture: " .. vim.inspect(stored.error))
        local read_back = store.read_session({ storage_root = root, session_id = local_value.id })
        ctx.truthy(read_back.ok)
        ctx.eq(#read_back.value.threads, #local_value.threads)
        ctx.eq(#read_back.value.publication_attempts, #local_value.publication_attempts)
        ctx.truthy(read_back.value.reviewed[next(read_back.value.reviewed)] ~= nil)

        local built = bundle.build({ session = local_value.id, storage_root = root })
        ctx.truthy(built.ok, "bundle compatibility fixture: " .. vim.inspect(built.error))
        ctx.truthy(next(built.value.objects) ~= nil, "bundle carries referenced object")
        local repo = lean.repo("lean000-target")
        defer(repo.cleanup)
        local repository = ctx.await(function(done)
          return git.discover({ cwd = repo.dir }, done)
        end, 15000).value
        local target_root = store.resolve_root({ repository = repository }).value
        local restored = ctx.await(function(done)
          return bundle.restore({
            bundle = built.value,
            repository = repository,
            storage_root = target_root,
          }, done)
        end, 30000)
        ctx.truthy(restored.ok, "bundle restore compatibility: " .. vim.inspect(restored.error))
        ctx.eq(#restored.value.session.threads, #local_value.threads)
        ctx.eq(#restored.value.session.publication_attempts, #local_value.publication_attempts)
      end)
    end,
  },
  {
    name = "shared lean fixture helpers build isolated repos, requests, anchors, and fake transports",
    tags = { "LP-00" },
    run = function(ctx)
      lean.with_cleanup(function(defer)
        local repo = lean.repo("lean000-helper")
        defer(repo.cleanup)
        local file = lean.file_snapshot(repo)
        ctx.truthy(file.ok, "file snapshot")
        local revision = schema.new_revision({
          content_source = "worktree",
          base_ref = "main",
          base_oid = "base",
          head_oid = "head",
          policy = "direct",
          files = { { path = "a.txt", side = "content", snapshot_id = file.value.id } },
        }).value
        local document = schema.new_session({
          name = "Lean helper",
          source = { kind = "local", content_source = "worktree", checkout_id = "checkout" },
          comparison = {
            content_source = "worktree",
            base_ref = "main",
            base_oid = "base",
            head_oid = "head",
            policy = "direct",
          },
          revisions = { revision },
          current_revision_id = revision.id,
        }).value
        local anchor = lean.anchor(revision.id, file.value.id)
        ctx.truthy(schema.validate_anchor(anchor).ok, "shared anchor builder")
        local request = lean.request(document, "/tmp/store", "lean-request", { anchor = anchor, body = "body" })
        ctx.eq(request.session, document.id)
        ctx.eq(request.request_id, "lean-request")
        local transport, calls = lean.fake_transport(function(kind)
          if kind == "read" then
            return lean.ok({ data = { number = 1 } })
          end
          return lean.err("invalid_request", "unexpected")
        end)
        transport.rest_get("/x", {}, function(result)
          ctx.truthy(result.ok)
        end)
        ctx.eq(#calls.reads, 1)
      end)
    end,
  },
}
