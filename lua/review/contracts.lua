-- Shared structural contracts for efiew.nvim.
--
-- This module deliberately contains no feature behavior. It defines the
-- result/error, actor, mutation-request, source/comparison, range, event,
-- exactly-once, and cancellation shapes documented in docs/contracts.md so
-- every later ticket validates the same boundaries.

local M = {}

local function non_empty_string(value)
  return type(value) == "string" and value ~= ""
end

local function is_integer(value)
  return type(value) == "number" and value == math.floor(value)
end

local function invalid(code, message, details)
  return M.err(code, message, details)
end

M.ERROR_CODES = {
  invalid_request = "invalid_request",
  invalid_config = "invalid_config",
  invalid_range = "invalid_range",
  invalid_source = "invalid_source",
  invalid_event = "invalid_event",
  invalid_actor = "invalid_actor",
  missing_action = "missing_action",
  unknown_action = "unknown_action",
  not_implemented = "not_implemented",
  conflict = "conflict",
  anchor_ambiguous = "anchor_ambiguous",
  source_modified = "source_modified",
  provider_ineligible = "provider_ineligible",
  unsupported_schema = "unsupported_schema",
  invalid_schema = "invalid_schema",
  invalid_state = "invalid_state",
  duplicate_id = "duplicate_id",
  invalid_snapshot = "invalid_snapshot",
  snapshot_mismatch = "snapshot_mismatch",
  unavailable_snapshot = "unavailable_snapshot",
  unknown_snapshot = "unknown_snapshot",
  snapshot_read_failed = "snapshot_read_failed",
  store_io_error = "store_io_error",
  lock_timeout = "lock_timeout",
  lock_owner_mismatch = "lock_owner_mismatch",
  injected_fault = "injected_fault",
  not_found = "not_found",
  selection_required = "selection_required",
  branch_changed = "branch_changed",
  checkout_mismatch = "checkout_mismatch",
  no_binding = "no_binding",
  binding_stale = "binding_stale",
  binding_invalid = "binding_invalid",
  invalid_action = "invalid_action",
  invalid_flag = "invalid_flag",
  no_session = "no_session",
  invalid_url = "invalid_url",
  gh_missing = "gh_missing",
  auth_required = "auth_required",
  rate_limited = "rate_limited",
  permission_denied = "permission_denied",
  validation = "validation",
  network_error = "network_error",
  provider_error = "provider_error",
  provider_invalid_response = "provider_invalid_response",
  repository_unresolved = "repository_unresolved",
  repository_ambiguous = "repository_ambiguous",
  provider_metadata_changed = "provider_metadata_changed",
  fetch_failed = "fetch_failed",
  cache_missing = "cache_missing",
  invalid_report_revision = "invalid_report_revision",
  unsaved_overlay = "unsaved_overlay",
  immutable_source = "immutable_source",
  receipt_failed = "receipt_failed",
  already_applied = "already_applied",
  attempt_not_found = "attempt_not_found",
  operation_not_found = "operation_not_found",
  reconciliation_required = "reconciliation_required",
  authorization_required = "authorization_required",
  id_family_mismatch = "id_family_mismatch",
  not_a_worktree = "not_a_worktree",
  missing_object = "missing_object",
  git_failed = "git_failed",
  git_timeout = "git_timeout",
  git_parse_failed = "git_parse_failed",
  cancelled = "cancelled",
}

M.ACTOR_KINDS = { human = true, agent = true }
M.SOURCE_KINDS = { ["local"] = true, commit = true, pr = true }
M.CONTENT_SOURCES = { worktree = true, index = true, commit = true, pr = true }
M.COMPARISON_POLICIES = { direct = true, ["merge-base"] = true }

M.EVENTS = {
  session_opened = "ReviewSessionOpened",
  session_closed = "ReviewSessionClosed",
  revision_changed = "ReviewRevisionChanged",
  thread_changed = "ReviewThreadChanged",
}

-- A synchronous result is either { ok = true, value = ... } or
-- { ok = false, error = { code, message, details } }.
function M.ok(value)
  return { ok = true, value = value }
end

function M.err(code, message, details)
  if not non_empty_string(code) then
    error("contracts.err: code must be a non-empty string", 2)
  end
  if not non_empty_string(message) then
    error("contracts.err: message must be a non-empty string", 2)
  end
  return {
    ok = false,
    error = { code = code, message = message, details = details },
  }
