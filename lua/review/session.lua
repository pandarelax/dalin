-- Session identity, revisions, comparison targets, and per-checkout bindings.
--
-- Local sessions are bound per checkout by an independently atomic binding
-- file. Session IDs are opaque and never embed branch names or head SHAs.
-- Refresh appends immutable revisions and never rewrites an existing manifest.

local contracts = require("review.contracts")
local git = require("review.git")
local ids = require("review.id")
local schema = require("review.schema")
local snapshot = require("review.snapshot")
local store = require("review.store")

local M = {}

local function read_file_bytes(path)
  local fd = vim.uv.fs_open(path, "r", 438)
  if not fd then
    return nil
  end
  local stat = vim.uv.fs_fstat(fd)
  local bytes = ""
  if stat and stat.size and stat.size > 0 then
    bytes = vim.uv.fs_read(fd, stat.size, 0)
  end
  vim.uv.fs_close(fd)
  return bytes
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

local function ensure_dir(path)
  local created = vim.fn.mkdir(path, "p")
  if created ~= 1 and vim.fn.isdirectory(path) ~= 1 then
    return false
  end
  return true
end

local function binding_dir(root)
  return root .. "/bindings"
end

function M.binding_file(root, checkout_id)
  return binding_dir(root) .. "/" .. checkout_id .. ".json"
end

local function load_binding(root, checkout_id)
  local path = M.binding_file(root, checkout_id)
  local bytes = read_file_bytes(path)
  if not bytes then
    return nil
  end
  local ok, binding = pcall(vim.json.decode, bytes)
  if not ok or type(binding) ~= "table" then
    return nil, "invalid JSON"
  end
  if binding.schema ~= 1
    or binding.checkout_id ~= checkout_id
    or not ids.is_valid(binding.session_id, "s")
  then
    return nil, "invalid binding fields"
  end
  return binding
end

local function write_binding(root, repository, session_id)
  local directory = binding_dir(root)
  if not ensure_dir(directory) then
    return contracts.err("store_io_error", "could not create bindings directory", { path = directory })
  end

  local binding = {
    schema = 1,
    checkout_id = repository.checkout_id,
    repository_id = repository.repository_id,
    session_id = session_id,
    root = repository.root,
    git_dir = repository.git_dir,
    common_dir = repository.common_dir,
    branch = repository.context.branch,
    detached = repository.context.detached,
    head_oid = repository.context.head_oid,
    bound_at = schema.now(),
  }

  local encoded, encode_error = pcall(vim.json.encode, binding)
  if not encoded then
    return contracts.err("invalid_state", "could not encode binding", {
      error = tostring(encode_error),
    })
  end

  local target = M.binding_file(root, repository.checkout_id)
  local temp = target .. ".tmp." .. ids.new("l")
  local fd, open_error = vim.uv.fs_open(temp, "w", 420)
  if not fd then
    return contracts.err("store_io_error", "could not create binding temp file", {
      path = temp,
      error = tostring(open_error),
    })
  end
  local ok, write_error = write_all(fd, encode_error)
  if not ok then
    vim.uv.fs_close(fd)
    vim.uv.fs_unlink(temp)
    return contracts.err("store_io_error", "could not write binding", { error = write_error })
  end
  local fsync_ok, fsync_error = vim.uv.fs_fsync(fd)
  vim.uv.fs_close(fd)
  if not fsync_ok then
    vim.uv.fs_unlink(temp)
    return contracts.err("store_io_error", "could not flush binding", {
      error = tostring(fsync_error),
    })
  end
  local renamed, rename_error = vim.uv.fs_rename(temp, target)
  if not renamed then
    vim.uv.fs_unlink(temp)
    return contracts.err("store_io_error", "could not publish binding", {
      error = tostring(rename_error),
    })
  end
  return contracts.ok(binding)
end

function M.read_binding(opts)
  opts = opts or {}
  local root_result = store.resolve_root(opts)
  if not root_result.ok then
    return root_result
  end
  local checkout_id = opts.checkout_id
  if checkout_id == nil and type(opts.repository) == "table" then
    checkout_id = opts.repository.checkout_id
  end
  if type(checkout_id) ~= "string" or checkout_id == "" then
    return contracts.err("invalid_request", "checkout_id is required")
  end
  local binding, binding_error = load_binding(root_result.value, checkout_id)
  if not binding then
    if binding_error then
      return contracts.err("binding_invalid", "binding file is not valid", {
        checkout_id = checkout_id,
        error = binding_error,
      })
    end
    return contracts.err("no_binding", "checkout has no active session binding", {
      checkout_id = checkout_id,
    })
  end
  return contracts.ok(binding)
