-- Floating cursor-anchored body-only Markdown/suggestion composer.

local M = {}
local state = {}
local placeholder_ns = nil

local function buffer_valid(bufnr)
  return type(bufnr) == "number" and vim.api.nvim_buf_is_valid(bufnr)
end

local function ns()
  if not placeholder_ns then placeholder_ns = vim.api.nvim_create_namespace("efiew_composer_placeholder") end
  return placeholder_ns
end

function M.is_composer(bufnr)
  return buffer_valid(bufnr) and state[bufnr] ~= nil
end

local function body_lines(body)
  if body == nil or body == "" then return { "" } end
  return vim.split(body, "\n", { plain = true })
end

local function anchor_position(info)
  local win = info.source_win
  if not (type(win) == "number" and vim.api.nvim_win_is_valid(win)) then return { row = 1, col = 1 } end
  local ok, position = pcall(vim.fn.screenpos, win, info.source_line, info.source_col)
  if not ok or type(position) ~= "table" or position.row == 0 then return { row = 1, col = 1 } end
  return position
end

local function window_config(info)
  local width = math.max(20, math.min(info.width, vim.o.columns - 4))
  local height = math.max(1, math.min(vim.api.nvim_buf_line_count(info.bufnr), info.max_height))
  local pos = anchor_position(info)
  local row = pos.row
  if row + height + 2 > vim.o.lines then row = pos.row - height - 2 end
  row = math.max(0, math.min(row, math.max(0, vim.o.lines - height - 3)))
  local col = math.max(0, math.min(pos.col - 1, math.max(0, vim.o.columns - width - 3)))
  local title = info.title
  if #title > width - 4 then title = title:sub(1, width - 7) .. "..." end
  return {
    relative = "editor", row = row, col = col, width = width, height = height,
    style = "minimal", border = "rounded", title = " " .. title .. " ", title_pos = "left",
  }
end

local function refresh(bufnr)
  local info = state[bufnr]
  if not info or not buffer_valid(bufnr) then return end
  local lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
  local empty = #lines == 1 and lines[1] == ""
  local ns_id = ns()
  vim.api.nvim_buf_clear_namespace(bufnr, ns_id, 0, -1)
  if empty then
    vim.api.nvim_buf_set_extmark(bufnr, ns_id, 0, 0, {
      virt_text = { { info.placeholder, "Comment" } },
      virt_text_pos = "overlay",
      priority = 10,
    })
  end
  if info.win and vim.api.nvim_win_is_valid(info.win) then
    pcall(vim.api.nvim_win_set_config, info.win, window_config(info))
  end
end

local function close_buffer(bufnr, cancelled)
  local info = state[bufnr]
  if not info then return end
  state[bufnr] = nil
  pcall(vim.api.nvim_clear_autocmds, { buffer = bufnr, event = { "TextChanged", "TextChangedI" } })
  if cancelled and type(info.opts.on_cancel) == "function" then pcall(info.opts.on_cancel) end
  if info.win and vim.api.nvim_win_is_valid(info.win) then pcall(vim.api.nvim_win_close, info.win, true) end
  if vim.api.nvim_buf_is_valid(bufnr) then pcall(vim.api.nvim_buf_delete, bufnr, { force = true }) end
end

function M.body(bufnr)
  if not M.is_composer(bufnr) then return nil end
  return table.concat(vim.api.nvim_buf_get_lines(bufnr, 0, -1, false), "\n")
end

function M.set_body(bufnr, text)
  if not M.is_composer(bufnr) then return nil, "not a composer buffer" end
  vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, body_lines(text))
  refresh(bufnr)
  return true, nil
end

local function is_dirty(bufnr)
  local info = state[bufnr]
  return info ~= nil and M.body(bufnr) ~= info.initial_body
end

