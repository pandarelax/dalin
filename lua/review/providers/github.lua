-- GitHub destination resolution across explicit URLs, fork origins, upstream
-- remotes, and enterprise hosts. No network call is made here.

local contracts = require("review.contracts")
local git = require("review.git")
local ids = require("review.id")
local schema = require("review.schema")
local store = require("review.store")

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

-- Resolve a repository destination without requiring a PR number. Used by
-- explicit PR creation, where the destination and branches are supplied.
function M.resolve_repository(opts, callback)
  opts = opts or {}
  if opts.hostname and opts.owner and opts.repo then
    callback(contracts.ok({
      hostname = opts.hostname,
      owner = opts.owner,
      repo = opts.repo,
      source = "explicit",
    }))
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
      callback(contracts.err("repository_ambiguous", "multiple remotes require --remote or explicit destination", {
        candidates = candidates,
      }))
      return
    end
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
      source = source,
      remote = locator.remote,
      url = locator.url,
    }))
  end)
end

local function fetch_ref(repository, url, sha, ref, callback)
  git.exec({
    cwd = repository.root,
    args = { "fetch", "--no-tags", "--no-write-fetch-head", url, "+" .. sha .. ":" .. ref },
  }, function(fetched)
    if not fetched.ok then
      callback(contracts.err("fetch_failed", "could not fetch PR objects", {
        sha = sha,
        ref = ref,
        cause = fetched.error,
      }))
      return
    end
    git.exec({
      cwd = repository.root,
      args = { "rev-parse", ref },
    }, function(verified)
      if not verified.ok then
        callback(verified)
        return
      end
      if vim.trim(verified.value.stdout) ~= sha then
        callback(contracts.err("provider_metadata_changed", "fetched OID does not match provider metadata", {
          expected = sha,
          actual = vim.trim(verified.value.stdout),
          ref = ref,
        }))
        return
      end
      callback(contracts.ok({ sha = sha, ref = ref }))
    end)
  end)
end

local function metadata_parts(data)
  if type(data) ~= "table" or type(data.head) ~= "table" or type(data.base) ~= "table" then
    return nil, contracts.err("provider_invalid_response", "PR metadata is incomplete")
  end
  local head_sha = data.head.sha
  local base_sha = data.base.sha
  if type(head_sha) ~= "string" or type(base_sha) ~= "string" then
    return nil, contracts.err("provider_invalid_response", "PR metadata lacks head/base SHAs")
  end
  return {
    head_sha = head_sha,
    base_sha = base_sha,
    title = data.title or ("PR #" .. tostring(data.number or "")),
    number = data.number,
    head_ref = data.head.ref,
    base_ref = data.base.ref,
    head_clone = data.head.repo and data.head.repo.clone_url,
    base_clone = data.base.repo and data.base.repo.clone_url,
    head_repo = data.head.repo and data.head.repo.full_name,
    base_repo = data.base.repo and data.base.repo.full_name,
  }
end

local function find_pr_session(root, provider)
  local listed = store.list_sessions({ storage_root = root })
  if not listed.ok then
    return nil
  end
  for _, summary in ipairs(listed.value.sessions) do
    local existing = summary.source and summary.source.provider
    if summary.source
      and summary.source.kind == "pr"
      and existing
      and existing.hostname == provider.hostname
      and existing.owner == provider.owner
      and existing.repo == provider.repo
      and existing.number == provider.number
    then
      local loaded = store.read_session({ storage_root = root, session_id = summary.id })
      if loaded.ok then
        return loaded.value
      end
    end
  end
  return nil
end

local function build_revision(comparison, head_sha, base_sha, merge_base)
  local files = {}
  for _, entry in ipairs(comparison.files) do
    files[#files + 1] = {
      path = entry.path_new or entry.path_old,
      side = "content",
      version = entry.new_version or entry.old_version,
      mode = entry.new_mode or entry.old_mode,
    }
  end
  return schema.new_revision({
    content_source = "pr",
    source_head_oid = head_sha,
    base_ref = base_sha,
    base_oid = merge_base,
    head_oid = head_sha,
    merge_base_oid = merge_base,
    policy = "merge-base",
    files = files,
  })
