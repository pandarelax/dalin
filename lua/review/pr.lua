-- Read-only GitHub PR review integration.
--
-- `open`/`import` are explicit network entry points. `open({cached=true})` and
-- `refresh` use only existing store/owned-ref data and never create a transport.

local api = require("review.api")
local contracts = require("review.contracts")
local conversations = require("review.providers.github_conversations")
local diff_ui = require("review.ui.diff")
local explorer = require("review.ui.explorer")
local github = require("review.providers.github")
local github_merge = require("review.providers.github_merge")
local git = require("review.git")
local ids = require("review.id")
local lifecycle = require("review.lifecycle")
local session = require("review.session")
local store = require("review.store")
local worktree = require("review.worktree")

local M = {}

local function find_session(root, provider)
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

local function with_repository(opts, callback)
  return git.discover({ cwd = opts.cwd or vim.fn.getcwd() }, callback)
end

local function import_observation(transport, locator, callback)
  conversations.fetch_all(transport, locator, callback)
end

function M.open(opts, callback)
  opts = opts or {}
  local function cached_provider(provider)
    if not provider or not provider.number then
      callback(contracts.err("invalid_request", "cached PR open requires a PR number/URL"))
      return
    end
    with_repository(opts, function(found)
      if not found.ok then
        callback(found)
        return
      end
      local root = store.resolve_root({ repository = found.value, storage_root = opts.storage_root })
      if not root.ok then
        callback(root)
        return
      end
      local existing = find_session(root.value, provider)
      if not existing then
        callback(contracts.err("cache_missing", "no cached PR session; run :Review pr without --cached", {
          provider = provider,
        }))
        return
      end
      callback(contracts.ok({
        session = existing,
        repository = found.value,
        cached = true,
      }))
    end)
  end

  if opts.cached then
    local provider = opts.hostname and {
      hostname = opts.hostname,
      owner = opts.owner,
      repo = opts.repo,
      number = tonumber(opts.number or opts.pr),
    } or nil
    if provider and provider.number then
      cached_provider(provider)
      return nil
    end
    return github.resolve({
      cwd = opts.cwd,
      number = opts.number,
      pr = opts.pr,
      url = opts.url,
      remote = opts.remote,
    }, function(locator)
      if not locator.ok then
        callback(locator)
        return
      end
      cached_provider(locator.value)
    end)
  end

  if opts.transport == nil then
    callback(contracts.err("invalid_request", "opening a PR requires an explicit GitHub transport"))
    return nil
  end

  return github.open_pr({
    cwd = opts.cwd,
    number = opts.number,
    pr = opts.pr,
    url = opts.url,
    hostname = opts.hostname,
    owner = opts.owner,
    repo = opts.repo,
    transport = opts.transport,
  }, function(opened)
    if not opened.ok then
      callback(opened)
      return
    end
    local locator = opened.value.locator
    import_observation(opts.transport, locator, function(observation)
      if not observation.ok then
        callback(observation)
        return
      end
      with_repository(opts, function(found)
        if not found.ok then
          callback(found)
          return
        end
        local root = store.resolve_root({ repository = found.value, storage_root = opts.storage_root })
        if not root.ok then
          callback(root)
          return
        end
        github_merge.merge({
          storage_root = root.value,
          session_id = opened.value.session.id,
          revision_id = opened.value.session.current_revision_id,
          request_id = ids.new("o"),
          observation = observation.value,
        }, function(merged)
          if not merged.ok then
            callback(merged)
            return
          end
          callback(contracts.ok({
            session = merged.value.session,
            repository = found.value,
            locator = locator,
            observation = observation.value,
          }))
        end)
      end)
    end)
  end)
end

function M.import(opts, callback)
  opts = opts or {}
  if opts.transport == nil then
    callback(contracts.err("invalid_request", "import requires an explicit GitHub transport"))
    return nil
  end
  if opts.repository == nil and opts.storage_root == nil then
    return git.discover({ cwd = opts.cwd or vim.fn.getcwd() }, function(found)
      if not found.ok then
        callback(found)
        return
      end
      opts.repository = found.value
      M.import(opts, callback)
    end)
  end
  local root = store.resolve_root({ repository = opts.repository, storage_root = opts.storage_root })
  if not root.ok then
    callback(root)
    return nil
  end
  local loaded = store.read_session({ storage_root = root.value, session_id = opts.session_id })
  if not loaded.ok then
    callback(loaded)
    return nil
  end
  local provider = loaded.value.source.provider
  return M.open({
    cwd = opts.cwd or (opts.repository and opts.repository.root),
    number = provider.number,
    hostname = provider.hostname,
    owner = provider.owner,
    repo = provider.repo,
    transport = opts.transport,
    repository = opts.repository,
    storage_root = opts.storage_root,
  }, callback)
