-- Asynchronous, offline Git adapter and comparison orchestration.
--
-- Every Git invocation uses an argument array, an explicit working directory,
-- a prompt-free environment, disabled external diff/textconv, and no network
-- entry point. Missing objects are reported rather than fetched.

local contracts = require("review.contracts")
local diff = require("review.diff")

local M = {}

local DEFAULT_TIMEOUT = 30000
local CONTENT_SOURCES = { worktree = true, index = true, commit = true }

local EMPTY_TREE = {
  sha1 = "4b825dc642cb6eb9a060e54bf8d69288fbee4904",
  sha256 = "6ef19b41225c5369f1c104d45d8d85efa9b057b53b14b4b9b939dd74decc5321",
}

local BASE_ENV = {
  GIT_OPTIONAL_LOCKS = "0",
  GIT_TERMINAL_PROMPT = "0",
  GIT_NO_LAZY_FETCH = "1",
  GIT_PAGER = "cat",
  LC_ALL = "C",
}

local function trim(value)
  return vim.trim(value or "")
end

local function canonical(path)
  if type(path) ~= "string" or path == "" then
    return path
  end
  local resolved = vim.uv.fs_realpath(path)
  if resolved then
    return resolved
  end
  return vim.fn.fnamemodify(path, ":p")
end

local function empty_tree_oid(repository)
  return EMPTY_TREE[repository.object_format or "sha1"] or EMPTY_TREE.sha1
end

local function error_details(spec, result)
  return {
    args = vim.deepcopy(spec.args),
    cwd = spec.cwd,
    code = result and result.code or nil,
    signal = result and result.signal or nil,
    stderr = trim(result and result.stderr or ""),
  }
end

local function classify_failure(spec, result)
  local stderr = result.stderr or ""
  local lower = stderr:lower()
  local details = error_details(spec, result)

  if result.code == 124 then
    return contracts.err("git_timeout", "git command timed out", details)
  end

  if lower:find("bad object", 1, true)
    or lower:find("unable to read", 1, true)
    or lower:find("object file", 1, true)
    or lower:find("promisor", 1, true)
    or lower:find("could not fetch", 1, true)
    or (lower:find("missing", 1, true) and lower:find("object", 1, true))
  then
    return contracts.err(
      "missing_object",
      "Git object is unavailable offline; no fetch was attempted",
      details
    )
  end

  return contracts.err("git_failed", "git command failed", details)
end

-- Run one Git command asynchronously. The completion callback fires exactly
-- once, including when cancel() is used. cancel() is idempotent.
function M.exec(spec, callback)
  if type(spec) ~= "table" or type(spec.args) ~= "table" then
    error("git.exec: spec.args must be a list", 2)
  end
  if type(callback) ~= "function" then
    error("git.exec: callback must be a function", 2)
  end

  local command = { "git" }
  vim.list_extend(command, spec.args)

  local env = vim.tbl_extend("force", {}, BASE_ENV, spec.env or {})
  local options = {
    cwd = spec.cwd,
    env = env,
    text = true,
    timeout = spec.timeout or DEFAULT_TIMEOUT,
  }

  local completed = false
  local cancelled = false
  local process = nil
  local handle = {}

  local function finish(result)
    if completed then
      return
    end
    completed = true
    callback(result)
  end

  local function deliver(fn)
    if vim.in_fast_event() then
      vim.schedule(fn)
    else
      fn()
    end
  end

  local ok, spawned = pcall(vim.system, command, options, function(result)
    if cancelled then
      return
    end
    deliver(function()
      if cancelled then
        return
      end
      if result.code ~= 0 then
        finish(classify_failure(spec, result))
        return
      end
      finish(contracts.ok({
        code = result.code,
        stdout = result.stdout or "",
        stderr = result.stderr or "",
      }))
    end)
  end)

  if not ok then
    finish(contracts.err("git_failed", "could not start git", {
      args = vim.deepcopy(spec.args),
      cwd = spec.cwd,
      error = tostring(spawned),
    }))
  else
    process = spawned
  end

  function handle.cancel()
    if completed or cancelled then
      return false
    end
    cancelled = true
    if process then
      pcall(process.kill, process, 15)
    end
    finish(contracts.err("cancelled", "git command cancelled", {
      args = vim.deepcopy(spec.args),
      cwd = spec.cwd,
    }))
    return true
  end

  function handle.is_cancelled()
    return cancelled
  end

  return handle
