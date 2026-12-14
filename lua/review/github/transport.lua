-- Injectable gh api transport for explicit GitHub PR operations.
local M = {}
M.API_VERSION = "2022-11-28"
local function trim(s) return ((s or ""):gsub("^%s+", ""):gsub("%s+$", "")) end
local function sanitize(text)
  text = tostring(text or "")
  text = text:gsub("github_pat_[%w_]+", "[REDACTED]")
  text = text:gsub("gh[pousr]_[%w_]+", "[REDACTED]")
  return text
end
local function classify(result)
  local text = tostring(result.stderr or "") .. "\n" .. tostring(result.stdout or "")
  local lower = text:lower()
  local code = result.code
  if code == 127 or lower:find("command not found", 1, true) then return "gh not installed" end
  if lower:find("gh auth login", 1, true) or code == 401 or lower:find('"status":"401"', 1, true)
    or lower:find("bad credentials", 1, true) or lower:find("requires authentication", 1, true) then
    return "gh auth login required"
  end
  if code == 429 or lower:find("rate limit", 1, true) or lower:find("secondary rate", 1, true)
    or lower:find('"status":"429"', 1, true) then return "rate limited" end
  if code == 404 or lower:find('"status":"404"', 1, true) or lower:find("not found", 1, true) then
    return "not found"
  end
  if code == 422 or lower:find('"status":"422"', 1, true) or lower:find("validation failed", 1, true)
    or lower:find("unprocessable", 1, true) then return "validation error" end
  if code == 403 or lower:find('"status":"403"', 1, true) or lower:find("forbidden", 1, true)
    or lower:find("permission", 1, true) then return "permission denied" end
  if lower:find("could not resolve host", 1, true) or lower:find("connection", 1, true)
    or lower:find("timed out", 1, true) or lower:find("network", 1, true) then return "network error" end
  return "gh failed: " .. sanitize(trim(text))
end
local function default_exec(cmd, opts, callback)
  local ok, proc = pcall(vim.system, cmd, opts, function(result) callback(result) end)
  if not ok then
    vim.schedule(function()
      callback({ code = 127, stdout = "", stderr = tostring(proc) })
    end)
  end
  return proc
end
local function api_args(method, path, opts, extra)
  local args = {
    "gh", "api", "--method", method,
    "-H", "Accept: application/vnd.github+json",
    "-H", "X-GitHub-Api-Version:" .. M.API_VERSION,
  }
  if opts.hostname then
    args[#args + 1] = "--hostname"
    args[#args + 1] = opts.hostname
  end
  for _, flag in ipairs(extra or {}) do args[#args + 1] = flag end
  args[#args + 1] = path
  return args
end
local function decode(stdout)
  if stdout == nil or trim(stdout) == "" then return {}, nil end
  local ok, value = pcall(vim.json.decode, stdout)
  if not ok then return nil, "gh returned invalid JSON" end
  return value, nil
end
function M.new(opts)
  opts = opts or {}
  local exec = opts.exec or default_exec
  local env = vim.tbl_extend("force", { GH_PROMPT_DISABLED = "1" }, opts.env or {})
  local function run(args, body, cb)
    local done = false
    local function finish(result)
      if done then return end
      done = true
      vim.schedule(function()
        local code = result and result.code or -1
        if code ~= 0 then
          cb(result, classify(result or {}))
        else
          cb(result, nil)
        end
      end)
    end
    local ok, err = pcall(exec, args, { env = env, stdin = body, text = true }, finish)
    if not ok then
      vim.schedule(function()
        if not done then
          done = true
          cb(nil, sanitize("gh failed: " .. tostring(err)))
        end
      end)
    end
  end
  local transport = {}
  function transport.rest_get(path, get_opts, cb)
    if type(get_opts) == "function" then cb, get_opts = get_opts, {} end
    get_opts = get_opts or {}
    local extra = {}
    if get_opts.paginate then extra[#extra + 1] = "--paginate" end
    if get_opts.slurp then extra[#extra + 1] = "--slurp" end
    run(api_args("GET", path, get_opts, extra), nil, function(result, err)
      if err then return cb(nil, err) end
      local value, decode_err = decode(result.stdout)
      if decode_err then return cb(nil, decode_err) end
      cb(value, nil)
    end)
  end
  function transport.rest_write(method, path, body, write_opts, cb)
    if type(write_opts) == "function" then cb, write_opts = write_opts, {} end
    write_opts = write_opts or {}
    local encoded
    local ok, value = pcall(vim.json.encode, body or {})
    if ok then encoded = value else return cb(nil, "could not encode request body") end
    run(api_args(method:upper(), path, write_opts, { "--input", "-" }), encoded, function(result, err)
      if err then return cb(nil, err) end
      local decoded, decode_err = decode(result.stdout)
      if decode_err then return cb(nil, decode_err) end
      cb(decoded, nil)
    end)
  end
  function transport.graphql(query, variables, graphql_opts, cb)
    if type(graphql_opts) == "function" then cb, graphql_opts = graphql_opts, {} end
    graphql_opts = graphql_opts or {}
    local extra = {}
    if graphql_opts.hostname then
      extra[#extra + 1] = { "--hostname", graphql_opts.hostname }
    end
    local args = {
      "gh", "api", "graphql",
      "-H", "Accept: application/vnd.github+json",
      "-H", "X-GitHub-Api-Version:" .. M.API_VERSION,
    }
    if graphql_opts.hostname then
      args[#args + 1] = "--hostname"
      args[#args + 1] = graphql_opts.hostname
    end
    args[#args + 1] = "--input"
    args[#args + 1] = "-"
    local ok, encoded = pcall(vim.json.encode, { query = query, variables = variables or {} })
    if not ok then return cb(nil, "could not encode GraphQL request") end
    run(args, encoded, function(result, err)
      if err then return cb(nil, err) end
      local doc, decode_err = decode(result.stdout)
      if decode_err then return cb(nil, decode_err) end
      if type(doc) == "table" and type(doc.errors) == "table" and #doc.errors > 0 then
        local first = doc.errors[1]
        local message = type(first) == "table" and first.message or tostring(first)
        return cb(nil, sanitize(message))
      end
      cb(type(doc) == "table" and doc.data ~= nil and doc.data or doc, nil)
    end)
  end
  return transport
end
M.sanitize = sanitize
M.classify = classify
return M
