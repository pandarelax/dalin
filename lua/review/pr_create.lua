-- Explicit PR creation from an already pushed branch.
--
-- The module never pushes, checks out, retargets, or publishes review feedback.
-- It verifies the remote branch, records creation intent, and reconciles an
-- uncertain/lost creation response before allowing another creation attempt.

local composer = require("review.ui.composer")
local contracts = require("review.contracts")
local github = require("review.providers.github")
local git = require("review.git")
local ids = require("review.id")
local lifecycle = require("review.lifecycle")
local store = require("review.store")

local M = {}

local function record_path(root, request_id)
  return root .. "/pr-creations/" .. request_id .. ".json"
end

local function read_record(root, request_id)
  local path = record_path(root, request_id)
  if vim.fn.filereadable(path) ~= 1 then
    return nil
  end
  local ok, value = pcall(vim.json.decode, table.concat(vim.fn.readfile(path), "\n"))
  if not ok or type(value) ~= "table" then
    return nil
  end
  return value
end

local function write_record(root, record)
  local directory = root .. "/pr-creations"
  vim.fn.mkdir(directory, "p")
  local path = record_path(root, record.request_id)
  local temp = path .. ".tmp." .. ids.new("l")
  local fd = vim.uv.fs_open(temp, "w", 420)
  if not fd then
    return contracts.err("store_io_error", "could not write PR creation record", { path = temp })
  end
  vim.uv.fs_write(fd, vim.json.encode(record), 0)
  vim.uv.fs_close(fd)
  local renamed = vim.uv.fs_rename(temp, path)
  if not renamed then
    vim.uv.fs_unlink(temp)
    return contracts.err("store_io_error", "could not publish PR creation record", { path = path })
  end
  return contracts.ok(record)
end

local function parse_head(head)
  local owner, branch = head:match("^([^:]+):(.+)$")
  return owner, branch or head
end

local function local_branch_sha(cwd, branch, callback)
  return git.exec({ cwd = cwd, args = { "rev-parse", "--verify", "refs/heads/" .. branch } }, function(result)
    if not result.ok then
      callback(nil)
      return
    end
    callback(vim.trim(result.value.stdout))
  end)
end

function M.prepare(opts, callback)
  opts = opts or {}
  if type(opts.base) ~= "string" or opts.base == "" then
    callback(contracts.err("invalid_request", "pr-create requires --base"))
    return nil
  end
  if type(opts.head) ~= "string" or opts.head == "" then
    callback(contracts.err("invalid_request", "pr-create requires --head"))
    return nil
  end
  if type(opts.title) ~= "string" or opts.title == "" then
    callback(contracts.err("invalid_request", "pr-create requires a title"))
    return nil
  end
  if opts.transport == nil then
    callback(contracts.err("invalid_request", "pr-create requires an explicit GitHub transport"))
    return nil
  end
  return github.resolve_repository({
    cwd = opts.cwd,
    remote = opts.remote,
    hostname = opts.hostname,
    owner = opts.owner,
    repo = opts.repo,
  }, function(destination)
    if not destination.ok then
      callback(destination)
      return
    end
    local locator = destination.value
    local head_owner, branch = parse_head(opts.head)
    head_owner = head_owner or locator.owner
    opts.transport.rest_get(
      ("/repos/%s/%s/branches/%s"):format(head_owner, locator.repo, branch),
      { hostname = locator.hostname },
      function(remote_branch)
        if not remote_branch.ok then
          if remote_branch.error.code == "not_found" then
            callback(contracts.err("branch_not_pushed", "head branch is not available remotely", {
              branch = branch,
              action = "push the branch before creating a PR",
              command = ("git push -u %s %s"):format(opts.remote or "origin", branch),
            }))
          else
            callback(remote_branch)
          end
          return
        end
        local remote_sha = remote_branch.value.data
          and remote_branch.value.data.commit
          and remote_branch.value.data.commit.sha
        local function finish(local_sha)
          if local_sha ~= nil and remote_sha ~= nil and local_sha ~= remote_sha then
            callback(contracts.err("branch_not_pushed", "local head has commits not present on the remote branch", {
              branch = branch,
              local_sha = local_sha,
              remote_sha = remote_sha,
              action = "push the branch before creating a PR",
              command = ("git push -u %s %s"):format(opts.remote or "origin", branch),
            }))
            return
          end
          local root = store.resolve_root({
            storage_root = opts.storage_root,
            repository = opts.repository,
          })
          if not root.ok then
            callback(root)
            return
          end
          local preview = {
            schema = "efiew.pr-create/1",
            hostname = locator.hostname,
            owner = locator.owner,
            repo = locator.repo,
            base = opts.base,
            head = opts.head,
            head_owner = head_owner,
            head_branch = branch,
            title = opts.title,
            body = opts.body or "",
            draft = opts.draft_pr == true,
            remote = opts.remote,
            remote_head_sha = remote_sha,
            local_head_sha = local_sha,
            request_id = opts.request_id or ids.new("o"),
            storage_root = root.value,
          }
          preview.payload = {
            title = preview.title,
            body = preview.body,
            head = preview.head,
            base = preview.base,
            draft = preview.draft,
          }
          callback(contracts.ok(preview))
        end
        local_branch_sha(opts.cwd or vim.fn.getcwd(), branch, finish)
      end
    )
  end)
