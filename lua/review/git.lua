-- Lean Git adapter: repository discovery, diffs, remotes, and read-only fetches.
local store = require("review.store")
local M = {}
local EMPTY_TREE = "4b825dc642cb6eb9a060e54bf8d69288fbee4904"
local BASE = { "git", "-c", "core.quotepath=false" }
local function trim(s) return ((s or ""):gsub("^%s+", ""):gsub("%s+$", "")) end
local function command(args) return vim.list_extend(vim.deepcopy(BASE), args) end
local function sysopts(opts)
  return { cwd = opts.cwd, text = opts.text ~= false, env = opts.env, timeout = opts.timeout }
end
local function normalize(result, err)
  local out = { stdout = result and result.stdout or "", stderr = result and result.stderr or "", code = result and result.code or -1 }
  if out.code ~= 0 and not err then err = trim(out.stderr) ~= "" and trim(out.stderr) or ("git exited with code " .. tostring(out.code)) end
  return out, err
end
function M.exec(args, opts, callback)
  local done = false
  local proc = vim.system(command(args), sysopts(opts or {}), function(result)
    local out, err = normalize(result)
    vim.schedule(function() if not done then done = true; callback(out, err) end end)
  end)
  return { cancel = function() if proc and proc.kill then pcall(function() proc:kill(9) end) end end }
end
function M.exec_sync(args, opts)
  local ok, result = pcall(vim.system, command(args), sysopts(opts or {}))
  if not ok then return nil, tostring(result) end
  return normalize(result:wait())
end
local function canonical(path)
  if not path or path == "" then return path end
  local r = vim.uv.fs_realpath(path) or vim.fn.fnamemodify(path, ":p")
  return #r > 1 and r:gsub("/+$", "") or r
end
local function discover_info(cwd, root, git_dir, common_raw, branch_res, head_res)
  if not root or root == "" then return nil, "not inside a git repository" end
  local abs_root, abs_git = canonical(root), canonical(git_dir)
  local common = common_raw
  if common ~= "" and common:sub(1, 1) ~= "/" then common = canonical((cwd or vim.fn.getcwd()) .. "/" .. common)
  else common = canonical(common) end
  local function first(res)
    local v = res and res.code == 0 and trim(res.stdout) or ""
    return v ~= "" and v or nil
  end
  local branch, head = first(branch_res), first(head_res)
  return { root = abs_root, git_dir = abs_git, common_dir = common,
    checkout_id = vim.fn.sha256(abs_git):sub(1, 16), branch = branch,
    detached = branch == nil, head_oid = head, unborn = head == nil }, nil
end
function M.discover_sync(cwd)
  cwd = cwd or vim.fn.getcwd()
  local o = { cwd = cwd }
  local root_res, root_err = M.exec_sync({ "rev-parse", "--show-toplevel" }, o)
  if not root_res or root_res.code ~= 0 then return nil, root_err or "not a git repository" end
  local git_res = M.exec_sync({ "rev-parse", "--absolute-git-dir" }, o)
  if not git_res or git_res.code ~= 0 then return nil, "could not locate git dir" end
  local common_res = M.exec_sync({ "rev-parse", "--git-common-dir" }, o)
  if not common_res or common_res.code ~= 0 then return nil, "could not locate common dir" end
  local branch_res = M.exec_sync({ "symbolic-ref", "--short", "HEAD" }, o) or { code = 1, stdout = "" }
  local head_res = M.exec_sync({ "rev-parse", "--verify", "HEAD" }, o) or { code = 1, stdout = "" }
  return discover_info(cwd, trim(root_res.stdout), trim(git_res.stdout), trim(common_res.stdout), branch_res, head_res)
