-- Readable Markdown feedback export.

local M = {}

local function range_text(entry)
  if entry.start_line == nil then
    return ""
  end
  if entry.end_line == entry.start_line then
    return ":" .. entry.start_line
  end
  return (":%d-%d"):format(entry.start_line, entry.end_line)
end

local function max_backticks(text)
  local maximum = 0
  for run in (text or ""):gmatch("`+") do
    maximum = math.max(maximum, #run)
  end
  return maximum
end

local function fence(text, language)
  local ticks = string.rep("`", math.max(3, max_backticks(text) + 1))
  local header = language and (language .. "\n") or ""
  return ticks .. header .. (text or "") .. (text and text:sub(-1) == "\n" and "" or "\n") .. ticks
end

local function availability(entry)
  return entry.availability or (entry.current and entry.current.availability) or "unknown"
end

function M.render(envelope)
  local lines = {
    "# efiew feedback export",
    "",
    "- session: " .. (envelope.session and envelope.session.name or "") .. " (" .. (envelope.session and envelope.session.id or "") .. ")",
    "- generation: " .. tostring(envelope.session and envelope.session.generation or ""),
    "- revision: " .. tostring(envelope.session and envelope.session.current_revision_id or ""),
    "- source: " .. tostring(envelope.session and envelope.session.source and envelope.session.source.kind or ""),
    "- comparison: " .. tostring(envelope.session and envelope.session.comparison and envelope.session.comparison.content_source or ""),
    "- threads: " .. tostring(envelope.count or #(envelope.threads or {})),
    "",
  }

  local by_file = {}
  local order = {}
  for _, entry in ipairs(envelope.threads or {}) do
    local path = entry.path or "<unknown>"
    if by_file[path] == nil then
      by_file[path] = {}
      order[#order + 1] = path
    end
    by_file[path][#by_file[path] + 1] = entry
  end
  table.sort(order)

  for _, path in ipairs(order) do
    lines[#lines + 1] = "## " .. path
    local reviewed = envelope.reviewed and envelope.reviewed[path]
    if reviewed then
      if reviewed.valid then
        lines[#lines + 1] = "Reviewed: yes"
      else
        lines[#lines + 1] = "Reviewed: invalid (" .. tostring(reviewed.reason or "changed") .. ")"
      end
    else
      lines[#lines + 1] = "Reviewed: no"
    end
    lines[#lines + 1] = ""

    for _, entry in ipairs(by_file[path]) do
      lines[#lines + 1] = ("### [%s] %s%s — %s"):format(
        entry.type,
        path,
        range_text(entry),
        tostring(entry.anchor_state or (entry.current and entry.current.state) or "unknown")
      )
      lines[#lines + 1] = ("- id: %s"):format(entry.id)
      lines[#lines + 1] = ("- resolution: %s"):format(entry.resolution)
      lines[#lines + 1] = ("- availability: %s"):format(availability(entry))
      if entry.scope == "file" then
        lines[#lines + 1] = "- scope: file (no line coordinates)"
      end
      local current = entry.current or {}
      if current.start_line ~= nil then
        lines[#lines + 1] = ("- current: %s:%d-%d (%s)"):format(
          current.path or path,
          current.start_line,
          current.end_line,
          current.state
        )
      else
        lines[#lines + 1] = ("- current: no canonical location (%s)"):format(current.state or "missing")
      end
      if current.reason then
        lines[#lines + 1] = "- current reason: " .. current.reason
      end
      if entry.anchor_state == "ambiguous"
        or entry.anchor_state == "missing"
        or entry.anchor_state == "outdated"
      then
        lines[#lines + 1] = "- ANCHOR UNCERTAIN: do not treat this as a verified disk coordinate"
      end
      if availability(entry) == "buffer_only" then
        lines[#lines + 1] = "- BUFFER ONLY: original text came from an unsaved buffer"
      end

      local original = entry.original or {}
      local evidence = {}
      for _, line in ipairs(original.context_before or {}) do
        evidence[#evidence + 1] = line
      end
      for _, line in ipairs(original.selected_lines or {}) do
        evidence[#evidence + 1] = line
      end
      for _, line in ipairs(original.context_after or {}) do
        evidence[#evidence + 1] = line
      end
      if #evidence > 0 then
        lines[#lines + 1] = ""
        lines[#lines + 1] = "Original evidence:"
        lines[#lines + 1] = fence(table.concat(evidence, "\n"), nil)
      else
        lines[#lines + 1] = "Original evidence: unavailable"
      end
      lines[#lines + 1] = ""

      for _, comment in ipairs(entry.comments or {}) do
        lines[#lines + 1] = ("#### %s (%s)%s%s"):format(
          comment.author and comment.author.name or "author",
          comment.visibility,
          comment.edited and " [edited]" or "",
          comment.deleted and " [deleted]" or ""
        )
        lines[#lines + 1] = comment.body or ""
        if comment.suggestion then
          lines[#lines + 1] = ""
          lines[#lines + 1] = "Original suggestion lines:"
          lines[#lines + 1] = fence(table.concat(comment.suggestion.original_lines or {}, "\n"), nil)
          lines[#lines + 1] = "Replacement suggestion:"
          lines[#lines + 1] = fence(table.concat(comment.suggestion.replacement_lines or {}, "\n"), "suggestion")
        end
        if comment.conflict then
          lines[#lines + 1] = "CONFLICT: local and remote bodies changed independently"
          lines[#lines + 1] = "Remote body:"
          lines[#lines + 1] = fence(comment.conflict.remote_body, nil)
        end
        lines[#lines + 1] = ""
      end

      for _, report in ipairs(entry.reports or {}) do
        lines[#lines + 1] = ("#### agent report: %s%s"):format(
          report.state,
          report.historical and " (historical)" or ""
        )
        lines[#lines + 1] = ("- inspected revision: %s"):format(report.inspected_revision_id)
        lines[#lines + 1] = ("- applicable to current: %s"):format(tostring(report.applicable_to_current == true))
        lines[#lines + 1] = report.body or ""
        lines[#lines + 1] = ""
      end
    end
  end

  return table.concat(lines, "\n")
end

function M.write(path, envelope)
  local data = M.render(envelope)
  local fd, error_message = vim.uv.fs_open(path, "w", 420)
  if not fd then
    return { ok = false, error = { code = "store_io_error", message = "could not open Markdown export", details = { error = tostring(error_message), path = path } } }
  end
  local written = vim.uv.fs_write(fd, data, 0)
  vim.uv.fs_close(fd)
  if not written then
    return { ok = false, error = { code = "store_io_error", message = "could not write Markdown export", details = { path = path } } }
  end
  return { ok = true, value = { path = path, bytes = #data } }
end

return M
