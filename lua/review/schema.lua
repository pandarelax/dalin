-- Schema v1 constructors and validators for persistent review documents.
--
-- Validation keeps independent state dimensions independent: reviewer
-- resolution, anchor confidence, content availability, agent disposition, and
-- publication state are checked separately rather than collapsed into one
-- status string.

local contracts = require("review.contracts")
local ids = require("review.id")
local snapshot = require("review.snapshot")

local M = {}

M.VERSION = 1

M.SOURCES = snapshot.SOURCES
M.AVAILABILITY = snapshot.AVAILABILITY
M.CONTENT_SOURCES = { worktree = true, index = true, commit = true, pr = true }
M.POLICIES = { direct = true, ["merge-base"] = true }
M.RESOLUTIONS = { open = true, resolved = true }
M.SCOPES = { line = true, range = true, hunk = true, file = true }
M.SIDES = { content = true, old = true, new = true }
M.ANCHOR_STATES = {
  exact = true,
  mapped = true,
  ambiguous = true,
  missing = true,
  outdated = true,
}
M.DISPOSITIONS = {
  addressed = true,
  needs_clarification = true,
  declined = true,
}
M.COMMENT_KINDS = { text = true, suggestion = true }
M.VISIBILITIES = { ["local"] = true, remote = true }
M.THREAD_TYPES = { note = true, issue = true, suggestion = true, praise = true }
M.ORIGINS = { ["local"] = true, remote = true, imported = true }
M.ACTOR_KINDS = { human = true, agent = true }
M.PUBLICATION_STATES = {
  planned = true,
  pending = true,
  in_flight = true,
  acknowledged = true,
  uncertain = true,
  failed = true,
  deferred = true,
}
M.OPERATION_STATES = M.PUBLICATION_STATES

local function err(code, message, details)
  return contracts.err(code, message, details)
end

local function invalid(field, message, details)
  local payload = details or {}
  payload.field = field
  return err("invalid_schema", message, payload)
end

local function is_table(value)
  return type(value) == "table"
end

local function non_empty_string(value)
  return type(value) == "string" and value ~= ""
end

local function validate_string(value, field, allow_empty)
  if type(value) ~= "string" or (not allow_empty and value == "") then
    return invalid(field, field .. " must be a non-empty string")
  end
  return nil
end

local function validate_optional_string(value, field)
  if value ~= nil and type(value) ~= "string" then
    return invalid(field, field .. " must be a string when present")
  end
  return nil
end

local function validate_enum(value, allowed, field)
  if not allowed[value] then
    return invalid(field, field .. " has an unsupported value", { value = value })
  end
  return nil
end

local function is_timestamp(value)
  return type(value) == "string"
    and value:match("^%d%d%d%d%-%d%d%-%d%dT%d%d:%d%d:%d%d%.?%d*Z$") ~= nil
end

local function validate_timestamp(value, field)
  if not is_timestamp(value) then
    return invalid(field, field .. " must be a UTC RFC 3339 timestamp")
  end
  return nil
end

local function validate_optional_timestamp(value, field)
  if value ~= nil then
    return validate_timestamp(value, field)
  end
  return nil
end

local function validate_id(value, prefix, field)
  if not ids.is_valid(value, prefix) then
    return invalid(field, ("%s must be a %s_<hex> ID"):format(field, prefix))
  end
  return nil
end

local function validate_snapshot_id(value, field)
  if value == nil then
    return nil
  end
  if type(value) ~= "string" or not value:match("^sha256:[0-9a-f]+$") then
    return invalid(field, field .. " must be a sha256:<hex> snapshot ID")
  end
  return nil
end

local function validate_range(start_line, end_line, field, scope)
  if scope == "file" then
    if start_line ~= nil or end_line ~= nil then
      return invalid(field, "file anchors must use null line fields")
    end
    return nil
  end
  local range = contracts.range(start_line, end_line)
  if not range.ok then
    return range
  end
  return nil
end

local function validate_string_array(value, field, optional)
  if value == nil and optional then
    return nil
  end
  if type(value) ~= "table" then
    return invalid(field, field .. " must be a list of strings")
  end
  for index, item in ipairs(value) do
    if type(item) ~= "string" then
      return invalid(field, ("%s[%d] must be a string"):format(field, index))
    end
  end
  return nil
end

local function validate_actor(actor, field)
  if type(actor) ~= "table" then
    return invalid(field, field .. " must be a table")
  end
  local name_error = validate_string(actor.name, field .. ".name")
  if name_error then
    return name_error
  end
  return validate_enum(actor.kind, M.ACTOR_KINDS, field .. ".kind")
end

