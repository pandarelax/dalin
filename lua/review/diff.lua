-- Pure comparison metadata and patch parsing.
--
-- This module turns machine-readable Git output and already-read working-tree
-- bytes into the comparison/file/hunk/row descriptors consumed by later
-- tickets. It never runs Git and never mutates the repository or editor.

local contracts = require("review.contracts")

local M = {}

local STATUS_NAMES = {
  A = "added",
  D = "deleted",
  M = "modified",
  R = "renamed",
  C = "copied",
  T = "type_changed",
}

local function trim(value)
  return vim.trim(value or "")
end

local function is_zero_oid(oid)
  return oid == nil or oid:match("^0+$") ~= nil
end

local function git_version(oid)
  if is_zero_oid(oid) then
    return nil
  end
  return "git:" .. oid
end

local function sha256_version(bytes)
  if bytes == nil then
    return nil
  end
  return "sha256:" .. vim.fn.sha256(bytes)
end

local function short_hash(value)
  return vim.fn.sha256(value):sub(1, 16)
end

local function read_file_bytes(path)
  local fd = vim.uv.fs_open(path, "r", 438)
  if not fd then
    return nil
  end
  local stat = vim.uv.fs_fstat(fd)
  local data = nil
  if stat and stat.size and stat.size > 0 then
    data = vim.uv.fs_read(fd, stat.size, 0)
  else
    data = ""
  end
  vim.uv.fs_close(fd)
  return data
end

local function is_binary_bytes(bytes)
  if bytes == nil then
    return false
  end
  return bytes:sub(1, 8000):find("\0", 1, true) ~= nil
end

local function executable_mode(stat)
  local bit = require("bit")
  if stat and stat.mode and bit.band(stat.mode, 64) ~= 0 then
    return "100755"
  end
  return "100644"
end

