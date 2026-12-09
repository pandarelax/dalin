-- `:Review` parser, handler registry, completion, and command registration.

local contracts = require("review.contracts")

local M = {}

local ACTION_LIST = {
  "apply",
  "attach",
  "clear",
  "close",
  "comment",
  "delete",
  "detach",
  "diff",
  "disable",
  "enable",
  "explorer",
  "export",
  "files",
  "find",
  "gc",
  "health",
  "help",
  "hunks",
  "import",
  "migrate",
  "next",
  "pr",
  "pr-create",
  "prev",
  "publish",
  "reanchor",
  "refresh",
  "reopen",
  "reply",
  "resolve",
  "restore",
  "reviewed",
  "sessions",
  "start",
  "status",
  "suggest",
  "target",
  "thread",
  "threads",
  "toggle",
  "undo",
}

local ACTIONS = {}
for _, name in ipairs(ACTION_LIST) do
  ACTIONS[name] = true
end

local VALUE_FLAGS = {
  ["name"] = true,
  ["source"] = true,
  ["base"] = true,
  ["commit"] = true,
  ["head"] = true,
  ["id"] = true,
  ["type"] = true,
  ["session"] = true,
  ["filter"] = true,
  ["out"] = true,
  ["pr"] = true,
  ["submit"] = true,
  ["older-than"] = true,
  ["scope"] = true,
  ["expected-generation"] = true,
  ["storage-root"] = true,
  ["request-id"] = true,
  ["body"] = true,
  ["reuse"] = true,
  ["reconcile"] = true,
  ["attempt"] = true,
  ["operation"] = true,
  ["node-id"] = true,
  ["remote-id"] = true,
  ["evidence"] = true,
  ["title"] = true,
  ["remote"] = true,
  ["hostname"] = true,
  ["owner"] = true,
  ["repo"] = true,
  ["value"] = true,
}

local BOOLEAN_FLAGS = {
  ["file"] = true,
  ["new"] = true,
  ["direct"] = true,
  ["merge-base"] = true,
  ["pending"] = true,
  ["approve"] = true,
  ["comment"] = true,
  ["request-changes"] = true,
  ["dry-run"] = true,
  ["json"] = true,
  ["md"] = true,
  ["bundle"] = true,
  ["all"] = true,
  ["worktree"] = true,
  ["cached"] = true,
  ["draft-pr"] = true,
  ["signs"] = true,
  ["preview"] = true,
  ["resolved"] = true,
  ["resume"] = true,
  ["rebind"] = true,
  ["recover"] = true,
  ["merge"] = true,
}

local HANDLERS = {}

