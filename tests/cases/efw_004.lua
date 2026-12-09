-- EFW-004 coverage: atomic transactions, concurrency, locking, and fault
-- boundaries.

local H = require("tests.harness")
local contracts = require("review.contracts")
local ids = require("review.id")
local schema = require("review.schema")
local snapshot = require("review.snapshot")
local store = require("review.store")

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

local function new_session()
  return schema.new_session({
    source = {
      kind = "local",
      content_source = "worktree",
      checkout_id = "co_test",
      comparison = { base_ref = "HEAD", policy = "direct" },
    },
    comparison = { content_source = "worktree", base_ref = "HEAD", policy = "direct" },
  }).value
end

local function await_transaction(ctx, spec)
  return ctx.await(function(done)
    return store.transaction(spec, done)
  end, 15000)
end

local function create_session(ctx, root)
  local session = new_session()
  local result = await_transaction(ctx, {
    storage_root = root,
    session_id = session.id,
    initial_document = session,
    mutate = function(document)
      return contracts.ok({ document = document })
    end,
  })
  assert(result.ok, vim.inspect(result.error))
  return result.value.document
end

local function append_marker(marker, snap)
  return function(document, tx)
    if snap then
      local put = tx.put_object(snap)
      if not put.ok then
        return put
      end
    end
    document.remote_activity = document.remote_activity or {}
    document.remote_activity[#document.remote_activity + 1] = { marker = marker }
    return contracts.ok({ document = document, value = { marker = marker } })
  end
end

local function markers(document)
  local values = {}
  for _, entry in ipairs(document.remote_activity or {}) do
    values[entry.marker] = (values[entry.marker] or 0) + 1
  end
  return values
end

local function state_temp_files(root, session_id)
  return vim.fn.glob(root .. "/sessions/" .. session_id .. "/state.json.tmp.*", false, true)
end

return {
  {
    name = "store root resolution and read-only calls create no storage",
    tags = { "EFW-004", "M0" },
    run = function(ctx)
      local root = ctx.temp_dir("efw004-readonly") .. "/missing-store"
      ctx.eq(vim.uv.fs_stat(root), nil, "root before reads")

      ctx.eq(store.resolve_root({ storage_root = "/tmp/example/" }).value, "/tmp/example")
      ctx.eq(
        store.resolve_root({ repository = { common_dir = "/tmp/repo/.git" } }).value,
        "/tmp/repo/.git/review"
      )
      ctx.eq(store.resolve_root({ storage_root = "relative" }).error.code, "invalid_config")
      ctx.eq(store.resolve_root({}).error.code, "invalid_config")

      local missing = store.read_session({ storage_root = root, session_id = ids.new("s") })
      ctx.eq(missing.error.code, "not_found")
      ctx.eq(vim.uv.fs_stat(root), nil, "read_session did not create storage")

      local listed = store.list_sessions({ storage_root = root })
      ctx.truthy(listed.ok, "list sessions")
      ctx.eq(listed.value.count, 0)
      ctx.eq(vim.uv.fs_stat(root), nil, "list_sessions did not create storage")

      local lock = store.lock_status({ storage_root = root })
      ctx.truthy(lock.ok, "lock status")
      ctx.eq(lock.value.locked, false)
      ctx.eq(vim.uv.fs_stat(root), nil, "lock_status did not create storage")

      local object = store.read_object({ storage_root = root }, "sha256:" .. string.rep("a", 64))
      ctx.eq(object.error.code, "unknown_snapshot")
      ctx.eq(vim.uv.fs_stat(root), nil, "read_object did not create storage")
    end,
  },

  {
    name = "transactions persist new sessions, generations, request IDs, and immutable objects",
    tags = { "EFW-004", "M0" },
    run = function(ctx)
      with_cleanup(function(defer)
        local parent = ctx.temp_dir("efw004-tx")
        defer(function()
          ctx.rmrf(parent)
        end)
        local root = parent .. "/store"
        local session = create_session(ctx, root)

        ctx.eq(session.generation, 0)
        local read = store.read_session({ storage_root = root, session_id = session.id })
        ctx.truthy(read.ok, "read created session")
        ctx.eq(read.value.generation, 0)
        ctx.truthy(vim.uv.fs_stat(root .. "/sessions/" .. session.id .. "/state.json"), "state file")

        local first = await_transaction(ctx, {
          storage_root = root,
          session_id = session.id,
          request_id = "req-first",
          expected_generation = 0,
          mutate = append_marker("A"),
        })
        ctx.truthy(first.ok, "first mutation")
        ctx.eq(first.value.generation, 1)
        ctx.eq(first.value.value.marker, "A")

        local duplicate = await_transaction(ctx, {
          storage_root = root,
          session_id = session.id,
          request_id = "req-first",
          mutate = append_marker("B"),
        })
        ctx.truthy(duplicate.ok, "duplicate request")
        ctx.eq(duplicate.value.duplicate, true)
        ctx.eq(duplicate.value.generation, 1)
        ctx.eq(duplicate.value.value.marker, "A")

        local second = await_transaction(ctx, {
          storage_root = root,
          session_id = session.id,
          request_id = "req-second",
          expected_generation = 1,
          mutate = append_marker("C"),
        })
        ctx.truthy(second.ok, "second mutation")
        ctx.eq(second.value.generation, 2)

        local conflict = await_transaction(ctx, {
          storage_root = root,
          session_id = session.id,
          expected_generation = 0,
          mutate = append_marker("D"),
        })
        ctx.falsy(conflict.ok, "stale generation")
        ctx.eq(conflict.error.code, "conflict")

        local after_conflict = store.read_session({ storage_root = root, session_id = session.id }).value
        ctx.eq(after_conflict.generation, 2)
        ctx.eq(markers(after_conflict).A, 1)
        ctx.eq(markers(after_conflict).B, nil)
        ctx.eq(markers(after_conflict).C, 1)
        ctx.eq(markers(after_conflict).D, nil)
        ctx.eq(after_conflict.applied_requests["req-first"].generation, 1)

        local evidence = snapshot.from_bytes("durable object").value
        local with_object = await_transaction(ctx, {
          storage_root = root,
          session_id = session.id,
          request_id = "req-object",
          mutate = append_marker("object", evidence),
        })
        ctx.truthy(with_object.ok, "object mutation")
        ctx.eq(with_object.value.generation, 3)
        ctx.eq(store.read_object({ storage_root = root }, evidence.id).value, "durable object")
        ctx.truthy(store.put_object({ storage_root = root }, evidence).ok, "deduplicated object write")

        local listed = store.list_sessions({ storage_root = root })
        ctx.truthy(listed.ok, "list after writes")
        ctx.eq(listed.value.count, 1)
        ctx.eq(listed.value.sessions[1].id, session.id)
        ctx.eq(listed.value.sessions[1].generation, 3)
        ctx.eq(vim.fn.isdirectory(root .. "/lock"), 0, "lock released")
        ctx.eq(#state_temp_files(root, session.id), 0, "no state temp files")
      end)
    end,
  },

  {
    name = "independent processes preserve both mutations and repeated request IDs stay idempotent",
    tags = { "EFW-004", "M0" },
    run = function(ctx)
      with_cleanup(function(defer)
        local parent = ctx.temp_dir("efw004-multiprocess")
        defer(function()
          ctx.rmrf(parent)
        end)
        local root = parent .. "/store"
        local session = create_session(ctx, root)

        local function spawn(marker, request_id)
          return vim.system({
            vim.v.progpath,
            "--clean",
            "--headless",
            "-l",
            ctx.plugin_root .. "/tests/fixtures/store_mutation_runner.lua",
            root,
            session.id,
            request_id,
            marker,
          }, { cwd = parent, text = true, timeout = 30000 })
        end

        local first = spawn("p1", "req-p1")
        local second = spawn("p2", "req-p2")
        local first_result = first:wait()
        local second_result = second:wait()
        ctx.eq(first_result.code, 0, "first process: " .. first_result.stderr)
        ctx.eq(second_result.code, 0, "second process: " .. second_result.stderr)

        local document = store.read_session({ storage_root = root, session_id = session.id }).value
        ctx.eq(document.generation, 2)
        ctx.eq(markers(document).p1, 1)
        ctx.eq(markers(document).p2, 1)
        ctx.truthy(document.applied_requests["req-p1"], "first request recorded")
        ctx.truthy(document.applied_requests["req-p2"], "second request recorded")

        local duplicate = spawn("p1-again", "req-p1")
        local duplicate_result = duplicate:wait()
        ctx.eq(duplicate_result.code, 0, "duplicate process")
        local after_duplicate = store.read_session({ storage_root = root, session_id = session.id }).value
        ctx.eq(after_duplicate.generation, 2)
        ctx.eq(markers(after_duplicate).p1, 1)
        ctx.eq(markers(after_duplicate)["p1-again"], nil)

        local stale = await_transaction(ctx, {
          storage_root = root,
          session_id = session.id,
          expected_generation = 1,
          mutate = append_marker("stale"),
        })
        ctx.eq(stale.error.code, "conflict")
        local final = store.read_session({ storage_root = root, session_id = session.id }).value
        ctx.eq(final.generation, 2)
        ctx.eq(markers(final).stale, nil)
        ctx.eq(vim.fn.isdirectory(root .. "/lock"), 0, "lock released after concurrency")
      end)
    end,
  },

  {
    name = "foreign locks are bounded, cancellable, and cannot be stolen or released",
    tags = { "EFW-004", "M0" },
    run = function(ctx)
      with_cleanup(function(defer)
        local parent = ctx.temp_dir("efw004-locks")
        defer(function()
          ctx.rmrf(parent)
        end)
        local root = parent .. "/store"
        local session = create_session(ctx, root)
        local lock_dir = root .. "/lock"
        local foreign = {
          token = ids.new("l"),
          pid = 999999,
          hostname = "foreign",
          acquired_at = schema.now(),
        }

        local function create_foreign_lock()
          vim.fn.mkdir(lock_dir, "p")
          vim.fn.writefile({ vim.json.encode(foreign) }, lock_dir .. "/owner.json")
        end

        create_foreign_lock()
        local status = store.lock_status({ storage_root = root })
        ctx.truthy(status.value.locked, "foreign lock visible")
        ctx.eq(status.value.owner.token, foreign.token)
        ctx.eq(status.value.abandoned, "unknown")

        local timeout = await_transaction(ctx, {
          storage_root = root,
          session_id = session.id,
          timeout_ms = 100,
          mutate = append_marker("blocked"),
        })
        ctx.eq(timeout.error.code, "lock_timeout")
        ctx.truthy(vim.fn.isdirectory(lock_dir) == 1, "lock remains after timeout")
        ctx.eq(markers(store.read_session({ storage_root = root, session_id = session.id }).value).blocked, nil)

        local wrong = store.release_lock({ storage_root = root }, ids.new("l"))
        ctx.eq(wrong.error.code, "lock_owner_mismatch")
        ctx.truthy(vim.fn.isdirectory(lock_dir) == 1, "foreign lock not released")

        local released = store.release_lock({ storage_root = root }, foreign.token)
        ctx.truthy(released.ok, "foreign lock released by its owner")
        ctx.eq(vim.fn.isdirectory(lock_dir), 0)

        create_foreign_lock()
        local cancelled = ctx.await(function(done)
          local handle = store.transaction({
            storage_root = root,
            session_id = session.id,
            timeout_ms = 3000,
            mutate = append_marker("cancelled"),
          }, done)
          vim.defer_fn(function()
            handle.cancel()
          end, 20)
          return handle
        end, 5000)
        ctx.eq(cancelled.error.code, "cancelled")
        ctx.truthy(vim.fn.isdirectory(lock_dir) == 1, "cancelled wait leaves foreign lock")
        ctx.eq(markers(store.read_session({ storage_root = root, session_id = session.id }).value).cancelled, nil)
        store.release_lock({ storage_root = root }, foreign.token)
      end)
    end,
  },

  {
    name = "injected faults preserve the previous state or leave a complete new state",
    tags = { "EFW-004", "M0" },
    run = function(ctx)
      with_cleanup(function(defer)
        local parent = ctx.temp_dir("efw004-faults")
        defer(function()
          ctx.rmrf(parent)
          store.set_fault_hook(nil)
        end)
        local root = parent .. "/store"
        local session = create_session(ctx, root)
        local evidence = snapshot.from_bytes("fault object").value

        local before_commit = {
          "before_object_write",
          "after_object_write",
          "before_state_write",
          "after_state_write",
          "before_fsync",
          "after_fsync",
          "before_rename",
        }

        for _, boundary in ipairs(before_commit) do
          local before = store.read_session({ storage_root = root, session_id = session.id }).value
          store.set_fault_hook(function(current)
            if current == boundary then
              return "injected " .. boundary
            end
          end)
          local result = await_transaction(ctx, {
            storage_root = root,
            session_id = session.id,
            mutate = append_marker(boundary, evidence),
          })
          store.set_fault_hook(nil)
          ctx.falsy(result.ok, "fault should fail: " .. boundary)
          ctx.eq(result.error.code, "injected_fault", "fault code: " .. boundary)
          local after = store.read_session({ storage_root = root, session_id = session.id })
          ctx.truthy(after.ok, "state readable after fault: " .. boundary)
          ctx.eq(after.value.generation, before.generation, "generation preserved: " .. boundary)
          ctx.eq(markers(after.value)[boundary], nil, "mutation not committed: " .. boundary)
          ctx.eq(#state_temp_files(root, session.id), 0, "temp files cleaned: " .. boundary)
          ctx.eq(vim.fn.isdirectory(root .. "/lock"), 0, "lock released after fault: " .. boundary)
        end

        store.set_fault_hook(function(boundary)
          if boundary == "after_rename" then
            return "injected after_rename"
          end
        end)
        local after_rename = await_transaction(ctx, {
          storage_root = root,
          session_id = session.id,
          mutate = append_marker("after_rename", evidence),
        })
        store.set_fault_hook(nil)
        ctx.truthy(after_rename.ok, "after_rename reports committed state")
        ctx.truthy(after_rename.value.warnings, "after_rename warning")
        local committed = store.read_session({ storage_root = root, session_id = session.id }).value
        ctx.eq(markers(committed).after_rename, 1)
        ctx.eq(vim.fn.isdirectory(root .. "/lock"), 0, "lock released after rename fault")

        store.set_fault_hook(function(boundary)
          if boundary == "before_lock_release" then
            return "injected before_lock_release"
          end
        end)
        local before_release = await_transaction(ctx, {
          storage_root = root,
          session_id = session.id,
          mutate = append_marker("before_lock_release"),
        })
        store.set_fault_hook(nil)
        ctx.truthy(before_release.ok, "before_lock_release reports committed state")
        ctx.truthy(before_release.value.warnings, "before_lock_release warning")
        local locked = store.lock_status({ storage_root = root })
        ctx.truthy(locked.value.locked, "lock retained when release is interrupted")
        if locked.value.owner and locked.value.owner.token then
          store.release_lock({ storage_root = root }, locked.value.owner.token)
        end

        store.set_fault_hook(function(boundary)
          if boundary == "after_lock_release" then
            return "injected after_lock_release"
          end
        end)
        local after_release = await_transaction(ctx, {
          storage_root = root,
          session_id = session.id,
          mutate = append_marker("after_lock_release"),
        })
        store.set_fault_hook(nil)
        ctx.truthy(after_release.ok, "after_lock_release reports committed state")
        ctx.truthy(after_release.value.warnings, "after_lock_release warning")
        ctx.eq(vim.fn.isdirectory(root .. "/lock"), 0, "lock released despite warning")
      end)
    end,
  },
}
