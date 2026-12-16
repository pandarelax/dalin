-- Snacks picker adapter with a vim.ui.select fallback.

local M = {}
local active = {}
local warned_snacks = false

local function author_name(comment)
  if type(comment.author) == "table" then return comment.author.name or "author" end
  if type(comment.author) == "string" and comment.author ~= "" then return comment.author end
  return "author"
end

local function thread_location(thread)
  local anchor = thread.anchor or {}
  local current = anchor.current or {}
  local original = anchor.original or {}
  local path = current.path or original.path or "?"
  if anchor.scope == "file" then return path, nil end
  local line = current.start_line or original.start_line
  if type(line) == "number" then return path, line end
  return path, nil
end

local function comment_preview(thread)
  local parts = {}
  for _, comment in ipairs(thread.comments or {}) do
    parts[#parts + 1] = ("**%s**\n%s"):format(author_name(comment), comment.body or "")
    if comment.suggestion then
      local lines = { "```diff" }
      for _, line in ipairs(comment.suggestion.original_lines or {}) do lines[#lines + 1] = "- " .. line end
      for _, line in ipairs(comment.suggestion.replacement_lines or {}) do lines[#lines + 1] = "+ " .. line end
      lines[#lines + 1] = "```"
      parts[#parts + 1] = table.concat(lines, "\n")
    end
  end
  return table.concat(parts, "\n\n")
end

local function first_line(text)
  for _, line in ipairs(vim.split(text or "", "\n", { plain = true })) do
    if line ~= "" then return line end
  end
  return ""
end

function M.format_thread_item(thread, repo_root)
  local path, line = thread_location(thread)
  local comments = thread.comments or {}
  local first_body = comments[1] and comments[1].body or ""
  local preview = first_line(first_body)
  local label = ("%s:%s [%s] %s"):format(path, tostring(line or 1), thread.type or "issue", preview)
  return {
    id = thread.id,
    text = label,
    file = repo_root .. "/" .. path,
    pos = { line or 1, 0 },
    preview = { text = comment_preview(thread), ft = "markdown" },
    thread = thread,
  }
end

local function format_item(item) return { { item.text or "", "Normal" } } end

local function selected_items(p)
  local selected = (p and type(p.selected) == "function") and p:selected({ fallback = true }) or {}
  if #selected == 0 and p and type(p.current) == "function" then
    local current = p:current()
    if current then selected = { current } end
  end
  return selected
end

local function key_action_entry(lhs, spec, picker_ref)
  local fn = type(spec) == "function" and spec
    or (type(spec) == "table" and (spec.fn or spec.action)) or nil
  if type(fn) ~= "function" then return nil end
  local desc = type(spec) == "table" and spec.desc or nil
  local action = function(p)
    local selected = selected_items(p)
    if p and p.close then pcall(p.close, p) end
    if picker_ref.picker then active[picker_ref.picker] = nil end
    fn(p, selected)
  end
  return setmetatable({ lhs = lhs, desc = desc, action = action },
    { __call = function(self, ...) return self.action(...) end })
end

function M.select(items, opts, on_select)
  opts = opts or {}
  items = items or {}
  if opts.picker == "snacks" then
    local ok, snacks = pcall(require, "snacks")
    if ok and type(snacks) == "table" and snacks.picker and type(snacks.picker.pick) == "function" then
      local picker
      local picker_ref = {}
      local config = {
        title = opts.title or "Review threads",
        items = items,
        format = format_item,
        confirm = function(p, item)
          if p and p.close then pcall(p.close, p) end
          if picker then active[picker] = nil end
          if item then on_select(item) end
        end,
        on_close = function()
          if picker then active[picker] = nil end
        end,
      }
      if opts.actions then config.actions = opts.actions end
      if opts.win then config.win = opts.win end
      if opts.key_actions then
        config.win = config.win or {}
        config.win.input = config.win.input or {}
        config.win.input.keys = config.win.input.keys or {}
        for lhs, spec in pairs(opts.key_actions) do
          local entry = key_action_entry(lhs, spec, picker_ref)
          if entry then config.win.input.keys[lhs] = entry end
        end
      end
      picker = snacks.picker.pick(config)
      picker_ref.picker = picker
      if picker then active[picker] = true end
      return picker
    end
    if not warned_snacks then
      warned_snacks = true
      vim.notify("efiew: snacks.nvim not available; falling back to vim.ui.select", vim.log.levels.WARN)
    end
  end
  vim.ui.select(items, {
    prompt = opts.prompt or opts.title or "Review threads",
    format_item = function(item) return item.text or item.id or tostring(item) end,
  }, function(item)
    if item then on_select(item) end
  end)
  return nil
end

function M.pick_many(items, opts, on_select)
  opts = opts or {}
  items = items or {}
  if opts.picker == "snacks" then
    local ok, snacks = pcall(require, "snacks")
    if ok and type(snacks) == "table" and snacks.picker and type(snacks.picker.pick) == "function" then
      local picker
      picker = snacks.picker.pick({
        title = opts.title or "Select threads (<Tab> mark, <CR> confirm)",
        items = items,
        format = format_item,
        confirm = function(p, item)
          local selected = (p and type(p.selected) == "function") and p:selected({ fallback = true }) or {}
          if #selected == 0 and item then selected = { item } end
          if p and p.close then pcall(p.close, p) end
          if picker then active[picker] = nil end
          if #selected > 0 then on_select(selected) end
        end,
        on_close = function()
          if picker then active[picker] = nil end
        end,
      })
      if picker then active[picker] = true end
      return picker
    end
  end
  local ui_buffer = require("review.ui.buffer")
  local bufnr, win = ui_buffer.open_split({ name = "efiew://select", filetype = "markdown" })
  local marked = {}
  local function row() return vim.api.nvim_win_get_cursor(win)[1] end
  local function close() ui_buffer.close(bufnr) end
  local function render()
    local lines = {}
    for index, item in ipairs(items) do
      lines[index] = (marked[index] and "[x] " or "[ ] ") .. (item.text or item.id or tostring(item))
    end
    lines[#items + 1] = "<Space> toggle · a all · n none · <CR> confirm · q cancel"
    ui_buffer.set_lines(bufnr, lines)
  end
  local function map(lhs, fn, desc) ui_buffer.map(bufnr, "n", lhs, fn, desc) end
  vim.b[bufnr].efiew_select = true
  render()
  vim.bo[bufnr].modifiable, vim.bo[bufnr].readonly = false, true
  pcall(vim.api.nvim_win_set_cursor, win, { 1, 0 })
  map("<Space>", function()
    local current = row()
    if items[current] then marked[current] = not marked[current] render() end
  end, "efiew toggle selection")
  map("a", function() for index in ipairs(items) do marked[index] = true end render() end, "efiew select all")
  map("n", function() marked = {} render() end, "efiew select none")
  map("<CR>", function()
    local selected = {}
    for index, item in ipairs(items) do
      if marked[index] then selected[#selected + 1] = item end
    end
    if #selected == 0 and items[row()] then selected[1] = items[row()] end
    close()
    if #selected > 0 then on_select(selected) end
  end, "efiew confirm selection")
  map("q", close, "efiew cancel selection")
  return bufnr
end

function M.close_all()
  for picker in pairs(active) do
    pcall(function() picker:close() end)
  end
  active = {}
end

return M