end
function M.discover(cwd, callback)
  cwd = cwd or vim.fn.getcwd()
  local out, remaining, failed = {}, 5, nil
  local function done(key, res, err, optional)
    if res then out[key] = res end
    if not optional and (err or not res or res.code ~= 0) and not failed then failed = err or "git command failed" end
    remaining = remaining - 1
    if remaining > 0 then return end
    if failed then return callback(nil, failed) end
    local branch, head = out.branch or { code = 1, stdout = "" }, out.head or { code = 1, stdout = "" }
    callback(discover_info(cwd, trim(out.root.stdout), trim(out.git.stdout), trim(out.common.stdout), branch, head))
  end
  local o = { cwd = cwd }
  local specs = {
    { "root", { "rev-parse", "--show-toplevel" }, false },
    { "git", { "rev-parse", "--absolute-git-dir" }, false },
    { "common", { "rev-parse", "--git-common-dir" }, false },
    { "branch", { "symbolic-ref", "--short", "HEAD" }, true },
    { "head", { "rev-parse", "--verify", "HEAD" }, true },
  }
  for _, spec in ipairs(specs) do
    M.exec(spec[2], o, function(res, err) done(spec[1], res, err, spec[3]) end)
  end
end
local function parse_url(url)
  local host, rest = url:match("^[^/@:]+@([^:/]+):(.+)$")
  if not host then
    local scheme, after = url:match("^(%a[%w+.-]*)://(.+)$")
    if scheme then
      local authority, path = after:match("^([^/]+)/?(.*)$")
      host, rest = authority:gsub("^[^@]*@", ""):gsub(":%d+$", ""), path
    end
  end
  if not host or not rest then return nil end
  local path = rest:gsub("^/+", ""):gsub("%.git$", "")
  local owner, repo = path:match("^([^/]+)/([^/]+)")
  if not owner or not repo then return nil end
  return host:lower(), owner, repo
end
function M.remotes(cwd, callback)
  M.exec({ "remote", "-v" }, { cwd = cwd or vim.fn.getcwd() }, function(res, err)
    if err then return callback(nil, err) end
    local remotes = {}
    for line in (res.stdout or ""):gmatch("[^\r\n]+") do
      local name, url, kind = line:match("^(%S+)%s+(%S+)%s+%((%a+)%)")
      if name and url and kind == "fetch" then
        local hostname, owner, repo = parse_url(url)
        remotes[name] = { name = name, url = url, hostname = hostname, owner = owner, repo = repo }
      end
    end
    callback(remotes, nil)
  end)
end
function M.fetch_ref(root, remote_url, sha, local_ref, callback)
  M.exec({ "fetch", "--no-tags", "--no-write-fetch-head", remote_url, "+" .. sha .. ":" .. local_ref }, { cwd = root }, function(_, err)
    if err then return callback(nil, err) end
    M.exec({ "rev-parse", local_ref }, { cwd = root }, function(rev, rev_err)
      if rev_err then return callback(nil, rev_err) end
      if trim(rev.stdout) ~= sha then return callback(nil, "fetched ref does not match requested commit") end
      callback(true, nil)
    end)
  end)
end
function M.show_file(root, ref, rel_path)
  local ok, result = pcall(vim.system, command({ "show", ref .. ":" .. rel_path }), { cwd = root, text = false })
  if not ok then return nil, tostring(result) end
  local res = result:wait()
  if res.code ~= 0 then return nil, trim(res.stderr) ~= "" and trim(res.stderr) or "git show failed" end
  return res.stdout or "", nil
