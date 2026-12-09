-- Atomic repository-local session store.
--
-- Reads observe one complete generation and never take a lock or create files.
-- Mutations acquire an owned repository lock with bounded asynchronous waiting,
-- reread the latest state inside the lock, apply a transform, write immutable
-- objects first, then replace state.json atomically.

local contracts = require("review.contracts")
local ids = require("review.id")
local schema = require("review.schema")
local snapshot = require("review.snapshot")

local M = {}

local DEFAULT_TIMEOUT_MS = 5000
local POLL_MS = 25
local fault_hook = nil

function M.set_fault_hook(hook)
  fault_hook = hook
end

local function fault(boundary, info)
  if fault_hook == nil then
    return nil
  end
  local ok, result = pcall(fault_hook, boundary, info)
  if not ok then
    return contracts.err("injected_fault", "fault injected at " .. boundary, {
      boundary = boundary,
      error = tostring(result),
    })
  end
  if type(result) == "string" then
    return contracts.err("injected_fault", result, { boundary = boundary })
  end
  if type(result) == "table" and result.ok == false then
    return result
  end
  return nil
end

local function absolute(path)
  local resolved = vim.fn.fnamemodify(path, ":p")
  if #resolved > 1 then
    resolved = resolved:gsub("/+$", "")
  end
  return resolved
end

function M.resolve_root(opts)
  opts = opts or {}
  local root = nil
  if opts.storage_root ~= nil then
    if type(opts.storage_root) ~= "string" or opts.storage_root == "" then
      return contracts.err("invalid_config", "storage.root must be a non-empty string")
    end
    if opts.storage_root:sub(1, 1) ~= "/" then
      return contracts.err("invalid_config", "storage.root must be an absolute path")
    end
    root = absolute(opts.storage_root)
  elseif type(opts.repository) == "table" and opts.repository.common_dir ~= nil then
    root = absolute(opts.repository.common_dir .. "/review")
  else
    return contracts.err("invalid_config", "storage root requires storage.root or repository.common_dir")
  end
  return contracts.ok(root)
end

local function ensure_dir(path)
  local created = vim.fn.mkdir(path, "p")
  if created ~= 1 and vim.fn.isdirectory(path) ~= 1 then
    return false
  end
  return true
end

local function session_dir(root, session_id)
  return root .. "/sessions/" .. session_id
end

local function state_path(root, session_id)
  return session_dir(root, session_id) .. "/state.json"
end

local function objects_dir(root)
  return root .. "/objects/sha256"
end

local function object_path(root, hash)
  return objects_dir(root) .. "/" .. hash
end

local function lock_dir(root)
  return root .. "/lock"
end

local function owner_path(root)
  return lock_dir(root) .. "/owner.json"
end

local function read_file_bytes(path)
  local fd, open_error = vim.uv.fs_open(path, "r", 438)
  if not fd then
    return nil, tostring(open_error)
  end
  local stat = vim.uv.fs_fstat(fd)
  local bytes = ""
  if stat and stat.size and stat.size > 0 then
    bytes = vim.uv.fs_read(fd, stat.size, 0)
  end
  vim.uv.fs_close(fd)
  return bytes
end

local function is_missing_error(error)
  local value = tostring(error or ""):lower()
  return value:find("enoent", 1, true) ~= nil or value:find("no such file", 1, true) ~= nil
end

local function read_json(path)
  local bytes, read_error = read_file_bytes(path)
  if not bytes then
    return nil, read_error
  end
  local ok, decoded = pcall(vim.json.decode, bytes)
  if not ok then
    return nil, "invalid JSON"
  end
  return decoded
end

local function write_all(fd, data)
  local offset = 0
  while offset < #data do
    local written, write_error = vim.uv.fs_write(fd, data, offset)
    if not written or written <= 0 then
      return nil, tostring(write_error or "short write")
    end
    offset = offset + written
  end
  return true
end

