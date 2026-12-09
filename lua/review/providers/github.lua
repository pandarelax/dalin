-- GitHub destination resolution across explicit URLs, fork origins, upstream
-- remotes, and enterprise hosts. No network call is made here.

local contracts = require("review.contracts")
local git = require("review.git")

local M = {}

local function clean_repo(value)
  return value:gsub("%.git$", ""):gsub("/+$", "")
end

function M.parse_url(url)
  if type(url) ~= "string" then
    return contracts.err("invalid_url", "GitHub URL must be a string")
  end
  local hostname, owner, repo, number = url:match("^https?://([^/]+)/([^/]+)/([^/]+)/pull/(%d+)")
  if hostname == nil then
    return contracts.err("invalid_url", "URL is not a pull-request URL", { url = url })
  end
  return contracts.ok({
    hostname = hostname,
    owner = owner,
    repo = clean_repo(repo),
    number = tonumber(number),
    url = url,
    source = "explicit_url",
  })
end

function M.parse_remote(url)
  if type(url) ~= "string" or url == "" then
    return nil
  end
  local hostname, owner, repo = nil, nil, nil
  hostname, owner, repo = url:match("^https?://([^/]+)/([^/]+)/([^/]+)$")
  if hostname == nil then
    hostname, owner, repo = url:match("^ssh://[^@]+@([^/]+)/([^/]+)/([^/]+)$")
  end
  if hostname == nil then
    hostname, owner, repo = url:match("^git://([^/]+)/([^/]+)/([^/]+)$")
  end
  if hostname == nil then
    hostname, owner, repo = url:match("^[^@]+@([^:]+):([^/]+)/([^/]+)$")
  end
  if hostname == nil then
    return nil
  end
  return {
    hostname = hostname,
    owner = owner,
    repo = clean_repo(repo),
  }
end

function M.remote_locators(output)
  local locators = {}
  for line in (output or ""):gmatch("[^\n]+") do
    local name, url, kind = line:match("^(%S+)%s+(%S+)%s+%((%a+)%)$")
    if name and kind == "fetch" then
      local parsed = M.parse_remote(url)
      if parsed then
        parsed.remote = name
        parsed.url = url
        locators[name] = parsed
      end
    end
  end
  return locators
end

local function choose(locators, preferred)
  if preferred and locators[preferred] then
    return locators[preferred], preferred
  end
  if locators.upstream then
    return locators.upstream, "upstream"
  end
  if locators.origin then
    return locators.origin, "origin"
  end
  local names = {}
  for name in pairs(locators) do
    names[#names + 1] = name
  end
  table.sort(names)
  if #names == 1 then
    return locators[names[1]], names[1]
  end
  if #names == 0 then
    return nil, nil
  end
  return nil, "ambiguous"
end

-- Resolve {cwd, pr|url|number, remote?, hostname?, owner?, repo?}.
function M.resolve(opts, callback)
  opts = opts or {}

  if type(opts.url) == "string" or (type(opts.pr) == "string" and opts.pr:match("^https?://")) then
    local parsed = M.parse_url(opts.url or opts.pr)
    if not parsed.ok then
      callback(parsed)
    else
      callback(parsed)
    end
    return nil
  end

  local number = opts.number
  if number == nil and type(opts.pr) == "string" then
    number = tonumber(opts.pr:match("#?(%d+)$"))
  elseif number == nil and type(opts.pr) == "number" then
    number = opts.pr
  end
  if number == nil then
    callback(contracts.err("invalid_request", "resolve requires a PR number or URL"))
    return nil
  end

  local function finish_from(locator, source)
    if locator == nil then
      callback(contracts.err("repository_unresolved", "could not resolve a GitHub repository", {
        cwd = opts.cwd,
      }))
      return
    end
    callback(contracts.ok({
      hostname = opts.hostname or locator.hostname,
      owner = opts.owner or locator.owner,
      repo = opts.repo or locator.repo,
      number = number,
      source = source,
      remote = locator.remote,
      url = locator.url,
    }))
  end

  if opts.hostname and opts.owner and opts.repo then
    finish_from({ hostname = opts.hostname, owner = opts.owner, repo = opts.repo }, "explicit")
    return nil
  end

  return git.exec({
    cwd = opts.cwd or vim.fn.getcwd(),
    args = { "remote", "-v" },
  }, function(result)
    if not result.ok then
      callback(result)
      return
    end
    local locators = M.remote_locators(result.value.stdout)
    local locator, source = choose(locators, opts.remote)
    if locator == nil and source == "ambiguous" then
      local candidates = {}
      for name, value in pairs(locators) do
        candidates[#candidates + 1] = {
          remote = name,
          hostname = value.hostname,
          owner = value.owner,
          repo = value.repo,
        }
      end
      callback(contracts.err("repository_ambiguous", "multiple remotes require --remote or an explicit URL", {
        candidates = candidates,
      }))
      return
    end
    finish_from(locator, source)
  end)
end

return M
