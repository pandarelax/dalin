-- Publication preview and explicit selection buffer.
--
-- The buffer shows the destination, reviewed revision, candidate operations,
-- independent-visibility boundaries, and blocked alternatives. Nothing is
-- selected by default; submitting requires an explicit submit action.

local contracts = require("review.contracts")
local lifecycle = require("review.lifecycle")

local M = {}

local state = {}

local function buffer_valid(bufnr)
  return type(bufnr) == "number" and vim.api.nvim_buf_is_valid(bufnr)
end

function M.is_publication(bufnr)
  return buffer_valid(bufnr) and state[bufnr] ~= nil
end

local function key_set(value)
  local result = {}
  if type(value) ~= "table" then
    return result
  end
  for key, item in pairs(value) do
    if type(key) == "number" then
      if type(item) == "string" then
        result[item] = true
      end
    elseif type(key) == "string" and (item == true or item == 1) then
      result[key] = true
    end
  end
  return result
end

local function effective_plan(info)
  if info.include_summary and info.summary_plan ~= nil then
    return info.summary_plan
  end
  return info.plan
end

local function operation_label(operation)
  local payload = operation.payload or {}
  local location = payload.path or "?"
  if payload.start_line ~= nil or payload.line ~= nil then
    local start_line = payload.start_line or payload.line
    local end_line = payload.line or start_line
    if end_line == start_line then
      location = ("%s:%d"):format(location, start_line)
    else
      location = ("%s:%d-%d"):format(location, start_line, end_line)
    end
  end
  return ("%s (%s) %s"):format(operation.kind, operation.visibility or "independent", location)
end

local function preview_body(body)
  local text = tostring(body or ""):gsub("\n", " ")
  if #text > 72 then
    text = text:sub(1, 69) .. "..."
  end
  return text
end