end

-- Offline refresh: owned refs and local store only, no transport.
function M.refresh(opts, callback)
  opts = opts or {}
  local root = store.resolve_root({ repository = opts.repository, storage_root = opts.storage_root })
  if not root.ok then
    callback(root)
    return nil
  end
  local loaded = store.read_session({ storage_root = root.value, session_id = opts.session_id })
  if not loaded.ok then
    callback(loaded)
    return nil
  end
  local cwd = opts.cwd or loaded.value.source.root or vim.fn.getcwd()
  return with_repository({ cwd = cwd }, function(found)
    if not found.ok then
      callback(found)
      return
    end
    session.refresh({
      repository = found.value,
      session_id = loaded.value.id,
    }, function(result)
      if not result.ok then
        callback(result)
        return
      end
      callback(contracts.ok({ session = result.value, repository = found.value }))
    end)
  end)
end

function M.open_diff(opts, callback)
  opts = opts or {}
  local root = store.resolve_root({ repository = opts.repository, storage_root = opts.storage_root })
  if not root.ok then
    callback(root)
    return nil
  end
  local loaded = store.read_session({ storage_root = root.value, session_id = opts.session_id })
  if not loaded.ok then
    callback(loaded)
    return nil
  end
  local document = loaded.value
  local revision = nil
  for _, candidate in ipairs(document.revisions) do
    if candidate.id == document.current_revision_id then
      revision = candidate
      break
    end
  end
  if not revision then
    callback(contracts.err("not_found", "PR session has no current revision"))
    return nil
  end
  local cwd = opts.cwd or document.source.root or vim.fn.getcwd()
  return with_repository({ cwd = cwd }, function(found)
    if not found.ok then
      callback(found)
      return
    end
    git.compare({
      repository = found.value,
      content_source = "commit",
      head = revision.head_oid,
      base = revision.base_oid,
      policy = "direct",
    }, function(comparison)
      if not comparison.ok then
        callback(comparison)
        return
      end
      callback(diff_ui.open(comparison.value, {
        session_id = document.id,
        revision_id = revision.id,
        on_comment = opts.on_comment,
      }))
    end)
  end)
end

function M.activity(session_document)
  return vim.deepcopy(session_document.remote_activity or {})
end

function M.panel(opts, callback)
  local result = M.open(opts, function(opened)
    if not opened.ok then
      callback(opened)
      return
    end
    local activated = lifecycle.activate({
      session_id = opened.value.session.id,
      storage_root = store.resolve_root({ repository = opened.value.repository }).value,
    })
    if not activated.ok then
      callback(activated)
      return
    end
    local entries = api.entries({
      session = opened.value.session.id,
      storage_root = store.resolve_root({ repository = opened.value.repository }).value,
    })
    local provider = opened.value.session.source.provider
    local panel = explorer.open_panel({
      session = opened.value.session.id,
      storage_root = store.resolve_root({ repository = opened.value.repository }).value,
      session_id = opened.value.session.id,
      session_name = opened.value.session.name,
      context = ("PR #%d %s/%s"):format(provider.number, provider.owner, provider.repo),
      entries = entries.ok and entries.value.entries or {},
      handlers = {},
    })
    callback(contracts.ok({
      session = opened.value.session,
      panel = panel.value,
      repository = opened.value.repository,
    }))
  end)
  return result
end

local function command_handler(method, network)
  return {
    run = function(parsed)
      local opts = {
        cwd = vim.fn.getcwd(),
        number = parsed.positionals[1] or parsed.flags.pr,
        url = parsed.positionals[1],
        cached = parsed.flags.cached == true,
        worktree = parsed.flags.worktree == true,
        session_id = parsed.flags.session,
        transport = network and require("review.providers.github_transport").new() or nil,
      }
      M[method](opts, function(result)
        if not result.ok then
          vim.notify("efiew: " .. result.error.message, vim.log.levels.ERROR)
          return
        end
        local opened = result.value
        local repository = opened.repository
        if repository ~= nil and opened.session ~= nil then
          session.select({
            repository = repository,
            session_id = opened.session.id,
          }, function(selected)
            if selected.ok then
              lifecycle.activate({ repository = repository })
            end
            if opts.worktree then
              worktree.open_or_create(opened.session, {
                worktree = true,
                repository = repository,
              }, function(created)
                if created.ok and created.value.path then
                  vim.notify("efiew: worktree " .. created.value.path, vim.log.levels.INFO)
                end
              end)
            end
          end)
        end
        vim.notify("efiew: PR review ready", vim.log.levels.INFO)
      end)
      return contracts.ok({ pending = true })
    end,
  }
end

function M.register_commands(commands)
  commands.register("pr", command_handler("open", true))
  commands.register("import", command_handler("import", true))
end

return M