local function validate_remote(remote, field)
  if remote == nil then
    return nil
  end
  if type(remote) ~= "table" then
    return invalid(field, field .. " must be a table when present")
  end
  for _, key in ipairs({
    "provider",
    "hostname",
    "owner",
    "repo",
    "node_id",
    "graphql_id",
    "rest_id",
    "thread_node_id",
    "comment_node_id",
    "author",
    "body",
  }) do
    if remote[key] ~= nil and type(remote[key]) ~= "string" then
      return invalid(field .. "." .. key, field .. "." .. key .. " must be a string")
    end
  end
  if remote.number ~= nil and (type(remote.number) ~= "number" or remote.number < 1) then
    return invalid(field .. ".number", field .. ".number must be a positive integer")
  end
  return nil
end

function M.now()
  return os.date("!%Y-%m-%dT%H:%M:%SZ")
end

-- Opaque remote identifiers are preserved as strings so large numeric IDs
-- survive without Lua/JSON precision loss.
function M.remote_id(value)
  if non_empty_string(value) then
    return contracts.ok(value)
  end
  if type(value) == "number" and value == math.floor(value) and value >= 0 then
    if value > 9007199254740991 then
      return err("invalid_schema", "large numeric remote IDs must be passed as strings")
    end
    return contracts.ok(string.format("%.0f", value))
  end
  return err("invalid_schema", "remote ID must be an opaque non-empty string")
end

function M.validate_suggestion(suggestion, field)
  field = field or "suggestion"
  if type(suggestion) ~= "table" then
    return invalid(field, field .. " must be a table")
  end
  local snapshot_error = validate_snapshot_id(suggestion.original_snapshot_id, field .. ".original_snapshot_id")
  if snapshot_error then
    return snapshot_error
  end
  if suggestion.original_snapshot_id == nil then
    return invalid(field .. ".original_snapshot_id", "suggestion requires original_snapshot_id")
  end
  local range_error = validate_range(suggestion.start_line, suggestion.end_line, field, "range")
  if range_error then
    return range_error
  end
  local lines_error = validate_string_array(suggestion.original_lines, field .. ".original_lines", false)
  if lines_error then
    return lines_error
  end
  local expected = suggestion.end_line - suggestion.start_line + 1
  if #suggestion.original_lines ~= expected then
    return invalid(field .. ".original_lines", "original_lines count does not match the suggestion range")
  end
  local hash_error = validate_string(suggestion.original_hash, field .. ".original_hash")
  if hash_error then
    return hash_error
  end
  return validate_string_array(suggestion.replacement_lines, field .. ".replacement_lines", false)
end

function M.validate_comment(comment)
  if type(comment) ~= "table" then
    return invalid("comment", "comment must be a table")
  end
  local id_error = validate_id(comment.id, "c", "comment.id")
  if id_error then
    return id_error
  end
  local actor_error = validate_actor(comment.author, "comment.author")
  if actor_error then
    return actor_error
  end
  local kind_error = validate_enum(comment.kind, M.COMMENT_KINDS, "comment.kind")
  if kind_error then
    return kind_error
  end
  local body_error = validate_string(comment.body, "comment.body", true)
  if body_error then
    return body_error
  end
  local visibility_error = validate_enum(comment.visibility, M.VISIBILITIES, "comment.visibility")
  if visibility_error then
    return visibility_error
  end
  if comment.kind == "suggestion" then
    local suggestion_error = M.validate_suggestion(comment.suggestion, "comment.suggestion")
    if suggestion_error then
      return suggestion_error
    end
  elseif comment.suggestion ~= nil then
    return invalid("comment.suggestion", "text comments must not carry a suggestion payload")
  end
  local remote_error = validate_remote(comment.remote, "comment.remote")
  if remote_error then
    return remote_error
  end
  local created_error = validate_timestamp(comment.created_at, "comment.created_at")
  if created_error then
    return created_error
  end
  local edited_error = validate_optional_timestamp(comment.edited_at, "comment.edited_at")
  if edited_error then
    return edited_error
  end
  local deleted_error = validate_optional_timestamp(comment.deleted_at, "comment.deleted_at")
  if deleted_error then
    return deleted_error
  end
  if comment.history ~= nil then
    if type(comment.history) ~= "table" then
      return invalid("comment.history", "comment.history must be a list")
    end
    for index, entry in ipairs(comment.history) do
      if type(entry) ~= "table" then
        return invalid(("comment.history[%d]"):format(index), "history entries must be tables")
      end
      if validate_string(entry.body, "comment.history.body", true) then
        return invalid(("comment.history[%d].body"):format(index), "history body must be a string")
      end
    end
  end
  return contracts.ok(comment)
end