end

-- Run a list of dynamic steps. Each step may provide command(state) -> spec
-- and handle(state, result) -> true | false | Result. A false verdict stops
-- with the current Git result; a Result stops with that result.
local function pipeline(steps, initial, callback)
  local state = initial or {}
  local index = 1
  local current = nil
  local completed = false
  local cancelled = false
  local handle = {}

  local function finish(result)
    if completed then
      return
    end
    completed = true
    callback(result)
  end

  local function advance()
    if completed or cancelled then
      return
    end
    if index > #steps then
      finish(contracts.ok(state))
      return
    end

    local step = steps[index]
    local spec = nil
    if step.command then
      spec = step.command(state)
    end

    if spec == nil then
      index = index + 1
      advance()
      return
    end

    current = M.exec(spec, function(result)
      if completed or cancelled then
        return
      end
      local verdict = nil
      if step.handle then
        verdict = step.handle(state, result)
      end
      if verdict == false then
        finish(result)
        return
      end
      if type(verdict) == "table" and verdict.ok ~= nil then
        finish(verdict)
        return
      end
      index = index + 1
      advance()
    end)
  end

  function handle.cancel()
    if completed or cancelled then
      return false
    end
    cancelled = true
    if current then
      current.cancel()
    end
    finish(contracts.err("cancelled", "git operation cancelled"))
    return true
  end

  function handle.is_cancelled()
    return cancelled
  end

  advance()
  return handle
end

local function build_repository(state)
  local root = canonical(state.root)
  local git_dir = canonical(state.git_dir)
  local common_dir = canonical(state.common_dir)
  return {
    root = root,
    git_dir = git_dir,
    common_dir = common_dir,
    cwd = canonical(state.cwd),
    checkout_id = "co_" .. vim.fn.sha256(git_dir),
    repository_id = "repo_" .. vim.fn.sha256(common_dir),
    is_bare = state.bare == "true",
    is_worktree = true,
    object_format = state.object_format or "sha1",
    context = {
      head_oid = state.head_oid,
      branch = state.branch,
      detached = state.detached or false,
      unborn = state.unborn or false,
    },
  }
end

-- Resolve a repository descriptor from any directory inside a worktree.
function M.discover(opts, callback)
  if type(callback) ~= "function" then
    error("git.discover: callback must be a function", 2)
  end

  local cwd = opts
  if type(opts) == "table" then
    cwd = opts.cwd
  end
  cwd = vim.fn.fnamemodify(cwd or vim.fn.getcwd(), ":p")

  local steps = {
    {
      name = "inside",
      command = function()
        return { args = { "rev-parse", "--is-inside-work-tree" }, cwd = cwd }
      end,
      handle = function(_, result)
        if not result.ok then
          local stderr = result.error and result.error.details and result.error.details.stderr or ""
          if stderr:lower():find("not a git repository", 1, true) then
            return contracts.err("not_a_worktree", "not inside a Git worktree", { cwd = cwd })
          end
          return false
        end
        if trim(result.value.stdout) ~= "true" then
          return contracts.err("not_a_worktree", "not inside a Git worktree", { cwd = cwd })
        end
        return true
      end,
    },
    {
      name = "layout",
      command = function()
        return {
          args = {
            "rev-parse",
            "--path-format=absolute",
            "--show-toplevel",
            "--absolute-git-dir",
            "--git-common-dir",
            "--is-bare-repository",
            "--show-object-format",
          },
          cwd = cwd,
        }
      end,
      handle = function(state, result)
        if not result.ok then
          return false
        end
        local lines = vim.split(trim(result.value.stdout), "\n", { trimempty = true })
        if #lines < 5 then
          return contracts.err("git_failed", "unexpected rev-parse layout output", {
            stdout = result.value.stdout,
          })
        end
        state.root = lines[1]
        state.git_dir = lines[2]
        state.common_dir = lines[3]
        state.bare = lines[4]
        state.object_format = lines[5]
        return true
      end,
    },
    {
      name = "head",
      command = function()
        return { args = { "rev-parse", "--verify", "HEAD" }, cwd = cwd }
      end,
      handle = function(state, result)
        if result.ok then
          state.head_oid = trim(result.value.stdout)
        else
          state.unborn = true
        end
        return true
      end,
    },
    {
      name = "branch",
      command = function()
        return { args = { "symbolic-ref", "--quiet", "--short", "HEAD" }, cwd = cwd }
      end,
      handle = function(state, result)
        if result.ok then
          state.branch = trim(result.value.stdout)
        else
          state.detached = true
        end
        return true
      end,
    },
  }

  return pipeline(steps, { cwd = cwd }, function(result)
    if not result.ok then
      callback(result)
      return
    end
    callback(contracts.ok(build_repository(result.value)))
  end)