end
local function parse_raw(raw)
  local files, tokens = {}, {}
  for part in (raw or ""):gmatch("([^%z]+)") do tokens[#tokens + 1] = part end
  local i = 1
  while i <= #tokens do
    local header = tokens[i]
    i = i + 1
    if header:sub(1, 1) == ":" then
      local fields = vim.split(header:sub(2), " ", { plain = true, trimempty = true })
      local code = (fields[5] or "M"):sub(1, 1)
      local path_old, path_new
      if code == "R" or code == "C" then path_old, path_new, i = tokens[i], tokens[i + 1], i + 2
      else
        local path = tokens[i]
        i = i + 1
        if code == "A" then path_new = path elseif code == "D" then path_old = path else path_old, path_new = path, path end
      end
      local status = code == "A" and "added" or code == "D" and "deleted" or (code == "R" or code == "C") and "renamed" or "modified"
      files[#files + 1] = { path = path_new or path_old, path_old = path_old, path_new = path_new, status = status, binary = false, hunks = {} }
    end
  end
  return files
end
local function strip_path(value)
  if value == "/dev/null" or value == nil then return nil end
  value = value:gsub("\t$", "")
  if value:sub(1, 2) == "a/" or value:sub(1, 2) == "b/" then return value:sub(3) end
  return value
end
local function parse_hunk_header(line)
  local os, oc, ns, nc = line:match("^@@ %-(%d+),?(%d*) %+(%d+),?(%d*) @@")
  if not os then return nil end
  return { header = line, old_start = tonumber(os), old_count = oc ~= "" and tonumber(oc) or 1, new_start = tonumber(ns), new_count = nc ~= "" and tonumber(nc) or 1, rows = {} }
end
local function add_row(hunk, kind, text, old_line, new_line)
  hunk.rows[#hunk.rows + 1] = { kind = kind, text = text, old_line = old_line, new_line = new_line }
end
local function parse_unified(text)
  local sections, current, hunk = {}, nil, nil
  local old_line, new_line = 0, 0
  for line in ((text or "") .. "\n"):gmatch("(.-)\n") do
    if line:sub(1, 11) == "diff --git " then
      local old_p, new_p = line:match("^diff %-%-git a/(.+) b/(.+)$")
      current = { old_path = old_p, new_path = new_p, binary = false, hunks = {} }
      sections[#sections + 1] = current
      hunk = nil
    elseif current then
      if line:sub(1, 4) == "--- " then current.old_path = strip_path(line:sub(5))
      elseif line:sub(1, 4) == "+++ " then current.new_path = strip_path(line:sub(5))
      elseif line:sub(1, 12) == "rename from " then current.old_path = line:sub(13)
      elseif line:sub(1, 10) == "rename to " then current.new_path = line:sub(11)
      elseif line:sub(1, 13) == "Binary files " or line == "GIT binary patch" then current.binary, hunk = true, nil
      elseif line:sub(1, 3) == "@@ " then
        hunk = parse_hunk_header(line)
        if hunk then current.hunks[#current.hunks + 1] = hunk; old_line, new_line = hunk.old_start, hunk.new_start end
      elseif hunk then
        local prefix = line:sub(1, 1)
        if prefix == " " then add_row(hunk, "context", line:sub(2), old_line, new_line); old_line, new_line = old_line + 1, new_line + 1
        elseif prefix == "+" then add_row(hunk, "addition", line:sub(2), nil, new_line); new_line = new_line + 1
        elseif prefix == "-" then add_row(hunk, "deletion", line:sub(2), old_line, nil); old_line = old_line + 1 end
      end
    end
  end
  return sections
end
local function split_bytes(bytes)
  if bytes == nil or bytes == "" then return {} end
  local s = bytes:gsub("\r\n", "\n"):gsub("\r", "\n")
  if s:sub(-1) == "\n" then s = s:sub(1, -2) end
  local lines = {}
  for line in (s .. "\n"):gmatch("(.-)\n") do lines[#lines + 1] = line end
  return lines
end
local function attach_patches(files, sections)
  for _, section in ipairs(sections) do
    local target
    for _, file in ipairs(files) do
      if (section.new_path and (file.path_new == section.new_path or file.path == section.new_path))
        or (section.old_path and (file.path_old == section.old_path or file.path == section.old_path)) then
        target = file
        break
      end
    end
    if target then
      if section.binary then target.binary, target.status, target.hunks = true, "binary", {} else target.hunks = section.hunks or {} end
    end
  end
end
local function untracked_files(root, names_text)
  local files = {}
  for path in (names_text or ""):gmatch("([^%z]+)") do
    local bytes = store.read_bytes(root .. "/" .. path) or ""
    local file = { path = path, path_old = nil, path_new = path, status = "untracked", binary = false, hunks = {} }
    if bytes:find("\0", 1, true) then file.binary, file.status = true, "binary"
    else
      local lines, rows = split_bytes(bytes), {}
      for index, line in ipairs(lines) do rows[index] = { kind = "addition", text = line, old_line = nil, new_line = index } end
      if #lines > 0 then
        file.hunks[1] = { header = ("@@ -0,0 +1,%d @@"):format(#lines), old_start = 0, old_count = 0, new_start = 1, new_count = #lines, rows = rows }
      end
    end
    files[#files + 1] = file
  end
  return files
end
local function resolve_base_sync(opts)
  local root, base_ref = opts.root, opts.base_ref or "HEAD"
  local merge = opts.policy == "merge-base"
  local args = merge and { "merge-base", base_ref, opts.head_ref or "HEAD" } or { "rev-parse", "--verify", base_ref }
  local res = M.exec_sync(args, { cwd = root })
  if res and res.code == 0 then return trim(res.stdout), nil end
  if base_ref == "HEAD" then return EMPTY_TREE, nil end
  return nil, (merge and "could not resolve merge base for " or "could not resolve base_ref: ") .. base_ref
end
local function collect(root, source, raw_args, text_args, head_oid, finish, callback)
  M.exec(raw_args, { cwd = root }, function(raw_res, raw_err)
    if raw_err then return callback(nil, raw_err) end
    local files = parse_raw(raw_res.stdout)
    M.exec(text_args, { cwd = root }, function(text_res, text_err)
      if text_err then return callback(nil, text_err) end
      attach_patches(files, parse_unified(text_res.stdout))
      if source ~= "worktree" then return finish(files, head_oid) end
      M.exec({ "ls-files", "--others", "--exclude-standard", "-z" }, { cwd = root }, function(ls_res, ls_err)
        if ls_err then return callback(nil, ls_err) end
        for _, file in ipairs(untracked_files(root, ls_res.stdout)) do files[#files + 1] = file end
        finish(files, head_oid)
      end)
    end)
  end)
end
function M.diff(opts, callback)
  opts = opts or {}
  local root = opts.root
  if not root or root == "" then return callback(nil, "root is required") end
  local source, context = opts.content_source or "worktree", tostring(opts.context or 3)
  local base_oid, base_err = resolve_base_sync(opts)
  if not base_oid then return callback(nil, base_err) end
  if base_oid == EMPTY_TREE then M.exec_sync({ "hash-object", "-w", "-t", "tree", "/dev/null" }, { cwd = root }) end
  local function finish(files, head_oid)
    table.sort(files, function(a, b) return tostring(a.path) < tostring(b.path) end)
    callback({ base_oid = base_oid, head_oid = head_oid, files = files }, nil)
  end
  local flags = { "diff", "--no-ext-diff", "--no-textconv" }
  if source == "worktree" or source == "index" then
    local extra = source == "index" and { "--cached" } or {}
    local function args(kind)
      local a = vim.list_extend(vim.deepcopy(flags), kind == "raw" and { "--raw", "-z", "-M" } or { "-U" .. context, "--no-color", "-M" })
      a = vim.list_extend(a, extra)
      a[#a + 1] = base_oid
      return a
    end
    collect(root, source, args("raw"), args("text"), nil, finish, callback)
  else
    local head_ref = opts.head_ref or "HEAD"
    local head_res = M.exec_sync({ "rev-parse", "--verify", head_ref }, { cwd = root })
    if not head_res or head_res.code ~= 0 then return callback(nil, "could not resolve head ref: " .. head_ref) end
    local head_oid = trim(head_res.stdout)
    local raw_args = vim.list_extend(vim.deepcopy(flags), { "--raw", "-z", "-M", base_oid, head_oid })
    local text_args = vim.list_extend(vim.deepcopy(flags), { "-U" .. context, "--no-color", "-M", base_oid, head_oid })
    collect(root, source, raw_args, text_args, head_oid, finish, callback)
  end
end
M.EMPTY_TREE = EMPTY_TREE
M.parse_url = parse_url
return M
