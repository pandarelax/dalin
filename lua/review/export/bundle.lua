-- Portable review session bundles and validated restoration.
--
-- A bundle is a versioned JSON envelope containing the session document and
-- every referenced snapshot object. Restoration validates the whole envelope
-- before making any session state authoritative and never creates a checkout
-- binding or sends provider writes.

local contracts = require("review.contracts")
local export_json = require("review.export.json")
local ids = require("review.id")
local schema = require("review.schema")
local store = require("review.store")

local M = {}

M.SCHEMA = "efiew.bundle/1"

local function hash(value)
  return "sha256:" .. vim.fn.sha256(export_json.encode(value))
end

local function deep(value)
  return vim.deepcopy(value)
end

local function add_id(set, value)
  if type(value) == "string" and value:match("^sha256:[0-9a-f]+$") then
    set[value] = true
  end
end

local function collect_ids(document)
  local set = {}
  for _, revision in ipairs(document.revisions or {}) do
    for _, file in ipairs(revision.files or {}) do
      add_id(set, file.snapshot_id)
    end
  end
  for _, thread in ipairs(document.threads or {}) do
    add_id(set, thread.anchor and thread.anchor.original and thread.anchor.original.snapshot_id)
    add_id(set, thread.anchor and thread.anchor.current and thread.anchor.current.snapshot_id)
    for _, amendment in ipairs(thread.anchor and thread.anchor.amendments or {}) do
      add_id(set, amendment.snapshot_id)
    end
    for _, comment in ipairs(thread.comments or {}) do
      add_id(set, comment.suggestion and comment.suggestion.original_snapshot_id)
    end
    for _, application in ipairs(thread.applications or {}) do
      add_id(set, application.before_hash)
      add_id(set, application.after_hash)
    end
    for _, report in ipairs(thread.addressed_reports or {}) do
      for _, value in pairs(report.resulting_hashes or {}) do
        add_id(set, value)
      end
    end
  end
  for _, mark in pairs(document.reviewed or {}) do
    add_id(set, mark.fingerprint and mark.fingerprint.version)
  end
  return set
end

function M.collect_ids(document)
  return collect_ids(document)
end

local function safe_path(path)
  if type(path) ~= "string" or path == "" then
    return false
  end
  if path:sub(1, 1) == "/" or path:find("\\", 1, true) then
    return false
  end
  for segment in path:gmatch("[^/]+") do
    if segment == ".." or segment == "." then
      return false
    end
  end
  return true
end

local function validate_paths(document)
  local function check(path, field)
    if path ~= nil and not safe_path(path) then
      return contracts.err("invalid_bundle", "bundle contains an unsafe repository-relative path", {
        field = field,
        path = path,
      })
    end
    return nil
  end
  local source = document.source or {}
  local error_value = check(source.path, "source.path")
  if error_value then
    return error_value
  end
  for revision_index, revision in ipairs(document.revisions or {}) do
    for file_index, file in ipairs(revision.files or {}) do
      error_value = check(file.path, ("revisions[%d].files[%d].path"):format(revision_index, file_index))
      if error_value then
        return error_value
      end
    end
  end
  for thread_index, thread in ipairs(document.threads or {}) do
    local anchor = thread.anchor or {}
    error_value = check(anchor.original and anchor.original.path, ("threads[%d].anchor.original.path"):format(thread_index))
    if error_value then
      return error_value
    end
    error_value = check(anchor.current and anchor.current.path, ("threads[%d].anchor.current.path"):format(thread_index))
    if error_value then
      return error_value
    end
    for amendment_index, amendment in ipairs(anchor.amendments or {}) do
      error_value = check(
        amendment.path,
        ("threads[%d].anchor.amendments[%d].path"):format(thread_index, amendment_index)
      )
      if error_value then
        return error_value
      end
    end
  end
  for attempt_index, attempt in ipairs(document.publication_attempts or {}) do
    for operation_index, operation in ipairs(attempt.operations or {}) do
      error_value = check(
        operation.payload and operation.payload.path,
        ("publication_attempts[%d].operations[%d].payload.path"):format(attempt_index, operation_index)
      )
      if error_value then
        return error_value
      end
    end
  end
  return nil