local function tokenize(line)
  local tokens = {}
  local index = 1
  while index <= #line do
    while index <= #line and line:sub(index, index):match("%s") do
      index = index + 1
    end
    if index > #line then
      break
    end
    local quote = line:sub(index, index)
    if quote == '"' or quote == "'" then
      index = index + 1
      local buffer = {}
      while index <= #line do
        local char = line:sub(index, index)
        if char == "\\" and index < #line then
          index = index + 1
          buffer[#buffer + 1] = line:sub(index, index)
        elseif char == quote then
          index = index + 1
          break
        else
          buffer[#buffer + 1] = char
        end
        index = index + 1
      end
      tokens[#tokens + 1] = table.concat(buffer)
    else
      local start = index
      while index <= #line and not line:sub(index, index):match("%s") do
        index = index + 1
      end
      tokens[#tokens + 1] = line:sub(start, index - 1)
    end
  end
  return tokens
end

function M.actions()
  return vim.deepcopy(ACTION_LIST)
end

function M.registered_actions()
  local values = {}
  for action in pairs(HANDLERS) do
    values[#values + 1] = action
  end
  table.sort(values)
  return values
end

function M.help()
  return table.concat({
    "efiew :Review commands",
    "  actions: " .. table.concat(ACTION_LIST, ", "),
    "  common flags: --name, --source worktree|index, --base <ref>, --commit <oid>,",
    "                --file, --type note|issue|suggestion|praise, --session <id>",
    "  ranges: :'<,'>Review comment anchors the visual line selection",
  }, "\n")
end

function M.parse(line, context)
  context = context or {}
  local tokens = tokenize(line or "")
  local action = tokens[1]
  if action == nil then
    return contracts.err(
      contracts.ERROR_CODES.missing_action,
      "missing :Review action",
      { usage = ":Review <action> [options]" }
    )
  end
  if not ACTIONS[action] then
    return contracts.err(
      contracts.ERROR_CODES.unknown_action,
      ("unknown :Review action %q"):format(action),
      { action = action }
    )
  end

  local flags = {}
  local positionals = {}
  local index = 2
  local stop_flags = false
  while index <= #tokens do
    local token = tokens[index]
    if token == "--" and not stop_flags then
      stop_flags = true
      index = index + 1
    elseif not stop_flags and token:sub(1, 2) == "--" then
      local key, inline = token:match("^%-%-([%w%-]+)=(.*)$")
      if key == nil then
        key = token:sub(3)
      end
      if VALUE_FLAGS[key] then
        local value = inline
        if value == nil then
          value = tokens[index + 1]
          if value == nil then
            return contracts.err("invalid_flag", "--" .. key .. " requires a value", {
              action = action,
              flag = key,
            })
          end
          index = index + 1
        end
        flags[key] = value
      elseif BOOLEAN_FLAGS[key] then
        if inline ~= nil then
          flags[key] = inline
        else
          flags[key] = true
        end
      else
        return contracts.err("invalid_flag", ("unknown flag --%s"):format(key), {
          action = action,
          flag = key,
        })
      end
      index = index + 1
    else
      positionals[#positionals + 1] = token
      index = index + 1
    end
  end

  local range = nil
  if (context.range or 0) > 0 and context.line1 ~= nil and context.line2 ~= nil then
    range = {
      start_line = math.min(context.line1, context.line2),
      end_line = math.max(context.line1, context.line2),
    }
  end

  return contracts.ok({
    action = action,
    flags = flags,
    positionals = positionals,
    range = range,
    raw = line,
  })
end

function M.register(action, handler)
  if not ACTIONS[action] then
    error("review.commands.register: unknown action " .. tostring(action), 2)
  end
  HANDLERS[action] = handler
end

function M.unregister(action)
  HANDLERS[action] = nil
end

function M.dispatch(line, context)
  local parsed = M.parse(line, context)
  if not parsed.ok then
    return parsed
  end
  local handler = HANDLERS[parsed.value.action]
  if handler == nil then
    return contracts.not_implemented(parsed.value.action)
  end
  local result = handler.run(parsed.value, context)
  if not contracts.is_result(result) then
    return contracts.err("invalid_request", "command handler returned a non-Result value", {
      action = parsed.value.action,
    })
  end
  return result
end

function M.complete(arglead, cmdline, cursorpos)
  local before = cmdline:sub(1, cursorpos)
  local words = vim.split(before, "%s+", { trimempty = true })
  local ends_with_space = before:match("%s$") ~= nil

  if #words == 1 then
    local matches = {}
    for _, name in ipairs(ACTION_LIST) do
      if name:sub(1, #arglead) == arglead then
        matches[#matches + 1] = name
      end
    end
    return matches
  end
  if #words == 2 and not ends_with_space then
    local partial = words[2] or arglead
    local matches = {}
    for _, name in ipairs(ACTION_LIST) do
      if name:sub(1, #partial) == partial then
        matches[#matches + 1] = name
      end
    end
    return matches
  end

  local action = words[2]
  local handler = HANDLERS[action]
  if handler and handler.complete then
    local parsed = M.parse(table.concat(words, " ", 2))
    if parsed.ok then
      return handler.complete(arglead, parsed.value)
    end
  end

  if arglead:sub(1, 2) == "--" then
    local matches = {}
    for flag in pairs(VALUE_FLAGS) do
      matches[#matches + 1] = "--" .. flag
    end
    for flag in pairs(BOOLEAN_FLAGS) do
      matches[#matches + 1] = "--" .. flag
    end
    table.sort(matches)
    local filtered = {}
    for _, flag in ipairs(matches) do
      if flag:sub(1, #arglead) == arglead then
        filtered[#filtered + 1] = flag
      end
    end
    return filtered
  end
  return {}
end

function M.handle(line, context)
  local result = M.dispatch(line, context)
  if not result.ok then
    local level = vim.log.levels.ERROR
    if result.error.code == contracts.ERROR_CODES.not_implemented then
      level = vim.log.levels.WARN
    end
    vim.notify("efiew: " .. result.error.message, level)
  end
  return result
end

function M.register_command()
  pcall(vim.api.nvim_del_user_command, "Review")
  vim.api.nvim_create_user_command("Review", function(command)
    M.handle(command.args, {
      range = command.range,
      line1 = command.line1,
      line2 = command.line2,
    })
  end, {
    nargs = "*",
    range = true,
    desc = "efiew code review commands",
    complete = M.complete,
  })
end

function M.register_defaults()
  M.register_command()
end

return M
