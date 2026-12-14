-- Feedback export: structured JSON (efiew.feedback/2) and agent-friendly Markdown.

local store = require("review.store")
local threads = require("review.threads")
local M = {}

M.SCHEMA = "efiew.feedback/2"

function M.build(session, opts)
  local list = threads.list(session, opts or {})
  return {
    schema = M.SCHEMA,
    session = {
      id = session.id,
      name = session.name,
      revision = session.revision,
      source = vim.deepcopy(session.source or {}),
    },
    count = #list,
    threads = list,
  }
end

function M.to_json(envelope)
  return vim.json.encode(envelope)
end

local function author_name(actor)
  if type(actor) == "table" then return actor.name or "unknown" end
  if type(actor) == "string" and actor ~= "" then return actor end
  return "unknown"
end

local function thread_location(thread)
  local anchor = thread.anchor or {}
  local original = anchor.original or {}
  local current = anchor.current or {}
  local path = current.path or original.path or "?"
  if anchor.scope == "file" then return path end
  local start_line = original.start_line
  local end_line = original.end_line or start_line
  if current.start_line and (current.state == "exact" or current.state == "mapped") then
    start_line, end_line = current.start_line, current.end_line or current.start_line
  end
  if type(start_line) ~= "number" then return path end
  return ("%s:%d-%d"):format(path, start_line, end_line or start_line)
end

local function suggestion_block(suggestion)
  local lines = { "```diff" }
  for _, line in ipairs(suggestion.original_lines or {}) do
    lines[#lines + 1] = "- " .. line
  end
  for _, line in ipairs(suggestion.replacement_lines or {}) do
    lines[#lines + 1] = "+ " .. line
  end
  lines[#lines + 1] = "```"
  return lines
end

function M.to_markdown(envelope)
  local lines = {}
  local session = envelope.session or {}
  local source = session.source or {}
  local source_text = source.branch or "unknown"
  if source.kind == "pr" and type(source.pr) == "table" then
    source_text = ("PR #%s (%s/%s)"):format(source.pr.number, source.pr.owner, source.pr.repo)
  end
  lines[#lines + 1] = ("# Review feedback: %s"):format(session.name or session.id or "review")
  lines[#lines + 1] = ""
  lines[#lines + 1] = ("- source: %s"):format(source_text)
  lines[#lines + 1] = ("- threads: %d"):format(envelope.count or 0)
  for _, thread in ipairs(envelope.threads or {}) do
    lines[#lines + 1] = ""
    lines[#lines + 1] = ("### [%s] %s (%s) [id: %s]"):format(
      thread.type or "issue", thread_location(thread), thread.resolution or "open", thread.id
    )
    local selected = (thread.anchor and thread.anchor.original and thread.anchor.original.selected_lines) or {}
    if #selected > 0 then
      for _, line in ipairs(selected) do
        lines[#lines + 1] = "> " .. line
      end
    end
    for _, comment in ipairs(thread.comments or {}) do
      lines[#lines + 1] = ""
      local edited = comment.edited_at and " [edited]" or ""
      lines[#lines + 1] = ("**%s**%s"):format(author_name(comment.author), edited)
      if type(comment.body) == "string" and comment.body ~= "" then
        for body_line in (comment.body .. "\n"):gmatch("(.-)\n") do
          lines[#lines + 1] = body_line
        end
      end
      if comment.suggestion then
        for _, block_line in ipairs(suggestion_block(comment.suggestion)) do
          lines[#lines + 1] = block_line
        end
      end
    end
    local report = threads.latest_report(thread)
    if report then
      lines[#lines + 1] = ""
      lines[#lines + 1] = ("**Report: %s** (%s)"):format(report.state, author_name(report.actor))
      if type(report.body) == "string" and report.body ~= "" then
        for body_line in (report.body .. "\n"):gmatch("(.-)\n") do
          lines[#lines + 1] = body_line
        end
      end
    end
  end
  return table.concat(lines, "\n") .. "\n"
end

local function infer_format(out, format)
  if format == "json" then return "json" end
  if format == "md" or format == "markdown" then return "markdown" end
  local lower = tostring(out):lower()
  if lower:match("%.json$") then return "json" end
  if lower:match("%.md$") or lower:match("%.markdown$") then return "markdown" end
  return "json"
end

function M.run(session, opts)
  opts = opts or {}
  local envelope = M.build(session, opts)
  local json = M.to_json(envelope)
  local markdown = M.to_markdown(envelope)
  local out = opts.out
  if out then
    local format = infer_format(out, opts.format)
    local content = format == "markdown" and markdown or json
    local written, err = store.write_atomic(out, content)
    if not written then return nil, err end
  end
  return { envelope = envelope, json = json, markdown = markdown, out = out }, nil
end

return M
