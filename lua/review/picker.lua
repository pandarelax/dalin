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

function M.select(items, opts, on_select)
  opts = opts or {}
  items = items or {}
  if opts.picker == "snacks" then
    local ok, snacks = pcall(require, "snacks")
    if ok and type(snacks) == "table" and snacks.picker and type(snacks.picker.pick) == "function" then
      local picker
      picker = snacks.picker.pick({
        title = opts.title or "Review threads",
        items = items,
        format = function(item)
          return { { item.text or "", "Normal" } }
        end,
        confirm = function(p, item)
          if p and p.close then pcall(p.close, p) end
          if picker then active[picker] = nil end
          if item then on_select(item) end
        end,
        on_close = function()
          if picker then active[picker] = nil end
        end,
      })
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

function M.close_all()
  for picker in pairs(active) do
    pcall(function() picker:close() end)
  end
  active = {}
end

return M