function M.save(bufnr)
  if not M.is_composer(bufnr) then return nil, "not a composer buffer" end
  local info = state[bufnr]
  if info.saving then return true, nil end
  info.saving = true
  local body = M.body(bufnr)
  local completed = false
  local function done(value, err)
    if completed then return end
    completed = true
    if err ~= nil then
      info.saving = false
      vim.notify("efiew: " .. tostring(err), vim.log.levels.ERROR)
      return
    end
    close_buffer(bufnr, false)
  end
  local ok, v1, v2 = pcall(info.opts.on_submit, body, done)
  if not ok then
    info.saving = false
    local message = tostring(v1)
    vim.notify("efiew: " .. message, vim.log.levels.ERROR)
    return nil, message
  end
  if not completed then
    if v2 ~= nil then
      done(v1, v2)
    elseif type(v1) == "string" then
      done(nil, v1)
    elseif v1 == false then
      done(nil, "submit failed")
    elseif v1 ~= nil then
      done(v1, nil)
    end
  end
  return true, nil
end

local function discard(bufnr)
  close_buffer(bufnr, true)
  return true, nil
end

function M.close(bufnr, choice)
  if not M.is_composer(bufnr) then return nil, "not a composer buffer" end
  if not is_dirty(bufnr) then return discard(bufnr) end
  if choice == "save" then return M.save(bufnr) end
  if choice == "discard" then return discard(bufnr) end
  if choice == "cancel" then return false, nil end
  vim.ui.select({ "Save", "Discard", "Cancel" }, { prompt = "Composer has unsaved changes:" }, function(selected)
    if selected == "Save" then M.save(bufnr)
    elseif selected == "Discard" then discard(bufnr) end
  end)
  return true, nil
end

function M.close_all()
  for _, bufnr in ipairs(vim.tbl_keys(state)) do close_buffer(bufnr, true) end
  state = {}
end

function M.open(opts)
  opts = opts or {}
  if type(opts.on_submit) ~= "function" then return nil, nil, "composer requires on_submit" end
  local source_win = vim.api.nvim_get_current_win()
  local cursor = vim.api.nvim_win_get_cursor(source_win)
  local bufnr = vim.api.nvim_create_buf(false, true)
  local initial_body = opts.body or ""
  vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, body_lines(initial_body))
  vim.bo[bufnr].buftype = "nofile"
  vim.bo[bufnr].bufhidden = "wipe"
  vim.bo[bufnr].swapfile = false
  vim.bo[bufnr].filetype = "markdown"

  local info = {
    opts = opts, bufnr = bufnr, source_win = source_win,
    source_line = cursor[1], source_col = math.max(1, cursor[2] + 1),
    initial_body = initial_body, saving = false,
    placeholder = opts.placeholder or "Write a comment…",
    title = opts.title or "Comment",
    width = opts.width or 60, max_height = opts.max_height or 12,
  }
  state[bufnr] = info
  local ok, win = pcall(vim.api.nvim_open_win, bufnr, true, window_config(info))
  if not ok then
    state[bufnr] = nil
    pcall(vim.api.nvim_buf_delete, bufnr, { force = true })
    return nil, nil, "could not open composer window: " .. tostring(win)
  end
  info.win = win
  vim.b[bufnr].efiew_composer = true
  vim.wo[win].wrap = true
  vim.wo[win].linebreak = true
  vim.wo[win].cursorline = false

  local function map(mode, lhs, rhs, desc)
    vim.keymap.set(mode, lhs, rhs, { buffer = bufnr, desc = desc, nowait = true })
  end
  map("n", "<C-s>", function() M.save(bufnr) end, "efiew save comment")
  map("i", "<C-s>", function() M.save(bufnr) end, "efiew save comment")
  map("n", "q", function() M.close(bufnr) end, "efiew close composer")
  map("n", "<Esc>", function() M.close(bufnr) end, "efiew close composer")

  vim.api.nvim_create_autocmd({ "TextChanged", "TextChangedI" }, {
    buffer = bufnr,
    callback = function() refresh(bufnr) end,
  })
  refresh(bufnr)
  local last_line = vim.api.nvim_buf_line_count(bufnr)
  local last = vim.api.nvim_buf_get_lines(bufnr, last_line - 1, last_line, false)[1] or ""
  pcall(vim.api.nvim_win_set_cursor, win, { last_line, #last })
  if opts.insert ~= false and #vim.api.nvim_list_uis() > 0 then vim.cmd.startinsert() end
  return bufnr, win, nil
end

return M