function M.validate_report(report)
  if type(report) ~= "table" then
    return invalid("report", "report must be a table")
  end
  local id_error = validate_id(report.id, "a", "report.id")
  if id_error then
    return id_error
  end
  local state_error = validate_enum(report.state, M.DISPOSITIONS, "report.state")
  if state_error then
    return state_error
  end
  local actor_error = validate_actor(report.actor, "report.actor")
  if actor_error then
    return actor_error
  end
  local body_error = validate_string(report.body, "report.body", true)
  if body_error then
    return body_error
  end
  local revision_error = validate_id(report.inspected_revision_id, "r", "report.inspected_revision_id")
  if revision_error then
    return revision_error
  end
  if report.resulting_hashes ~= nil then
    if type(report.resulting_hashes) ~= "table" then
      return invalid("report.resulting_hashes", "resulting_hashes must be a table")
    end
    for path, hash in pairs(report.resulting_hashes) do
      if type(path) ~= "string" or type(hash) ~= "string" then
        return invalid("report.resulting_hashes", "resulting_hashes must map paths to hash strings")
      end
    end
  end
  if validate_timestamp(report.created_at, "report.created_at") then
    return invalid("report.created_at", "report.created_at must be a UTC RFC 3339 timestamp")
  end
  return contracts.ok(report)
end

function M.validate_application(application)
  if type(application) ~= "table" then
    return invalid("application", "application must be a table")
  end
  if validate_id(application.comment_id, "c", "application.comment_id") then
    return invalid("application.comment_id", "application.comment_id must be a comment ID")
  end
  if validate_string(application.before_hash, "application.before_hash") then
    return invalid("application.before_hash", "application.before_hash must be a non-empty string")
  end
  if validate_string(application.after_hash, "application.after_hash") then
    return invalid("application.after_hash", "application.after_hash must be a non-empty string")
  end
  if validate_timestamp(application.applied_at, "application.applied_at") then
    return invalid("application.applied_at", "application.applied_at must be a UTC RFC 3339 timestamp")
  end
  return contracts.ok(application)
end

