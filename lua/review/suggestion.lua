-- Structured replacement suggestions and conservative remote Markdown parsing.
-- This module never edits source buffers; it builds immutable payloads for
-- authoring, export, and later guarded application.

local contracts = require("review.contracts")
local snapshot = require("review.snapshot")

local M = {}

local function hash_lines(lines)
  return "sha256:" .. vim.fn.sha256(table.concat(lines, "\n"))
end

function M.capture(opts)
  opts = opts or {}
  if type(opts.path) ~= "string" or opts.path == "" then
    return contracts.err("invalid_request", "suggestion requires a path")
  end
  if opts.side ~= nil and opts.side ~= "content" then
    return contracts.err("unsupported_side", "suggestions are supported only on content-side ranges", {
      side = opts.side,
    })
  end
  local start_line = opts.start_line
  local end_line = opts.end_line or start_line
  local range = contracts.range(start_line, end_line)
  if not range.ok then
    return range
  end
  local source = nil
  if opts.buffer and vim.api.nvim_buf_is_valid(opts.buffer) then
    source = snapshot.read_buffer(opts.buffer, { path = opts.path })
  else
    local root = opts.root
    if type(root) ~= "string" then
      return contracts.err("invalid_request", "suggestion requires root or buffer")
    end
    source = snapshot.read_file(root .. "/" .. opts.path, {
      source = "worktree",
      path = opts.path,
    })
  end
  if not source.ok then
    return source
  end
  local lines = snapshot.lines(source.value.bytes)
  local original = {}
  for line = start_line, end_line do
    if lines[line] == nil then
      return contracts.err("invalid_range", "suggestion range exceeds source length", {
        line = line,
      })
    end
    original[#original + 1] = lines[line]
  end
  if type(opts.replacement_lines) ~= "table" then
    return contracts.err("invalid_request", "suggestion requires replacement_lines")
  end
  for index, line in ipairs(opts.replacement_lines) do
    if type(line) ~= "string" then
      return contracts.err("invalid_request", "replacement_lines must be strings", { index = index })
    end
  end
  return contracts.ok({
    original_snapshot_id = source.value.id,
    start_line = start_line,
    end_line = end_line,
    original_lines = original,
    original_hash = hash_lines(original),
    replacement_lines = vim.deepcopy(opts.replacement_lines),
    availability = opts.buffer and "buffer_only" or "saved",
    path = opts.path,
  })
end

function M.preview(original_lines, replacement_lines)
  local lines = { "-- suggestion preview", "--- original" }
  for _, line in ipairs(original_lines or {}) do
    lines[#lines + 1] = "- " .. line
  end
  lines[#lines + 1] = "+++ replacement"
  for _, line in ipairs(replacement_lines or {}) do
    lines[#lines + 1] = "+ " .. line
  end
  if #(replacement_lines or {}) == 0 then
    lines[#lines + 1] = "+ (delete)"
  end
  return lines
end

function M.open_preview(opts)
  opts = opts or {}
  local bufnr = vim.api.nvim_create_buf(false, true)
  local lines = M.preview(opts.original_lines, opts.replacement_lines)
  vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, lines)
  vim.bo[bufnr].buftype = "nofile"
  vim.bo[bufnr].bufhidden = "wipe"
  vim.bo[bufnr].modifiable = false
  vim.bo[bufnr].readonly = true
  vim.bo[bufnr].filetype = "diff"
  local win = vim.api.nvim_get_current_win()
  if opts.split ~= false then
    vim.cmd("botright split")
    win = vim.api.nvim_get_current_win()
  end
  vim.api.nvim_win_set_buf(win, bufnr)
  vim.keymap.set("n", "q", function()
    if vim.api.nvim_buf_is_valid(bufnr) then
      pcall(vim.api.nvim_buf_delete, bufnr, { force = true })
    end
  end, { buffer = bufnr, desc = "close suggestion preview" })
  return contracts.ok({ bufnr = bufnr, win = win, lines = lines })
end

-- Parse a suggestion fence. Malformed or missing fences preserve raw Markdown
-- and are never executable.
function M.parse_markdown(body)
  body = body or ""
  local lines = vim.split(body, "\n", { plain = true })
  local open_index = nil
  local fence_char = nil
  local fence_length = nil
  local info = nil
  for index, line in ipairs(lines) do
    local fence, language = line:match("^(%`%`%`+)(%w*)$")
    if fence == nil then
      fence, language = line:match("^(~+)(%w*)$")
    end
    if fence and language == "suggestion" then
      open_index = index
      fence_char = fence:sub(1, 1)
      fence_length = #fence
      info = language
      break
    end
  end
  if open_index == nil then
    return {
      matched = false,
      executable = false,
      raw = body,
      reason = "no suggestion fence",
    }
  end
  local close_index = nil
  for index = open_index + 1, #lines do
    local candidate = lines[index]
    local ticks = candidate:match("^(%`+)$") or candidate:match("^(~+)$")
    if ticks and #ticks >= fence_length and ticks:sub(1, 1) == fence_char then
      close_index = index
      break
    end
  end
  if close_index == nil then
    return {
      matched = true,
      executable = false,
      raw = body,
      reason = "unterminated suggestion fence",
    }
  end
  local replacement = {}
  for index = open_index + 1, close_index - 1 do
    replacement[#replacement + 1] = lines[index]
  end
  return {
    matched = true,
    executable = false,
    raw = body,
    reason = "remote original must be verified before execution",
    replacement_lines = replacement,
    fence = info,
  }
end

-- Remote suggestions become executable only with caller-provided original
-- evidence that matches the captured hash.
function M.from_remote(comment, original_bytes)
  local parsed = M.parse_markdown(comment.body or "")
  parsed.comment_id = comment.id
  parsed.path = comment.path
  parsed.range = {
    start_line = comment.start_line or comment.line or comment.original_line,
    end_line = comment.end_line or comment.line or comment.original_line,
  }
  parsed.side = comment.side or "content"
  if not parsed.matched or not parsed.replacement_lines then
    parsed.executable = false
    return parsed
  end
  if type(original_bytes) ~= "string" or not parsed.range.start_line then
    parsed.executable = false
    return parsed
  end
  local lines = snapshot.lines(original_bytes)
  local original = {}
  for index = parsed.range.start_line, parsed.range.end_line do
    original[#original + 1] = lines[index]
  end
  parsed.original_lines = original
  parsed.original_hash = hash_lines(original)
  parsed.executable = parsed.side == "content"
  if not parsed.executable then
    parsed.reason = "only content-side suggestions are executable"
  end
  return parsed
end

function M.encode(replacement_lines)
  if type(replacement_lines) ~= "table" then
    return contracts.err("invalid_request", "replacement_lines must be a table")
  end
  local lines = { "```suggestion" }
  for _, line in ipairs(replacement_lines) do
    if type(line) ~= "string" then
      return contracts.err("invalid_request", "replacement_lines must be strings")
    end
    lines[#lines + 1] = line
  end
  lines[#lines + 1] = "```"
  return table.concat(lines, "\n")
end

return M