function M.read_session(opts)
  opts = opts or {}
  local root_result = M.resolve_root(opts)
  if not root_result.ok then
    return root_result
  end
  if not ids.is_valid(opts.session_id, "s") then
    return contracts.err("invalid_request", "session_id must be a session ID")
  end

  local doc, read_error = read_json(state_path(root_result.value, opts.session_id))
  if not doc then
    if is_missing_error(read_error) then
      return contracts.err("not_found", "session does not exist", { session = opts.session_id })
    end
    return contracts.err("invalid_state", "could not read session state", {
      session = opts.session_id,
      error = read_error,
    })
  end

  local valid = schema.validate_session(doc)
  if not valid.ok then
    return valid
  end
  return contracts.ok(doc)
end

function M.read_session_raw(opts)
  opts = opts or {}
  local root_result = M.resolve_root(opts)
  if not root_result.ok then
    return root_result
  end
  if not ids.is_valid(opts.session_id, "s") then
    return contracts.err("invalid_request", "session_id must be a session ID")
  end
  local doc, read_error = read_json(state_path(root_result.value, opts.session_id))
  if not doc then
    if is_missing_error(read_error) then
      return contracts.err("not_found", "session does not exist", { session = opts.session_id })
    end
    return contracts.err("invalid_state", "could not read session state", {
      session = opts.session_id,
      error = read_error,
    })
  end
  return contracts.ok(doc)
end

function M.inspect_session(opts)
  local raw = M.read_session_raw(opts)
  if not raw.ok then
    return raw
  end
  local document = raw.value
  if type(document.schema) == "number" and document.schema > schema.VERSION then
    return contracts.ok({
      document = document,
      schema = document.schema,
      read_only = true,
      reason = "newer_schema",
      supported = schema.VERSION,
    })
  end
  local valid = schema.validate_session(document)
  if not valid.ok then
    return valid
  end
  return contracts.ok({
    document = document,
    schema = document.schema,
    read_only = false,
    supported = schema.VERSION,
  })
end

