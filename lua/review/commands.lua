-- `:Review` command registration and parser skeleton.
--
-- EFW-001 only parses the action and returns explicit results. Every feature
-- action remains a not-implemented result until its owning ticket wires it in.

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
  "gc",
  "health",
  "help",
  "hunks",
  "import",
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

function M.actions()
  return vim.deepcopy(ACTION_LIST)
end

-- Parse a raw command line and return a Result. No action performs work here;
-- implemented actions replace their placeholder in later tickets.
function M.dispatch(line)
  local trimmed = vim.trim(line or "")
  local parts = vim.split(trimmed, "%s+", { trimempty = true })
  local action = parts[1]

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

  return contracts.not_implemented(action)
end

function M.complete(arglead, cmdline, cursorpos)
  local before = cmdline:sub(1, cursorpos)
  local words = vim.split(before, "%s+", { trimempty = true })
  local ends_with_space = before:match("%s$") ~= nil

  -- The first token is the command itself; completion only covers the action.
  if #words > 2 or (#words == 2 and ends_with_space) then
    return {}
  end

  local matches = {}
  for _, name in ipairs(ACTION_LIST) do
    if name:sub(1, #arglead) == arglead then
      matches[#matches + 1] = name
    end
  end
  return matches
end

function M.handle(line)
  local result = M.dispatch(line)
  if not result.ok then
    local level = vim.log.levels.ERROR
    if result.error.code == contracts.ERROR_CODES.not_implemented then
      level = vim.log.levels.WARN
    end
    vim.notify("efiew: " .. result.error.message, level)
  end
  return result
end

function M.register()
  pcall(vim.api.nvim_del_user_command, "Review")
  vim.api.nvim_create_user_command("Review", function(command)
    M.handle(command.args)
  end, {
    nargs = "*",
    desc = "efiew code review commands",
    complete = M.complete,
  })
end

return M
