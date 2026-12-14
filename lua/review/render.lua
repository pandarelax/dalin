-- Unified extmark/sign/virtual-text rendering for review threads.

local M = {}

local state = {
  mode = "virtual_lines",
  signs = true,
  show_resolved = false,
  max_lines = 20000,
}

local ns = nil
local function namespace()
  if not ns then ns = vim.api.nvim_create_namespace("efiew_review") end
  return ns
end

function M.configure(opts)
  opts = opts or {}
  if opts.mode ~= nil then state.mode = opts.mode end
  if opts.preview ~= nil then state.mode = opts.preview end
  if opts.signs ~= nil then state.signs = opts.signs end
  if opts.show_resolved ~= nil then state.show_resolved = opts.show_resolved end
  if opts.max_lines ~= nil then state.max_lines = opts.max_lines end
end

function M.state()
  return {
    mode = state.mode,
    signs = state.signs,
    show_resolved = state.show_resolved,
    max_lines = state.max_lines,
  }
end

local PREVIEW_CYCLE = { virtual_lines = "virtual_text", virtual_text = "off", off = "virtual_lines" }

function M.toggle(name, value)
  if name == "preview" then
    if value ~= nil then
      if PREVIEW_CYCLE[value] == nil then return nil, "unknown preview mode: " .. tostring(value) end
      state.mode = value
    else
      state.mode = PREVIEW_CYCLE[state.mode] or "virtual_lines"
    end
  elseif name == "signs" then
    state.signs = type(value) == "boolean" and value or not state.signs
  elseif name == "resolved" then
    state.show_resolved = type(value) == "boolean" and value or not state.show_resolved
  else
    return nil, "unknown toggle: " .. tostring(name)
  end
  return M.state(), nil
end

local function author_name(comment)
  if type(comment.author) == "table" then return comment.author.name or "author" end
  if type(comment.author) == "string" and comment.author ~= "" then return comment.author end
  return "author"
end

local function thread_path(thread)
  local anchor = thread.anchor or {}
  local current = anchor.current or {}
  local original = anchor.original or {}
  return current.path or original.path or ""
end

local function visible(thread, line_count)
  if thread.deleted_at then return false end
  if not state.show_resolved and (thread.resolution or "open") == "resolved" then return false end
  local anchor = thread.anchor or {}
  local current = anchor.current or {}
  if current.state ~= "exact" and current.state ~= "mapped" then return false end
  local start_line, end_line = current.start_line, current.end_line or current.start_line
  if type(start_line) ~= "number" or type(end_line) ~= "number" then
    return anchor.scope == "file"
  end
  return start_line >= 1 and end_line <= line_count and start_line <= end_line
end

local function comment_lines(thread)
  local lines = {}
  for _, comment in ipairs(thread.comments or {}) do
    local author = author_name(comment)
    local body_lines = vim.split(comment.body or "", "\n", { plain = true })
    local first = true
    for _, line in ipairs(body_lines) do
      if line ~= "" or first then
        lines[#lines + 1] = first and (author .. ": " .. line) or ("  " .. line)
        first = false
      end
    end
  end
  return lines
end

local function first_comment_line(thread)
  for _, comment in ipairs(thread.comments or {}) do
    for _, line in ipairs(vim.split(comment.body or "", "\n", { plain = true })) do
      if line ~= "" then return author_name(comment) .. ": " .. line end
    end
  end
  return nil
end

function M.clear_buffer(bufnr)
  if not ns or type(bufnr) ~= "number" or not vim.api.nvim_buf_is_valid(bufnr) then return end
  vim.api.nvim_buf_clear_namespace(bufnr, ns, 0, -1)
end

function M.render_buffer(bufnr, threads)
  if type(bufnr) ~= "number" or not vim.api.nvim_buf_is_valid(bufnr) then return end
  local line_count = vim.api.nvim_buf_line_count(bufnr)
  local ns_id = namespace()
  vim.api.nvim_buf_clear_namespace(bufnr, ns_id, 0, -1)
  if line_count > state.max_lines then return end

  for _, thread in ipairs(threads or {}) do
    if visible(thread, line_count) then
      local anchor = thread.anchor or {}
      local current = anchor.current or {}
      local start_line = current.start_line
      local end_line = current.end_line or start_line
      local resolved = (thread.resolution or "open") == "resolved"

      if anchor.scope == "file" or type(start_line) ~= "number" then
        local virt = comment_lines(thread)
        if state.mode == "virtual_lines" and #virt > 0 then
          local virt_lines = {}
          for _, text in ipairs(virt) do virt_lines[#virt_lines + 1] = { { text, "Comment" } } end
          vim.api.nvim_buf_set_extmark(bufnr, ns_id, 0, 0, { virt_lines = virt_lines })
        elseif state.mode == "virtual_text" then
          local text = first_comment_line(thread)
          if text then
            vim.api.nvim_buf_set_extmark(bufnr, ns_id, 0, 0, {
              virt_text = { { text, "Comment" } }, virt_text_pos = "eol",
            })
          end
        end
      else
        if state.signs then
          local opts = {
            end_row = end_line,
            end_col = 0,
            hl_group = "Visual",
            priority = 100,
            sign_text = resolved and "✓" or "!",
            sign_hl_group = resolved and "DiagnosticOk" or "DiagnosticWarn",
          }
          vim.api.nvim_buf_set_extmark(bufnr, ns_id, start_line - 1, 0, opts)
        end
        if state.mode == "virtual_lines" then
          local virt = comment_lines(thread)
          if #virt > 0 then
            local virt_lines = {}
            for _, text in ipairs(virt) do virt_lines[#virt_lines + 1] = { { text, "Comment" } } end
            vim.api.nvim_buf_set_extmark(bufnr, ns_id, end_line - 1, 0, { virt_lines = virt_lines })
          end
        elseif state.mode == "virtual_text" then
          local text = first_comment_line(thread)
          if text then
            vim.api.nvim_buf_set_extmark(bufnr, ns_id, end_line - 1, 0, {
              virt_text = { { text, "Comment" } }, virt_text_pos = "eol",
            })
          end
        end
      end
    end
  end
end

function M.clear_all()
  if not ns then return end
  for _, bufnr in ipairs(vim.api.nvim_list_bufs()) do
    M.clear_buffer(bufnr)
  end
end

return M
