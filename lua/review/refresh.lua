-- Resolve all conversation anchors against one candidate revision/content set.

local anchor = require("review.anchor")
local contracts = require("review.contracts")
local snapshot = require("review.snapshot")
local store = require("review.store")

local M = {}

local function candidate_for(path, candidates, document, repository)
  if candidates[path] ~= nil then
    return candidates[path]
  end
  if document.source.kind == "local" and repository ~= nil then
    return snapshot.read_file(repository.root .. "/" .. path, {
      source = "worktree",
      path = path,
    }).value
  end
  return nil
end

function M.document(document, opts)
  opts = opts or {}
  local candidates = opts.candidates or {}
  local changed = 0
  local uncertain = 0
  for _, thread in ipairs(document.threads or {}) do
    local original = thread.anchor.original
    local path = (thread.anchor.current and thread.anchor.current.path) or original.path
    local candidate = candidate_for(path, candidates, document, opts.repository)
    local original_bytes = nil
    if original.snapshot_id ~= nil and opts.root ~= nil then
      local object = store.read_object({ storage_root = opts.root }, original.snapshot_id)
      if object.ok then
        original_bytes = object.value
      end
    end
    local resolved = anchor.resolve({
      original = {
        revision_id = original.revision_id,
        path = original.path,
        side = original.side,
        snapshot_id = original.snapshot_id,
        snapshot_bytes = original_bytes,
        start_line = original.start_line,
        end_line = original.end_line,
        selected_lines = original.selected_lines,
        context_before = original.context_before,
        context_after = original.context_after,
        availability = original.availability,
        scope = thread.anchor.scope,
      },
      candidate = {
        path = path,
        side = thread.anchor.side,
        snapshot_id = candidate and candidate.id or nil,
        snapshot_bytes = candidate and candidate.bytes or nil,
        availability = candidate and candidate.availability or "unavailable",
      },
    }, {
      renames = opts.renames,
    })
    if resolved.ok then
      local value = resolved.value
      thread.anchor.current = {
        revision_id = document.current_revision_id,
        path = value.path or path,
        side = value.side or thread.anchor.side,
        snapshot_id = value.snapshot_id,
        state = value.state,
        start_line = value.start_line,
        end_line = value.end_line,
        availability = value.availability,
        reason = value.reason,
      }
      changed = changed + 1
      if value.state == "ambiguous" or value.state == "missing" or value.state == "outdated" then
        uncertain = uncertain + 1
      end
    else
      thread.anchor.current = {
        revision_id = document.current_revision_id,
        path = path,
        side = thread.anchor.side,
        state = "missing",
        availability = "unavailable",
        reason = resolved.error.message,
      }
      uncertain = uncertain + 1
    end
    for _, report in ipairs(thread.addressed_reports or {}) do
      report.applicable_to_current = report.inspected_revision_id == document.current_revision_id
      report.historical = report.applicable_to_current ~= true
    end
  end
  return contracts.ok({ changed = changed, uncertain = uncertain })
end

return M
