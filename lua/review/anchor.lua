-- Conservative anchor resolution.
--
-- The resolver is pure: it receives immutable original evidence and candidate
-- content bytes, and returns a confidence result plus a separate navigation
-- hint. It never mutates the original evidence and never turns an uncertain
-- match into a canonical location.

local contracts = require("review.contracts")
local snapshot = require("review.snapshot")

local M = {}

local MAX_DIFF_CELLS = 4000000

local function sha256_id(bytes)
  return "sha256:" .. vim.fn.sha256(bytes)
end

local function normalize(input, opts)
  if type(input) ~= "table" then
    return contracts.err("invalid_request", "anchor input must be a table")
  end
  local bytes = input.snapshot_bytes
  local id = input.snapshot_id
  if type(input.snapshot) == "table" then
    bytes = bytes or input.snapshot.bytes
    id = id or input.snapshot.id
  end
  if bytes == nil and id ~= nil and type(opts.snapshots) == "table" then
    bytes = opts.snapshots[id]
  end
  if bytes ~= nil and type(bytes) ~= "string" then
    return contracts.err("invalid_request", "snapshot bytes must be a string")
  end
  if bytes ~= nil then
    local actual = sha256_id(bytes)
    if id ~= nil and id ~= actual then
      return contracts.err("snapshot_mismatch", "snapshot bytes do not match snapshot ID", {
        expected = id,
        actual = actual,
      })
    end
    id = actual
  end
  return contracts.ok({
    bytes = bytes,
    snapshot_id = id,
    path = input.path,
    side = input.side,
    start_line = input.start_line,
    end_line = input.end_line,
    availability = input.availability or (input.snapshot and input.snapshot.availability),
  })
end

local function validate_range(start_line, end_line)
  if start_line == nil and end_line == nil then
    return nil, nil
  end
  local range = contracts.range(start_line, end_line)
  if not range.ok then
    return nil, range
  end
  return range.value, nil
end