end

local function locator_from(data, preview)
  return {
    hostname = preview.hostname,
    owner = preview.owner,
    repo = preview.repo,
    number = data.number,
    url = data.html_url,
    source = "created",
    head = preview.head,
    base = preview.base,
  }
end

local function complete_creation(record, locator)
  record.state = "acknowledged"
  record.locator = locator
  record.completed_at = require("review.schema").now()
  return write_record(record.storage_root, record)
end

function M.create(preview, opts, callback)
  opts = opts or {}
  if type(preview) ~= "table" or preview.schema ~= "efiew.pr-create/1" then
    callback(contracts.err("invalid_request", "PR creation requires a prepared preview"))
    return nil
  end
  if opts.transport == nil then
    callback(contracts.err("invalid_request", "PR creation requires an explicit transport"))
    return nil
  end
  local root = preview.storage_root
  local existing = read_record(root, preview.request_id)
  if existing ~= nil then
    if existing.state == "acknowledged" then
      callback(contracts.ok({
        locator = existing.locator,
        creation = existing,
        duplicate = true,
      }))
      return nil
    end
    if existing.state == "uncertain" or existing.state == "in_flight" then
      callback(contracts.err(
        "reconciliation_required",
        "an earlier PR creation may have succeeded; reconcile before creating again",
        { creation = existing }
      ))
      return nil
    end
  end
  local record = {
    schema = "efiew.pr-create-record/1",
    request_id = preview.request_id,
    state = "in_flight",
    preview = vim.deepcopy(preview),
    storage_root = root,
    started_at = require("review.schema").now(),
  }
  local written = write_record(root, record)
  if not written.ok then
    callback(written)
    return nil
  end
  return opts.transport.rest_write("POST", ("/repos/%s/%s/pulls"):format(preview.owner, preview.repo), {
    title = preview.title,
    body = preview.body,
    head = preview.head,
    base = preview.base,
    draft = preview.draft == true,
  }, { hostname = preview.hostname }, function(result)
    if not result.ok then
      if result.error.details and (result.error.details.uncertain or result.error.details.in_flight)
        or result.error.code == "cancelled"
        or result.error.code == "network_error"
      then
        record.state = "uncertain"
        record.error = result.error
        write_record(root, record)
        callback(contracts.err("reconciliation_required", "PR creation outcome is uncertain", {
          uncertain = true,
          creation = record,
          cause = result.error,
        }))
        return
      end
      record.state = "failed"
      record.error = result.error
      write_record(root, record)
      callback(result)
      return
    end
    local locator = locator_from(result.value.data or {}, preview)
    local completed = complete_creation(record, locator)
    if not completed.ok then
      callback(completed)
      return
    end
    callback(contracts.ok({ locator = locator, creation = completed.value }))
  end)
end