end

function M.is_result(value)
  if type(value) ~= "table" then
    return false
  end
  if value.ok == true then
    return true
  end
  if value.ok ~= false or type(value.error) ~= "table" then
    return false
  end
  return non_empty_string(value.error.code) and non_empty_string(value.error.message)
end

-- A mutation request carries actor attribution, a retry-deduplication request
-- ID, and optional optimistic-concurrency expectations.
function M.actor(spec)
  if type(spec) ~= "table" then
    return invalid(M.ERROR_CODES.invalid_actor, "actor must be a table")
  end
  if not non_empty_string(spec.name) then
    return invalid(M.ERROR_CODES.invalid_actor, "actor.name must be a non-empty string")
  end
  if not M.ACTOR_KINDS[spec.kind] then
    return invalid(
      M.ERROR_CODES.invalid_actor,
      "actor.kind must be 'human' or 'agent'",
      { kind = spec.kind }
    )
  end
  return M.ok({ name = spec.name, kind = spec.kind })
end

function M.request(spec)
  if type(spec) ~= "table" then
    return invalid(M.ERROR_CODES.invalid_request, "mutation request must be a table")
  end
  if not non_empty_string(spec.session) then
    return invalid(M.ERROR_CODES.invalid_request, "request.session must be a non-empty string")
  end

  local actor = M.actor(spec.actor)
  if not actor.ok then
    return actor
  end

  if not non_empty_string(spec.request_id) then
    return invalid(M.ERROR_CODES.invalid_request, "request.request_id must be a non-empty string")
  end

  if spec.expected_generation ~= nil then
    if not is_integer(spec.expected_generation) or spec.expected_generation < 0 then
      return invalid(
        M.ERROR_CODES.invalid_request,
        "request.expected_generation must be a non-negative integer"
      )
    end
  end

  if spec.expected_file_hash ~= nil and not non_empty_string(spec.expected_file_hash) then
    return invalid(
      M.ERROR_CODES.invalid_request,
      "request.expected_file_hash must be a non-empty string"
    )
  end

  return M.ok({
    session = spec.session,
    actor = actor.value,
    request_id = spec.request_id,
    expected_generation = spec.expected_generation,
    expected_file_hash = spec.expected_file_hash,
  })
end

-- Domain ranges are one-based, inclusive, whole-line ranges.
function M.range(start_line, end_line)
  if end_line == nil then
    end_line = start_line
  end
  if not is_integer(start_line) or start_line < 1 then
    return invalid(M.ERROR_CODES.invalid_range, "range start_line must be a positive integer")
  end
  if not is_integer(end_line) or end_line < start_line then
    return invalid(
      M.ERROR_CODES.invalid_range,
      "range end_line must be an integer greater than or equal to start_line"
    )
  end
  return M.ok({ start_line = start_line, end_line = end_line })
end

local function validate_comparison(spec)
  if spec == nil then
    return M.ok(nil)
  end
  if type(spec) ~= "table" then
    return invalid(M.ERROR_CODES.invalid_source, "source.comparison must be a table")
  end
  if spec.policy ~= nil and not M.COMPARISON_POLICIES[spec.policy] then
    return invalid(
      M.ERROR_CODES.invalid_source,
      "source.comparison.policy must be 'direct' or 'merge-base'"
    )
  end
  for _, key in ipairs({ "base_ref", "base_oid", "head_oid" }) do
    if spec[key] ~= nil and not non_empty_string(spec[key]) then
      return invalid(
        M.ERROR_CODES.invalid_source,
        ("source.comparison.%s must be a non-empty string when present"):format(key)
      )
    end
  end
  return M.ok({
    base_ref = spec.base_ref,
    base_oid = spec.base_oid,
    head_oid = spec.head_oid,
    policy = spec.policy,
  })
end

local CONTENT_BY_SOURCE = {
  ["local"] = { worktree = true, index = true },
  commit = { commit = true },
  pr = { pr = true },
}

