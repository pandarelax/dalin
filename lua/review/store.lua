-- Compact repository-local session store (schema = 2).
-- All public functions return idiomatic `value, err` (or `nil, err`).

local M = {}
local SAFE_NAME = "^[%w_%-]+$"
local random_counter = 0

local function absolute(path)
  local r = vim.fn.fnamemodify(path, ":p")
  return #r > 1 and r:gsub("/+$", "") or r
end

local function safe_name(name)
  return type(name) == "string" and name ~= "" and name ~= "." and name ~= ".."
    and name:match(SAFE_NAME) ~= nil
end

local function random_hex()
  local bytes
  if vim.uv and vim.uv.random then
    local ok, value = pcall(vim.uv.random, 8)
    if ok then bytes = value end
  end
  if type(bytes) == "string" and #bytes >= 8 then
    return bytes:sub(1, 8):gsub(".", function(c) return ("%02x"):format(c:byte()) end)
  end
  random_counter = random_counter + 1
  local seed = tostring(vim.uv and vim.uv.hrtime and vim.uv.hrtime() or os.clock())
    .. tostring(math.random()) .. tostring(random_counter)
  return vim.fn.sha256(seed):sub(1, 16)
end

function M.new_id(prefix) return (prefix or "id") .. "_" .. random_hex() end

function M.now() return os.date("!%Y-%m-%dT%H:%M:%SZ") end

function M.sha256(bytes) return "sha256:" .. vim.fn.sha256(bytes or "") end

function M.resolve_root(opts)
  opts = opts or {}
  if opts.storage_root ~= nil then
    if type(opts.storage_root) ~= "string" or opts.storage_root == "" then
      return nil, "storage.root must be a non-empty string"
    end
    if opts.storage_root:sub(1, 1) ~= "/" then return nil, "storage.root must be an absolute path" end
    return absolute(opts.storage_root), nil
  end
  local repo = opts.repository
  if type(repo) == "table" and type(repo.common_dir) == "string" and repo.common_dir ~= "" then
    return absolute(repo.common_dir .. "/review"), nil
  end
  return nil, "storage root requires storage.root or repository.common_dir"
end