end

function M.current(opts)
  opts = opts or {}
  local binding_result = M.read_binding(opts)
  if not binding_result.ok then
    return binding_result
  end
  local root_result = store.resolve_root(opts)
  if not root_result.ok then
    return root_result
  end
  local session_result = store.read_session({
    storage_root = root_result.value,
    session_id = binding_result.value.session_id,
  })
  if not session_result.ok then
    return contracts.err("binding_stale", "bound session cannot be loaded", {
      binding = binding_result.value,
      error = session_result.error,
    })
  end
  return contracts.ok({ binding = binding_result.value, session = session_result.value })
end

function M.list(opts)
  return store.list_sessions(opts)
end

function M.get(opts)
  return store.read_session(opts)
end

local function async_handle(callback)
  local completed = false
  local cancelled = false
  local current = nil
  local handle = {}

  local function finish(result)
    if completed then
      return
    end
    completed = true
    callback(result)
  end

  function handle.finish(result)
    finish(result)
  end

  function handle.set(inner)
    if completed or cancelled then
      if inner and inner.cancel then
        inner.cancel()
      end
      return
    end
    current = inner
  end

  function handle.cancel()
    if completed or cancelled then
      return false
    end
    cancelled = true
    if current then
      current.cancel()
    end
    finish(contracts.err("cancelled", "session operation cancelled"))
    return true
  end

  function handle.is_cancelled()
    return cancelled
  end

  function handle.is_done()
    return completed
  end

  return handle
end

local function branch_mismatch(session, repository)
  if session.source.kind ~= "local" then
    return false
  end
  return (session.source.branch or nil) ~= (repository.context.branch or nil)
    or (session.source.detached or false) ~= (repository.context.detached or false)
end

