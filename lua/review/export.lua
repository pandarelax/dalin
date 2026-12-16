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

local function thread_path(thread)
  local anchor = thread.anchor or {}
  local original = anchor.original or {}
  local current = anchor.current or {}
  return current.path or original.path or "?"
end

local function thread_range(thread)
  local anchor = thread.anchor or {}
  if anchor.scope == "file" then return nil end
  local original = anchor.original or {}
  local current = anchor.current or {}
  local start_line = original.start_line
  local end_line = original.end_line or start_line
  if current.start_line and (current.state == "exact" or current.state == "mapped") then
    start_line, end_line = current.start_line, current.end_line or current.start_line
  end
  if type(start_line) ~= "number" then return nil end
  return start_line, end_line or start_line
end

local function thread_location(thread)
  local path = thread_path(thread)
  local start_line, end_line = thread_range(thread)
  if not start_line then return path end
  if start_line == end_line then return ("%s:%d"):format(path, start_line) end
  return ("%s:%d-%d"):format(path, start_line, end_line)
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

local function suggestion_prompt_block(suggestion)
  local replacement = suggestion.replacement_lines or {}
  local longest = 0
  for _, line in ipairs(replacement) do
    for run in tostring(line):gmatch("`+") do
      if #run > longest then longest = #run end
    end
  end
  local fence = string.rep("`", math.max(3, longest + 1))
  local lines = { fence }
  vim.list_extend(lines, replacement)
  lines[#lines + 1] = fence
  return lines
end

local function prompt_thread_lines(thread)
  local blocks = {}
  for _, comment in ipairs(thread.comments or {}) do
    if not comment.deleted_at then
      local block = {}
      local body = type(comment.body) == "string" and comment.body or ""
      if body ~= "" then
        vim.list_extend(block, vim.split(body, "\n", { plain = true }))
      end
      if comment.suggestion then
        block[#block + 1] = "Replace with:"
        vim.list_extend(block, suggestion_prompt_block(comment.suggestion))
      end
      if #block > 0 then blocks[#blocks + 1] = table.concat(block, "\n") end
    end
  end
  if #blocks == 0 then return {} end
  return vim.split(table.concat(blocks, "\n"), "\n", { plain = true })
end

local function prompt_line_label(thread)
  local start_line, end_line = thread_range(thread)
  if not start_line then return nil end
  if start_line == end_line then return ("L%d"):format(start_line) end
  return ("L%d-%d"):format(start_line, end_line)
end

local function prompt_thread_has_suggestion(thread)
  for _, comment in ipairs(thread.comments or {}) do
    if not comment.deleted_at and comment.suggestion then return true end
  end
  return false
end

function M.to_prompt(envelope)
  local order, groups = {}, {}
  for _, thread in ipairs(envelope.threads or {}) do
    local path = thread_path(thread)
    if not groups[path] then
      groups[path] = {}
      order[#order + 1] = path
    end
    local group = groups[path]
    group[#group + 1] = thread
  end
  local blocks = {}
  for _, path in ipairs(order) do
    local group = groups[path]
    if #group == 1 then
      local lines = { "@" .. thread_location(group[1]) }
      vim.list_extend(lines, prompt_thread_lines(group[1]))
      blocks[#blocks + 1] = table.concat(lines, "\n")
    else
      local lines = { "@" .. path }
      for _, thread in ipairs(group) do
        local body = prompt_thread_lines(thread)
        if #body > 0 then
          local label = prompt_line_label(thread)
          if label and #body == 1 and not prompt_thread_has_suggestion(thread) then
            lines[#lines + 1] = label .. ": " .. body[1]
          else
            if label then lines[#lines + 1] = label .. ":" end
            vim.list_extend(lines, body)
          end
        end
      end
      blocks[#blocks + 1] = table.concat(lines, "\n")
    end
  end
  return table.concat(blocks, "\n\n")
end

local function infer_format(out, format)
  if format == "json" then return "json" end
  if format == "prompt" then return "prompt" end
  if format == "md" or format == "markdown" then return "markdown" end
  local lower = tostring(out):lower()
  if lower:match("%.json$") then return "json" end
  if lower:match("%.md$") or lower:match("%.markdown$") then return "markdown" end
  if lower:match("%.prompt$") then return "prompt" end
  return "json"
end

function M.run(session, opts)
  opts = opts or {}
  local envelope = M.build(session, opts)
  local prompt = M.to_prompt(envelope)
  local json = M.to_json(envelope)
  local markdown = M.to_markdown(envelope)
  local out = opts.out
  if out then
    local format = infer_format(out, opts.format)
    local content = format == "markdown" and markdown or (format == "prompt" and prompt or json)
    local written, err = store.write_atomic(out, content)
    if not written then return nil, err end
  end
  return { envelope = envelope, prompt = prompt, json = json, markdown = markdown, out = out }, nil
end

function M.deliver(text, opts)
  opts = opts or {}
  if opts.out then
    local written, err = store.write_atomic(opts.out, text)
    if not written then return nil, err end
    return "file", nil
  end
  if opts.target == "sidekick" then
    local ok, cli = pcall(require, "sidekick.cli")
    if not ok or type(cli) ~= "table" or type(cli.send) ~= "function" then
      return nil, "sidekick.nvim is not installed"
    end
    local sent_ok, send_err = pcall(cli.send, { msg = text, submit = opts.submit })
    if not sent_ok then return nil, tostring(send_err) end
    return "sidekick", nil
  end
  pcall(vim.fn.setreg, "+", text)
  pcall(vim.fn.setreg, '"', text)
  return "clipboard", nil
end

function M.prompt(opts)
  opts = opts or {}
  local review = require("review")
  local st = review.state()
  if not st.active then return nil, "no active review session" end
  local session, err = store.read_session(st.store_root, st.session_id)
  if not session then return nil, err end
  local filter = { path = opts.path, resolution = opts.all and "all" or nil }
  if opts.ids then filter.ids = opts.ids
  elseif opts.id then filter.ids = { opts.id } end
  if opts.current then
    local name = vim.api.nvim_buf_get_name(vim.api.nvim_get_current_buf())
    local rel, rel_err = require("review.anchor").relative_path(st.repo_root, name)
    if not rel then return nil, rel_err end
    local matches = threads.at_location(session, rel, vim.api.nvim_win_get_cursor(0)[1])
    if #matches == 0 then return nil, nil end
    filter.ids = vim.tbl_map(function(thread) return thread.id end, matches)
  end
  local envelope = M.build(session, filter)
  if (envelope.count or 0) == 0 then return nil, nil end
  return M.to_prompt(envelope), nil
end

return M