function M.validate_anchor(anchor, opts)
  opts = opts or {}
  if type(anchor) ~= "table" then
    return invalid("anchor", "anchor must be a table")
  end
  local scope_error = validate_enum(anchor.scope, M.SCOPES, "anchor.scope")
  if scope_error then
    return scope_error
  end
  local side_error = validate_enum(anchor.side, M.SIDES, "anchor.side")
  if side_error then
    return side_error
  end
  if type(anchor.original) ~= "table" then
    return invalid("anchor.original", "anchor.original must be a table")
  end
  if type(anchor.current) ~= "table" then
    return invalid("anchor.current", "anchor.current must be a table")
  end

  local original = anchor.original
  if validate_id(original.revision_id, "r", "anchor.original.revision_id") then
    return invalid("anchor.original.revision_id", "original revision ID must be a revision ID")
  end
  if validate_string(original.path, "anchor.original.path") then
    return invalid("anchor.original.path", "original path must be a non-empty string")
  end
  if validate_enum(original.source, M.SOURCES, "anchor.original.source") then
    return invalid("anchor.original.source", "original source is not supported")
  end
  if validate_optional_string(original.commit_oid, "anchor.original.commit_oid") then
    return invalid("anchor.original.commit_oid", "commit_oid must be a string")
  end
  if original.snapshot_id ~= nil then
    local snapshot_error = validate_snapshot_id(original.snapshot_id, "anchor.original.snapshot_id")
    if snapshot_error then
      return snapshot_error
    end
  end
  local availability = original.availability or "saved"
  if validate_enum(availability, M.AVAILABILITY, "anchor.original.availability") then
    return invalid("anchor.original.availability", "original availability is not supported")
  end
  if availability ~= "unavailable" and original.snapshot_id == nil then
    return invalid("anchor.original.snapshot_id", "available original evidence requires a snapshot ID")
  end
  local original_range_error = validate_range(
    original.start_line,
    original.end_line,
    "anchor.original",
    anchor.scope
  )
  if original_range_error then
    return original_range_error
  end
  if anchor.scope ~= "file" then
    if availability == "unavailable" then
      if original.selected_lines ~= nil and type(original.selected_lines) ~= "table" then
        return invalid("anchor.original.selected_lines", "unavailable original selected_lines must be a list or null")
      end
    else
      if type(original.selected_lines) ~= "table" then
        return invalid("anchor.original.selected_lines", "line/range anchors require selected_lines")
      end
      if validate_string_array(original.selected_lines, "anchor.original.selected_lines", false) then
        return invalid("anchor.original.selected_lines", "selected_lines must be a list of strings")
      end
      local expected = original.end_line - original.start_line + 1
      if #original.selected_lines ~= expected then
        return err("snapshot_mismatch", "selected_lines count does not match the original range", {
          expected = expected,
          actual = #original.selected_lines,
        })
      end
    end
  elseif original.selected_lines ~= nil and type(original.selected_lines) ~= "table" then
    return invalid("anchor.original.selected_lines", "file anchors must use null or empty selected lines")
  end
  if validate_string_array(original.context_before, "anchor.original.context_before", true) then
    return invalid("anchor.original.context_before", "context_before must be a list of strings")
  end
  if validate_string_array(original.context_after, "anchor.original.context_after", true) then
    return invalid("anchor.original.context_after", "context_after must be a list of strings")
  end
  if original.hunk ~= nil and type(original.hunk) ~= "table" then
    return invalid("anchor.original.hunk", "hunk evidence must be a table")
  end

  local current = anchor.current
  if validate_id(current.revision_id, "r", "anchor.current.revision_id") then
    return invalid("anchor.current.revision_id", "current revision ID must be a revision ID")
  end
  if validate_string(current.path, "anchor.current.path") then
    return invalid("anchor.current.path", "current path must be a non-empty string")
  end
  if validate_snapshot_id(current.snapshot_id, "anchor.current.snapshot_id") then
    return invalid("anchor.current.snapshot_id", "current snapshot ID must be a sha256:<hex> ID")
  end
  if validate_enum(current.state, M.ANCHOR_STATES, "anchor.current.state") then
    return invalid("anchor.current.state", "current anchor state is not supported")
  end
  if validate_enum(current.availability, M.AVAILABILITY, "anchor.current.availability") then
    return invalid("anchor.current.availability", "current availability is not supported")
  end
  local current_range_error = nil
  if anchor.scope ~= "file"
    and current.start_line == nil
    and current.end_line == nil
    and (current.state == "ambiguous" or current.state == "missing" or current.state == "outdated")
  then
    current_range_error = nil
  else
    current_range_error = validate_range(
      current.start_line,
      current.end_line,
      "anchor.current",
      anchor.scope
    )
  end
  if current_range_error then
    return current_range_error
  end
  if current.reason ~= nil and type(current.reason) ~= "string" then
    return invalid("anchor.current.reason", "current.reason must be a string")
  end

  if anchor.amendments ~= nil then
    if type(anchor.amendments) ~= "table" then
      return invalid("anchor.amendments", "anchor.amendments must be a list")
    end
    for index, amendment in ipairs(anchor.amendments) do
      local field = ("anchor.amendments[%d]"):format(index)
      if type(amendment) ~= "table" then
        return invalid(field, "anchor amendments must be tables")
      end
      if validate_id(amendment.revision_id, "r", field .. ".revision_id") then
        return invalid(field .. ".revision_id", "amendment revision ID is invalid")
      end
      if validate_string(amendment.path, field .. ".path") then
        return invalid(field .. ".path", "amendment path must be a non-empty string")
      end
      if validate_enum(amendment.side, M.SIDES, field .. ".side") then
        return invalid(field .. ".side", "amendment side is not supported")
      end
      local snapshot_error = validate_snapshot_id(amendment.snapshot_id, field .. ".snapshot_id")
      if snapshot_error then
        return snapshot_error
      end
      local amendment_range_error = validate_range(
        amendment.start_line,
        amendment.end_line,
        field,
        "range"
      )
      if amendment_range_error then
        return amendment_range_error
      end
      if validate_string_array(amendment.selected_lines, field .. ".selected_lines", false) then
        return invalid(field .. ".selected_lines", "amendment selected_lines must be a list of strings")
      end
      local expected = amendment.end_line - amendment.start_line + 1
      if #amendment.selected_lines ~= expected then
        return err("snapshot_mismatch", "amendment selected_lines count does not match range", {
          field = field,
        })
      end
      if validate_string_array(amendment.context_before, field .. ".context_before", true) then
        return invalid(field .. ".context_before", "amendment context_before must be a list of strings")
      end
      if validate_string_array(amendment.context_after, field .. ".context_after", true) then
        return invalid(field .. ".context_after", "amendment context_after must be a list of strings")
      end
      if validate_actor(amendment.actor, field .. ".actor") then
        return invalid(field .. ".actor", "amendment actor is invalid")
      end
      if validate_timestamp(amendment.at, field .. ".at") then
        return invalid(field .. ".at", "amendment time must be a UTC RFC 3339 timestamp")
      end
      if amendment.reason ~= nil and type(amendment.reason) ~= "string" then
        return invalid(field .. ".reason", "amendment reason must be a string")
      end
    end
  end

  if original.snapshot_id and type(opts.snapshots) == "table" then
    local bytes = opts.snapshots[original.snapshot_id]
    if type(bytes) == "string" then
      local actual_id = "sha256:" .. vim.fn.sha256(bytes)
      if actual_id ~= original.snapshot_id then
        return err("snapshot_mismatch", "original snapshot content does not match its ID", {
          expected = original.snapshot_id,
          actual = actual_id,
        })
      end
      if anchor.scope ~= "file" then
        local lines = snapshot.lines(bytes)
        local selected = {}
        for line = original.start_line, original.end_line do
          selected[#selected + 1] = lines[line]
        end
        if not vim.deep_equal(selected, original.selected_lines) then
          return err("snapshot_mismatch", "original selected lines do not match snapshot content", {
            snapshot_id = original.snapshot_id,
          })
        end
      end
    end
  end

  return contracts.ok(anchor)
end

function M.validate_thread(thread, opts)
  opts = opts or {}
  if type(thread) ~= "table" then
    return invalid("thread", "thread must be a table")
  end
  if validate_id(thread.id, "t", "thread.id") then
    return invalid("thread.id", "thread ID must be a thread ID")
  end
  if validate_enum(thread.type, M.THREAD_TYPES, "thread.type") then
    return invalid("thread.type", "thread type is not supported")
  end
  if validate_enum(thread.origin, M.ORIGINS, "thread.origin") then
    return invalid("thread.origin", "thread origin is not supported")
  end
  if validate_enum(thread.resolution, M.RESOLUTIONS, "thread.resolution") then
    return invalid("thread.resolution", "thread resolution is not supported")
  end
  local anchor_error = M.validate_anchor(thread.anchor, opts)
  if not anchor_error.ok then
    return anchor_error
  end
  if validate_timestamp(thread.created_at, "thread.created_at") then
    return invalid("thread.created_at", "thread.created_at must be a UTC RFC 3339 timestamp")
  end
  if validate_timestamp(thread.updated_at, "thread.updated_at") then
    return invalid("thread.updated_at", "thread.updated_at must be a UTC RFC 3339 timestamp")
  end
  if thread.deleted_at ~= nil and validate_timestamp(thread.deleted_at, "thread.deleted_at") then
    return invalid("thread.deleted_at", "thread.deleted_at must be a UTC RFC 3339 timestamp")
  end
  if thread.remote ~= nil and validate_remote(thread.remote, "thread.remote") then
    return invalid("thread.remote", "thread.remote must be a table")
  end

  local seen = {}
  local function claim(value, kind)
    if seen[value] then
      return err("duplicate_id", "duplicate ID in thread", { id = value, kind = kind })
    end
    seen[value] = true
    return nil
  end

  if type(thread.comments) ~= "table" then
    return invalid("thread.comments", "thread.comments must be a list")
  end
  for _, comment in ipairs(thread.comments) do
    local comment_error = M.validate_comment(comment)
    if not comment_error.ok then
      return comment_error
    end
    local duplicate = claim(comment.id, "comment")
    if duplicate then
      return duplicate
    end
  end

  if type(thread.addressed_reports) ~= "table" then
    return invalid("thread.addressed_reports", "addressed_reports must be a list")
  end
  for _, report in ipairs(thread.addressed_reports) do
    local report_error = M.validate_report(report)
    if not report_error.ok then
      return report_error
    end
    local duplicate = claim(report.id, "report")
    if duplicate then
      return duplicate
    end
  end

  if type(thread.applications) ~= "table" then
    return invalid("thread.applications", "applications must be a list")
  end
  for _, application in ipairs(thread.applications) do
    local application_error = M.validate_application(application)
    if not application_error.ok then
      return application_error
    end
  end

  return contracts.ok(thread)
end

function M.validate_revision(revision)
  if type(revision) ~= "table" then
    return invalid("revision", "revision must be a table")
  end
  if validate_id(revision.id, "r", "revision.id") then
    return invalid("revision.id", "revision ID must be a revision ID")
  end
  if validate_timestamp(revision.created_at, "revision.created_at") then
    return invalid("revision.created_at", "revision.created_at must be a UTC RFC 3339 timestamp")
  end
  if validate_enum(revision.content_source, M.CONTENT_SOURCES, "revision.content_source") then
    return invalid("revision.content_source", "revision content source is not supported")
  end
  for _, key in ipairs({ "source_head_oid", "base_ref", "base_oid", "head_oid", "merge_base_oid" }) do
    if revision[key] ~= nil and type(revision[key]) ~= "string" then
      return invalid("revision." .. key, "revision." .. key .. " must be a string")
    end
  end
  if revision.policy ~= nil and not M.POLICIES[revision.policy] then
    return invalid("revision.policy", "revision.policy must be direct or merge-base")
  end
  if type(revision.files) ~= "table" then
    return invalid("revision.files", "revision.files must be a list")
  end
  for index, file in ipairs(revision.files) do
    local field = ("revision.files[%d]"):format(index)
    if type(file) ~= "table" then
      return invalid(field, "revision file references must be tables")
    end
    if validate_string(file.path, field .. ".path") then
      return invalid(field .. ".path", "revision file path must be a non-empty string")
    end
    if file.side ~= nil and not M.SIDES[file.side] then
      return invalid(field .. ".side", "revision file side must be content, old, or new")
    end
    local snapshot_error = validate_snapshot_id(file.snapshot_id, field .. ".snapshot_id")
    if snapshot_error then
      return snapshot_error
    end
    if file.mode ~= nil and type(file.mode) ~= "string" then
      return invalid(field .. ".mode", "revision file mode must be a string")
    end
    if file.version ~= nil and type(file.version) ~= "string" then
      return invalid(field .. ".version", "revision file version must be a string")
    end
  end
  return contracts.ok(revision)
end

function M.validate_publication_attempt(attempt)
  if type(attempt) ~= "table" then
    return invalid("publication_attempt", "publication attempt must be a table")
  end
  if validate_id(attempt.id, "p", "publication_attempt.id") then
    return invalid("publication_attempt.id", "publication attempt ID is invalid")
  end
  if validate_enum(attempt.state, M.PUBLICATION_STATES, "publication_attempt.state") then
    return invalid("publication_attempt.state", "publication attempt state is not supported")
  end
  if attempt.target_revision_id ~= nil then
    if validate_id(attempt.target_revision_id, "r", "publication_attempt.target_revision_id") then
      return invalid("publication_attempt.target_revision_id", "target revision ID is invalid")
    end
  end
  if validate_timestamp(attempt.created_at, "publication_attempt.created_at") then
    return invalid("publication_attempt.created_at", "created_at must be a UTC RFC 3339 timestamp")
  end
  if attempt.updated_at ~= nil and validate_timestamp(attempt.updated_at, "publication_attempt.updated_at") then
    return invalid("publication_attempt.updated_at", "updated_at must be a UTC RFC 3339 timestamp")
  end
  if type(attempt.operations) ~= "table" then
    return invalid("publication_attempt.operations", "operations must be a list")
  end
  local seen = {}
  for index, operation in ipairs(attempt.operations) do
    local field = ("publication_attempt.operations[%d]"):format(index)
    if type(operation) ~= "table" then
      return invalid(field, "operations must be tables")
    end
    if validate_id(operation.id, "o", field .. ".id") then
      return invalid(field .. ".id", "operation ID is invalid")
    end
    if seen[operation.id] then
      return err("duplicate_id", "duplicate operation ID", { id = operation.id })
    end
    seen[operation.id] = true
    if validate_string(operation.kind, field .. ".kind") then
      return invalid(field .. ".kind", "operation kind must be a non-empty string")
    end
    if validate_enum(operation.state, M.OPERATION_STATES, field .. ".state") then
      return invalid(field .. ".state", "operation state is not supported")
    end
    if validate_string(operation.payload_hash, field .. ".payload_hash") then
      return invalid(field .. ".payload_hash", "operation payload_hash must be a non-empty string")
    end
    if operation.dependencies ~= nil and type(operation.dependencies) ~= "table" then
      return invalid(field .. ".dependencies", "operation dependencies must be a list")
    end
  end
  return contracts.ok(attempt)
end

function M.validate_session(doc, opts)
  opts = opts or {}
  if type(doc) ~= "table" then
    return invalid("session", "session document must be a table")
  end
  if doc.schema == nil then
    return invalid("schema", "session.schema is required")
  end
  if doc.schema ~= M.VERSION then
    local details = {
      found = doc.schema,
      supported = M.VERSION,
    }
    if type(doc.schema) == "number" and doc.schema > M.VERSION then
      details.read_only = true
      details.reason = "newer_schema"
    end
    return err("unsupported_schema", "session schema is not supported by this reader", details)
  end
  if type(doc.generation) ~= "number" or doc.generation ~= math.floor(doc.generation) or doc.generation < 0 then
    return invalid("generation", "session.generation must be a non-negative integer")
  end
  if validate_id(doc.id, "s", "session.id") then
    return invalid("session.id", "session ID must be a session ID")
  end
  if validate_string(doc.name, "session.name") then
    return invalid("session.name", "session.name must be a non-empty string")
  end
  if validate_timestamp(doc.created_at, "session.created_at") then
    return invalid("session.created_at", "created_at must be a UTC RFC 3339 timestamp")
  end
  if validate_timestamp(doc.updated_at, "session.updated_at") then
    return invalid("session.updated_at", "updated_at must be a UTC RFC 3339 timestamp")
  end

  local seen = {}
  local function claim(value, kind)
    if seen[value] then
      return err("duplicate_id", "duplicate ID in session", { id = value, kind = kind })
    end
    seen[value] = true
    return nil
  end
  local duplicate = claim(doc.id, "session")
  if duplicate then
    return duplicate
  end

  local source_spec = vim.deepcopy(doc.source or {})
  if source_spec.content_source == nil and type(doc.comparison) == "table" then
    source_spec.content_source = doc.comparison.content_source
  end
  local source = contracts.source(source_spec)
  if not source.ok then
    return source
  end

  if type(doc.comparison) ~= "table" then
    return invalid("comparison", "session.comparison must be a table")
  end
  if validate_enum(doc.comparison.content_source, M.CONTENT_SOURCES, "comparison.content_source") then
    return invalid("comparison.content_source", "comparison content source is not supported")
  end
  if doc.comparison.content_source ~= source.value.content_source then
    return invalid("comparison", "source and comparison content sources must match")
  end
  for _, key in ipairs({ "base_ref", "base_oid", "head_oid" }) do
    if doc.comparison[key] ~= nil and type(doc.comparison[key]) ~= "string" then
      return invalid("comparison." .. key, "comparison." .. key .. " must be a string")
    end
  end
  if doc.comparison.policy ~= nil and not M.POLICIES[doc.comparison.policy] then
    return invalid("comparison.policy", "comparison.policy must be direct or merge-base")
  end

  local revision_ids = {}
  if type(doc.revisions) ~= "table" then
    return invalid("revisions", "session.revisions must be a list")
  end
  for _, revision in ipairs(doc.revisions) do
    local revision_error = M.validate_revision(revision)
    if not revision_error.ok then
      return revision_error
    end
    duplicate = claim(revision.id, "revision")
    if duplicate then
      return duplicate
    end
    revision_ids[revision.id] = true
  end

  if doc.current_revision_id ~= nil then
    if validate_id(doc.current_revision_id, "r", "current_revision_id") then
      return invalid("current_revision_id", "current_revision_id must be a revision ID")
    end
    if not revision_ids[doc.current_revision_id] then
      return invalid("current_revision_id", "current_revision_id does not reference a revision")
    end
  end

  if type(doc.threads) ~= "table" then
    return invalid("threads", "session.threads must be a list")
  end
  for _, thread in ipairs(doc.threads) do
    local thread_error = M.validate_thread(thread, opts)
    if not thread_error.ok then
      return thread_error
    end
    duplicate = claim(thread.id, "thread")
    if duplicate then
      return duplicate
    end
    local original_revision = thread.anchor.original.revision_id
    local current_revision = thread.anchor.current.revision_id
    if not revision_ids[original_revision] then
      return invalid("thread.anchor.original.revision_id", "anchor references an unknown revision", {
        revision_id = original_revision,
      })
    end
    if not revision_ids[current_revision] then
      return invalid("thread.anchor.current.revision_id", "current anchor references an unknown revision", {
        revision_id = current_revision,
      })
    end
    for _, comment in ipairs(thread.comments) do
      duplicate = claim(comment.id, "comment")
      if duplicate then
        return duplicate
      end
    end
    for _, report in ipairs(thread.addressed_reports) do
      duplicate = claim(report.id, "report")
      if duplicate then
        return duplicate
      end
    end
  end

  if type(doc.publication_attempts) ~= "table" then
    return invalid("publication_attempts", "session.publication_attempts must be a list")
  end
  for _, attempt in ipairs(doc.publication_attempts) do
    local attempt_error = M.validate_publication_attempt(attempt)
    if not attempt_error.ok then
      return attempt_error
    end
    duplicate = claim(attempt.id, "publication_attempt")
    if duplicate then
      return duplicate
    end
    if attempt.target_revision_id and not revision_ids[attempt.target_revision_id] then
      return invalid("publication_attempt.target_revision_id", "publication targets an unknown revision", {
        revision_id = attempt.target_revision_id,
      })
    end
    for _, operation in ipairs(attempt.operations) do
      duplicate = claim(operation.id, "operation")
      if duplicate then
        return duplicate
      end
    end
  end

  if type(doc.reviewed) ~= "table" then
    return invalid("reviewed", "session.reviewed must be a table")
  end
  for key, value in pairs(doc.reviewed) do
    if type(key) ~= "string" or type(value) ~= "table" then
      return invalid("reviewed", "reviewed fingerprints must map strings to tables")
    end
  end
  if doc.applied_requests ~= nil then
    if type(doc.applied_requests) ~= "table" then
      return invalid("applied_requests", "session.applied_requests must be a table")
    end
    for request_id, entry in pairs(doc.applied_requests) do
      if type(request_id) ~= "string" or request_id == "" or type(entry) ~= "table" then
        return invalid("applied_requests", "applied_requests must map request IDs to entries")
      end
      if type(entry.generation) ~= "number"
        or entry.generation ~= math.floor(entry.generation)
        or entry.generation < 0
      then
        return invalid("applied_requests.generation", "applied request generation must be a non-negative integer")
      end
      if validate_timestamp(entry.at, "applied_requests.at") then
        return invalid("applied_requests.at", "applied request time must be a UTC RFC 3339 timestamp")
      end
    end
  end
  for _, field in ipairs({ "remote_activity", "owned_resources", "undo" }) do
    if type(doc[field]) ~= "table" then
      return invalid(field, "session." .. field .. " must be a table")
    end
  end

  return contracts.ok(doc)
end

-- Explicit migration registry. No historical product schema is invented here;
-- callers/tests can register a synthetic step from an older version. Migration
-- stops at the first provider failure and never rewrites the original document.
M.MIGRATIONS = {}

function M.migrate(doc)
  if type(doc) ~= "table" or type(doc.schema) ~= "number" then
    return invalid("schema", "migration requires a numeric schema version")
  end
  if doc.schema == M.VERSION then
    return contracts.ok(vim.deepcopy(doc))
  end
  if doc.schema > M.VERSION then
    return err("unsupported_schema", "newer session schemas are read-only", {
      found = doc.schema,
      supported = M.VERSION,
      read_only = true,
      reason = "newer_schema",
    })
  end
  local current = vim.deepcopy(doc)
  local version = current.schema
  local steps = 0
  while version < M.VERSION do
    local migration = M.MIGRATIONS[version]
    if type(migration) ~= "function" then
      return err("unsupported_schema", "no migration is available for this schema", {
        found = doc.schema,
        supported = M.VERSION,
        from = version,
        to = M.VERSION,
        missing_migration = true,
      })
    end
    local ok, migrated = pcall(migration, vim.deepcopy(current))
    if not ok then
      return err("migration_failed", "migration step failed", {
        from = version,
        error = tostring(migrated),
      })
    end
    if contracts.is_result(migrated) then
      if not migrated.ok then
        return migrated
      end
      migrated = migrated.value
    end
    if type(migrated) ~= "table" or type(migrated.schema) ~= "number" or migrated.schema <= version then
      return err("migration_failed", "migration step did not advance the schema version", {
        from = version,
      })
    end
    current = migrated
    version = current.schema
    steps = steps + 1
    if steps > 100 then
      return err("migration_failed", "migration did not converge")
    end
  end
  local valid = M.validate_session(current)
  if not valid.ok then
    return valid
  end
  return contracts.ok(current)
end

local function finish_constructor(result)
  if not result.ok then
    return result
  end
  return contracts.ok(result.value)
end

function M.new_revision(fields)
  fields = vim.deepcopy(fields or {})
  local revision = {
    id = fields.id or ids.new("r"),
    created_at = fields.created_at or M.now(),
    content_source = fields.content_source,
    source_head_oid = fields.source_head_oid,
    base_ref = fields.base_ref,
    base_oid = fields.base_oid,
    head_oid = fields.head_oid,
    merge_base_oid = fields.merge_base_oid,
    policy = fields.policy,
    files = fields.files or {},
  }
  return finish_constructor(M.validate_revision(revision))
end

function M.new_thread(fields)
  fields = vim.deepcopy(fields or {})
  local thread = {
    id = fields.id or ids.new("t"),
    type = fields.type or "issue",
    origin = fields.origin or "local",
    resolution = fields.resolution or "open",
    anchor = fields.anchor,
    comments = fields.comments or {},
    addressed_reports = fields.addressed_reports or {},
    applications = fields.applications or {},
    remote = fields.remote,
    created_at = fields.created_at or M.now(),
    updated_at = fields.updated_at or fields.created_at or M.now(),
    deleted_at = fields.deleted_at,
  }
  return finish_constructor(M.validate_thread(thread))
end

function M.new_comment(fields)
  fields = vim.deepcopy(fields or {})
  local comment = {
    id = fields.id or ids.new("c"),
    author = fields.author or { name = "reviewer", kind = "human" },
    kind = fields.kind or "text",
    body = fields.body or "",
    suggestion = fields.suggestion,
    visibility = fields.visibility or "local",
    remote = fields.remote,
    created_at = fields.created_at or M.now(),
    edited_at = fields.edited_at,
    deleted_at = fields.deleted_at,
    history = fields.history or {},
  }
  return finish_constructor(M.validate_comment(comment))
end

function M.new_report(fields)
  fields = vim.deepcopy(fields or {})
  local report = {
    id = fields.id or ids.new("a"),
    state = fields.state or "addressed",
    actor = fields.actor or { name = "agent", kind = "agent" },
    body = fields.body or "",
    inspected_revision_id = fields.inspected_revision_id,
    resulting_hashes = fields.resulting_hashes or {},
    created_at = fields.created_at or M.now(),
  }
  return finish_constructor(M.validate_report(report))
end

function M.new_publication_attempt(fields)
  fields = vim.deepcopy(fields or {})
  local attempt = {
    id = fields.id or ids.new("p"),
    state = fields.state or "planned",
    target_revision_id = fields.target_revision_id,
    operations = fields.operations or {},
    created_at = fields.created_at or M.now(),
    updated_at = fields.updated_at or fields.created_at or M.now(),
  }
  return finish_constructor(M.validate_publication_attempt(attempt))
end

function M.new_session(fields)
  fields = vim.deepcopy(fields or {})
  local comparison = fields.comparison
  if comparison == nil and type(fields.source) == "table" then
    comparison = {
      content_source = fields.source.content_source,
      base_ref = fields.source.comparison and fields.source.comparison.base_ref,
      policy = fields.source.comparison and fields.source.comparison.policy,
    }
  end
  local session = {
    schema = M.VERSION,
    generation = fields.generation or 0,
    id = fields.id or ids.new("s"),
    name = fields.name or "Review",
    created_at = fields.created_at or M.now(),
    updated_at = fields.updated_at or fields.created_at or M.now(),
    source = fields.source,
    comparison = comparison,
    revisions = fields.revisions or {},
    current_revision_id = fields.current_revision_id,
    threads = fields.threads or {},
    reviewed = fields.reviewed or {},
    applied_requests = fields.applied_requests or {},
    publication_attempts = fields.publication_attempts or {},
    remote_activity = fields.remote_activity or {},
    owned_resources = fields.owned_resources or {},
    undo = fields.undo or {},
  }
  return finish_constructor(M.validate_session(session))
end

return M