function M.list_sessions(opts)
  opts = opts or {}
  local root_result = M.resolve_root(opts)
  if not root_result.ok then
    return root_result
  end
  local root = root_result.value
  local directory = root .. "/sessions"
  if vim.fn.isdirectory(directory) ~= 1 then
    return contracts.ok({ sessions = {}, count = 0 })
  end

  local names = vim.fn.readdir(directory)
  table.sort(names)
  local sessions = {}
  for _, name in ipairs(names) do
    if ids.is_valid(name, "s") and vim.fn.isdirectory(directory .. "/" .. name) == 1 then
      local result = M.read_session({ storage_root = root, session_id = name })
      if result.ok then
        sessions[#sessions + 1] = {
          id = result.value.id,
          name = result.value.name,
          generation = result.value.generation,
          updated_at = result.value.updated_at,
          source = {
            kind = result.value.source.kind,
            content_source = result.value.source.content_source,
            checkout_id = result.value.source.checkout_id,
            repository_id = result.value.source.repository_id,
            branch = result.value.source.branch,
            detached = result.value.source.detached,
            root = result.value.source.root,
            oid = result.value.source.oid,
            provider = result.value.source.provider,
          },
        }
      else
        sessions[#sessions + 1] = { id = name, error = result.error }
      end
    end
  end
  return contracts.ok({ sessions = sessions, count = #sessions })
end

function M.read_object(opts, id)
  local root_result = M.resolve_root(opts)
  if not root_result.ok then
    return root_result
  end
  if type(id) ~= "string" or not id:match("^sha256:[0-9a-f]+$") then
    return contracts.err("invalid_snapshot", "object ID must be sha256:<hex>")
  end
  local hash = id:sub(8)
  local bytes, read_error = read_file_bytes(object_path(root_result.value, hash))
  if not bytes then
    return contracts.err("unknown_snapshot", "snapshot object is not present", {
      id = id,
      error = read_error,
    })
  end
  if vim.fn.sha256(bytes) ~= hash then
    return contracts.err("snapshot_mismatch", "stored object does not match its ID", { id = id })
  end
  return contracts.ok(bytes)
end

local function write_object_atomic(root, descriptor, token)
  local hash = descriptor.hash
  local directory = objects_dir(root)
  if not ensure_dir(directory) then
    return contracts.err("store_io_error", "could not create object directory", { path = directory })
  end
  local target = object_path(root, hash)
  if vim.uv.fs_stat(target) then
    return contracts.ok(descriptor.id)
  end

  local before = fault("before_object_write", { id = descriptor.id, path = target })
  if before then
    return before
  end

  local temp = target .. ".tmp." .. token
  local fd, open_error = vim.uv.fs_open(temp, "w", 420)
  if not fd then
    return contracts.err("store_io_error", "could not create object temp file", {
      path = temp,
      error = tostring(open_error),
    })
  end
  local ok, write_error = write_all(fd, descriptor.bytes)
  if not ok then
    vim.uv.fs_close(fd)
    vim.uv.fs_unlink(temp)
    return contracts.err("store_io_error", "could not write object", {
      path = temp,
      error = write_error,
    })
  end
  local fsync_ok, fsync_error = vim.uv.fs_fsync(fd)
  vim.uv.fs_close(fd)
  if not fsync_ok then
    vim.uv.fs_unlink(temp)
    return contracts.err("store_io_error", "could not flush object", {
      path = temp,
      error = tostring(fsync_error),
    })
  end
  local renamed, rename_error = vim.uv.fs_rename(temp, target)
  if not renamed then
    vim.uv.fs_unlink(temp)
    return contracts.err("store_io_error", "could not publish object", {
      path = target,
      error = tostring(rename_error),
    })
  end

  local after = fault("after_object_write", { id = descriptor.id, path = target })
  if after then
    return after
  end
  return contracts.ok(descriptor.id)
end

function M.put_object(opts, descriptor)
  local root_result = M.resolve_root(opts)
  if not root_result.ok then
    return root_result
  end
  local valid = snapshot.validate_descriptor(descriptor)
  if not valid.ok then
    return valid
  end
  if descriptor.availability == "unavailable" then
    return contracts.err("unavailable_snapshot", "cannot store unavailable snapshot bytes")
  end
  return write_object_atomic(root_result.value, descriptor, ids.new("l"))
end

local function write_state_atomic(root, session_id, doc, token)
  local directory = session_dir(root, session_id)
  if not ensure_dir(directory) then
    return contracts.err("store_io_error", "could not create session directory", { path = directory })
  end
  local target = state_path(root, session_id)
  local temp = target .. ".tmp." .. token
  local data
  do
    local encoded, encode_error = pcall(vim.json.encode, doc)
    if not encoded then
      return contracts.err("invalid_state", "could not encode session state", {
        session = session_id,
        error = tostring(encode_error),
      })
    end
    data = encode_error
  end

  local before = fault("before_state_write", { session = session_id, path = target })
  if before then
    return before
  end

  local fd, open_error = vim.uv.fs_open(temp, "w", 420)
  if not fd then
    return contracts.err("store_io_error", "could not create state temp file", {
      path = temp,
      error = tostring(open_error),
    })
  end

  local function cleanup()
    pcall(vim.uv.fs_close, fd)
    pcall(vim.uv.fs_unlink, temp)
  end

  local ok, write_error = write_all(fd, data)
  if not ok then
    cleanup()
    return contracts.err("store_io_error", "could not write state", { path = temp, error = write_error })
  end

  local after_write = fault("after_state_write", { session = session_id, path = temp })
  if after_write then
    cleanup()
    return after_write
  end

  local before_fsync = fault("before_fsync", { session = session_id, path = temp })
  if before_fsync then
    cleanup()
    return before_fsync
  end
  local fsync_ok, fsync_error = vim.uv.fs_fsync(fd)
  if not fsync_ok then
    cleanup()
    return contracts.err("store_io_error", "could not flush state", {
      path = temp,
      error = tostring(fsync_error),
    })
  end
  local after_fsync = fault("after_fsync", { session = session_id, path = temp })
  if after_fsync then
    cleanup()
    return after_fsync
  end

  vim.uv.fs_close(fd)

  local before_rename = fault("before_rename", { session = session_id, path = target })
  if before_rename then
    pcall(vim.uv.fs_unlink, temp)
    return before_rename
  end
  local renamed, rename_error = vim.uv.fs_rename(temp, target)
  if not renamed then
    pcall(vim.uv.fs_unlink, temp)
    return contracts.err("store_io_error", "could not replace state atomically", {
      path = target,
      error = tostring(rename_error),
    })
  end

  local dir_fd = vim.uv.fs_open(directory, "r", 0)
  if dir_fd then
    pcall(vim.uv.fs_fsync, dir_fd)
    vim.uv.fs_close(dir_fd)
  end

  local after_rename = fault("after_rename", { session = session_id, path = target })
  if after_rename then
    after_rename.error.details = after_rename.error.details or {}
    after_rename.error.details.committed = true
    return after_rename
  end
  return contracts.ok({ committed = true })
end

local function write_owner(root, token)
  local owner = {
    token = token,
    pid = vim.uv.os_getpid(),
    hostname = tostring(vim.uv.os_gethostname() or ""),
    acquired_at = schema.now(),
  }
  local data = vim.json.encode(owner)
  local path = owner_path(root)
  local fd, open_error = vim.uv.fs_open(path, "w", 420)
  if not fd then
    return nil, tostring(open_error)
  end
  local ok, write_error = write_all(fd, data)
  if not ok then
    vim.uv.fs_close(fd)
    vim.uv.fs_unlink(path)
    return nil, write_error
  end
  local fsync_ok, fsync_error = vim.uv.fs_fsync(fd)
  vim.uv.fs_close(fd)
  if not fsync_ok then
    vim.uv.fs_unlink(path)
    return nil, tostring(fsync_error)
  end
  return owner
end

local function acquire_root(root, token)
  if not ensure_dir(root) then
    return nil, contracts.err("store_io_error", "could not create storage root", { path = root })
  end
  local created, mkdir_error = vim.uv.fs_mkdir(lock_dir(root), 448)
  if created then
    local owner, owner_error = write_owner(root, token)
    if not owner then
      pcall(vim.uv.fs_unlink, owner_path(root))
      pcall(vim.uv.fs_rmdir, lock_dir(root))
      return nil, contracts.err("store_io_error", "could not write lock owner", {
        error = tostring(owner_error),
      })
    end
    return owner
  end

  if tostring(mkdir_error):upper():find("EEXIST", 1, true) then
    local owner = read_json(owner_path(root))
    return nil, "busy", owner
  end
  return nil, contracts.err("store_io_error", "could not create lock directory", {
    path = lock_dir(root),
    error = tostring(mkdir_error),
  })
end

local function release_root(root, token)
  if vim.fn.isdirectory(lock_dir(root)) ~= 1 then
    return contracts.ok({ released = false })
  end
  local owner, owner_error = read_json(owner_path(root))
  if not owner then
    return contracts.err("lock_owner_mismatch", "lock owner cannot be verified", {
      error = owner_error,
      lock_dir = lock_dir(root),
    })
  end
  if owner.token ~= token then
    return contracts.err("lock_owner_mismatch", "lock is owned by another process", {
      owner = owner,
      expected_token = token,
    })
  end

  local before = fault("before_lock_release", { token = token })
  if before then
    return before
  end
  local unlinked, unlink_error = vim.uv.fs_unlink(owner_path(root))
  if not unlinked then
    return contracts.err("store_io_error", "could not remove lock owner", {
      error = tostring(unlink_error),
    })
  end
  local removed, remove_error = vim.uv.fs_rmdir(lock_dir(root))
  if not removed then
    return contracts.err("store_io_error", "could not remove lock directory", {
      error = tostring(remove_error),
    })
  end
  local after = fault("after_lock_release", { token = token })
  if after then
    after.error.details = after.error.details or {}
    after.error.details.released = true
    return after
  end
  return contracts.ok({ released = true })
end

function M.migrate_session(opts, callback)
  opts = opts or {}
  local root_result = M.resolve_root(opts)
  if not root_result.ok then
    callback(root_result)
    return nil
  end
  if not ids.is_valid(opts.session_id, "s") then
    callback(contracts.err("invalid_request", "migrate_session requires a session ID"))
    return nil
  end
  local root = root_result.value
  local token = ids.new("l")
  local owner, acquire_error = acquire_root(root, token)
  if owner == nil then
    if acquire_error == "busy" then
      callback(contracts.err("lock_timeout", "store is locked by another operation"))
    else
      callback(acquire_error)
    end
    return nil
  end
  local raw = read_json(state_path(root, opts.session_id))
  if not raw then
    release_root(root, token)
    callback(contracts.err("not_found", "session does not exist", { session = opts.session_id }))
    return nil
  end
  if type(raw.schema) == "number" and raw.schema > schema.VERSION then
    release_root(root, token)
    callback(contracts.err("unsupported_schema", "newer session schemas are read-only", {
      found = raw.schema,
      supported = schema.VERSION,
      read_only = true,
      reason = "newer_schema",
    }))
    return nil
  end
  if raw.schema == schema.VERSION then
    release_root(root, token)
    callback(contracts.ok({
      session = raw,
      migrated = false,
      from = raw.schema,
      to = schema.VERSION,
    }))
    return nil
  end
  local migrated = schema.migrate(raw)
  if not migrated.ok then
    release_root(root, token)
    callback(migrated)
    return nil
  end
  local backup = state_path(root, opts.session_id)
    .. ".bak."
    .. tostring(raw.schema)
    .. "."
    .. tostring(os.time())
  local copied, copy_error = vim.uv.fs_copyfile(state_path(root, opts.session_id), backup)
  if not copied then
    release_root(root, token)
    callback(contracts.err("store_io_error", "could not create migration backup", {
      backup = backup,
      error = tostring(copy_error),
    }))
    return nil
  end
  local written = write_state_atomic(root, opts.session_id, migrated.value, token)
  local released = release_root(root, token)
  if not written.ok then
    callback(written)
    return nil
  end
  if not released.ok then
    callback(released)
    return nil
  end
  callback(contracts.ok({
    session = migrated.value,
    migrated = true,
    from = raw.schema,
    to = schema.VERSION,
    backup = backup,
  }))
  return nil
end

function M.release_lock(opts, token)
  local root_result = M.resolve_root(opts)
  if not root_result.ok then
    return root_result
  end
  if type(token) ~= "string" or token == "" then
    return contracts.err("invalid_request", "lock token is required")
  end
  return release_root(root_result.value, token)
end

-- Explicit session deletion for the clear command. Bindings for the deleted
-- session are removed; objects and owned Git resources are left for maintenance
-- GC, which can verify reachability under fresh state.
function M.delete_session(opts)
  opts = opts or {}
  local root_result = M.resolve_root(opts)
  if not root_result.ok then
    return root_result
  end
  if not ids.is_valid(opts.session_id, "s") then
    return contracts.err("invalid_request", "delete_session requires a session ID")
  end
  local root = root_result.value
  local target = session_dir(root, opts.session_id)
  if vim.fn.isdirectory(target) ~= 1 then
    return contracts.err("not_found", "session does not exist", { session = opts.session_id })
  end
  local token = ids.new("l")
  local owner, acquire_error = acquire_root(root, token)
  if owner == nil then
    if acquire_error == "busy" then
      return contracts.err("lock_timeout", "store is locked by another operation")
    end
    return acquire_error
  end
  local removed = vim.fn.delete(target, "rf")
  if removed ~= 0 then
    release_root(root, token)
    return contracts.err("store_io_error", "could not remove session directory", { path = target })
  end
  local bindings = root .. "/bindings"
  if vim.fn.isdirectory(bindings) == 1 then
    for _, name in ipairs(vim.fn.readdir(bindings)) do
      if name:match("%.json$") then
        local path = bindings .. "/" .. name
        local binding = read_json(path)
        if type(binding) == "table" and binding.session_id == opts.session_id then
          vim.uv.fs_unlink(path)
        end
      end
    end
  end
  local released = release_root(root, token)
  if not released.ok then
    return released
  end
  return contracts.ok({
    session_id = opts.session_id,
    removed = true,
    path = target,
    released = released.value.released,
  })
end

function M.lock_status(opts)
  local root_result = M.resolve_root(opts)
  if not root_result.ok then
    return root_result
  end
  local root = root_result.value
  if vim.fn.isdirectory(lock_dir(root)) ~= 1 then
    return contracts.ok({ locked = false })
  end
  local owner, owner_error = read_json(owner_path(root))
  return contracts.ok({
    locked = true,
    owner = owner,
    abandoned = "unknown",
    note = "age alone never proves a lock is abandoned",
    error = owner and nil or owner_error,
  })
end

-- Mutation callback contract:
--   mutate(document_copy, ctx) -> Result<{ document = new_document, value = ... }>
-- ctx.put_object(snapshot_descriptor) writes immutable content under the lock.
function M.transaction(spec, callback)
  if type(callback) ~= "function" then
    error("store.transaction: callback must be a function", 2)
  end

  local completed = false
  local cancelled = false
  local timer = nil
  local handle = {}

  local function stop_timer()
    if timer then
      if not timer:is_closing() then
        timer:stop()
        timer:close()
      end
      timer = nil
    end
  end

  local function finish(result)
    if completed then
      return
    end
    completed = true
    stop_timer()
    callback(result)
  end

  function handle.cancel()
    if completed or cancelled then
      return false
    end
    cancelled = true
    finish(contracts.err("cancelled", "store transaction cancelled"))
    return true
  end

  function handle.is_cancelled()
    return cancelled
  end

  if type(spec) ~= "table" or type(spec.mutate) ~= "function" then
    finish(contracts.err("invalid_request", "transaction requires a mutate function"))
    return handle
  end
  if not ids.is_valid(spec.session_id, "s") then
    finish(contracts.err("invalid_request", "transaction requires a session ID"))
    return handle
  end
  if spec.request_id ~= nil and (type(spec.request_id) ~= "string" or spec.request_id == "") then
    finish(contracts.err("invalid_request", "request_id must be a non-empty string"))
    return handle
  end
  if spec.expected_generation ~= nil
    and (type(spec.expected_generation) ~= "number"
      or spec.expected_generation ~= math.floor(spec.expected_generation)
      or spec.expected_generation < 0)
  then
    finish(contracts.err("invalid_request", "expected_generation must be a non-negative integer"))
    return handle
  end
  if spec.timeout_ms ~= nil
    and (type(spec.timeout_ms) ~= "number" or spec.timeout_ms < 0)
  then
    finish(contracts.err("invalid_request", "timeout_ms must be a non-negative number"))
    return handle
  end

  local root_result = M.resolve_root(spec)
  if not root_result.ok then
    finish(root_result)
    return handle
  end
  local root = root_result.value
  local session_id = spec.session_id
  local token = ids.new("l")
  local timeout_ms = spec.timeout_ms or DEFAULT_TIMEOUT_MS
  local started = vim.uv.hrtime()

  local function release_and_finish(result, committed)
    local release = release_root(root, token)
    if not release.ok then
      if result.ok then
        result.value.warnings = result.value.warnings or {}
        result.value.warnings[#result.value.warnings + 1] = {
          code = release.error.code,
          message = release.error.message,
          details = release.error.details,
        }
      else
        result.error.details = result.error.details or {}
        result.error.details.lock_release_error = {
          code = release.error.code,
          message = release.error.message,
          details = release.error.details,
        }
      end
    end
    finish(result)
  end

  local function run_mutation()
    local existing, read_error = read_json(state_path(root, session_id))
    local is_new = false
    local doc = nil

    if existing then
      local valid = schema.validate_session(existing)
      if not valid.ok then
        release_and_finish(valid, false)
        return
      end
      doc = existing
    elseif is_missing_error(read_error) and spec.initial_document ~= nil then
      doc = vim.deepcopy(spec.initial_document)
      if doc.id ~= session_id then
        release_and_finish(contracts.err("invalid_request", "initial document ID does not match session ID"), false)
        return
      end
      doc.generation = 0
      local valid = schema.validate_session(doc)
      if not valid.ok then
        release_and_finish(valid, false)
        return
      end
      is_new = true
    elseif is_missing_error(read_error) then
      release_and_finish(contracts.err("not_found", "session does not exist", { session = session_id }), false)
      return
    else
      release_and_finish(contracts.err("invalid_state", "could not read session state", {
        session = session_id,
        error = read_error,
      }), false)
      return
    end

    if spec.expected_generation ~= nil and doc.generation ~= spec.expected_generation then
      release_and_finish(contracts.err("conflict", "session generation changed", {
        expected = spec.expected_generation,
        actual = doc.generation,
      }), false)
      return
    end

    if spec.request_id ~= nil then
      doc.applied_requests = doc.applied_requests or {}
      local previous = doc.applied_requests[spec.request_id]
      if previous then
        release_and_finish(contracts.ok({
          document = doc,
          generation = doc.generation,
          duplicate = true,
          value = previous.result,
        }), false)
        return
      end
    end

    local ctx = {
      root = root,
      session_id = session_id,
      generation = doc.generation,
      request_id = spec.request_id,
      put_object = function(descriptor)
        return write_object_atomic(root, descriptor, token)
      end,
    }

    local mutation = spec.mutate(vim.deepcopy(doc), ctx)
    if not contracts.is_result(mutation) then
      release_and_finish(contracts.err("invalid_request", "mutation must return a Result"), false)
      return
    end
    if not mutation.ok then
      release_and_finish(mutation, false)
      return
    end

    local payload = mutation.value
    local new_doc = nil
    local result_value = nil
    if type(payload) == "table" and type(payload.document) == "table" then
      new_doc = payload.document
      result_value = payload.value
    elseif type(payload) == "table" and payload.schema ~= nil then
      new_doc = payload
    else
      release_and_finish(
        contracts.err("invalid_request", "mutation must return { document = session }"),
        false
      )
      return
    end

    if new_doc.id ~= session_id then
      release_and_finish(contracts.err("invalid_request", "mutated document ID changed"), false)
      return
    end

    local generation = is_new and 0 or (doc.generation + 1)
    new_doc.generation = generation
    new_doc.updated_at = schema.now()
    new_doc.applied_requests = new_doc.applied_requests or {}
    if spec.request_id ~= nil then
      new_doc.applied_requests[spec.request_id] = {
        generation = generation,
        at = schema.now(),
        result = result_value,
      }
    end

    local valid = schema.validate_session(new_doc)
    if not valid.ok then
      release_and_finish(valid, false)
      return
    end

    local written = write_state_atomic(root, session_id, new_doc, token)
    if not written.ok then
      if written.error.details and written.error.details.committed then
        release_and_finish(contracts.ok({
          document = new_doc,
          generation = generation,
          value = result_value,
          warnings = {
            {
              code = written.error.code,
              message = written.error.message,
              details = written.error.details,
            },
          },
        }), true)
      else
        release_and_finish(written, false)
      end
      return
    end

    release_and_finish(contracts.ok({
      document = new_doc,
      generation = generation,
      value = result_value,
    }), true)
  end

  local function attempt()
    if completed then
      return
    end
    local owner, busy, owner_info = acquire_root(root, token)
    if owner then
      run_mutation()
      return
    end
    if busy == "busy" then
      local elapsed = (vim.uv.hrtime() - started) / 1000000
      if elapsed >= timeout_ms then
        finish(contracts.err("lock_timeout", "timed out waiting for repository lock", {
          waited_ms = math.floor(elapsed),
          owner = owner_info,
        }))
      else
        timer = vim.uv.new_timer()
        local current = timer
        current:start(POLL_MS, 0, vim.schedule_wrap(function()
          if timer == current then
            timer = nil
          end
          if not current:is_closing() then
            current:stop()
            current:close()
          end
          attempt()
        end))
      end
      return
    end
    finish(busy)
  end

  attempt()
  return handle
end

return M
