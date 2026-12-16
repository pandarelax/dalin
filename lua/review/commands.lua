-- Declarative :Review command parser, completion, and dispatch.

local M = {}
local handlers = {}

local ACTIONS = {
  start    = { flags = { new = "bool", name = "str", base = "str", source = "str" }, desc = "Start or resume a local review session" },
  stop     = { flags = {}, desc = "Stop review UI and clear overlays" },
  status   = { flags = {}, desc = "Show active review session summary" },
  sessions = { flags = {}, desc = "List or switch sessions" },
  comment  = { flags = { file = "bool", type = "str", body = "str" }, desc = "Add a comment at cursor or selection" },
  suggest  = { flags = { body = "str" }, desc = "Suggest a code replacement for selection" },
  apply    = { flags = { id = "str" }, desc = "Apply a suggestion to the buffer" },
  thread   = { flags = { id = "str" }, desc = "Open thread at cursor" },
  reply    = { flags = { id = "str", body = "str" }, desc = "Reply to thread at cursor" },
  edit     = { flags = { id = "str", body = "str" }, desc = "Edit focused comment" },
  resolve  = { flags = { id = "str", select = "bool", all = "bool" }, desc = "Resolve thread(s)" },
  reopen   = { flags = { id = "str" }, desc = "Reopen thread at cursor" },
  delete   = { flags = { id = "str", select = "bool", all = "bool" }, desc = "Soft-delete thread(s)" },
  close    = { flags = {}, desc = "Open popup to resolve or delete threads" },
  undo     = { flags = {}, desc = "Undo last thread deletion" },
  find     = { flags = { all = "bool", resolved = "bool", addressed = "bool" }, desc = "Find threads with picker" },
  next     = { flags = { all = "bool" }, desc = "Jump to next thread" },
  prev     = { flags = { all = "bool" }, desc = "Jump to previous thread" },
  diff     = { flags = { base = "str", staged = "bool" }, desc = "Open builtin unified diff viewer" },
  refresh  = { flags = {}, desc = "Re-resolve thread anchors against current files" },
  reviewed = { flags = {}, desc = "Toggle reviewed mark for current file" },
  toggle   = { flags = {}, desc = "Toggle preview, signs, or resolved visibility" },
  export   = {
    flags = {
      prompt = "bool", json = "bool", md = "bool",
      out = "str", all = "bool", path = "str",
      current = "bool", select = "bool", id = "str", ids = "str",
      to = "str",
    },
    desc = "Export feedback (single, selected, or all)",
  },
  help     = { flags = {}, desc = "Show :Review commands" },
  pr       = { flags = { cached = "bool", remote = "str" }, desc = "Open a GitHub PR for review" },
  import   = { flags = {}, desc = "Import updates for the active PR session" },
  publish  = { flags = { approve = "bool", ["request-changes"] = "bool", comment = "bool", pending = "bool", ["dry-run"] = "bool", body = "str" }, desc = "Preview and publish PR review feedback" },
}
local ALIASES = { disable = "stop", threads = "find" }
local ENUMS = {
  type = { "issue", "question", "nitpick", "suggestion" },
  source = { "worktree", "index" },
  to = { "clipboard", "sidekick" },
}
local TOGGLE_TARGETS = { "preview", "signs", "resolved" }

