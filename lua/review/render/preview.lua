-- Optional virtual-text/virtual-lines previews over normalized entries.
--
-- Decoration only: source bytes, undo state, window options (including
-- statuscolumn), and the domain store are never changed.

local contracts = require("review.contracts")

local M = {}

local namespace = nil
local by_buffer = {}
local state = {
  mode = "off",
  signs = true,
  show_resolved = true,
  max_lines = 20000,
}

local function ns()
  if namespace == nil then
    namespace = vim.api.nvim_create_namespace("efiew_preview")
  end
  return namespace
end

function M.configure(opts)
  opts = opts or {}
  if opts.mode ~= nil then
    if opts.mode ~= "off" and opts.mode ~= "virtual_text" and opts.mode ~= "virtual_lines" then
      return contracts.err("invalid_request", "unsupported preview mode", { mode = opts.mode })
    end
    state.mode = opts.mode
  end
  if opts.signs ~= nil then
    state.signs = opts.signs == true
  end
  if opts.show_resolved ~= nil then
    state.show_resolved = opts.show_resolved == true
  end
  if opts.max_lines ~= nil then
    state.max_lines = math.max(1, opts.max_lines)
  end
  return contracts.ok(vim.deepcopy({
    mode = state.mode,
    signs = state.signs,
    show_resolved = state.show_resolved,
    max_lines = state.max_lines,
  }))
end

function M.mode()
  return state.mode
end

function M.namespace()
  return ns()
end

function M.show_resolved()
  return state.show_resolved
end

function M.signs()
  return state.signs
end

local function next_mode(mode)
  if mode == "off" then
    return "virtual_text"
  elseif mode == "virtual_text" then
    return "virtual_lines"
  end
  return "off"
end

function M.toggle(name, value)
  if name == "preview" then
    state.mode = value or next_mode(state.mode)
  elseif name == "signs" then
    state.signs = value ~= nil and value == true or not state.signs
    require("review.render.extmarks").set_signs_enabled(state.signs)
  elseif name == "resolved" then
    state.show_resolved = value ~= nil and value == true or not state.show_resolved
  else
    return contracts.err("invalid_request", "unknown presentation toggle", { name = name })
  end
  return contracts.ok(vim.deepcopy({
    mode = state.mode,
    signs = state.signs,
    show_resolved = state.show_resolved,
  }))
end

local function visible(entry)
  if entry.deleted then
    return false
  end
  if entry.resolution == "resolved" and not state.show_resolved then
    return false
  end
  local current = entry.current
  if current == nil or current.start_line == nil or current.end_line == nil then
    return false
  end
  return current.state == "exact" or current.state == "mapped"
end

local function first_line(text)
  local line = vim.split(text or "", "\n", { plain = true })[1] or ""
  if #line > 120 then
    line = line:sub(1, 117) .. "..."
  end
  return line
end

local function card_lines(entry, expanded)
  local header = ("%s %s%s [%s]"):format(
    entry.type or "issue",
    entry.path or "?",
    entry.start_line and (":" .. entry.start_line) or "",
    entry.resolution or "open"
  )
  local meta = ("  %s/%s%s"):format(
    entry.scope or "line",
    entry.anchor_state or "?",
    entry.disposition and (" · " .. entry.disposition) or ""
  )
  local lines = { header, meta }
  for _, comment in ipairs(entry.comments or {}) do
    if not comment.deleted then
      local body = expanded and vim.split(comment.body or "", "\n", { plain = true })
        or { first_line(comment.body) }
      local name = comment.author and comment.author.name or "author"
      for index, line in ipairs(body) do
        lines[#lines + 1] = ("  %s%s: %s"):format(name, index == 1 and "" or "…", line)
      end
    end
  end
  if #(entry.reports or {}) > 0 then
    lines[#lines + 1] = ("  reports: %d"):format(#entry.reports)
  end
  return lines
end

local function summary_line(entry)
  for _, comment in ipairs(entry.comments or {}) do
    if not comment.deleted and (comment.body or "") ~= "" then
      local name = comment.author and comment.author.name or "comment"
      return ("%s: %s"):format(name, first_line(comment.body))
    end
  end
  return first_line(("%s %s%s"):format(
    entry.type or "issue",
    entry.path or "?",
    entry.start_line and (":" .. entry.start_line) or ""
  ))
end

local function clear(bufnr)
  if vim.api.nvim_buf_is_valid(bufnr) then
    vim.api.nvim_buf_clear_namespace(bufnr, ns(), 0, -1)
  end
  by_buffer[bufnr] = nil
end

function M.clear(bufnr)
  clear(bufnr)
  return contracts.ok(true)
end

function M.clear_all()
  for bufnr in pairs(by_buffer) do
    clear(bufnr)
  end
  return contracts.ok(true)
end

function M.is_rendered(bufnr)
  return by_buffer[bufnr] ~= nil
end

function M.render(bufnr, entries, opts)
  opts = opts or {}
  if not vim.api.nvim_buf_is_valid(bufnr) then
    return contracts.err("invalid_request", "preview requires a valid buffer")
  end
  clear(bufnr)
  if state.mode == "off" then
    return contracts.ok({ rendered = 0, truncated = false, mode = "off" })
  end
  local limit = opts.max_lines or state.max_lines
  local expanded = {}
  for _, id in ipairs(opts.expanded_ids or {}) do
    expanded[id] = true
  end
  local line_count = vim.api.nvim_buf_line_count(bufnr)
  local used = 0
  local rendered = 0
  local ids = {}
  for _, entry in ipairs(entries or {}) do
    if visible(entry) and entry.current.start_line <= line_count then
      local lines = card_lines(entry, expanded[entry.id] == true)
      if used + #lines > limit then
        break
      end
      used = used + #lines
      rendered = rendered + 1
      local row = entry.current.start_line - 1
      if state.mode == "virtual_text" then
        ids[#ids + 1] = vim.api.nvim_buf_set_extmark(bufnr, ns(), row, 0, {
          virt_text = { { " efiew: " .. summary_line(entry), "Comment" } },
          virt_text_pos = "eol",
          hl_group = "Visual",
          priority = 20,
        })
      else
        local virt_lines = {}
        for _, line in ipairs(lines) do
          virt_lines[#virt_lines + 1] = { { line, "Comment" } }
        end
        ids[#ids + 1] = vim.api.nvim_buf_set_extmark(bufnr, ns(), row, 0, {
          virt_lines = virt_lines,
          virt_lines_above = false,
          hl_group = "Visual",
          priority = 20,
        })
      end
    end
  end
  by_buffer[bufnr] = ids
  return contracts.ok({
    rendered = rendered,
    truncated = rendered < #(entries or {}),
    mode = state.mode,
    lines = used,
  })
end

return M