end

local function portable_document(document)
  local copy = deep(document)
  copy.generation = 0
  if copy.source ~= nil then
    copy.source.root = nil
  end
  copy.owned_resources = {}
  return copy
end

local function envelope_body(bundle)
  return {
    schema = bundle.schema,
    created_at = bundle.created_at,
    source = bundle.source,
    session = bundle.session,
    objects = bundle.objects,
  }
end

function M.seal(bundle)
  bundle.schema = bundle.schema or M.SCHEMA
  bundle.created_at = bundle.created_at or schema.now()
  bundle.content_hash = hash(envelope_body(bundle))
  return bundle
end

local function encode_objects(root, document)
  local referenced = collect_ids(document)
  local object_ids = vim.tbl_keys(referenced)
  table.sort(object_ids)
  local objects = {}
  for _, id in ipairs(object_ids) do
    local bytes = store.read_object({ storage_root = root }, id)
    if not bytes.ok then
      return contracts.err("missing_object", "bundle references a missing snapshot object", {
        id = id,
        cause = bytes.error,
      })
    end
    objects[id] = {
      id = id,
      encoding = "base64",
      bytes = vim.base64.encode(bytes.value),
    }
  end
  return contracts.ok(objects)
end

function M.build(request)
  request = request or {}
  local root = store.resolve_root(request)
  if not root.ok then
    return root
  end
  local loaded = store.read_session({
    storage_root = root.value,
    session_id = request.session or request.session_id,
  })
  if not loaded.ok then
    return loaded
  end
  local document = portable_document(loaded.value)
  local valid = schema.validate_session(document)
  if not valid.ok then
    return valid
  end
  local path_error = validate_paths(document)
  if path_error then
    return path_error
  end
  local objects = encode_objects(root.value, document)
  if not objects.ok then
    return objects
  end
  local bundle = {
    schema = M.SCHEMA,
    created_at = schema.now(),
    source = {
      session_id = loaded.value.id,
      name = loaded.value.name,
      checkout_id = loaded.value.source and loaded.value.source.checkout_id,
      provider = loaded.value.source and loaded.value.source.provider,
    },
    session = document,
    objects = objects.value,
  }
  M.seal(bundle)
  return contracts.ok(bundle)
end

function M.write(request)
  request = request or {}
  local built = M.build(request)
  if not built.ok then
    return built
  end
  if type(request.out) ~= "string" or request.out == "" then
    return contracts.err("invalid_request", "bundle export requires --out <path>")
  end
  local written = require("review.export.json").write(request.out, built.value)
  if not written.ok then
    return written
  end
  return contracts.ok({
    bundle = built.value,
    out = written.value,
    objects = vim.tbl_count(built.value.objects),
    content_hash = built.value.content_hash,
  })
end

local function decode_objects(bundle, referenced)
  local objects = {}
  for id, entry in pairs(bundle.objects or {}) do
    if type(id) ~= "string" or not id:match("^sha256:[0-9a-f]+$") then
      return contracts.err("invalid_bundle", "bundle object keys must be snapshot IDs", { id = id })
    end
    if type(entry) ~= "table" or entry.id ~= id or entry.encoding ~= "base64"
      or type(entry.bytes) ~= "string"
    then
      return contracts.err("invalid_bundle", "bundle object entry is malformed", { id = id })
    end
    local ok, bytes = pcall(vim.base64.decode, entry.bytes)
    if not ok or type(bytes) ~= "string" then
      return contracts.err("invalid_bundle", "bundle object is not valid base64", { id = id })
    end
    local expected = id:sub(8)
    if vim.fn.sha256(bytes) ~= expected then
      return contracts.err("snapshot_mismatch", "bundle object content does not match its ID", {
        id = id,
      })
    end
    objects[id] = bytes
  end
  for id in pairs(referenced) do
    if objects[id] == nil then
      return contracts.err("missing_object", "bundle is missing a referenced snapshot object", {
        id = id,
      })
    end
  end
  return contracts.ok(objects)