local function tokenize(line)
  local tokens, i, n = {}, 1, #(line or "")
  line = line or ""
  while i <= n do
    while i <= n and line:sub(i, i):match("%s") do i = i + 1 end
    if i > n then break end
    local buf, quote = {}, nil
    while i <= n do
      local ch = line:sub(i, i)
      if quote then
        if ch == "\\" and quote == '"' and i < n then
          buf[#buf + 1] = line:sub(i + 1, i + 1)
          i = i + 2
        elseif ch == quote then
          quote = nil
          i = i + 1
        else
          buf[#buf + 1] = ch
          i = i + 1
        end
      else
        if ch == '"' or ch == "'" then
          quote = ch
          i = i + 1
        elseif ch == "\\" and i < n then
          buf[#buf + 1] = line:sub(i + 1, i + 1)
          i = i + 2
        elseif ch:match("%s") then
          break
        else
          buf[#buf + 1] = ch
          i = i + 1
        end
      end
    end
    if quote then return nil, "unterminated quote" end
    tokens[#tokens + 1] = table.concat(buf)
  end
  return tokens, nil
end

local function normalize_range(range_ctx)
  if range_ctx == nil then return nil end
  if type(range_ctx) == "number" then
    return { line1 = range_ctx, line2 = range_ctx, start_line = range_ctx, end_line = range_ctx }
  end
  if type(range_ctx) == "table" then
    local l1 = range_ctx.line1 or range_ctx.start_line
    local l2 = range_ctx.line2 or range_ctx.end_line or l1
    if type(l1) == "number" and type(l2) == "number" then
      local start_line, end_line = math.min(l1, l2), math.max(l1, l2)
      return { line1 = start_line, line2 = end_line, start_line = start_line, end_line = end_line }
    end
    return range_ctx
  end
  return nil
end

function M.parse(line, range_ctx)
  local tokens, err = tokenize(line or "")
  if not tokens then return nil, err end
  if #tokens == 0 then return nil, "missing action" end
  local raw_action = tokens[1]
  local action = ALIASES[raw_action] or raw_action
  local spec = ACTIONS[action]
  if not spec then return nil, "unknown action: " .. raw_action end

  local flags, positionals, i, end_flags = {}, {}, 2, false
  while i <= #tokens do
    local token = tokens[i]
    i = i + 1
    if not end_flags and token == "--" then
      end_flags = true
    elseif not end_flags and token:sub(1, 2) == "--" then
      local name, value = token:match("^%-%-([^=]+)=(.*)$")
      local has_eq = name ~= nil
      if not name then name = token:sub(3) end
      local kind = spec.flags[name]
      if not kind then return nil, ("unknown flag for %s: --%s"):format(action, name) end
      if kind == "bool" then
        if has_eq then
          if value == "true" then flags[name] = true
          elseif value == "false" then flags[name] = false
          else return nil, ("flag --%s does not take a value"):format(name) end
        else
          flags[name] = true
        end
      else
        if not has_eq then
          if i > #tokens then return nil, ("flag --%s requires a value"):format(name) end
          value = tokens[i]
          i = i + 1
        end
        flags[name] = value
      end
    else
      positionals[#positionals + 1] = token
    end
  end
  return { action = action, flags = flags, positionals = positionals, range = normalize_range(range_ctx) }, nil
end

local function starts_with(value, prefix)
  return value:sub(1, #prefix) == prefix
end

local function sorted_keys(tbl)
  local keys = vim.tbl_keys(tbl)
  table.sort(keys)
  return keys
end

function M.complete(arglead, cmdline, cursorpos)
  arglead = arglead or ""
  local prefix = (cmdline or ""):sub(1, cursorpos or #(cmdline or ""))
  local rest = prefix:match("[Rr]eview%s+(.*)$") or ""
  local words = {}
  for word in rest:gmatch("%S+") do words[#words + 1] = word end
  if arglead ~= "" and #words > 0 and words[#words] == arglead then table.remove(words) end
  local action = words[1]
  if action then action = ALIASES[action] or action end

  if not action then
    local candidates = {}
    for _, name in ipairs(sorted_keys(ACTIONS)) do candidates[#candidates + 1] = name end
    for _, name in ipairs(sorted_keys(ALIASES)) do candidates[#candidates + 1] = name end
    table.sort(candidates)
    local matches = {}
    for _, name in ipairs(candidates) do
      if starts_with(name, arglead) then matches[#matches + 1] = name end
    end
    return matches
  end
  local spec = ACTIONS[action]
  if not spec then return {} end

  local enum_values = {}
  local flag_value = arglead:match("^%-%-([%w%-]+)=(.*)$")
  if flag_value then
    local flag_name, current = arglead:match("^%-%-([%w%-]+)=(.*)$")
    local values = ENUMS[flag_name] or {}
    for _, value in ipairs(values) do
      if starts_with(value, current) then enum_values[#enum_values + 1] = ("--%s=%s"):format(flag_name, value) end
    end
    return enum_values
  end
  if starts_with(arglead, "--") then
    local matches = {}
    for _, name in ipairs(sorted_keys(spec.flags)) do
      local flag = "--" .. name
      if starts_with(flag, arglead) then matches[#matches + 1] = flag end
    end
    return matches
  end
  local previous = words[#words]
  local previous_name = previous and previous:match("^%-%-(.+)$")
  if previous_name and ENUMS[previous_name] then
    local matches = {}
    for _, value in ipairs(ENUMS[previous_name]) do
      if starts_with(value, arglead) then matches[#matches + 1] = value end
    end
    return matches
  end
  if action == "toggle" and (previous == "toggle" or #words == 1) then
    local matches = {}
    for _, value in ipairs(TOGGLE_TARGETS) do
      if starts_with(value, arglead) then matches[#matches + 1] = value end
    end
    return matches
  end
  return {}
end

function M.register(action, fn)
  if not ACTIONS[action] and not ALIASES[action] then return nil, "unknown action: " .. tostring(action) end
  if type(fn) ~= "function" then return nil, "handler must be a function" end
  handlers[action] = fn
  return true, nil
end

function M.dispatch(line, range_ctx)
  local parsed, parse_err = M.parse(line, range_ctx)
  if not parsed then return nil, parse_err end
  local fn = handlers[parsed.action]
  if not fn then return nil, "action not implemented: " .. parsed.action end
  local ok, value, err = pcall(fn, parsed)
  if not ok then return nil, tostring(value) end
  return value, err
end

function M.setup_user_command()
  vim.api.nvim_create_user_command("Review", function(opts)
    local range_ctx = nil
    if opts.range and opts.range > 0 then range_ctx = { line1 = opts.line1, line2 = opts.line2 } end
    local _, err = M.dispatch(opts.args or "", range_ctx)
    if err then vim.notify("efiew: " .. tostring(err), vim.log.levels.ERROR) end
  end, {
    nargs = "*",
    range = true,
    complete = M.complete,
    desc = "efiew review",
  })
end

function M.help_text()
  local lines = { "efiew :Review commands:" }
  for _, name in ipairs(sorted_keys(ACTIONS)) do
    local spec = ACTIONS[name]
    local flags = {}
    for _, flag in ipairs(sorted_keys(spec.flags)) do
      flags[#flags + 1] = "--" .. flag
    end
    local flag_text = #flags > 0 and ("[" .. table.concat(flags, " ") .. "]") or ""
    lines[#lines + 1] = ("  %-10s %-42s %s"):format(name, flag_text, spec.desc)
  end
  lines[#lines + 1] = "  aliases: disable -> stop, threads -> find"
  return table.concat(lines, "\n")
end

M.ACTIONS = ACTIONS
M.ALIASES = ALIASES

return M
