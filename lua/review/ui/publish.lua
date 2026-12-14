-- Selectable publication preview split for GitHub PR review operations.
local ui_buffer = require("review.ui.buffer")
local M = {}
local state = {}
local seq = 0
local FOOTER = "Space toggle · a select all · n select none · <CR>/s submit · q cancel"
local function destination(locator)
  if type(locator) ~= "table" then return "PR" end
  return ("%s/%s#%s"):format(locator.owner or "?", locator.repo or "?", tostring(locator.number or "?"))
end
function M.render_lines(plan, selected, locator)
  local lines, row_to_op = {}, {}
  lines[#lines + 1] = "# Publish to " .. destination(locator)
  lines[#lines + 1] = "Mode: " .. tostring(plan.pending and "PENDING" or plan.event or "COMMENT")
  if plan.review_body and plan.review_body ~= "" then
    lines[#lines + 1] = "Review body: " .. plan.review_body
  end
  lines[#lines + 1] = ""
  lines[#lines + 1] = "## Eligible operations"
  if #(plan.operations or {}) == 0 then
    lines[#lines + 1] = "(none)"
  else
    for _, op in ipairs(plan.operations) do
      local mark = selected and selected[op.id] and "[x] " or "[ ] "
      lines[#lines + 1] = mark .. (op.label or (op.kind .. " " .. tostring(op.id)))
      row_to_op[#lines] = op
    end
  end
  lines[#lines + 1] = ""
  lines[#lines + 1] = "## Blocked items"
  if #(plan.blocked or {}) == 0 then
    lines[#lines + 1] = "(none)"
  else
    for _, item in ipairs(plan.blocked or {}) do
      lines[#lines + 1] = ("- %s (%s)"):format(item.label or item.reason, item.reason)
    end
  end
  lines[#lines + 1] = ""
  lines[#lines + 1] = FOOTER
  return lines, row_to_op
end
function M.is_publish(bufnr) return type(bufnr) == "number" and vim.api.nvim_buf_is_valid(bufnr) and state[bufnr] ~= nil end
function M.selected(bufnr)
  local info = state[bufnr]
  if not info then return nil end
  return vim.deepcopy(info.selected)
end
local function close(bufnr, cancelled)
  local info = state[bufnr]
  state[bufnr] = nil
  if info and cancelled and type(info.opts.on_cancel) == "function" then pcall(info.opts.on_cancel) end
  ui_buffer.close(bufnr)
  return true, nil
end
function M.close(bufnr)
  if not M.is_publish(bufnr) then return nil, "not a publish buffer" end
  return close(bufnr, true)
end
function M.close_all() for _, bufnr in ipairs(vim.tbl_keys(state)) do close(bufnr, true) end; state = {} end
local function refresh(bufnr)
  local info = state[bufnr]
  if not info then return end
  local lines, rows = M.render_lines(info.plan, info.selected, info.locator)
  info.rows = rows
  info.lines = lines
  ui_buffer.set_lines(bufnr, lines)
  if info.win and vim.api.nvim_win_is_valid(info.win) then
    local cursor = vim.api.nvim_win_get_cursor(info.win)[1]
    pcall(vim.api.nvim_win_set_cursor, info.win, { math.min(cursor, #lines), 0 })
  end
end
local function toggle_at_cursor(bufnr)
  local info = state[bufnr]
  if not info.win or not vim.api.nvim_win_is_valid(info.win) then return end
  local op = info.rows[vim.api.nvim_win_get_cursor(info.win)[1]]
  if not op then return end
  info.selected[op.id] = not info.selected[op.id]
  refresh(bufnr)
end
local function set_all(bufnr, value)
  local info = state[bufnr]
  for _, op in ipairs(info.plan.operations or {}) do info.selected[op.id] = value end
  refresh(bufnr)
end
local function submit(bufnr)
  local info = state[bufnr]
  if not info then return end
  local ids, inline_count = {}, 0
  for _, op in ipairs(info.plan.operations or {}) do
    if info.selected[op.id] then
      ids[#ids + 1] = op.id
      if op.kind == "inline_comment" then inline_count = inline_count + 1 end
    end
  end
  local function do_submit()
    if type(info.opts.on_submit) ~= "function" then
      vim.notify("efiew: no publish submit handler", vim.log.levels.WARN)
      return
    end
    local completed = false
    local function done(result, err)
      if completed then return end
      completed = true
      if err then
        vim.notify("efiew: " .. tostring(err), vim.log.levels.ERROR)
        return
      end
      close(bufnr, false)
      if type(info.opts.on_result) == "function" then pcall(info.opts.on_result, result) end
    end
    local ok, v1, v2 = pcall(info.opts.on_submit, ids, done)
    if not ok then vim.notify("efiew: " .. tostring(v1), vim.log.levels.ERROR); return end
    if not completed then
      if v2 ~= nil then done(v1, v2)
      elseif v1 ~= nil then done(v1, nil) end
    end
  end
  local needs_confirm = inline_count == 0 and not info.plan.pending
    and (info.plan.event == "APPROVE" or info.plan.event == "REQUEST_CHANGES")
  if needs_confirm then
    vim.ui.select({ "Submit", "Cancel" }, { prompt = "Submit review without inline comments?" },
      function(choice) if choice == "Submit" then do_submit() end end)
  else do_submit() end
end
function M.open(plan, opts)
  opts = opts or {}
  local locator = opts.locator or plan.locator
  seq = seq + 1
  local bufnr, win = ui_buffer.open_split({
    name = ("efiew://publish/%s-%d"):format(tostring(locator and locator.number or "pr"), seq),
    filetype = "markdown",
    split = opts.split,
  })
  local selected = {}
  for _, op in ipairs(plan.operations or {}) do selected[op.id] = true end
  local info = { plan = plan, opts = opts, locator = locator, selected = selected, win = win, rows = {} }
  state[bufnr] = info
  vim.b[bufnr].efiew_publish = true
  refresh(bufnr)
  vim.bo[bufnr].modifiable = false
  vim.bo[bufnr].readonly = true
  local function map(lhs, fn, desc) ui_buffer.map(bufnr, "n", lhs, fn, desc) end
  map(" ", function() toggle_at_cursor(bufnr) end, "efiew toggle operation")
  map("a", function() set_all(bufnr, true) end, "efiew select all")
  map("n", function() set_all(bufnr, false) end, "efiew select none")
  map("<CR>", function() submit(bufnr) end, "efiew submit publication")
  map("s", function() submit(bufnr) end, "efiew submit publication")
  map("q", function() close(bufnr, true) end, "efiew cancel publication")
  return bufnr, win, nil
end
return M