function M.reconcile_creation(opts, callback)
  opts = opts or {}
  local root = store.resolve_root(opts)
  if not root.ok then
    callback(root)
    return nil
  end
  local record = nil
  if opts.request_id ~= nil then
    record = read_record(root.value, opts.request_id)
  elseif type(opts.creation) == "table" then
    record = opts.creation
  end
  if record == nil then
    callback(contracts.err("not_found", "PR creation record does not exist"))
    return nil
  end
  if record.state == "acknowledged" then
    callback(contracts.ok({ reconciled = true, creation = record, locator = record.locator }))
    return nil
  end
  local function finish(locator)
    local completed = complete_creation(record, locator)
    if not completed.ok then
      callback(completed)
      return
    end
    callback(contracts.ok({ reconciled = true, creation = completed.value, locator = locator }))
  end
  if type(opts.locator) == "table" then
    finish(opts.locator)
    return nil
  end
  if opts.transport == nil then
    callback(contracts.err("invalid_request", "PR creation reconciliation requires transport or locator"))
    return nil
  end
  local preview = record.preview
  return opts.transport.rest_get(
    ("/repos/%s/%s/pulls?head=%s:%s&state=all&per_page=100"):format(
      preview.owner,
      preview.repo,
      preview.head_owner,
      preview.head_branch
    ),
    { hostname = preview.hostname, paginate = true },
    function(result)
      if not result.ok then
        callback(result)
        return
      end
      local data = result.value.data or {}
      local list = data
      if data[1] ~= nil and type(data[1]) == "table" and data[1].number == nil then
        list = {}
        for _, page in ipairs(data) do
          for _, item in ipairs(page) do
            list[#list + 1] = item
          end
        end
      end
      local matches = {}
      for _, item in ipairs(list) do
        if item.head and item.head.ref == preview.head_branch
          and item.base and item.base.ref == preview.base
          and item.title == preview.title
        then
          matches[#matches + 1] = item
        end
      end
      if #matches ~= 1 then
        callback(contracts.ok({
          reconciled = false,
          reason = #matches == 0 and "no_match" or "ambiguous",
          candidates = matches,
          creation = record,
        }))
        return
      end
      finish(locator_from(matches[1], preview))
    end
  )
end

function M.render_preview(preview)
  local lines = {
    "# Create pull request",
    ("  destination: %s/%s/%s"):format(preview.hostname, preview.owner, preview.repo),
    ("  base: %s"):format(preview.base),
    ("  head: %s"):format(preview.head),
    ("  draft: %s"):format(preview.draft and "yes" or "no"),
    "",
    "## Title",
    "  " .. preview.title,
    "",
    "## Body",
  }
  for _, line in ipairs(vim.split(preview.body or "", "\n", { plain = true })) do
    lines[#lines + 1] = line
  end
  return lines
end

function M.open_preview(preview, opts)
  opts = opts or {}
  local bufnr = vim.api.nvim_create_buf(false, true)
  vim.bo[bufnr].buftype = "nofile"
  vim.bo[bufnr].bufhidden = "wipe"
  vim.bo[bufnr].swapfile = false
  vim.bo[bufnr].filetype = "markdown"
  local lines = M.render_preview(preview)
  vim.bo[bufnr].modifiable = true
  vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, lines)
  vim.bo[bufnr].modifiable = false
  vim.cmd("botright split")
  local win = vim.api.nvim_get_current_win()
  vim.api.nvim_win_set_buf(win, bufnr)
  local state = { preview = preview, opts = opts, submitting = false, bufnr = bufnr, win = win }
  local function close()
    if state.submitting then
      return
    end
    if vim.api.nvim_win_is_valid(win) then
      pcall(vim.api.nvim_win_close, win, true)
    end
    if vim.api.nvim_buf_is_valid(bufnr) then
      pcall(vim.api.nvim_buf_delete, bufnr, { force = true })
    end
  end
  vim.keymap.set("n", "q", close, { buffer = bufnr, desc = "cancel PR creation" })
  vim.keymap.set("n", "s", function()
    if state.submitting then
      return
    end
    state.submitting = true
    opts.on_create(preview, function(result)
      state.submitting = false
      if result.ok then
        close()
      else
        vim.notify("efiew: " .. result.error.message, vim.log.levels.ERROR)
      end
    end)
  end, { buffer = bufnr, desc = "create PR" })
  lifecycle.own_buffer(bufnr, { scratch = true })
  lifecycle.own_window(win, { close = true })
  return contracts.ok({ bufnr = bufnr, win = win })
end

function M.flow(opts, callback)
  opts = opts or {}
  local function preview(prepared)
    local function open(body)
      prepared.body = body
      prepared.payload.body = body
      M.open_preview(prepared, {
        on_create = function(value, done)
          M.create(value, opts, done)
        end,
      })
    end
    if opts.body ~= nil then
      open(opts.body)
      callback(contracts.ok({ pending = true, preview = prepared }))
      return
    end
    composer.open({
      title = "Pull request body",
      context = { "Title: " .. prepared.title, "Head: " .. prepared.head, "Base: " .. prepared.base },
      body = "",
      on_submit = function(body, done)
        open(body)
        done(contracts.ok({ pending = true }))
      end,
    })
    callback(contracts.ok({ pending = true }))
  end
  return M.prepare(opts, function(result)
    if not result.ok then
      callback(result)
      return
    end
    if opts.title == nil then
      vim.ui.input({ prompt = "Pull request title: " }, function(input)
        if input == nil or input == "" then
          callback(contracts.ok({ cancelled = true }))
          return
        end
        result.value.title = input
        result.value.payload.title = input
        preview(result.value)
      end)
      return
    end
    preview(result.value)
  end)
end

local function command_handler()
  return {
    run = function(parsed)
      local opts = {
        cwd = vim.fn.getcwd(),
        base = parsed.flags.base,
        head = parsed.flags.head,
        title = parsed.flags.title,
        body = parsed.flags.body,
        draft_pr = parsed.flags["draft-pr"] == true,
        remote = parsed.flags.remote,
        hostname = parsed.flags.hostname,
        owner = parsed.flags.owner,
        repo = parsed.flags.repo,
        request_id = parsed.flags["request-id"] or ids.new("o"),
        transport = require("review.providers.github_transport").new(),
      }
      M.flow(opts, function(result)
        if not result.ok then
          vim.notify("efiew: " .. result.error.message, vim.log.levels.ERROR)
        elseif result.value.cancelled then
          vim.notify("efiew: PR creation cancelled", vim.log.levels.INFO)
        elseif result.value.locator then
          vim.notify("efiew: created " .. tostring(result.value.locator.url), vim.log.levels.INFO)
        end
      end)
      return contracts.ok({ pending = true })
    end,
  }
end

function M.register_commands(commands)
  commands.register("pr-create", command_handler())
end

return M
