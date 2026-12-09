-- Publication command orchestration: preview, dry-run, and explicit submission.
--
-- Provider reads happen only for explicit publish preview/dry-run/submit paths.
-- Writes happen only after the reviewer submits a selected preview plan.

local contracts = require("review.contracts")
local git = require("review.git")
local ids = require("review.id")
local publish = require("review.publish")
local session = require("review.session")
local store = require("review.store")
local ui = require("review.ui.publication")

local M = {}

local function notify_result(result)
  if not result.ok then
    vim.notify("efiew: " .. result.error.message, vim.log.levels.ERROR)
  else
    vim.notify("efiew: publication preview ready", vim.log.levels.INFO)
  end
end

local function with_session(opts, callback)
  return git.discover({ cwd = opts.cwd or vim.fn.getcwd() }, function(found)
    if not found.ok then
      callback(found)
      return
    end
    local repository = found.value
    local root = store.resolve_root({ repository = repository, storage_root = opts.storage_root })
    if not root.ok then
      callback(root)
      return
    end
    if opts.session_id ~= nil then
      local loaded = store.read_session({ storage_root = root.value, session_id = opts.session_id })
      if not loaded.ok then
        callback(loaded)
        return
      end
      callback(contracts.ok({ repository = repository, root = root.value, session = loaded.value }))
      return
    end
    local current = session.current({ repository = repository, storage_root = opts.storage_root })
    if not current.ok then
      callback(contracts.err("no_session", "no active review session; run :Review start or :Review pr", {
        cause = current.error,
      }))
      return
    end
    callback(contracts.ok({ repository = repository, root = root.value, session = current.value.session }))
  end)
end

local function locator_for(document, opts)
  if opts.locator then
    return opts.locator
  end
  local provider = document.source and document.source.provider
  if document.source and document.source.kind == "pr" and provider then
    return {
      hostname = provider.hostname,
      owner = provider.owner,
      repo = provider.repo,
      number = provider.number,
    }
  end
  return nil
end

local function preview_options(context, opts)
  return {
    cwd = opts.cwd,
    session_id = context.session.id,
    storage_root = context.root,
    repository = context.repository,
    context = opts.context,
    transport = opts.transport,
    locator = locator_for(context.session, opts),
    account = opts.account,
    can_file_comments = opts.can_file_comments,
    event = opts.event,
  }
end

function M.preview(opts, callback)
  opts = opts or {}
  return with_session(opts, function(context)
    if not context.ok then
      callback(context)
      return
    end
    local value = context.value
    if value.session.source.kind ~= "pr" then
      callback(contracts.err("invalid_request", "publish requires a PR review session", {
        source = value.session.source.kind,
      }))
      return
    end
    local plan_opts = preview_options(value, opts)
    if plan_opts.context == nil and (plan_opts.transport == nil or plan_opts.locator == nil) then
      callback(contracts.err(
        "invalid_request",
        "publishing requires an explicit GitHub transport and PR destination"
      ))
      return
    end
    publish.preview(plan_opts, function(result)
      if not result.ok then
        callback(result)
        return
      end
      callback(contracts.ok({
        plan = result.value.plan,
        summary_plan = result.value.summary_plan,
        repository = value.repository,
        session = value.session,
        storage_root = value.root,
      }))
    end)
  end)
end

function M.open(opts, callback)
  opts = opts or {}
  return M.preview(opts, function(result)
    if not result.ok then
      callback(result)
      return
    end
    local pending = opts.pending == true
    local function open_view(pending_reviews)
      local opened = ui.open(result.value.plan, {
        summary_plan = result.value.summary_plan,
        mode = pending and "pending" or "immediate",
        pending_reviews = pending_reviews,
        handlers = {
          submit = function(plan, selection, done)
            if pending then
              M.create_pending({
                cwd = opts.cwd,
                session_id = result.value.session.id,
                storage_root = result.value.storage_root,
                repository = result.value.repository,
                plan = plan,
                selection = selection,
                transport = opts.transport,
                locator = opts.locator,
                context = opts.context,
                event = opts.event,
                review_body = opts.review_body,
                create_new = opts.create_new,
                reuse_review = opts.reuse_review,
                reuse_review_id = opts.reuse_review_id,
                request_id = opts.request_id,
              }, done)
              return
            end
            M.submit({
              cwd = opts.cwd,
              session_id = result.value.session.id,
              storage_root = result.value.storage_root,
              repository = result.value.repository,
              plan = plan,
              selection = selection,
              transport = opts.transport,
              locator = opts.locator,
              context = opts.context,
              event = opts.event,
              request_id = opts.request_id,
            }, done)
          end,
        },
      })
      if not opened.ok then
        callback(opened)
        return
      end
      callback(contracts.ok({
        plan = result.value.plan,
        summary_plan = result.value.summary_plan,
        bufnr = opened.value.bufnr,
        win = opened.value.win,
        mode = pending and "pending" or "immediate",
        pending_reviews = pending_reviews,
      }))
    end
    if pending and opts.transport and opts.create_new ~= true
      and opts.reuse_review == nil and opts.reuse_review_id == nil
    then
      publish.list_pending_reviews({
        transport = opts.transport,
        locator = opts.locator or result.value.plan.destination,
        account = opts.account or (result.value.context and result.value.context.account),
      }, function(listed)
        open_view(listed.ok and listed.value.reviews or {})
      end)
      return
    end
    open_view(nil)
  end)
