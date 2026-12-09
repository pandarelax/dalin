-- Offline health report: versions, configuration, store permissions, schema
-- issues, and limits. It never constructs a provider transport or reads secrets.

local contracts = require("review.contracts")
local git = require("review.git")
local store = require("review.store")

local M = {}

local function command_version(command)
  if vim.fn.executable(command) ~= 1 then
    return nil, false
  end
  local result = vim.system({ command, "--version" }, { text = true, timeout = 10000 }):wait()
  if result.code ~= 0 then
    return nil, true
  end
  local first = vim.split(result.stdout or "", "\n", { trimempty = true })[1]
  return first, true
end

local function writable(path)
  if type(path) ~= "string" then
    return nil
  end
  local stat = vim.uv.fs_stat(path)
  if stat == nil then
    return "missing"
  end
  local ok = vim.uv.fs_access(path, "W")
  return ok and "writable" or "read_only"
end

function M.report(opts)
  opts = opts or {}
  local config = opts.config or {}
  local neovim = vim.version()
  local git_version, git_available = command_version("git")
  local gh_version, gh_available = command_version("gh")
  local report = {
    schema = "efiew.health/1",
    neovim = {
      version = tostring(neovim),
      major = neovim.major,
      minor = neovim.minor,
      patch = neovim.patch,
      prerelease = neovim.prerelease,
    },
    git = {
      available = git_available,
      version = git_version,
    },
    gh = {
      available = gh_available,
      version = gh_version,
      note = "optional; missing gh does not affect local review or health",
    },
    config = {
      actor = config.actor,
      ui = config.ui,
      limits = config.limits,
      storage_root = config.storage and config.storage.root or nil,
    },
    store = nil,
    sessions = { count = 0, invalid = {} },
    issues = {},
  }
  local root = nil
  if opts.repository ~= nil then
    local resolved = store.resolve_root({ repository = opts.repository })
    if resolved.ok then
      root = resolved.value
    end
  elseif opts.storage_root ~= nil then
    local resolved = store.resolve_root({ storage_root = opts.storage_root })
    if resolved.ok then
      root = resolved.value
    end
  elseif config.storage and config.storage.root ~= nil then
    local resolved = store.resolve_root({ storage_root = config.storage.root })
    if resolved.ok then
      root = resolved.value
    end
  end
  if root ~= nil then
    local lock = store.lock_status({ storage_root = root })
    report.store = {
      root = root,
      exists = vim.fn.isdirectory(root) == 1,
      access = writable(root),
      lock = lock.ok and lock.value or nil,
    }
    if report.store.access == "read_only" then
      report.issues[#report.issues + 1] = {
        code = "store_read_only",
        severity = "error",
        message = "review storage root is not writable",
      }
    end
    local sessions = store.list_sessions({ storage_root = root })
    if sessions.ok then
      report.sessions.count = sessions.value.count
      for _, summary in ipairs(sessions.value.sessions) do
        if summary.error ~= nil then
          report.sessions.invalid[#report.sessions.invalid + 1] = {
            id = summary.id,
            code = summary.error.code,
            details = summary.error.details,
          }
        end
      end
    else
      report.issues[#report.issues + 1] = {
        code = sessions.error.code,
        severity = "error",
        message = sessions.error.message,
      }
    end
  else
    report.issues[#report.issues + 1] = {
      code = "storage_unconfigured",
      severity = "warning",
      message = "no review storage root is configured for this checkout",
    }
  end
  if not git_available then
    report.issues[#report.issues + 1] = {
      code = "git_missing",
      severity = "error",
      message = "git is required for local review",
    }
  end
  report.ok = #vim.tbl_filter(function(issue)
    return issue.severity == "error"
  end, report.issues) == 0
  return contracts.ok(report)
end

function M.health(opts, callback)
  opts = opts or {}
  local function finish(repository)
    local config = opts.config
    if config == nil then
      local ok, root = pcall(require, "review")
      if ok and root.is_configured() then
        config = root.config()
      end
    end
    callback(M.report({
      repository = repository,
      storage_root = opts.storage_root,
      config = config,
    }))
  end
  if opts.repository ~= nil or opts.storage_root ~= nil then
    finish(opts.repository)
    return nil
  end
  return git.discover({ cwd = opts.cwd or vim.fn.getcwd() }, function(found)
    finish(found.ok and found.value or nil)
  end)
end

return M