local function path_is_within(root, path)
  root = vim.fs.normalize(root)
  path = vim.fs.normalize(path)
  return path == root or path:sub(1, #root + 1) == root .. "/"
end

function M.is_unsafe_symlink(root, relative_path, target)
  if type(target) ~= "string" or target == "" then
    return true
  end
  if target:sub(1, 1) == "/" or target:match("^%a:[/\\]") then
    return true
  end
  local directory = vim.fn.fnamemodify(root .. "/" .. relative_path, ":h")
  return not path_is_within(root, directory .. "/" .. target)
end

function M.split_nul(value)
  local output = {}
  if type(value) ~= "string" or value == "" then
    return output
  end
  local start = 1
  while true do
    local position = value:find("\0", start, true)
    if not position then
      break
    end
    output[#output + 1] = value:sub(start, position - 1)
    start = position + 1
  end
  if start <= #value then
    output[#output + 1] = value:sub(start)
  end
  return output
end

-- Parse `git diff --raw -z --no-abbrev` output. Paths arrive NUL-delimited and
-- unquoted, so spaces, Unicode, and newlines survive unchanged.
function M.parse_raw(stdout, opts)
  opts = opts or {}
  local tokens = M.split_nul(stdout)
  if opts.max_files ~= nil and #tokens > opts.max_files * 16 then
    return contracts.err("limit_exceeded", "diff file list exceeds the configured limit", {
      kind = "files",
      limit = opts.max_files,
    })
  end
  local entries = {}
  local index = 1

  while index <= #tokens do
    local header = tokens[index]
    if header == "" then
      index = index + 1
    else
      local old_mode, new_mode, old_oid, new_oid, status =
        header:match("^:(%d+) (%d+) ([0-9a-fA-F]+) ([0-9a-fA-F]+) ([A-Z][0-9]*)$")
      if not old_mode then
        return contracts.err("git_parse_failed", "unexpected git diff --raw header", {
          header = header,
        })
      end

      local path_old = tokens[index + 1]
      if path_old == nil then
        return contracts.err("git_parse_failed", "git diff --raw metadata ended mid-record", {
          header = header,
        })
      end

      local path_new = path_old
      local consumed = 2
      local code = status:sub(1, 1)
      if code == "R" or code == "C" then
        path_new = tokens[index + 2]
        consumed = 3
        if path_new == nil then
          return contracts.err("git_parse_failed", "git diff --raw rename metadata ended mid-record", {
            header = header,
          })
        end
      end

      entries[#entries + 1] = {
        path_old = path_old,
        path_new = path_new,
        status_code = code,
        status = status,
        old_mode = old_mode,
        new_mode = new_mode,
        old_oid = old_oid,
        new_oid = new_oid,
      }
      index = index + consumed
    end
  end

  return contracts.ok(entries)
end

local function count_or_one(value)
  if value == nil or value == "" then
    return 1
  end
  return tonumber(value)
end

-- Parse `git diff --patch` into per-file sections and hunk rows. Pathname
-- discovery stays in parse_raw; this function only needs hunk coordinates and
-- line text.
function M.parse_patch(stdout, opts)
  opts = opts or {}
  local lines = vim.split(stdout or "", "\n", { plain = true })
  if opts.max_lines ~= nil and #lines > opts.max_lines then
    return contracts.err("limit_exceeded", "diff patch exceeds the configured line limit", {
      kind = "render_lines",
      limit = opts.max_lines,
      actual = #lines,
    })
  end
  if #lines > 0 and lines[#lines] == "" then
    table.remove(lines)
  end

  local sections = {}
  local section = nil
  local hunk = nil
  local old_line = 0
  local new_line = 0

  local function finish_hunk()
    if hunk and section then
      section.hunks[#section.hunks + 1] = hunk
    end
    hunk = nil
  end

  local function finish_section()
    finish_hunk()
    if section then
      sections[#sections + 1] = section
    end
    section = nil
  end

  for _, line in ipairs(lines) do
    if line:sub(1, 11) == "diff --git " then
      finish_section()
      section = { hunks = {}, binary = false }
    elseif section then
      if line == "GIT binary patch" or line:match("^Binary files .* differ$") then
        section.binary = true
      elseif line:match("^old mode %d+$") then
        section.old_mode = line:match("(%d+)$")
      elseif line:match("^new mode %d+$") then
        section.new_mode = line:match("(%d+)$")
      elseif line:match("^deleted file mode %d+$") then
        section.old_mode = line:match("(%d+)$")
        section.deleted = true
      elseif line:match("^new file mode %d+$") then
        section.new_mode = line:match("(%d+)$")
        section.added = true
      elseif line:sub(1, 2) == "@@" then
        finish_hunk()
        local old_start, old_count, new_start, new_count, heading =
          line:match("^@@ %-(%d+),?(%d*) %+(%d+),?(%d*) @@(.*)$")
        if not old_start then
          return contracts.err("git_parse_failed", "unexpected hunk header", { line = line })
        end
        hunk = {
          old_start = tonumber(old_start),
          old_count = count_or_one(old_count),
          new_start = tonumber(new_start),
          new_count = count_or_one(new_count),
          heading = trim(heading),
          rows = {},
        }
        old_line = hunk.old_start
        new_line = hunk.new_start
      elseif hunk then
        local marker = line:sub(1, 1)
        local text = line:sub(2)
        if marker == " " then
          hunk.rows[#hunk.rows + 1] = {
            kind = "context",
            text = text,
            old_line = old_line,
            new_line = new_line,
          }
          old_line = old_line + 1
          new_line = new_line + 1
        elseif marker == "+" then
          hunk.rows[#hunk.rows + 1] = {
            kind = "addition",
            text = text,
            old_line = nil,
            new_line = new_line,
          }
          new_line = new_line + 1
        elseif marker == "-" then
          hunk.rows[#hunk.rows + 1] = {
            kind = "deletion",
            text = text,
            old_line = old_line,
            new_line = nil,
          }
          old_line = old_line + 1
        elseif marker ~= "\\" then
          return contracts.err("git_parse_failed", "unexpected patch line", { line = line })
        end
      end
    end
  end

  finish_section()
  return contracts.ok(sections)
end

local function build_hunks(path_old, path_new, section, old_version, new_version)
  local hunks = {}
  for _, raw_hunk in ipairs(section and section.hunks or {}) do
    local id = "h_" .. short_hash(table.concat({
      path_old or "",
      path_new or "",
      tostring(raw_hunk.old_start),
      tostring(raw_hunk.old_count),
      tostring(raw_hunk.new_start),
      tostring(raw_hunk.new_count),
    }, "\0"))

    local rows = {}
    for _, raw_row in ipairs(raw_hunk.rows) do
      rows[#rows + 1] = {
        kind = raw_row.kind,
        text = raw_row.text,
        path_old = path_old,
        path_new = path_new,
        old_line = raw_row.old_line,
        new_line = raw_row.new_line,
        old_version = old_version,
        new_version = new_version,
        hunk_id = id,
      }
    end

    hunks[#hunks + 1] = {
      id = id,
      old_start = raw_hunk.old_start,
      old_count = raw_hunk.old_count,
      new_start = raw_hunk.new_start,
      new_count = raw_hunk.new_count,
      heading = raw_hunk.heading,
      rows = rows,
    }
  end
  return hunks
end

local function new_side_text(hunks)
  local lines = {}
  for _, hunk in ipairs(hunks) do
    for _, row in ipairs(hunk.rows) do
      if row.new_line then
        lines[row.new_line] = row.text
      end
    end
  end
  if #lines == 0 then
    return nil
  end
  local output = {}
  for index = 1, #lines do
    output[index] = lines[index] or ""
  end
  return table.concat(output, "\n")
end

local function build_entry(meta, section, unmerged, opts)
  local code = meta.status_code
  local status = STATUS_NAMES[code] or "modified"
  local conflicted = unmerged[meta.path_new] or unmerged[meta.path_old] or false
  if conflicted then
    status = "conflicted"
  end

  local path_old = meta.path_old
  local path_new = meta.path_new
  if status == "added" then
    path_old = nil
  elseif status == "deleted" then
    path_new = nil
  end

  local kind = "text"
  local old_mode = meta.old_mode ~= "000000" and meta.old_mode or nil
  local new_mode = meta.new_mode ~= "000000" and meta.new_mode or nil
  if old_mode == "160000" or new_mode == "160000" then
    kind = "submodule"
  elseif section and section.binary then
    kind = "binary"
  elseif new_mode == "120000" or (new_mode == nil and old_mode == "120000") then
    kind = "symlink"
  end

  local old_version = git_version(meta.old_oid)
  local new_version = git_version(meta.new_oid)
  local unreadable = false

  if opts.content_source == "worktree" and status ~= "deleted" then
    local target = path_new or path_old
    local full_path = target and (opts.root .. "/" .. target) or nil
    local stat = full_path and vim.uv.fs_lstat(full_path) or nil
    if not stat then
      unreadable = true
    elseif stat.type == "link" then
      local link_target = vim.uv.fs_readlink(full_path)
      if link_target == nil then
        unreadable = true
      else
        new_version = sha256_version(link_target)
      end
    else
      local bytes = read_file_bytes(full_path)
      if bytes == nil then
        unreadable = true
      else
        new_version = sha256_version(bytes)
      end
    end
  end

  local hunks = build_hunks(path_old, path_new, section, old_version, new_version)

  local unsupported = nil
  if status == "conflicted" then
    unsupported = "conflict"
  elseif kind == "binary" then
    unsupported = "binary"
  elseif kind == "submodule" then
    unsupported = "submodule"
  elseif unreadable then
    unsupported = "unreadable"
  elseif kind == "symlink" then
    local target = new_side_text(hunks)
    if target and path_new and M.is_unsafe_symlink(opts.root, path_new, target) then
      unsupported = "unsafe_symlink"
    end
  end

  if unsupported then
    hunks = {}
  end

  local mode_only = not unsupported
    and #hunks == 0
    and old_mode ~= nil
    and new_mode ~= nil
    and old_mode ~= new_mode
    and kind == "text"

  local entry = {
    id = "f_" .. short_hash(table.concat({
      path_old or "",
      path_new or "",
      status,
      old_version or "",
      new_version or "",
    }, "\0")),
    status = status,
    kind = kind,
    path_old = path_old,
    path_new = path_new,
    display_path = path_new or path_old,
    old_mode = old_mode,
    new_mode = new_mode,
    old_version = old_version,
    new_version = new_version,
    mode_only = mode_only,
    unsupported = unsupported,
    hunks = hunks,
  }

  return entry
end

local function untracked_hunk(path, lines)
  local id = "h_" .. short_hash(table.concat({ path, "untracked", tostring(#lines) }, "\0"))
  local rows = {}
  for index, text in ipairs(lines) do
    rows[#rows + 1] = {
      kind = "addition",
      text = text,
      path_old = nil,
      path_new = path,
      old_line = nil,
      new_line = index,
      old_version = nil,
      new_version = nil,
      hunk_id = id,
    }
  end
  return {
    id = id,
    old_start = 0,
    old_count = 0,
    new_start = 1,
    new_count = #lines,
    heading = "",
    rows = rows,
  }
end

local function build_untracked(path, opts)
  local full_path = opts.root .. "/" .. path
  local stat = vim.uv.fs_lstat(full_path)
  local entry = {
    id = "f_" .. short_hash(path .. "\0untracked"),
    status = "untracked",
    kind = "text",
    path_old = nil,
    path_new = path,
    display_path = path,
    old_mode = nil,
    new_mode = nil,
    old_version = nil,
    new_version = nil,
    mode_only = false,
    unsupported = nil,
    hunks = {},
  }

  if not stat then
    entry.unsupported = "unreadable"
    return entry
  end

  if stat.type == "link" then
    local target = vim.uv.fs_readlink(full_path)
    entry.kind = "symlink"
    entry.new_mode = "120000"
    entry.new_version = sha256_version(target)
    if M.is_unsafe_symlink(opts.root, path, target) then
      entry.unsupported = "unsafe_symlink"
    else
      local hunk = untracked_hunk(path, { target })
      hunk.rows[1].new_version = entry.new_version
      entry.hunks = { hunk }
    end
    return entry
  end

  if stat.type ~= "file" then
    entry.kind = "special"
    entry.unsupported = "unsupported_type"
    return entry
  end

  local bytes = read_file_bytes(full_path)
  entry.new_mode = executable_mode(stat)
  entry.new_version = sha256_version(bytes)

  if is_binary_bytes(bytes) then
    entry.kind = "binary"
    entry.unsupported = "binary"
    return entry
  end

  local lines_ok, lines = pcall(vim.fn.readfile, full_path)
  if not lines_ok then
    entry.unsupported = "unreadable"
    return entry
  end
  if #lines > 0 then
    local hunk = untracked_hunk(path, lines)
    for _, row in ipairs(hunk.rows) do
      row.new_version = entry.new_version
    end
    entry.hunks = { hunk }
  end
  return entry
end

-- Assemble a comparison result from raw metadata, patch text, unmerged paths,
-- and untracked paths. `opts.root` must be the absolute worktree root.
function M.build_comparison(opts)
  local raw = M.parse_raw(opts.raw, { max_files = opts.max_files })
  if not raw.ok then
    return raw
  end
  local patch = M.parse_patch(opts.patch, { max_lines = opts.max_lines })
  if not patch.ok then
    return patch
  end

  if #raw.value ~= #patch.value then
    return contracts.err("git_parse_failed", "git diff --raw and --patch returned different file counts", {
      raw_count = #raw.value,
      patch_count = #patch.value,
    })
  end

  local unmerged = {}
  for _, path in ipairs(M.split_nul(opts.unmerged or "")) do
    local parsed = path:match("^%d+ %x+ %d+\t(.+)$")
    if parsed then
      unmerged[parsed] = true
    end
  end

  local files = {}
  for index, meta in ipairs(raw.value) do
    files[#files + 1] = build_entry(meta, patch.value[index], unmerged, opts)
  end

  if opts.content_source == "worktree" then
    for _, path in ipairs(M.split_nul(opts.untracked or "")) do
      if path ~= "" then
        files[#files + 1] = build_untracked(path, opts)
      end
    end
  end

  table.sort(files, function(left, right)
    local left_path = left.display_path or ""
    local right_path = right.display_path or ""
    if left_path == right_path then
      return (left.path_old or "") < (right.path_old or "")
    end
    return left_path < right_path
  end)

  local summary = {
    files = #files,
    hunks = 0,
    additions = 0,
    deletions = 0,
    unsupported = 0,
  }
  for _, entry in ipairs(files) do
    if entry.unsupported then
      summary.unsupported = summary.unsupported + 1
    end
    for _, hunk in ipairs(entry.hunks) do
      summary.hunks = summary.hunks + 1
      for _, row in ipairs(hunk.rows) do
        if row.kind == "addition" then
          summary.additions = summary.additions + 1
        elseif row.kind == "deletion" then
          summary.deletions = summary.deletions + 1
        end
      end
    end
  end

  return contracts.ok({
    repository = opts.repository,
    comparison = {
      content_source = opts.content_source,
      base_ref = opts.base_ref,
      base_oid = opts.base_oid,
      head_oid = opts.head_oid,
      policy = opts.policy,
    },
    files = files,
    summary = summary,
  })
end

return M