function M.read_bytes(path)
  local fd, open_err = vim.uv.fs_open(path, "r", 438)
  if not fd then return nil, tostring(open_err or "could not open file") end
  local stat, stat_err = vim.uv.fs_fstat(fd)
  if not stat then
    vim.uv.fs_close(fd)
    return nil, tostring(stat_err or "could not stat file")
  end
  local size, chunks, offset = stat.size or 0, {}, 0
  while offset < size do
    local chunk, read_err = vim.uv.fs_read(fd, size - offset, offset)
    if not chunk or #chunk == 0 then
      vim.uv.fs_close(fd)
      return nil, tostring(read_err or "could not read file")
    end
    chunks[#chunks + 1] = chunk
    offset = offset + #chunk
  end
  vim.uv.fs_close(fd)
  return table.concat(chunks), nil
end

local function write_all(fd, bytes)
  local offset = 0
  while offset < #bytes do
    local written, err = vim.uv.fs_write(fd, bytes:sub(offset + 1), offset)
    if not written then return nil, tostring(err or "could not write file") end
    if written <= 0 then return nil, "could not write file" end
    offset = offset + written
  end
  return true, nil
end

function M.write_atomic(path, bytes)
  if type(path) ~= "string" or path == "" then return nil, "path must be a non-empty string" end
  bytes = bytes or ""
  local parent = vim.fn.fnamemodify(path, ":h")
  if parent ~= "" and vim.fn.isdirectory(parent) ~= 1 then
    vim.fn.mkdir(parent, "p")
    if vim.fn.isdirectory(parent) ~= 1 then return nil, "could not create directory: " .. parent end
  end
  local tmp = path .. ".tmp." .. random_hex()
  local fd, open_err = vim.uv.fs_open(tmp, "w", 420)
  if not fd then return nil, tostring(open_err or "could not create temporary file") end
  local ok, write_err = write_all(fd, bytes)
  if ok then
    local synced, sync_err = vim.uv.fs_fsync(fd)
    if not synced then ok, write_err = nil, tostring(sync_err or "could not sync file") end
  end
  vim.uv.fs_close(fd)
  if not ok then
    vim.uv.fs_unlink(tmp)
    return nil, write_err
  end
  local renamed, rename_err = vim.uv.fs_rename(tmp, path)
  if not renamed then
    vim.uv.fs_unlink(tmp)
    return nil, tostring(rename_err or "could not replace file")
  end
  return true, nil
end

function M.put_object(root, bytes)
  if type(root) ~= "string" or root == "" then return nil, "store root is required" end
  if type(bytes) ~= "string" then return nil, "object bytes must be a string" end
  local hash = vim.fn.sha256(bytes)
  local path = root .. "/objects/" .. hash
  if vim.uv.fs_stat(path) then return "sha256:" .. hash, nil end
  local ok, err = M.write_atomic(path, bytes)
  if not ok then return nil, err end
  return "sha256:" .. hash, nil
end

function M.get_object(root, snapshot_id)
  if type(snapshot_id) ~= "string" or not snapshot_id:match("^sha256:[0-9a-f]+$") then
    return nil, "object id must be sha256:<hex>"
  end
  local hash = snapshot_id:sub(8)
  local bytes, err = M.read_bytes(root .. "/objects/" .. hash)
  if not bytes then return nil, err end
  if vim.fn.sha256(bytes) ~= hash then return nil, "stored object does not match its id" end
  return bytes, nil
end

function M.new_session(opts)
  opts = opts or {}
  local source = vim.deepcopy(opts.source or {})
  source.kind = source.kind or opts.kind or "local"
  source.root = source.root or opts.root
  source.checkout_id = source.checkout_id or opts.checkout_id
  source.branch = source.branch or opts.branch
  source.detached = source.detached ~= nil and source.detached or opts.detached or false
  source.content_source = source.content_source or opts.content_source
    or (source.kind == "pr" and "pr" or "worktree")
  source.base_ref = source.base_ref or opts.base_ref or "HEAD"
  source.policy = source.policy or opts.policy or "direct"
  source.pr = source.pr or opts.pr
  local now = M.now()
  local name = opts.name
  if name == nil and source.kind == "pr" and type(source.pr) == "table" and source.pr.number then
    name = "PR #" .. tostring(source.pr.number)
  end
  return {
    schema = 2,
    id = opts.id or M.new_id("s"),
    name = name or ("review " .. tostring(source.branch or "session")),
    created_at = now,
    updated_at = now,
    source = source,
    revision = 1,
    threads = {},
    reviewed = {},
    undo = {},
  }
end

local function session_path(root, session_id) return root .. "/sessions/" .. session_id .. ".json" end

function M.save_session(root, session)
  if type(root) ~= "string" or root == "" then return nil, "store root is required" end
  if type(session) ~= "table" or not safe_name(session.id) then
    return nil, "session must be a table with a valid id"
  end
  session.schema = 2
  session.updated_at = M.now()
  local ok, encoded = pcall(vim.json.encode, session)
  if not ok then return nil, "could not encode session: " .. tostring(encoded) end
  local written, err = M.write_atomic(session_path(root, session.id), encoded)
  if not written then return nil, err end
  return session, nil
end

function M.read_session(root, session_id)
  if type(root) ~= "string" or root == "" then return nil, "store root is required" end
  if not safe_name(session_id) then return nil, "invalid session id" end
  local bytes = M.read_bytes(session_path(root, session_id))
  if not bytes then return nil, "session not found: " .. session_id end
  local ok, doc = pcall(vim.json.decode, bytes)
  if not ok or type(doc) ~= "table" then return nil, "invalid session JSON: " .. session_id end
  if doc.schema ~= 2 then return nil, "unsupported session schema: " .. tostring(doc.schema) end
  if doc.id ~= session_id then return nil, "session id mismatch" end
  return doc, nil
end

function M.update_session(root, session_id, fn)
  if type(fn) ~= "function" then return nil, nil, "update function is required" end
  local session, read_err = M.read_session(root, session_id)
  if not session then return nil, nil, read_err end
  local ok, result, fn_err = pcall(fn, session)
  if not ok then return nil, nil, tostring(result) end
  if fn_err ~= nil then return nil, nil, fn_err end
  local saved, save_err = M.save_session(root, session)
  if not saved then return nil, nil, save_err end
  return saved, result, nil
end

function M.list_sessions(root)
  if type(root) ~= "string" or root == "" then return nil, "store root is required" end
  local directory = root .. "/sessions"
  if vim.fn.isdirectory(directory) ~= 1 then return {}, nil end
  local summaries = {}
  for _, name in ipairs(vim.fn.readdir(directory)) do
    local id = name:match("^(.+)%.json$")
    if id and safe_name(id) then
      local session = M.read_session(root, id)
      if session then
        summaries[#summaries + 1] = {
          id = session.id, name = session.name, created_at = session.created_at,
          updated_at = session.updated_at, revision = session.revision, source = session.source,
        }
      end
    end
  end
  table.sort(summaries, function(a, b)
    if a.updated_at ~= b.updated_at then return (a.updated_at or "") > (b.updated_at or "") end
    return tostring(a.id) < tostring(b.id)
  end)
  return summaries, nil
end

function M.write_binding(root, checkout_id, data)
  if type(root) ~= "string" or root == "" then return nil, "store root is required" end
  if not safe_name(checkout_id) then return nil, "invalid checkout id" end
  local binding = vim.deepcopy(data or {})
  binding.updated_at = M.now()
  local ok, encoded = pcall(vim.json.encode, binding)
  if not ok then return nil, "could not encode binding: " .. tostring(encoded) end
  local written, err = M.write_atomic(root .. "/bindings/" .. checkout_id .. ".json", encoded)
  if not written then return nil, err end
  return binding, nil
end

function M.read_binding(root, checkout_id)
  if type(root) ~= "string" or root == "" then return nil, "store root is required" end
  if not safe_name(checkout_id) then return nil, "invalid checkout id" end
  local bytes = M.read_bytes(root .. "/bindings/" .. checkout_id .. ".json")
  if not bytes then return nil, "binding not found: " .. checkout_id end
  local ok, binding = pcall(vim.json.decode, bytes)
  if not ok or type(binding) ~= "table" then return nil, "invalid binding JSON" end
  return binding, nil
end

function M.current_session(root, checkout_id)
  local binding, binding_err = M.read_binding(root, checkout_id)
  if not binding then return nil, nil, binding_err end
  if not safe_name(binding.session_id) then return nil, binding, "binding has no valid session_id" end
  local session, session_err = M.read_session(root, binding.session_id)
  if not session then return nil, binding, session_err end
  return session, binding, nil
end

local function lower(v) return type(v) == "string" and v:lower() or v end

function M.find_pr_session(root, locator)
  if type(locator) ~= "table" then return nil end
  local directory = root .. "/sessions"
  if vim.fn.isdirectory(directory) ~= 1 then return nil end
  for _, name in ipairs(vim.fn.readdir(directory)) do
    local id = name:match("^(.+)%.json$")
    if id and safe_name(id) then
      local session = M.read_session(root, id)
      local source = session and session.source
      local pr = source and source.pr
      if source and source.kind == "pr" and type(pr) == "table"
        and tostring(pr.number) == tostring(locator.number)
        and lower(pr.hostname) == lower(locator.hostname)
        and lower(pr.owner) == lower(locator.owner)
        and lower(pr.repo) == lower(locator.repo) then
        return session
      end
    end
  end
  return nil
end

return M