local function candidates_for(root, repository)
  local listed = store.list_sessions({ storage_root = root })
  if not listed.ok then
    return {}
  end
  local candidates = {}
  for _, summary in ipairs(listed.value.sessions) do
    local source = summary.source
    if source and source.kind == "local" then
      local missing_root = type(source.root) == "string" and vim.uv.fs_stat(source.root) == nil
      if source.checkout_id == repository.checkout_id
        or source.repository_id == repository.repository_id
        or source.root == repository.root
        or missing_root
      then
        candidates[#candidates + 1] = summary
      end
    end
  end
  return candidates
end

local function invalid_context(session, repository)
  if session.source.kind ~= "local" then
    return nil
  end
  if session.source.checkout_id ~= repository.checkout_id then
    return contracts.err("checkout_mismatch", "session belongs to a different checkout", {
      session_checkout = session.source.checkout_id,
      current_checkout = repository.checkout_id,
      session_root = session.source.root,
      current_root = repository.root,
    })
  end
  if branch_mismatch(session, repository) then
    return contracts.err("branch_changed", "session context branch changed", {
      session_branch = session.source.branch,
      current_branch = repository.context.branch,
      session_detached = session.source.detached,
      current_detached = repository.context.detached,
    })
  end
  return nil
end

local function local_source(repository, content_source)
  return {
    kind = "local",
    content_source = content_source,
    checkout_id = repository.checkout_id,
    repository_id = repository.repository_id,
    root = repository.root,
    git_dir = repository.git_dir,
    common_dir = repository.common_dir,
    branch = repository.context.branch,
    detached = repository.context.detached,
    head_oid = repository.context.head_oid,
    object_format = repository.object_format,
  }
end

local function commit_source(repository, oid)
  return {
    kind = "commit",
    content_source = "commit",
    oid = oid,
    repository_id = repository.repository_id,
    root = repository.root,
    git_dir = repository.git_dir,
    common_dir = repository.common_dir,
    object_format = repository.object_format,
  }
end

local function auto_name(repository)
  local label = repository.context.branch or "detached"
  return "review " .. label .. " " .. os.date("!%Y-%m-%dT%H:%M:%SZ")
end

-- Build a schema revision plus snapshot descriptors for worktree content.
local function make_revision(comparison)
  local files = {}
  local snapshots = {}

  for _, entry in ipairs(comparison.files) do
    local path = entry.path_new or entry.path_old
    local version = entry.new_version or entry.old_version
    local snapshot_id = nil

    if entry.path_new and entry.new_version and entry.new_version:match("^sha256:") then
      local candidate = snapshot.read_file(comparison.repository.root .. "/" .. entry.path_new, {
        source = "worktree",
        path = entry.path_new,
      })
      if candidate.ok and candidate.value.id == entry.new_version then
        snapshot_id = candidate.value.id
        snapshots[#snapshots + 1] = candidate.value
      end
    end

    files[#files + 1] = {
      path = path,
      side = "content",
      snapshot_id = snapshot_id,
      version = version,
      mode = entry.new_mode or entry.old_mode,
    }
  end

  local revision = schema.new_revision({
    content_source = comparison.comparison.content_source,
    source_head_oid = comparison.comparison.head_oid,
    base_ref = comparison.comparison.base_ref,
    base_oid = comparison.comparison.base_oid,
    head_oid = comparison.comparison.head_oid,
    merge_base_oid = comparison.comparison.policy == "merge-base"
        and comparison.comparison.base_oid
      or nil,
    policy = comparison.comparison.policy,
    files = files,
  })
  if not revision.ok then
    return revision
  end
  return contracts.ok({ revision = revision.value, snapshots = snapshots })
end

local function revision_signature(revision)
  local parts = {
    revision.content_source or "",
    revision.base_oid or "",
    revision.head_oid or "",
    revision.policy or "",
  }
  local files = {}
  for _, file in ipairs(revision.files or {}) do
    files[#files + 1] = table.concat({
      file.path or "",
      file.side or "",
      file.version or "",
      file.mode or "",
      file.snapshot_id or "",
    }, "\0")
  end
  table.sort(files)
  parts[#parts + 1] = table.concat(files, "\1")
  return table.concat(parts, "\2")
end

local function find_revision(document, revision_id)
  for _, revision in ipairs(document.revisions) do
    if revision.id == revision_id then
      return revision
    end
  end
  return nil
end

local function comparison_equal(left, right)
  return left.content_source == right.content_source
    and (left.base_ref or nil) == (right.base_ref or nil)
    and (left.base_oid or nil) == (right.base_oid or nil)
    and (left.head_oid or nil) == (right.head_oid or nil)
    and (left.policy or nil) == (right.policy or nil)
end

local function bind_and_finish(operation, root, repository, session)
  local bound = write_binding(root, repository, session.id)
  if not bound.ok then
    operation.finish(bound)
    return
  end
  operation.finish(contracts.ok(session))
end

local function put_snapshots(ctx, snapshots)
  for _, descriptor in ipairs(snapshots) do
    local stored = ctx.put_object(descriptor)
    if not stored.ok then
      return stored
    end
  end
  return nil
end

local function rebind_context(operation, root, repository, session)
  local handle = store.transaction({
    storage_root = root,
    session_id = session.id,
    expected_generation = session.generation,
    mutate = function(document)
      if document.source.kind == "local" then
        document.source.checkout_id = repository.checkout_id
        document.source.repository_id = repository.repository_id
        document.source.root = repository.root
        document.source.git_dir = repository.git_dir
        document.source.common_dir = repository.common_dir
        document.source.branch = repository.context.branch
        document.source.detached = repository.context.detached
        document.source.head_oid = repository.context.head_oid
      else
        document.source.repository_id = repository.repository_id
        document.source.root = repository.root
        document.source.git_dir = repository.git_dir
        document.source.common_dir = repository.common_dir
      end
      return contracts.ok({ document = document })
    end,
  }, function(result)
    if operation.is_cancelled() or operation.is_done() then
      return
    end
    if not result.ok then
      operation.finish(result)
      return
    end
    bind_and_finish(operation, root, repository, result.value.document)
  end)
  operation.set(handle)
end

local function create_local(operation, root, repository, opts)
  local content_source = opts.content_source or "worktree"
  if content_source ~= "worktree" and content_source ~= "index" then
    operation.finish(contracts.err("invalid_request", "local content source must be worktree or index"))
    return
  end

  local compare = git.compare({
    repository = repository,
    content_source = content_source,
    base = opts.base,
  }, function(result)
    if operation.is_cancelled() or operation.is_done() then
      return
    end
    if not result.ok then
      operation.finish(result)
      return
    end
    local built = make_revision(result.value)
    if not built.ok then
      operation.finish(built)
      return
    end
    local created = schema.new_session({
      name = opts.name or auto_name(repository),
      source = local_source(repository, content_source),
      comparison = result.value.comparison,
      revisions = { built.value.revision },
      current_revision_id = built.value.revision.id,
    })
    if not created.ok then
      operation.finish(created)
      return
    end
    local session = created.value
    local transaction = store.transaction({
      storage_root = root,
      session_id = session.id,
      initial_document = session,
      mutate = function(document, ctx)
        local put_error = put_snapshots(ctx, built.value.snapshots)
        if put_error then
          return put_error
        end
        return contracts.ok({ document = document })
      end,
    }, function(stored)
      if operation.is_cancelled() or operation.is_done() then
        return
      end
      if not stored.ok then
        operation.finish(stored)
        return
      end
      bind_and_finish(operation, root, repository, stored.value.document)
    end)
    operation.set(transaction)
  end)
  operation.set(compare)
end

local function create_commit(operation, root, repository, opts)
  if type(opts.head) ~= "string" or opts.head == "" then
    operation.finish(contracts.err("invalid_request", "commit start requires a head revision"))
    return
  end
  local compare = git.compare({
    repository = repository,
    content_source = "commit",
    head = opts.head,
    base = opts.base,
  }, function(result)
    if operation.is_cancelled() or operation.is_done() then
      return
    end
    if not result.ok then
      operation.finish(result)
      return
    end
    local built = make_revision(result.value)
    if not built.ok then
      operation.finish(built)
      return
    end
    local created = schema.new_session({
      name = opts.name or auto_name(repository),
      source = commit_source(repository, result.value.comparison.head_oid),
      comparison = result.value.comparison,
      revisions = { built.value.revision },
      current_revision_id = built.value.revision.id,
    })
    if not created.ok then
      operation.finish(created)
      return
    end
    local transaction = store.transaction({
      storage_root = root,
      session_id = created.value.id,
      initial_document = created.value,
      mutate = function(document, ctx)
        local put_error = put_snapshots(ctx, built.value.snapshots)
        if put_error then
          return put_error
        end
        return contracts.ok({ document = document })
      end,
    }, function(stored)
      if operation.is_cancelled() or operation.is_done() then
        return
      end
      if not stored.ok then
        operation.finish(stored)
        return
      end
      bind_and_finish(operation, root, repository, stored.value.document)
    end)
    operation.set(transaction)
  end)
  operation.set(compare)
end

local function start_local(operation, root, repository, opts)
  local binding, binding_error = load_binding(root, repository.checkout_id)
  if binding_error and not opts.new then
    operation.finish(contracts.err("binding_invalid", "checkout binding is not valid", {
      checkout_id = repository.checkout_id,
      error = binding_error,
    }))
    return
  end

  if binding and not opts.new then
    local loaded = store.read_session({ storage_root = root, session_id = binding.session_id })
    if not loaded.ok then
      operation.finish(contracts.err("binding_stale", "bound session cannot be loaded", {
        binding = binding,
        error = loaded.error,
      }))
      return
    end
    local session = loaded.value
    if session.source.kind ~= "local" then
      operation.finish(contracts.err("selection_required", "bound session is not a local review", {
        binding = binding,
        candidates = candidates_for(root, repository),
      }))
      return
    end
    if session.source.checkout_id ~= repository.checkout_id and not opts.resume then
      operation.finish(contracts.err("checkout_mismatch", "bound session belongs to another checkout", {
        session_checkout = session.source.checkout_id,
        current_checkout = repository.checkout_id,
        binding = binding,
      }))
      return
    end
    if branch_mismatch(session, repository) and not opts.resume then
      operation.finish(contracts.err("branch_changed", "checkout branch changed; explicit resume required", {
        binding = binding,
        session_branch = session.source.branch,
        current_branch = repository.context.branch,
        candidates = candidates_for(root, repository),
      }))
      return
    end
    if branch_mismatch(session, repository) or session.source.checkout_id ~= repository.checkout_id then
      rebind_context(operation, root, repository, session)
      return
    end
    bind_and_finish(operation, root, repository, session)
    return
  end

  if not opts.new then
    local candidates = candidates_for(root, repository)
    if #candidates > 0 then
      operation.finish(contracts.err("selection_required", "checkout has sessions but no binding", {
        checkout_id = repository.checkout_id,
        candidates = candidates,
      }))
      return
    end
  end

  create_local(operation, root, repository, opts)
end

local function start_commit(operation, root, repository, opts)
  local binding = load_binding(root, repository.checkout_id)
  if binding and not opts.new then
    local loaded = store.read_session({ storage_root = root, session_id = binding.session_id })
    if loaded.ok
      and loaded.value.source.kind == "commit"
      and (opts.head == nil or opts.head == loaded.value.source.oid)
    then
      bind_and_finish(operation, root, repository, loaded.value)
      return
    end
  end
  create_commit(operation, root, repository, opts)
end

function M.start(opts, callback)
  opts = opts or {}
  local operation = async_handle(callback)

  local function with_repository(repository)
    local root_result = store.resolve_root({
      storage_root = opts.storage_root,
      repository = repository,
    })
    if not root_result.ok then
      operation.finish(root_result)
      return
    end
    local root = root_result.value

    if opts.session_id ~= nil then
      local loaded = store.read_session({ storage_root = root, session_id = opts.session_id })
      if not loaded.ok then
        operation.finish(loaded)
        return
      end
      local session = loaded.value
      if session.source.kind == "local" then
        if session.source.checkout_id ~= repository.checkout_id and not opts.rebind then
          operation.finish(contracts.err("checkout_mismatch", "explicit session belongs to another checkout", {
            session_checkout = session.source.checkout_id,
            current_checkout = repository.checkout_id,
          }))
          return
        end
        if branch_mismatch(session, repository) and not (opts.resume or opts.rebind) then
          operation.finish(contracts.err("branch_changed", "explicit resume required for this branch", {
            session_branch = session.source.branch,
            current_branch = repository.context.branch,
          }))
          return
        end
        if branch_mismatch(session, repository) or session.source.checkout_id ~= repository.checkout_id then
          rebind_context(operation, root, repository, session)
          return
        end
      end
      bind_and_finish(operation, root, repository, session)
      return
    end

    if (opts.source or "local") == "commit" then
      start_commit(operation, root, repository, opts)
    else
      start_local(operation, root, repository, opts)
    end
  end

  if type(opts.repository) == "table" then
    with_repository(opts.repository)
  else
    local discovery = git.discover({ cwd = opts.cwd or vim.fn.getcwd() }, function(result)
      if operation.is_cancelled() or operation.is_done() then
        return
      end
      if not result.ok then
        operation.finish(result)
        return
      end
      with_repository(result.value)
    end)
    operation.set(discovery)
  end

  return operation
end

function M.select(opts, callback)
  opts = opts or {}
  local operation = async_handle(callback)

  local function with_repository(repository)
    local root_result = store.resolve_root({
      storage_root = opts.storage_root,
      repository = repository,
    })
    if not root_result.ok then
      operation.finish(root_result)
      return
    end
    local root = root_result.value
    if opts.session_id == nil then
      operation.finish(contracts.err("invalid_request", "select requires session_id"))
      return
    end
    local loaded = store.read_session({ storage_root = root, session_id = opts.session_id })
    if not loaded.ok then
      operation.finish(loaded)
      return
    end
    local session = loaded.value
    if session.source.kind == "local" then
      if session.source.checkout_id ~= repository.checkout_id and not opts.rebind then
        operation.finish(contracts.err("checkout_mismatch", "session belongs to another checkout", {
          session_checkout = session.source.checkout_id,
          current_checkout = repository.checkout_id,
        }))
        return
      end
      if branch_mismatch(session, repository) or session.source.checkout_id ~= repository.checkout_id then
        rebind_context(operation, root, repository, session)
        return
      end
    end
    bind_and_finish(operation, root, repository, session)
  end

  if type(opts.repository) == "table" then
    with_repository(opts.repository)
  else
    local discovery = git.discover({ cwd = opts.cwd or vim.fn.getcwd() }, function(result)
      if operation.is_cancelled() or operation.is_done() then
        return
      end
      if not result.ok then
        operation.finish(result)
        return
      end
      with_repository(result.value)
    end)
    operation.set(discovery)
  end

  return operation
end

local function compare_for_session(session, repository, base, policy, callback)
  if session.source.kind == "pr" then
    local current = find_revision(session, session.current_revision_id)
    if current == nil then
      return nil, contracts.err("not_found", "PR session has no current revision")
    end
    return git.compare({
      repository = repository,
      content_source = "commit",
      head = current.head_oid,
      base = base or current.base_oid,
      policy = policy,
    }, callback)
  end
  if session.comparison.content_source == "commit" or session.source.kind == "commit" then
    return git.compare({
      repository = repository,
      content_source = "commit",
      head = session.source.oid,
      base = base,
      policy = policy,
    }, callback)
  end
  return git.compare({
    repository = repository,
    content_source = session.comparison.content_source,
    base = base,
    policy = policy,
  }, callback)
end

local function apply_revision(operation, root, repository, session, candidate, snapshots, comparison)
  local expected = session.generation
  local transaction = store.transaction({
    storage_root = root,
    session_id = session.id,
    expected_generation = expected,
    mutate = function(document, ctx)
      local current = find_revision(document, document.current_revision_id)
      local appended = false
      if current == nil or revision_signature(current) ~= revision_signature(candidate) then
        document.revisions[#document.revisions + 1] = candidate
        document.current_revision_id = candidate.id
        appended = true
      end
      document.comparison = comparison
      if document.source.kind == "local" then
        document.source.head_oid = repository.context.head_oid
      end
      local put_error = put_snapshots(ctx, snapshots)
      if put_error then
        return put_error
      end
      return contracts.ok({
        document = document,
        value = { appended = appended, revision_id = document.current_revision_id },
      })
    end,
  }, function(result)
    if operation.is_cancelled() or operation.is_done() then
      return
    end
    if not result.ok then
      operation.finish(result)
      return
    end
    operation.finish(contracts.ok(result.value.document))
  end)
  operation.set(transaction)
end

local function refresh_or_target(opts, callback, target)
  opts = opts or {}
  local operation = async_handle(callback)
  local initial_root = store.resolve_root({
    storage_root = opts.storage_root,
    repository = opts.repository,
  })
  if not initial_root.ok then
    operation.finish(initial_root)
    return operation
  end
  local loaded = store.read_session({
    storage_root = initial_root.value,
    session_id = opts.session_id,
  })
  if not loaded.ok then
    operation.finish(loaded)
    return operation
  end
  local session = loaded.value

  local function with_repository(repository)
    local context_error = invalid_context(session, repository)
    if context_error then
      operation.finish(context_error)
      return
    end
    local root_result = store.resolve_root({
      storage_root = opts.storage_root,
      repository = repository,
    })
    if not root_result.ok then
      operation.finish(root_result)
      return
    end
    local root = root_result.value

    local base = opts.base
    local policy = opts.policy
    if target then
      if type(base) ~= "string" or base == "" then
        operation.finish(contracts.err("invalid_request", "target requires a base ref"))
        return
      end
      if policy == nil then
        policy = base == "HEAD" and "direct" or "merge-base"
        if session.source.kind == "commit" then
          policy = "direct"
        end
      end
    else
      base = session.comparison.base_ref
      policy = session.comparison.policy
    end

    local compare = compare_for_session(session, repository, base, policy, function(result)
      if operation.is_cancelled() or operation.is_done() then
        return
      end
      if not result.ok then
        operation.finish(result)
        return
      end
      if session.source.kind == "pr" then
        result.value.comparison.content_source = "pr"
      end
      local built = make_revision(result.value)
      if not built.ok then
        operation.finish(built)
        return
      end

      if not target then
        local current = find_revision(session, session.current_revision_id)
        if current
          and revision_signature(current) == revision_signature(built.value.revision)
          and comparison_equal(session.comparison, result.value.comparison)
        then
          operation.finish(contracts.ok(session))
          return
        end
      end

      apply_revision(
        operation,
        root,
        repository,
        session,
        built.value.revision,
        built.value.snapshots,
        result.value.comparison
      )
    end)
    operation.set(compare)
  end

  local discovery = git.discover({
    cwd = opts.cwd
      or (type(opts.repository) == "table" and opts.repository.root)
      or session.source.root
      or vim.fn.getcwd(),
  }, function(result)
    if operation.is_cancelled() or operation.is_done() then
      return
    end
    if not result.ok then
      operation.finish(result)
      return
    end
    with_repository(result.value)
  end)
  operation.set(discovery)

  return operation
end

function M.refresh(opts, callback)
  return refresh_or_target(opts, callback, false)
end

function M.target(opts, callback)
  return refresh_or_target(opts, callback, true)
end

return M