end

function M.validate(bundle)
  if type(bundle) ~= "table" then
    return contracts.err("invalid_bundle", "bundle must be a table")
  end
  if bundle.schema ~= M.SCHEMA then
    return contracts.err("unsupported_schema", "bundle schema is not supported", {
      found = bundle.schema,
      supported = M.SCHEMA,
    })
  end
  if type(bundle.source) ~= "table"
    or not ids.is_valid(bundle.source.session_id, "s")
    or type(bundle.source.name) ~= "string"
  then
    return contracts.err("invalid_bundle", "bundle source identity is malformed")
  end
  local valid = schema.validate_session(bundle.session)
  if not valid.ok then
    return valid
  end
  if bundle.session.id ~= bundle.source.session_id then
    return contracts.err("invalid_bundle", "bundle session identity does not match its source")
  end
  local path_error = validate_paths(bundle.session)
  if path_error then
    return path_error
  end
  if type(bundle.objects) ~= "table" then
    return contracts.err("invalid_bundle", "bundle objects must be a table")
  end
  local decoded = decode_objects(bundle, collect_ids(bundle.session))
  if not decoded.ok then
    return decoded
  end
  local expected = hash(envelope_body(bundle))
  if bundle.content_hash ~= expected then
    return contracts.err("bundle_hash_mismatch", "bundle content hash does not match its payload", {
      expected = expected,
      actual = bundle.content_hash,
    })
  end
  return contracts.ok({ bundle = bundle, objects = decoded.value })
end

function M.read(path)
  if type(path) ~= "string" or path == "" then
    return contracts.err("invalid_request", "restore requires a bundle path")
  end
  local fd, open_error = vim.uv.fs_open(path, "r", 438)
  if not fd then
    return contracts.err("invalid_request", "could not open bundle", {
      path = path,
      error = tostring(open_error),
    })
  end
  local stat = vim.uv.fs_fstat(fd)
  local bytes = ""
  if stat and stat.size and stat.size > 0 then
    bytes = vim.uv.fs_read(fd, stat.size, 0)
  end
  vim.uv.fs_close(fd)
  local ok, bundle = pcall(vim.json.decode, bytes)
  if not ok or type(bundle) ~= "table" then
    return contracts.err("invalid_bundle", "bundle file is not valid JSON", { path = path })
  end
  return contracts.ok(bundle)
end

local function target_id(bundle)
  local hex = tostring(bundle.content_hash or ""):gsub("^sha256:", ""):sub(1, 24)
  return "s_" .. hex
end

local function identity(document)
  local source = document.source or {}
  local provider = source.provider or {}
  return {
    kind = source.kind,
    content_source = source.content_source,
    hostname = provider.hostname,
    owner = provider.owner,
    repo = provider.repo,
    number = provider.number,
    oid = source.oid,
  }
end

local function same_identity(left, right)
  return vim.deep_equal(identity(left), identity(right))
end