local function lcs_ops(original, candidate)
  local n = #original
  local m = #candidate
  if n * m > MAX_DIFF_CELLS then
    return nil
  end

  local dp = {}
  for i = 0, n do
    dp[i] = {}
    for j = 0, m do
      dp[i][j] = 0
    end
  end
  for i = n - 1, 0, -1 do
    for j = m - 1, 0, -1 do
      if original[i + 1] == candidate[j + 1] then
        dp[i][j] = dp[i + 1][j + 1] + 1
      else
        dp[i][j] = math.max(dp[i + 1][j], dp[i][j + 1])
      end
    end
  end

  local ops = {}
  local i = 0
  local j = 0
  while i < n and j < m do
    if original[i + 1] == candidate[j + 1] then
      ops[#ops + 1] = { kind = "equal", old = i + 1, new = j + 1 }
      i = i + 1
      j = j + 1
    elseif dp[i + 1][j] >= dp[i][j + 1] then
      ops[#ops + 1] = { kind = "delete", old = i + 1 }
      i = i + 1
    else
      ops[#ops + 1] = { kind = "insert", new = j + 1 }
      j = j + 1
    end
  end
  while i < n do
    ops[#ops + 1] = { kind = "delete", old = i + 1 }
    i = i + 1
  end
  while j < m do
    ops[#ops + 1] = { kind = "insert", new = j + 1 }
    j = j + 1
  end
  return ops
end

local function map_range(original_lines, candidate_lines, start_line, end_line)
  local ops = lcs_ops(original_lines, candidate_lines)
  if ops == nil then
    return nil, "diff_too_large"
  end

  local mapping = {}
  for _, op in ipairs(ops) do
    if op.kind == "equal" then
      mapping[op.old] = op.new
    end
  end

  local mapped_start = mapping[start_line]
  if mapped_start == nil then
    return nil, "range_removed"
  end
  for line = start_line, end_line do
    if mapping[line] == nil then
      return nil, "range_removed"
    end
    if mapping[line] ~= mapped_start + (line - start_line) then
      return nil, "range_interrupted"
    end
    if candidate_lines[mapping[line]] ~= original_lines[line] then
      return nil, "text_changed"
    end
  end

  local mapped_end = mapped_start + (end_line - start_line)
  local checked = false
  local contiguous = true

  if start_line > 1 and mapping[start_line - 1] then
    checked = true
    if mapping[start_line - 1] + 1 ~= mapped_start then
      contiguous = false
    end
  end
  if end_line < #original_lines and mapping[end_line + 1] then
    checked = true
    if mapping[end_line + 1] ~= mapped_end + 1 then
      contiguous = false
    end
  end

  if not contiguous then
    return nil, "range_moved_or_replaced"
  end
  if not checked and not (start_line == 1 and end_line == #original_lines) then
    return nil, "range_isolated"
  end

  return {
    start_line = mapped_start,
    end_line = mapped_end,
  }
end

local function occurrences(candidate_lines, selected, before, after)
  local matches = {}
  if #selected == 0 then
    return matches
  end
  for start_line = 1, #candidate_lines - #selected + 1 do
    local equal = true
    for offset = 1, #selected do
      if candidate_lines[start_line + offset - 1] ~= selected[offset] then
        equal = false
        break
      end
    end
    if equal then
      local context_matches = true
      for index = 1, #before do
        local candidate_index = start_line - #before + index - 1
        if candidate_index < 1 or candidate_lines[candidate_index] ~= before[index] then
          context_matches = false
          break
        end
      end
      if context_matches and #after > 0 then
        for index = 1, #after do
          local candidate_index = start_line + #selected + index - 1
          if candidate_lines[candidate_index] ~= after[index] then
            context_matches = false
            break
          end
        end
      end
      matches[#matches + 1] = {
        start_line = start_line,
        end_line = start_line + #selected - 1,
        context_matches = context_matches,
      }
    end
  end
  return matches
end

local function choose_occurrences(matches, context_present)
  if not context_present then
    return matches
  end
  local contextual = {}
  for _, match in ipairs(matches) do
    if match.context_matches then
      contextual[#contextual + 1] = match
    end
  end
  return contextual
end

local function navigation_hint(candidate_path, matches)
  if #matches == 0 then
    return nil
  end
  return {
    path = candidate_path,
    start_line = matches[1].start_line,
    end_line = matches[1].end_line,
    note = "navigation hint only; not a canonical anchor",
  }
end

local function resolution(state, method, fields)
  local output = {
    state = state,
    method = method,
    path = fields.path,
    side = fields.side,
    snapshot_id = fields.snapshot_id,
    start_line = fields.start_line,
    end_line = fields.end_line,
    availability = fields.availability or "saved",
    reason = fields.reason,
    matches = fields.matches,
    navigation = fields.navigation,
    original_preserved = true,
    apply_allowed = false,
    publication_allowed = false,
  }

  if (state == "exact" or state == "mapped")
    and output.start_line ~= nil
    and (output.availability == "saved" or output.availability == "buffer_only")
  then
    output.apply_allowed = true
  end
  if (state == "exact" or state == "mapped")
    and output.start_line ~= nil
    and output.availability == "saved"
  then
    output.publication_allowed = true
  end
  return contracts.ok(output)
end

-- Resolve one original anchor against candidate content.
function M.resolve(input, opts)
  opts = opts or {}
  if type(input) ~= "table" then
    return contracts.err("invalid_request", "anchor.resolve requires an input table")
  end

  local original, original_error = normalize(input.original, opts)
  if not original.ok then
    return original_error
  end
  local candidate, candidate_error = normalize(input.candidate, opts)
  if not candidate.ok then
    return candidate_error
  end
  original = original.value
  candidate = candidate.value

  if type(original.path) ~= "string" or original.path == "" then
    return contracts.err("invalid_request", "original.path is required")
  end
  if original.side == nil then
    original.side = "content"
  end
  if candidate.side == nil then
    candidate.side = original.side
  end

  local scope = input.original.scope
  if scope == nil then
    scope = original.start_line == nil and "file" or "range"
  end

  local range, range_error = validate_range(original.start_line, original.end_line)
  if range_error then
    return range_error
  end

  local selected = input.original.selected_lines
  if scope ~= "file" then
    if type(selected) ~= "table" then
      return contracts.err("invalid_request", "non-file anchors require selected_lines")
    end
    local expected = original.end_line - original.start_line + 1
    if #selected ~= expected then
      return contracts.err("snapshot_mismatch", "selected_lines count does not match original range")
    end
  end
  local before = input.original.context_before or {}
  local after = input.original.context_after or {}
  local availability = candidate.availability or original.availability or "saved"

  if candidate.path == nil or candidate.path == "" then
    return resolution("missing", "none", {
      path = original.path,
      side = original.side,
      snapshot_id = candidate.snapshot_id,
      availability = "unavailable",
      reason = "candidate path is unavailable",
    })
  end

  if candidate.path ~= original.path then
    local rename = opts.rename
    if type(opts.renames) == "table" then
      rename = opts.renames[original.path] or rename
    end
    local verified = type(rename) == "table"
      and rename.verified == true
      and (rename.from == nil or rename.from == original.path)
      and (rename.to == nil or rename.to == candidate.path)
    if not verified then
      return resolution("outdated", "none", {
        path = candidate.path,
        side = candidate.side,
        snapshot_id = candidate.snapshot_id,
        availability = availability,
        reason = "path changed without a verified rename mapping",
      })
    end
  end

  if candidate.side ~= original.side then
    return resolution("outdated", "none", {
      path = candidate.path,
      side = candidate.side,
      snapshot_id = candidate.snapshot_id,
      availability = availability,
      reason = "Old/new side changed; original side is required",
    })
  end

  if original.bytes == nil then
    return resolution("missing", "none", {
      path = original.path,
      side = original.side,
      snapshot_id = original.snapshot_id,
      availability = original.availability or "unavailable",
      reason = "original snapshot is unavailable; refusing to pair old line numbers with new content",
    })
  end

  if candidate.bytes == nil then
    return resolution("missing", "none", {
      path = candidate.path,
      side = candidate.side,
      snapshot_id = candidate.snapshot_id,
      availability = availability,
      reason = "candidate content is unavailable",
    })
  end

  if scope == "file" then
    if original.snapshot_id ~= nil and original.snapshot_id == candidate.snapshot_id then
      return resolution("exact", "snapshot_identity", {
        path = candidate.path,
        side = candidate.side,
        snapshot_id = candidate.snapshot_id,
        availability = availability,
        reason = "file snapshot is unchanged",
      })
    end
    return resolution("mapped", "snapshot_identity", {
      path = candidate.path,
      side = candidate.side,
      snapshot_id = candidate.snapshot_id,
      availability = availability,
      reason = "verified file attachment",
    })
  end

  local original_lines = snapshot.lines(original.bytes)
  local candidate_lines = snapshot.lines(candidate.bytes)

  local selected_lines = selected
  if selected_lines == nil then
    selected_lines = {}
    for line = original.start_line, original.end_line do
      selected_lines[#selected_lines + 1] = original_lines[line]
    end
  end

  if original.snapshot_id ~= nil and original.snapshot_id == candidate.snapshot_id then
    return resolution("exact", "snapshot_identity", {
      path = candidate.path,
      side = candidate.side,
      snapshot_id = candidate.snapshot_id,
      start_line = original.start_line,
      end_line = original.end_line,
      availability = availability,
      reason = "file snapshot identity is unchanged",
    })
  end

  local mapped, map_reason = map_range(
    original_lines,
    candidate_lines,
    original.start_line,
    original.end_line
  )

  local all_matches = occurrences(candidate_lines, selected_lines, before, after)
  local context_present = #before > 0 or #after > 0
  local contextual = choose_occurrences(all_matches, context_present)

  if mapped == nil then
    if context_present then
      if #contextual > 1 then
        return resolution("ambiguous", "context_search", {
          path = candidate.path,
          side = candidate.side,
          snapshot_id = candidate.snapshot_id,
          availability = availability,
          reason = "multiple plausible matches; no canonical attachment",
          matches = contextual,
          navigation = navigation_hint(candidate.path, contextual),
        })
      end
      if #contextual == 1 then
        return resolution("mapped", "context_search", {
          path = candidate.path,
          side = candidate.side,
          snapshot_id = candidate.snapshot_id,
          start_line = contextual[1].start_line,
          end_line = contextual[1].end_line,
          availability = availability,
          reason = "unique selected text and context match",
          matches = contextual,
        })
      end
    end
    return resolution("outdated", "none", {
      path = candidate.path,
      side = candidate.side,
      snapshot_id = candidate.snapshot_id,
      availability = availability,
      reason = "original range was changed or removed without validated surrounding context ("
        .. tostring(map_reason)
        .. ")",
      navigation = navigation_hint(candidate.path, all_matches),
    })
  end

  if #contextual > 1 then
    return resolution("ambiguous", "context_search", {
      path = candidate.path,
      side = candidate.side,
      snapshot_id = candidate.snapshot_id,
      availability = availability,
      reason = "multiple plausible matches; no canonical attachment",
      matches = contextual,
      navigation = navigation_hint(candidate.path, contextual),
    })
  end

  if #contextual == 1 then
    return resolution("mapped", "range_diff", {
      path = candidate.path,
      side = candidate.side,
      snapshot_id = candidate.snapshot_id,
      start_line = contextual[1].start_line,
      end_line = contextual[1].end_line,
      availability = availability,
      reason = "untouched range mapped through edits with unique context",
      matches = contextual,
    })
  end

  if #all_matches > 1 then
    return resolution("ambiguous", "context_search", {
      path = candidate.path,
      side = candidate.side,
      snapshot_id = candidate.snapshot_id,
      availability = availability,
      reason = "selected text appears more than once",
      matches = all_matches,
      navigation = navigation_hint(candidate.path, all_matches),
    })
  end

  if #all_matches == 1 then
    return resolution("mapped", "range_diff", {
      path = candidate.path,
      side = candidate.side,
      snapshot_id = candidate.snapshot_id,
      start_line = all_matches[1].start_line,
      end_line = all_matches[1].end_line,
      availability = availability,
      reason = "untouched range mapped through edits",
      matches = all_matches,
    })
  end

  if #all_matches == 0 then
    return resolution("outdated", "range_diff", {
      path = candidate.path,
      side = candidate.side,
      snapshot_id = candidate.snapshot_id,
      availability = availability,
      reason = "range coordinates shifted but selected text no longer matches",
      navigation = navigation_hint(candidate.path, all_matches),
    })
  end

  return resolution("outdated", "none", {
    path = candidate.path,
    side = candidate.side,
    snapshot_id = candidate.snapshot_id,
    availability = availability,
    reason = "original range was changed or removed without a verified match",
    navigation = navigation_hint(candidate.path, all_matches),
  })
end

-- Explicit reattachment appends an attributed amendment and keeps the original
-- evidence byte-identical.
function M.reattach(anchor, selection)
  if type(anchor) ~= "table" or type(anchor.original) ~= "table" then
    return contracts.err("invalid_request", "reattach requires an anchor with original evidence")
  end
  if type(selection) ~= "table" then
    return contracts.err("invalid_request", "reattach requires a selection")
  end
  local range = contracts.range(selection.start_line, selection.end_line)
  if not range.ok then
    return range
  end
  if type(selection.path) ~= "string" or selection.path == "" then
    return contracts.err("invalid_request", "reattach selection requires a path")
  end
  if type(selection.selected_lines) ~= "table" then
    return contracts.err("invalid_request", "reattach selection requires selected_lines")
  end
  if type(selection.revision_id) ~= "string" or selection.revision_id == "" then
    return contracts.err("invalid_request", "reattach selection requires a revision_id")
  end
  local expected = range.value.end_line - range.value.start_line + 1
  if #selection.selected_lines ~= expected then
    return contracts.err("snapshot_mismatch", "reattach selected lines do not match range")
  end
  local actor = contracts.actor(selection.actor or { name = "reviewer", kind = "human" })
  if not actor.ok then
    return actor
  end

  local amended = vim.deepcopy(anchor)
  amended.amendments = amended.amendments or {}
  amended.amendments[#amended.amendments + 1] = {
    revision_id = selection.revision_id,
    path = selection.path,
    side = selection.side or anchor.side or "content",
    snapshot_id = selection.snapshot_id,
    start_line = range.value.start_line,
    end_line = range.value.end_line,
    selected_lines = vim.deepcopy(selection.selected_lines),
    context_before = vim.deepcopy(selection.context_before or {}),
    context_after = vim.deepcopy(selection.context_after or {}),
    actor = actor.value,
    at = selection.at or os.date("!%Y-%m-%dT%H:%M:%SZ"),
    reason = selection.reason or "explicit reattachment",
  }
  amended.current = {
    revision_id = selection.revision_id,
    path = selection.path,
    snapshot_id = selection.snapshot_id,
    state = "mapped",
    start_line = range.value.start_line,
    end_line = range.value.end_line,
    availability = selection.availability or "saved",
    reason = "explicit reattachment",
  }
  return contracts.ok(amended)
end

return M