function M.render_lines(plan, selected, opts)
  opts = opts or {}
  selected = key_set(selected)
  local lines = {}
  local index = {
    operations = {},
    blocked = {},
  }
  local destination = plan.destination or {}
  lines[#lines + 1] = ("# Publish review to %s %s/%s#%s"):format(
    destination.hostname or "?",
    destination.owner or "?",
    destination.repo or "?",
    tostring(destination.number or "?")
  )
  lines[#lines + 1] = ""
  lines[#lines + 1] = "## Destination"
  lines[#lines + 1] = "  account: " .. tostring(destination.account or "unknown")
  lines[#lines + 1] = "  head: " .. tostring((plan.revision or {}).head_oid or "?")
  lines[#lines + 1] = "  base: " .. tostring((plan.revision or {}).base_oid or "?")
  lines[#lines + 1] = "  event: " .. tostring(plan.event or "COMMENT")
  if opts.mode ~= nil then
    lines[#lines + 1] = "  mode: " .. (opts.mode == "pending" and "pending review" or "immediate submission")
  end
  if type(opts.pending_reviews) == "table" and #opts.pending_reviews > 0 then
    lines[#lines + 1] = ""
    lines[#lines + 1] = "## Existing pending reviews"
    for _, review in ipairs(opts.pending_reviews) do
      lines[#lines + 1] = ("  ! review %s owned by %s; reuse explicitly or request a new review"):format(
        tostring(review.id),
        tostring(review.user or "you")
      )
    end
  end

  lines[#lines + 1] = ""
  lines[#lines + 1] = "## Selected feedback"
  if #(plan.operations or {}) == 0 then
    lines[#lines + 1] = "  (no eligible operations)"
  else
    for _, operation in ipairs(plan.operations or {}) do
      local key = require("review.publish").operation_key(operation)
      local marker = selected[key] and "[x]" or "[ ]"
      lines[#lines + 1] = ("  %s %s"):format(marker, operation_label(operation))
      index.operations[#index.operations + 1] = {
        line = #lines,
        key = key,
        operation_id = operation.id,
      }
      local body = preview_body(operation.payload and operation.payload.body)
      if body ~= "" then
        lines[#lines + 1] = "      " .. body
      end
    end
  end

  lines[#lines + 1] = ""
  lines[#lines + 1] = "## Blocked or alternative feedback"
  if #(plan.blocked or {}) == 0 then
    lines[#lines + 1] = "  (none)"
  else
    for _, item in ipairs(plan.blocked or {}) do
      lines[#lines + 1] = ("  ! %s: %s"):format(
        item.kind or "feedback",
        item.reason or "provider_ineligible"
      )
      index.blocked[#index.blocked + 1] = {
        line = #lines,
        reason = item.reason,
      }
    end
  end

  lines[#lines + 1] = ""
  lines[#lines + 1] = "## Independent operations"
  local independent = 0
  for _, operation in ipairs(plan.operations or {}) do
    if operation.visibility == "independent" then
      independent = independent + 1
      lines[#lines + 1] = "  - " .. operation_label(operation)
    end
  end
  if independent == 0 then
    lines[#lines + 1] = "  (none)"
  end

  lines[#lines + 1] = ""
  lines[#lines + 1] = "## Actions"
  if opts.mode == "pending" then
    lines[#lines + 1] = "  t toggle operation, S include summary fallback, s track pending review, q close"
  else
    lines[#lines + 1] = "  t toggle operation, S include summary fallback, s submit, q close"
  end
  if opts.include_summary then
    lines[#lines + 1] = "  summary fallback: enabled"
  end
  return lines, index
end

local function set_lines(bufnr, lines)
  vim.bo[bufnr].modifiable = true
  vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, lines)
  vim.bo[bufnr].modifiable = false
end

local function render(bufnr)
  local info = state[bufnr]
  local lines, index = M.render_lines(effective_plan(info), info.selected, {
    include_summary = info.include_summary,
    mode = info.mode,
    pending_reviews = info.pending_reviews,
  })
  info.index = index
  set_lines(bufnr, lines)
end

function M.selection(bufnr)
  local info = state[bufnr]
  if info == nil then
    return contracts.err("invalid_request", "not a publication buffer")
  end
  local plan = effective_plan(info)
  local keys = {}
  local operation_ids = {}
  local payload_hashes = {}
  for _, operation in ipairs(plan.operations or {}) do
    local key = require("review.publish").operation_key(operation)
    if info.selected[key] then
      keys[#keys + 1] = key
      operation_ids[#operation_ids + 1] = operation.id
      payload_hashes[operation.id] = operation.payload_hash
    end
  end
  table.sort(keys)
  return contracts.ok({
    keys = keys,
    operation_ids = operation_ids,
    payload_hashes = payload_hashes,
    include_summary = info.include_summary == true,
  })
end

function M.selected_plan(bufnr)
  local info = state[bufnr]
  if info == nil then
    return contracts.err("invalid_request", "not a publication buffer")
  end
  return contracts.ok(effective_plan(info))
end

function M.select(bufnr, keys)
  local info = state[bufnr]
  if info == nil then
    return contracts.err("invalid_request", "not a publication buffer")
  end
  info.selected = key_set(keys)
  render(bufnr)
  return M.selection(bufnr)
end

function M.toggle(bufnr, target)
  local info = state[bufnr]
  if info == nil then
    return contracts.err("invalid_request", "not a publication buffer")
  end
  local key = target
  if type(target) == "number" then
    for _, item in ipairs(info.index.operations or {}) do
      if item.line == target or item.operation_id == target then
        key = item.key
        break
      end
    end
  elseif type(target) == "string" then
    for _, item in ipairs(info.index.operations or {}) do
      if item.operation_id == target then
        key = item.key
        break
      end
    end
  end
  if type(key) ~= "string" then
    return contracts.err("invalid_request", "publication toggle requires an operation")
  end
  info.selected[key] = not info.selected[key] or nil
  render(bufnr)
  return M.selection(bufnr)
end

function M.set_include_summary(bufnr, enabled)
  local info = state[bufnr]
  if info == nil then
    return contracts.err("invalid_request", "not a publication buffer")
  end
  if enabled and info.summary_plan == nil then
    return contracts.err("invalid_action", "no summary fallback plan is available")
  end
  info.include_summary = enabled == true
  render(bufnr)
  return contracts.ok({
    include_summary = info.include_summary,
    selection = M.selection(bufnr).value,
  })
end

local function toggle_at_cursor(bufnr)
  local info = state[bufnr]
  if info == nil then
    return
  end
  local line = vim.api.nvim_win_get_cursor(0)[1]
  for _, item in ipairs(info.index.operations or {}) do
    if item.line == line then
      M.toggle(bufnr, item.key)
      return
    end
  end
  vim.notify("efiew: place the cursor on a feedback operation to toggle it", vim.log.levels.WARN)
end

local function close_buffer(bufnr)
  local info = state[bufnr]
  if info == nil then
    return
  end
  state[bufnr] = nil
  if info.win and vim.api.nvim_win_is_valid(info.win) then
    pcall(vim.api.nvim_win_close, info.win, true)
  end
  if vim.api.nvim_buf_is_valid(bufnr) then
    pcall(vim.api.nvim_buf_delete, bufnr, { force = true })
  end
end

function M.close(bufnr)
  if not M.is_publication(bufnr) then
    return contracts.err("invalid_request", "not a publication buffer")
  end
  close_buffer(bufnr)
  return contracts.ok(true)
end

function M.submit(bufnr)
  local info = state[bufnr]
  if info == nil then
    return contracts.err("invalid_request", "not a publication buffer")
  end
  if info.submitting then
    return contracts.ok({ pending = true })
  end
  local selection = M.selection(bufnr)
  if not selection.ok then
    return selection
  end
  if #selection.value.keys == 0 then
    return contracts.err("selection_required", "select at least one feedback operation before publishing")
  end
  local handler = info.handlers.submit
  if handler == nil then
    return contracts.err("invalid_request", "publication submit handler is not available")
  end
  info.submitting = true
  local function done(result)
    info.submitting = false
    if result.ok then
      close_buffer(bufnr)
    else
      vim.notify("efiew: " .. result.error.message, vim.log.levels.ERROR)
    end
  end
  local ok, returned = pcall(handler, effective_plan(info), selection.value, done)
  if not ok then
    info.submitting = false
    return contracts.err("invalid_request", "publication submit handler failed", {
      error = tostring(returned),
    })
  end
  if contracts.is_result(returned) then
    done(returned)
  end
  return contracts.ok({ pending = true })
end

function M.open(plan, opts)
  opts = opts or {}
  if type(plan) ~= "table" then
    return contracts.err("invalid_request", "publication view requires a plan")
  end
  local bufnr = vim.api.nvim_create_buf(false, true)
  vim.bo[bufnr].buftype = "nofile"
  vim.bo[bufnr].bufhidden = "wipe"
  vim.bo[bufnr].swapfile = false
  vim.bo[bufnr].filetype = "markdown"

  local win = nil
  if opts.split ~= false then
    vim.cmd("botright split")
    win = vim.api.nvim_get_current_win()
    vim.api.nvim_win_set_buf(win, bufnr)
  else
    win = vim.api.nvim_get_current_win()
    vim.api.nvim_win_set_buf(win, bufnr)
  end

  state[bufnr] = {
    plan = plan,
    summary_plan = opts.summary_plan,
    selected = key_set(opts.selected_keys),
    include_summary = opts.include_summary == true,
    mode = opts.mode or "immediate",
    pending_reviews = opts.pending_reviews,
    handlers = opts.handlers or {},
    win = win,
    submitting = false,
  }
  vim.b[bufnr].efiew_publication = true
  render(bufnr)

  local function map(lhs, rhs, desc)
    vim.keymap.set("n", lhs, rhs, { buffer = bufnr, desc = desc, nowait = true })
  end
  map("q", function()
    M.close(bufnr)
  end, "efiew close publication preview")
  map("t", function()
    toggle_at_cursor(bufnr)
  end, "efiew toggle publication operation")
  map("S", function()
    local info = state[bufnr]
    M.set_include_summary(bufnr, not (info and info.include_summary))
  end, "efiew toggle summary fallback")
  map("s", function()
    M.submit(bufnr)
  end, "efiew submit selected publication")
  map("?", function()
    vim.notify("efiew publish: q close, t toggle, S summary fallback, s submit", vim.log.levels.INFO)
  end, "efiew publication help")

  lifecycle.own_buffer(bufnr, { scratch = true })
  lifecycle.own_window(win, { close = true })
  return contracts.ok({ bufnr = bufnr, win = win })
end

return M