end

function M.pending_reviews(opts, callback)
  opts = opts or {}
  return with_session(opts, function(context)
    if not context.ok then
      callback(context)
      return
    end
    local value = context.value
    local locator = locator_for(value.session, opts)
    if locator == nil then
      callback(contracts.err("invalid_request", "pending review discovery requires a PR session"))
      return
    end
    publish.list_pending_reviews({
      transport = opts.transport,
      locator = locator,
      account = opts.account,
    }, callback)
  end)
end

function M.create_pending(opts, callback)
  opts = opts or {}
  if opts.plan ~= nil then
    return publish.create_pending(opts, callback)
  end
  return M.preview(opts, function(result)
    if not result.ok then
      callback(result)
      return
    end
    opts.plan = result.value.plan
    opts.session_id = opts.session_id or result.value.session.id
    opts.storage_root = opts.storage_root or result.value.storage_root
    publish.create_pending(opts, callback)
  end)
end

function M.submit_pending(opts, callback)
  opts = opts or {}
  if opts.session_id ~= nil or opts.session ~= nil then
    return publish.submit_pending(opts, callback)
  end
  return with_session(opts, function(context)
    if not context.ok then
      callback(context)
      return
    end
    opts.session_id = context.value.session.id
    opts.storage_root = opts.storage_root or context.value.root
    opts.repository = opts.repository or context.value.repository
    publish.submit_pending(opts, callback)
  end)
end

function M.dry_run(opts, callback)
  opts = opts or {}
  return M.preview(opts, function(result)
    if not result.ok then
      callback(result)
      return
    end
    callback(contracts.ok({
      dry_run = true,
      plan = result.value.plan,
      summary_plan = result.value.summary_plan,
      eligible = #(result.value.plan.operations or {}),
      blocked = #(result.value.plan.blocked or {}),
      session = result.value.session,
      storage_root = result.value.storage_root,
    }))
  end)
end

function M.submit(opts, callback)
  opts = opts or {}
  if opts.plan ~= nil then
    return publish.submit(opts, callback)
  end
  return M.preview(opts, function(result)
    if not result.ok then
      callback(result)
      return
    end
    opts.plan = result.value.plan
    opts.session_id = opts.session_id or result.value.session.id
    opts.storage_root = opts.storage_root or result.value.storage_root
    publish.submit(opts, callback)
  end)
end

local function command_handler(method)
  return {
    run = function(parsed)
      local event = "COMMENT"
      if parsed.flags.approve then
        event = "APPROVE"
      elseif parsed.flags["request-changes"] then
        event = "REQUEST_CHANGES"
      end
      local opts = {
        cwd = vim.fn.getcwd(),
        session_id = parsed.flags.session,
        number = parsed.positionals[1] or parsed.flags.pr,
        event = event,
        dry_run = parsed.flags["dry-run"] == true,
        pending = parsed.flags.pending == true,
        create_new = parsed.flags.new == true,
        reuse_review_id = parsed.flags.reuse,
        review_body = parsed.flags.body,
        attempt_id = parsed.flags.submit,
        request_id = parsed.flags["request-id"] or ids.new("o"),
        transport = require("review.providers.github_transport").new(),
      }
      local target = method
      if method == "open" and parsed.flags["dry-run"] == true then
        target = "dry_run"
      elseif method == "open" and parsed.flags.submit ~= nil then
        target = "submit_pending"
      end
      M[target](opts, function(result)
        if not result.ok then
          notify_result(result)
        elseif target == "dry_run" then
          vim.notify(
            ("efiew: dry run only: %d eligible, %d blocked; no mutation sent"):format(
              result.value.eligible,
              result.value.blocked
            ),
            vim.log.levels.INFO
          )
        elseif target == "submit_pending" or result.value.pending == true then
          vim.notify("efiew: pending review tracked; submit it explicitly", vim.log.levels.INFO)
        else
          notify_result(result)
        end
      end)
      return contracts.ok({ pending = true })
    end,
  }
end

function M.register_commands(commands)
  commands.register("publish", command_handler("open"))
end

return M
