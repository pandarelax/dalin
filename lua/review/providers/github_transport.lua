-- Injectable GitHub read transport built on the authenticated `gh` CLI.
--
-- Only explicit PR/import callers construct or invoke a transport. Commands
-- such as setup, health, local navigation, export, and offline refresh never
-- reach this module. Tokens are never read or stored by efiew.

local contracts = require("review.contracts")

local M = {}

M.API_VERSION = "2022-11-28"
M.NETWORK_ACTIONS = {
  pr = true,
  import = true,
  publish = true,
  ["pr-create"] = true,
}

function M.is_network_action(action)
  return M.NETWORK_ACTIONS[action] == true
end

local function redact(text)
  if type(text) ~= "string" then
    return text
  end
  local value = text:gsub("gh[pousr]_[%w_]+", "[redacted]")
  value = value:gsub("github_pat_[%w_]+", "[redacted]")
  return value
end

local function classify(stderr, spawn_error)
  local value = (stderr or ""):lower()
  if spawn_error then
    local lower = tostring(spawn_error):lower()
    if lower:find("enoent", 1, true) or lower:find("not found", 1, true) then
      return "gh_missing", "gh CLI is not installed or not on PATH"
    end
  end
  if value:find("gh auth login", 1, true)
    or value:find("authentication", 1, true)
    or value:find("not logged in", 1, true)
    or value:find("bad credentials", 1, true)
  then
    return "auth_required", "GitHub CLI authentication is required"
  end
  if value:find("rate limit", 1, true) or value:find("http 429", 1, true) then
    return "rate_limited", "GitHub API rate limit reached"
  end
  if value:find("http 404", 1, true) or value:find("not found", 1, true) then
    return "not_found", "GitHub resource was not found"
  end
  if value:find("http 422", 1, true) or value:find("validation", 1, true) then
    return "validation", "GitHub rejected the request as invalid"
  end
  if value:find("http 403", 1, true)
    or value:find("forbidden", 1, true)
    or value:find("permission", 1, true)
  then
    return "permission_denied", "GitHub permission denied"
  end
  if value:find("could not resolve host", 1, true)
    or value:find("connection", 1, true)
    or value:find("network", 1, true)
  then
    return "network_error", "GitHub network request failed"
  end
  return "provider_error", "GitHub request failed"
end

local function command_for(spec)
  local command = { "gh", "api" }
  if spec.kind == "graphql" then
    vim.list_extend(command, {
      "graphql",
      "-H",
      "X-GitHub-Api-Version: " .. M.API_VERSION,
      "--input",
      "-",
    })
  elseif spec.kind == "write" then
    vim.list_extend(command, {
      "--method",
      spec.method,
      "-H",
      "Accept: application/vnd.github+json",
      "-H",
      "Content-Type: application/json",
      "-H",
      "X-GitHub-Api-Version: " .. M.API_VERSION,
      "--input",
      "-",
      spec.path,
    })
  else
    vim.list_extend(command, {
      "--method",
      "GET",
      "-H",
      "Accept: application/vnd.github+json",
      "-H",
      "X-GitHub-Api-Version: " .. M.API_VERSION,
    })
    if spec.paginate then
      command[#command + 1] = "--paginate"
      command[#command + 1] = "--slurp"
    end
    command[#command + 1] = spec.path
  end
  return command
end

function M.new(opts)
  opts = opts or {}
  local transport = { opts = opts }

  local function execute(spec, callback)
    local command = command_for(spec)
    local env = vim.tbl_extend("force", {
      GH_PROMPT_DISABLED = "1",
      GH_PAGER = "cat",
      NO_COLOR = "1",
      GIT_TERMINAL_PROMPT = "0",
    }, opts.env or {})
    if spec.hostname and spec.hostname ~= "" and spec.hostname ~= "github.com" then
      env.GH_HOST = spec.hostname
    end
    local process_opts = {
      cwd = opts.cwd,
      env = env,
      text = true,
      timeout = opts.timeout or 30000,
    }
    if spec.stdin ~= nil then
      process_opts.stdin = spec.stdin
    end

    local completed = false
    local cancelled = false
    local in_flight = false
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

    local exec = opts.exec or vim.system
    local ok, spawned = pcall(exec, command, process_opts, function(result)
      deliver(function()
        if cancelled then
          return
        end
        local stderr = result.stderr or ""
        if result.code ~= 0 then
          local code, message = classify(stderr, nil)
          finish(contracts.err(code, message, {
            status = result.code,
            stderr = redact(stderr),
            request = spec,
            in_flight = false,
          }))
          return
        end
        local decoded = nil
        if result.stdout and result.stdout ~= "" then
          local decoded_ok, value = pcall(vim.json.decode, result.stdout)
          if not decoded_ok then
            finish(contracts.err("provider_invalid_response", "GitHub returned invalid JSON", {
              stdout = redact(result.stdout),
              request = spec,
            }))
            return
          end
          decoded = value
        end
        if spec.kind == "graphql" and type(decoded) == "table" and decoded.errors ~= nil then
          finish(contracts.err("provider_error", "GraphQL returned errors", {
            errors = decoded.errors,
            data = decoded.data,
            request = spec,
          }))
          return
        end
        finish(contracts.ok({
          data = decoded,
          status = result.code,
          request = spec,
        }))
      end)
    end)

    if not ok then
      local code, message = classify("", spawned)
      finish(contracts.err(code, message, {
        request = spec,
        error = redact(tostring(spawned)),
      }))
    else
      process = spawned
    end

    function handle.cancel()
      if completed or cancelled then
        return false
      end
      cancelled = true
      in_flight = true
      if process and process.kill then
        pcall(process.kill, process, 15)
      end
      finish(contracts.err("cancelled", "GitHub request was cancelled", {
        request = spec,
        in_flight = in_flight,
        uncertain = true,
      }))
      return true
    end

    function handle.is_cancelled()
      return cancelled
    end

    return handle
  end

  function transport.rest_get(path, request_opts, callback)
    request_opts = request_opts or {}
    return execute({
      kind = "rest",
      path = path,
      hostname = request_opts.hostname,
      paginate = request_opts.paginate == true,
    }, callback)
  end

  function transport.graphql(query, variables, request_opts, callback)
    request_opts = request_opts or {}
    return execute({
      kind = "graphql",
      query = query,
      variables = variables,
      stdin = vim.json.encode({
        query = query,
        variables = variables or {},
      }),
      hostname = request_opts.hostname,
    }, callback)
  end

  function transport.rest_write(method, path, body, request_opts, callback)
    request_opts = request_opts or {}
    return execute({
      kind = "write",
      method = method,
      path = path,
      hostname = request_opts.hostname,
      stdin = vim.json.encode(body or {}),
    }, callback)
  end

  return transport
end

return M