end

local function default_policy(request, content_source)
  if content_source == "commit" then
    return "direct"
  end
  if request.base == nil or request.base == "HEAD" then
    return "direct"
  end
  return "merge-base"
end

local function is_default_base_failure(result)
  if result.error and result.error.code == "missing_object" then
    return false
  end
  local stderr = result.error and result.error.details and result.error.details.stderr or ""
  local lower = stderr:lower()
  return lower:find("needed a single revision", 1, true) ~= nil
    or lower:find("unknown revision", 1, true) ~= nil
    or lower:find("ambiguous argument", 1, true) ~= nil
end

local function diff_args(state, mode)
  local args = { "diff", "--no-ext-diff", "--no-textconv", "--find-renames", "--ignore-submodules=none", "--no-relative" }
  if mode == "raw" then
    vim.list_extend(args, { "--raw", "-z", "--no-abbrev" })
  else
    vim.list_extend(args, { "--patch", "--no-color", "--unified=3" })
  end
  if state.content_source == "index" then
    args[#args + 1] = "--cached"
  end
  if state.content_source == "commit" then
    args[#args + 1] = state.base_oid
    args[#args + 1] = state.head_oid
  else
    args[#args + 1] = state.base_oid
  end
  args[#args + 1] = "--"
  return args
end

local function run_compare(repository, request, callback)
  local content_source = request.content_source
  local policy = request.policy or default_policy(request, content_source)
  if policy ~= "direct" and policy ~= "merge-base" then
    callback(contracts.err("invalid_request", "comparison policy must be 'direct' or 'merge-base'", {
      policy = policy,
    }))
    return nil
  end

  local state = {
    content_source = content_source,
    policy = policy,
    base_ref = request.base,
  }
  if content_source ~= "commit" and state.base_ref == nil then
    state.base_ref = "HEAD"
  end

  local steps = {}

  if content_source == "commit" then
    if type(request.head) ~= "string" or request.head == "" then
      callback(contracts.err("invalid_request", "commit comparison requires a head revision", {
        content_source = content_source,
      }))
      return nil
    end

    steps[#steps + 1] = {
      name = "head",
      command = function()
        return {
          args = {
            "rev-parse",
            "--verify",
            "--end-of-options",
            request.head .. "^{commit}",
          },
          cwd = repository.root,
        }
      end,
      handle = function(current, result)
        if not result.ok then
          return false
        end
        current.head_oid = trim(result.value.stdout)
        return true
      end,
    }

    if request.base then
      steps[#steps + 1] = {
        name = "base",
        command = function()
          return {
            args = {
              "rev-parse",
              "--verify",
              "--end-of-options",
              request.base .. "^{commit}",
            },
            cwd = repository.root,
          }
        end,
        handle = function(current, result)
          if not result.ok then
            return false
          end
          current.base_oid = trim(result.value.stdout)
          return true
        end,
      }
    else
      steps[#steps + 1] = {
        name = "base",
        command = function(current)
          return {
            args = { "rev-parse", "--verify", "--end-of-options", current.head_oid .. "^" },
            cwd = repository.root,
          }
        end,
        handle = function(current, result)
          if result.ok then
            current.base_oid = trim(result.value.stdout)
            return true
          end
          if is_default_base_failure(result) then
            current.base_oid = empty_tree_oid(repository)
            return true
          end
          return false
        end,
      }
    end
  else
    state.head_oid = repository.context.head_oid
    if request.base ~= nil and request.base ~= "HEAD" then
      steps[#steps + 1] = {
        name = "base",
        command = function()
          return {
            args = {
              "rev-parse",
              "--verify",
              "--end-of-options",
              request.base .. "^{commit}",
            },
            cwd = repository.root,
          }
        end,
        handle = function(current, result)
          if not result.ok then
            return false
          end
          current.base_oid = trim(result.value.stdout)
          return true
        end,
      }
    elseif repository.context.unborn then
      state.base_oid = empty_tree_oid(repository)
    else
      state.base_oid = repository.context.head_oid
    end
  end

  if policy == "merge-base" then
    steps[#steps + 1] = {
      name = "merge_base",
      command = function(current)
        if not current.base_oid or not current.head_oid then
          return nil
        end
        if current.base_oid == empty_tree_oid(repository) then
          return nil
        end
        return {
          args = { "merge-base", "--end-of-options", current.base_oid, current.head_oid },
          cwd = repository.root,
        }
      end,
      handle = function(current, result)
        if not result.ok then
          return false
        end
        current.base_oid = trim(result.value.stdout)
        return true
      end,
    }
  end

  steps[#steps + 1] = {
    name = "raw",
    command = function(current)
      return { args = diff_args(current, "raw"), cwd = repository.root }
    end,
    handle = function(current, result)
      if not result.ok then
        return false
      end
      current.raw = result.value.stdout
      return true
    end,
  }

  steps[#steps + 1] = {
    name = "patch",
    command = function(current)
      return { args = diff_args(current, "patch"), cwd = repository.root }
    end,
    handle = function(current, result)
      if not result.ok then
        return false
      end
      current.patch = result.value.stdout
      return true
    end,
  }

  steps[#steps + 1] = {
    name = "unmerged",
    command = function()
      return { args = { "ls-files", "-u", "-z" }, cwd = repository.root }
    end,
    handle = function(current, result)
      if not result.ok then
        return false
      end
      current.unmerged = result.value.stdout
      return true
    end,
  }

  if content_source == "worktree" then
    steps[#steps + 1] = {
      name = "untracked",
      command = function()
        return {
          args = { "ls-files", "-z", "--others", "--exclude-standard" },
          cwd = repository.root,
        }
      end,
      handle = function(current, result)
        if not result.ok then
          return false
        end
        current.untracked = result.value.stdout
        return true
      end,
    }
  end

  return pipeline(steps, state, function(result)
    if not result.ok then
      callback(result)
      return
    end
    local current = result.value
    callback(diff.build_comparison({
      repository = repository,
      content_source = current.content_source,
      base_ref = current.base_ref,
      base_oid = current.base_oid,
      head_oid = current.head_oid,
      policy = current.policy,
      raw = current.raw or "",
      patch = current.patch or "",
      unmerged = current.unmerged or "",
      untracked = current.untracked or "",
      root = repository.root,
    }))
  end)
end

-- Produce an offline comparison for worktree, index, or commit content.
-- request = { cwd|repository, content_source, base?, head?, policy? }
function M.compare(request, callback)
  if type(request) ~= "table" then
    error("git.compare: request must be a table", 2)
  end
  if type(callback) ~= "function" then
    error("git.compare: callback must be a function", 2)
  end
  if not CONTENT_SOURCES[request.content_source] then
    callback(contracts.err("invalid_request", "comparison content_source must be worktree, index, or commit", {
      content_source = request.content_source,
    }))
    return nil
  end

  local completed = false
  local cancelled = false
  local current_handle = nil
  local handle = {}

  local function finish(result)
    if completed then
      return
    end
    completed = true
    callback(result)
  end

  local function continue_with(repository)
    if cancelled then
      return
    end
    local started = run_compare(repository, request, function(result)
      if cancelled then
        return
      end
      finish(result)
    end)
    if not completed then
      current_handle = started
    end
  end

  if type(request.repository) == "table" then
    continue_with(request.repository)
  else
    local discovery = M.discover({ cwd = request.cwd or vim.fn.getcwd() }, function(result)
      if cancelled or completed then
        return
      end
      if not result.ok then
        finish(result)
        return
      end
      continue_with(result.value)
    end)
    if current_handle == nil and not completed then
      current_handle = discovery
    end
  end

  function handle.cancel()
    if completed or cancelled then
      return false
    end
    cancelled = true
    if current_handle then
      current_handle.cancel()
    end
    finish(contracts.err("cancelled", "git comparison cancelled"))
    return true
  end

  function handle.is_cancelled()
    return cancelled
  end

  return handle
end

return M