-- A source descriptor keeps checkout identity, content source, pinned
-- versions, and comparison policy as separate fields.
function M.source(spec)
  if type(spec) ~= "table" then
    return invalid(M.ERROR_CODES.invalid_source, "source descriptor must be a table")
  end
  if not M.SOURCE_KINDS[spec.kind] then
    return invalid(
      M.ERROR_CODES.invalid_source,
      "source.kind must be 'local', 'commit', or 'pr'",
      { kind = spec.kind }
    )
  end
  if not M.CONTENT_SOURCES[spec.content_source] then
    return invalid(
      M.ERROR_CODES.invalid_source,
      "source.content_source must be 'worktree', 'index', 'commit', or 'pr'",
      { content_source = spec.content_source }
    )
  end
  if not CONTENT_BY_SOURCE[spec.kind][spec.content_source] then
    return invalid(
      M.ERROR_CODES.invalid_source,
      "source.content_source is not valid for this source kind",
      { kind = spec.kind, content_source = spec.content_source }
    )
  end

  if spec.path ~= nil and not non_empty_string(spec.path) then
    return invalid(M.ERROR_CODES.invalid_source, "source.path must be a non-empty string when present")
  end

  local normalized = {
    kind = spec.kind,
    content_source = spec.content_source,
    path = spec.path,
    oid = spec.oid,
    checkout_id = spec.checkout_id,
    provider = nil,
  }

  if spec.kind == "local" then
    if not non_empty_string(spec.checkout_id) then
      return invalid(
        M.ERROR_CODES.invalid_source,
        "local source requires a non-empty checkout_id"
      )
    end
  elseif spec.kind == "commit" then
    if not non_empty_string(spec.oid) then
      return invalid(M.ERROR_CODES.invalid_source, "commit source requires a non-empty oid")
    end
  elseif spec.kind == "pr" then
    local provider = spec.provider
    if type(provider) ~= "table" then
      return invalid(M.ERROR_CODES.invalid_source, "pr source requires a provider table")
    end
    for _, key in ipairs({ "hostname", "owner", "repo" }) do
      if not non_empty_string(provider[key]) then
        return invalid(
          M.ERROR_CODES.invalid_source,
          ("pr source provider.%s must be a non-empty string"):format(key)
        )
      end
    end
    if not is_integer(provider.number) or provider.number < 1 then
      return invalid(
        M.ERROR_CODES.invalid_source,
        "pr source provider.number must be a positive integer"
      )
    end
    normalized.provider = {
      hostname = provider.hostname,
      owner = provider.owner,
      repo = provider.repo,
      number = provider.number,
    }
  end

  local comparison = validate_comparison(spec.comparison)
  if not comparison.ok then
    return comparison
  end
  normalized.comparison = comparison.value

  return M.ok(normalized)
end

function M.event(name, payload)
  if not non_empty_string(name) or not name:match("^Review%u%w*$") then
    return invalid(
      M.ERROR_CODES.invalid_event,
      "event name must match ^Review%u%w*$",
      { name = name }
    )
  end
  if payload ~= nil and type(payload) ~= "table" then
    return invalid(M.ERROR_CODES.invalid_event, "event payload must be a table")
  end
  return M.ok({ name = name, payload = payload or {} })
end

-- Wrap a completion callback so a second invocation is a programming error,
-- not a silent duplicate. Process and bounded-lock operations use this.
function M.once(fn)
  if type(fn) ~= "function" then
    error("contracts.once: fn must be a function", 2)
  end
  local called = false
  return function(...)
    if called then
      error("completion callback invoked more than once", 2)
    end
    called = true
    return fn(...)
  end
end

-- Cancellation handles are idempotent. Cancelling fires listeners in
-- registration order; listeners added after cancellation fire immediately.
function M.cancel_handle()
  local cancelled = false
  local listeners = {}
  local handle = {}

  function handle.cancel()
    if cancelled then
      return false
    end
    cancelled = true
    for _, listener in ipairs(listeners) do
      listener()
    end
    listeners = {}
    return true
  end

  function handle.is_cancelled()
    return cancelled
  end

  function handle.on_cancel(listener)
    if type(listener) ~= "function" then
      error("cancel_handle.on_cancel: listener must be a function", 2)
    end
    if cancelled then
      listener()
      return
    end
    listeners[#listeners + 1] = listener
  end

  return handle
end

-- Explicit placeholder result for actions whose owning ticket has not landed.
function M.not_implemented(action, ticket)
  return M.err(
    M.ERROR_CODES.not_implemented,
    ("%s is not implemented yet"):format(action),
    { action = action, ticket = ticket }
  )
end

return M