local function merge_list(existing, imported, field)
  existing[field] = existing[field] or {}
  local seen = {}
  for _, item in ipairs(existing[field]) do
    seen[item.id] = item
  end
  for _, item in ipairs(imported[field] or {}) do
    if seen[item.id] == nil then
      existing[field][#existing[field] + 1] = deep(item)
      seen[item.id] = item
    elseif not vim.deep_equal(seen[item.id], item) then
      return contracts.err("conflict", "bundle history conflicts with the destination session", {
        field = field,
        id = item.id,
      })
    end
  end
  return nil
end

function M.merge(existing, imported)
  if not same_identity(existing, imported) then
    return contracts.err("conflict", "bundle source identity differs from the destination session")
  end
  local merged = deep(existing)
  for _, field in ipairs({ "revisions", "threads", "publication_attempts", "undo" }) do
    local error_value = merge_list(merged, imported, field)
    if error_value then
      return error_value
    end
  end
  merged.reviewed = merged.reviewed or {}
  for key, mark in pairs(imported.reviewed or {}) do
    if merged.reviewed[key] == nil then
      merged.reviewed[key] = deep(mark)
    elseif not vim.deep_equal(merged.reviewed[key], mark) then
      return contracts.err("conflict", "reviewed evidence conflicts with the destination session", {
        key = key,
      })
    end
  end
  return contracts.ok(merged)
end

local function prepared_document(bundle, restore, repository)
  local document = deep(bundle.session)
  document.id = restore.target_session_id
  document.generation = restore.generation or 0
  document.updated_at = schema.now()
  document.source = document.source or {}
  if repository ~= nil then
    document.source.root = repository.root
    if document.source.kind == "local" then
      document.source.checkout_id = repository.checkout_id
    end
  elseif document.source.kind == "local" then
    return contracts.err(
      "invalid_request",
      "restoring a local bundle requires the destination repository for checkout rebinding"
    )
  end
  document.source.imported_from_session = bundle.source.session_id
  document.source.imported_checkout_id = bundle.source.checkout_id
  return contracts.ok(document)
end

function M.restore(request, callback)
  request = request or {}
  local bundle = request.bundle
  if bundle == nil and request.path ~= nil then
    local loaded = M.read(request.path)
    if not loaded.ok then
      callback(loaded)
      return nil
    end
    bundle = loaded.value
  end
  if bundle == nil then
    callback(contracts.err("invalid_request", "restore requires a bundle or path"))
    return nil
  end
  local validated = M.validate(bundle)
  if not validated.ok then
    callback(validated)
    return nil
  end
  local root = store.resolve_root(request)
  if not root.ok then
    callback(root)
    return nil
  end
  local repository = request.repository
  local requested_id = request.session_id or request.target_session_id
  local target = requested_id or target_id(bundle)
  if not ids.is_valid(target, "s") then
    callback(contracts.err("invalid_request", "restore target session ID is invalid"))
    return nil
  end
  local existing = store.read_session({ storage_root = root.value, session_id = target })
  if existing.ok and request.merge ~= true then
    callback(contracts.err("conflict", "destination session already exists; explicit merge is required", {
      session_id = target,
    }))
    return nil
  end
  if not existing.ok and existing.error.code ~= "not_found" then
    callback(existing)
    return nil
  end
  local prepared = prepared_document(bundle, {
    target_session_id = target,
    generation = existing.ok and existing.value.generation or 0,
  }, repository)
  if not prepared.ok then
    callback(prepared)
    return nil
  end
  local total = 0
  for id, bytes in pairs(validated.value.objects) do
    local descriptor = require("review.snapshot").from_bytes(bytes, {
      source = "remote",
      availability = "snapshot_only",
    })
    if not descriptor.ok or descriptor.value.id ~= id then
      callback(contracts.err("snapshot_mismatch", "bundle object cannot be reconstructed", { id = id }))
      return nil
    end
    local stored = store.put_object({ storage_root = root.value }, descriptor.value)
    if not stored.ok then
      callback(stored)
      return nil
    end
    total = total + 1
  end
  local function finish(document)
    local transaction = store.transaction({
      storage_root = root.value,
      session_id = target,
      initial_document = existing.ok and nil or document,
      expected_generation = existing.ok and nil or 0,
      mutate = function(latest)
        if existing.ok then
          local merged = M.merge(latest, document)
          if not merged.ok then
            return merged
          end
          merged.value.source.imported_from_session = bundle.source.session_id
          merged.value.source.imported_checkout_id = bundle.source.checkout_id
          merged.value.source.root = document.source.root
          if document.source.kind == "local" and repository ~= nil then
            merged.value.source.checkout_id = repository.checkout_id
          end
          return contracts.ok({ document = merged.value })
        end
        return contracts.ok({ document = document })
      end,
    }, function(result)
      if not result.ok then
        callback(result)
        return
      end
      callback(contracts.ok({
        session = result.value.document,
        mapping = {
          source_session_id = bundle.source.session_id,
          target_session_id = target,
          source_checkout_id = bundle.source.checkout_id,
          target_checkout_id = result.value.document.source.checkout_id,
        },
        objects = total,
        content_hash = bundle.content_hash,
      }))
    end)
    return transaction
  end
  return finish(prepared.value)
end

return M