end

local function add_owned_ref(document, ref)
  document.owned_resources = document.owned_resources or {}
  for _, resource in ipairs(document.owned_resources) do
    if resource.kind == "git_ref" and resource.ref == ref then
      return
    end
  end
  document.owned_resources[#document.owned_resources + 1] = {
    kind = "git_ref",
    ref = ref,
    created_at = schema.now(),
  }
end

-- Open or resume an immutable PR snapshot without checking out the PR or
-- changing the current branch/index/worktree.
function M.open_pr(opts, callback)
  opts = opts or {}
  local transport = opts.transport
  if transport == nil then
    callback(contracts.err("invalid_request", "PR snapshot requires an explicit transport"))
    return nil
  end

  local resolved = M.resolve({
    cwd = opts.cwd,
    number = opts.number,
    pr = opts.pr,
    url = opts.url,
    hostname = opts.hostname,
    owner = opts.owner,
    repo = opts.repo,
  }, function(locator)
    if not locator.ok then
      callback(locator)
      return
    end
    local provider = locator.value
    transport.rest_get(("/repos/%s/%s/pulls/%d"):format(
      provider.owner,
      provider.repo,
      provider.number
    ), { hostname = provider.hostname }, function(first)
      if not first.ok then
        callback(first)
        return
      end
      local meta, meta_error = metadata_parts(first.value.data)
      if not meta then
        callback(meta_error)
        return
      end

      git.discover({ cwd = opts.cwd or vim.fn.getcwd() }, function(found)
        if not found.ok then
          callback(found)
          return
        end
        local repository = found.value
        local root = store.resolve_root({ repository = repository })
        if not root.ok then
          callback(root)
          return
        end
        local existing = find_pr_session(root.value, {
          hostname = provider.hostname,
          owner = provider.owner,
          repo = provider.repo,
          number = provider.number,
        })
        local session_id = existing and existing.id or ids.new("s")
        local head_ref = ("refs/review/%s/head/%s"):format(session_id, meta.head_sha)
        local base_ref = ("refs/review/%s/base/%s"):format(session_id, meta.base_sha)
        local head_url = meta.head_clone or ("https://%s/%s.git"):format(provider.hostname, meta.head_repo)
        local base_url = meta.base_clone or ("https://%s/%s.git"):format(provider.hostname, meta.base_repo)

        fetch_ref(repository, head_url, meta.head_sha, head_ref, function(head_fetched)
          if not head_fetched.ok then
            callback(head_fetched)
            return
          end
          fetch_ref(repository, base_url, meta.base_sha, base_ref, function(base_fetched)
            if not base_fetched.ok then
              callback(base_fetched)
              return
            end
            git.exec({
              cwd = repository.root,
              args = { "merge-base", meta.base_sha, meta.head_sha },
            }, function(merged)
              if not merged.ok then
                callback(contracts.err("missing_object", "PR merge base is unavailable", {
                  base = meta.base_sha,
                  head = meta.head_sha,
                  cause = merged.error,
                }))
                return
              end
              local merge_base = vim.trim(merged.value.stdout)
              git.compare({
                repository = repository,
                content_source = "commit",
                head = meta.head_sha,
                base = merge_base,
                policy = "direct",
              }, function(comparison)
                if not comparison.ok then
                  callback(comparison)
                  return
                end
                transport.rest_get(("/repos/%s/%s/pulls/%d"):format(
                  provider.owner,
                  provider.repo,
                  provider.number
                ), { hostname = provider.hostname }, function(second)
                  if not second.ok then
                    callback(second)
                    return
                  end
                  local latest = metadata_parts(second.value.data)
                  if not latest
                    or latest.head_sha ~= meta.head_sha
                    or latest.base_sha ~= meta.base_sha
                  then
                    callback(contracts.err("provider_metadata_changed", "PR head/base changed while fetching", {
                      requested_head = meta.head_sha,
                      current_head = latest and latest.head_sha,
                      requested_base = meta.base_sha,
                      current_base = latest and latest.base_sha,
                    }))
                    return
                  end

                  local revision = build_revision(comparison.value, meta.head_sha, meta.base_sha, merge_base)
                  if not revision.ok then
                    callback(revision)
                    return
                  end
                  local comparison_doc = {
                    content_source = "pr",
                    base_ref = meta.base_sha,
                    base_oid = merge_base,
                    head_oid = meta.head_sha,
                    policy = "merge-base",
                  }

                  if existing then
                    local current = nil
                    for _, candidate in ipairs(existing.revisions) do
                      if candidate.id == existing.current_revision_id then
                        current = candidate
                        break
                      end
                    end
                    if current
                      and current.base_oid == merge_base
                      and current.head_oid == meta.head_sha
                    then
                      callback(contracts.ok({ session = existing, revision = current, fetched = false, locator = provider }))
                      return
                    end
                    local transaction = store.transaction({
                      storage_root = root.value,
                      session_id = existing.id,
                      expected_generation = existing.generation,
                      mutate = function(document)
                        document.revisions[#document.revisions + 1] = revision.value
                        document.current_revision_id = revision.value.id
                        document.comparison = comparison_doc
                        add_owned_ref(document, head_ref)
                        add_owned_ref(document, base_ref)
                        return contracts.ok({ document = document })
                      end,
                    }, function(stored)
                      if not stored.ok then
                        callback(stored)
                        return
                      end
                      callback(contracts.ok({
                        session = stored.value.document,
                        revision = revision.value,
                        fetched = true,
                        locator = provider,
                      }))
                    end)
                    return transaction
                  end

                  local created = schema.new_session({
                    name = ("PR #%d %s"):format(provider.number, meta.title),
                    source = {
                      kind = "pr",
                      content_source = "pr",
                      provider = {
                        hostname = provider.hostname,
                        owner = provider.owner,
                        repo = provider.repo,
                        number = provider.number,
                      },
                      head_repository = meta.head_repo,
                      base_repository = meta.base_repo,
                    },
                    comparison = comparison_doc,
                    revisions = { revision.value },
                    current_revision_id = revision.value.id,
                  })
                  if not created.ok then
                    callback(created)
                    return
                  end
                  add_owned_ref(created.value, head_ref)
                  add_owned_ref(created.value, base_ref)
                  local transaction = store.transaction({
                    storage_root = root.value,
                    session_id = created.value.id,
                    initial_document = created.value,
                    mutate = function(document)
                      add_owned_ref(document, head_ref)
                      add_owned_ref(document, base_ref)
                      return contracts.ok({ document = document })
                    end,
                  }, function(stored)
                    if not stored.ok then
                      callback(stored)
                      return
                    end
                    callback(contracts.ok({
                      session = stored.value.document,
                      revision = revision.value,
                      fetched = true,
                      locator = provider,
                    }))
                  end)
                  return transaction
                end)
              end)
            end)
          end)
        end)
      end)
    end)
  end)
  return resolved
end

function M.read_file(opts, callback)
  opts = opts or {}
  if type(opts.oid) ~= "string" or type(opts.path) ~= "string" then
    callback(contracts.err("invalid_request", "read_file requires oid and path"))
    return nil
  end
  return git.exec({
    cwd = opts.cwd or vim.fn.getcwd(),
    args = { "cat-file", "blob", opts.oid .. ":" .. opts.path },
  }, function(result)
    if not result.ok then
      callback(result)
      return
    end
    callback(contracts.ok({ bytes = result.value.stdout }))
  end)
end

return M
