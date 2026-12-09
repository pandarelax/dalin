-- Clean-headless review-notes CLI. JSON to stdout, errors to stderr/nonzero.
-- This module uses the same domain API/store as the editor and never opens UI
-- or invokes provider transport.

local this_file = debug.getinfo(1, "S").source:sub(2)
local plugin_root = vim.fn.fnamemodify(this_file, ":p:h:h:h")
package.path = table.concat({
  plugin_root .. "/lua/?.lua",
  plugin_root .. "/lua/?/init.lua",
  plugin_root .. "/?.lua",
  package.path,
}, ";")
vim.opt.runtimepath:prepend(plugin_root)

local api = require("review.api")
local contracts = require("review.contracts")
local git = require("review.git")
local ids = require("review.id")
local session = require("review.session")
local snapshot = require("review.snapshot")
local store = require("review.store")

local M = {}

local VALUE_FLAGS = {
  repo = true,
  ["storage-root"] = true,
  session = true,
  id = true,
  ["body-file"] = true,
  actor = true,
  ["actor-kind"] = true,
  ["request-id"] = true,
  ["expected-generation"] = true,
  ["expected-file-hash"] = true,
  file = true,
  path = true,
  ["start-line"] = true,
  ["end-line"] = true,
  type = true,
  state = true,
  revision = true,
  hash = true,
  resolution = true,
  out = true,
}

local BOOLEAN_FLAGS = {
  json = true,
  md = true,
  ["include-resolved"] = true,
  ["include-deleted"] = true,
  bundle = true,
  merge = true,
}

local function parse(argv)
  local flags = {}
  local positionals = {}
  local index = 1
  while index <= #argv do
    local token = argv[index]
    if token:sub(1, 2) == "--" then
      local key = token:sub(3)
      if VALUE_FLAGS[key] then
        local value = argv[index + 1]
        if value == nil then
          return nil, "--" .. key .. " requires a value"
        end
        if key == "hash" then
          flags.hash = flags.hash or {}
          flags.hash[#flags.hash + 1] = value
        else
          flags[key] = value
        end
        index = index + 2
      elseif BOOLEAN_FLAGS[key] then
        flags[key] = true
        index = index + 1
      else
        return nil, "unknown flag --" .. key
      end
    else
      positionals[#positionals + 1] = token
      index = index + 1
    end
  end
  return { flags = flags, positionals = positionals }
end

local function absolute(path)
  local result = vim.fn.fnamemodify(path, ":p")
  if #result > 1 then
    result = result:gsub("/+$", "")
  end
  return result
end

local function run_async(fn, spec, timeout)
  local done = false
  local result = nil
  fn(spec, function(value)
    result = value
    done = true
  end)
  vim.wait(timeout or 20000, function()
    return done
  end, 10)
  if not done then
    return contracts.err("timeout", "operation timed out")
  end
  return result
end

local function discover(flags)
  local cwd = flags.repo and absolute(flags.repo) or vim.fn.getcwd()
  return run_async(function(spec, done)
    return git.discover(spec, done)
  end, { cwd = cwd }, 15000)
end

local function resolve_context(parsed)
  local flags = parsed.flags
  local storage_root = flags["storage-root"] and absolute(flags["storage-root"]) or nil
  local repository = nil
  if flags.repo or storage_root == nil then
    local found = discover(flags)
    if not found.ok then
      return found
    end
    repository = found.value
  end
  local session_id = flags.session
  if session_id == nil then
    if repository == nil then
      return contracts.err("no_session", "provide --session or a repository")
    end
    local current = session.current({ repository = repository, storage_root = storage_root })
    if not current.ok then
      return contracts.err("selection_required", "no unambiguous active session", {
        cause = current.error,
      })
    end
    session_id = current.value.session.id
  end
  local root = store.resolve_root({ repository = repository, storage_root = storage_root })
  if not root.ok then
    return root
  end
  local loaded = store.read_session({ storage_root = root.value, session_id = session_id })
  if not loaded.ok then
    return loaded
  end
  return contracts.ok({
    session = loaded.value,
    root = root.value,
    repository = repository,
  })
end

local function actor_for(flags)
  return {
    name = flags.actor or "agent",
    kind = flags["actor-kind"] or "agent",
  }
end

local function body_for(flags)
  if flags["body-file"] then
    local bytes = nil
    local fd = vim.uv.fs_open(flags["body-file"], "r", 438)
    if fd then
      local stat = vim.uv.fs_fstat(fd)
      bytes = stat and stat.size > 0 and vim.uv.fs_read(fd, stat.size, 0) or ""
      vim.uv.fs_close(fd)
    end
    if bytes == nil then
      return nil, "could not read --body-file"
    end
    return bytes
  end
  local stdin = io.stdin:read("*a")
  if stdin == nil or stdin == "" then
    return nil, "provide --body-file or stdin"
  end
  return stdin
end

local function request_for(context, flags, extra)
  local value = {
    session = context.session.id,
    storage_root = context.root,
    actor = actor_for(flags),
    request_id = flags["request-id"] or ids.new("o"),
  }
  if flags["expected-generation"] then
    value.expected_generation = tonumber(flags["expected-generation"])
  end
  for key, item in pairs(extra or {}) do
    value[key] = item
  end
  return value
end

local function add_anchor(context, flags)
  if not flags.file then
    return contracts.err("invalid_request", "add requires --file")
  end
  local root = context.session.source.root
  if not root then
    return contracts.err("invalid_request", "session has no local root")
  end
  local snapshot_result = snapshot.read_file(root .. "/" .. flags.file, {
    source = "worktree",
    path = flags.file,
  })
  if not snapshot_result.ok then
    return snapshot_result
  end
  if flags["expected-file-hash"] ~= nil then
    local expected = flags["expected-file-hash"]
    if expected ~= snapshot_result.value.id and expected ~= snapshot_result.value.hash then
      return contracts.err("source_modified", "expected file hash does not match saved file", {
        expected = expected,
        actual = snapshot_result.value.id,
      })
    end
  end
  local lines = snapshot.lines(snapshot_result.value.bytes)
  local start_line = tonumber(flags["start-line"])
  local end_line = tonumber(flags["end-line"]) or start_line
  local scope = start_line == nil and "file" or (start_line == end_line and "line" or "range")
  local selected = nil
  if scope ~= "file" then
    local range = contracts.range(start_line, end_line)
    if not range.ok then
      return range
    end
    selected = {}
    for line = start_line, end_line do
      selected[#selected + 1] = lines[line]
    end
  end
  local before = {}
  local after = {}
  if scope ~= "file" then
    for line = math.max(1, start_line - 2), start_line - 1 do
      before[#before + 1] = lines[line]
    end
    for line = end_line + 1, math.min(#lines, end_line + 2) do
      after[#after + 1] = lines[line]
    end
  end
  return contracts.ok({
    scope = scope,
    side = "content",
    original = {
      revision_id = context.session.current_revision_id,
      path = flags.file,
      source = "worktree",
      snapshot_id = snapshot_result.value.id,
      start_line = scope == "file" and nil or start_line,
      end_line = scope == "file" and nil or end_line,
      selected_lines = selected,
      context_before = before,
      context_after = after,
      availability = "saved",
    },
    current = {
      revision_id = context.session.current_revision_id,
      path = flags.file,
      snapshot_id = snapshot_result.value.id,
      state = "exact",
      start_line = scope == "file" and nil or start_line,
      end_line = scope == "file" and nil or end_line,
      availability = "saved",
    },
  })
end

local function hashes_from(flags)
  local hashes = {}
  for _, item in ipairs(flags.hash or {}) do
    local path, hash = item:match("^(.+)=(.+)$")
    if not path then
      return nil, "hash must be path=hash"
    end
    hashes[path] = hash
  end
  return hashes
end

local COMMANDS = {}

function COMMANDS.sessions(parsed)
  local flags = parsed.flags
  local root = flags["storage-root"] and absolute(flags["storage-root"]) or nil
  if root == nil and flags.repo then
    local repository = discover(flags)
    if not repository.ok then
      return repository
    end
    root = store.resolve_root({ repository = repository.value }).value
  end
  if root == nil then
    local repository = discover(flags)
    if not repository.ok then
      return repository
    end
    root = store.resolve_root({ repository = repository.value }).value
  end
  return session.list({ storage_root = root })
end

function COMMANDS.list(parsed)
  local context = resolve_context(parsed)
  if not context.ok then
    return context
  end
  local flags = parsed.flags
  return api.entries({
    session = context.value.session.id,
    storage_root = context.value.root,
    resolution = flags.resolution or (flags["include-resolved"] and "all") or "open",
    include_deleted = flags["include-deleted"] == true,
    path = flags.path,
  })
end

function COMMANDS.show(parsed)
  local context = resolve_context(parsed)
  if not context.ok then
    return context
  end
  if not parsed.flags.id then
    return contracts.err("invalid_request", "show requires --id")
  end
  return api.thread({
    session = context.value.session.id,
    storage_root = context.value.root,
    id = parsed.flags.id,
  })
end

function COMMANDS.add(parsed)
  local context = resolve_context(parsed)
  if not context.ok then
    return context
  end
  local body, body_error = body_for(parsed.flags)
  if not body then
    return contracts.err("invalid_request", body_error)
  end
  local anchor = add_anchor(context.value, parsed.flags)
  if not anchor.ok then
    return anchor
  end
  return run_async(function(spec, done)
    return api.add_thread(spec, done)
  end, request_for(context.value, parsed.flags, {
    anchor = anchor.value,
    body = body,
    type = parsed.flags.type or "issue",
  }))
end

function COMMANDS.reply(parsed)
  local context = resolve_context(parsed)
  if not context.ok then
    return context
  end
  if not parsed.flags.id then
    return contracts.err("invalid_request", "reply requires --id")
  end
  local body, body_error = body_for(parsed.flags)
  if not body then
    return contracts.err("invalid_request", body_error)
  end
  return run_async(function(spec, done)
    return api.reply(spec, done)
  end, request_for(context.value, parsed.flags, {
    thread_id = parsed.flags.id,
    body = body,
  }))
end

function COMMANDS.report(parsed)
  local context = resolve_context(parsed)
  if not context.ok then
    return context
  end
  if not parsed.flags.id then
    return contracts.err("invalid_request", "report requires --id")
  end
  local body, body_error = body_for(parsed.flags)
  if not body then
    return contracts.err("invalid_request", body_error)
  end
  local hashes, hash_error = hashes_from(parsed.flags)
  if not hashes then
    return contracts.err("invalid_request", hash_error)
  end
  return run_async(function(spec, done)
    return api.report(spec, done)
  end, request_for(context.value, parsed.flags, {
    thread_id = parsed.flags.id,
    state = parsed.flags.state or "addressed",
    inspected_revision_id = parsed.flags.revision or context.value.session.current_revision_id,
    resulting_hashes = hashes,
    body = body,
  }))
end

function COMMANDS.health(parsed)
  local repository = nil
  if parsed.flags.repo ~= nil or parsed.flags["storage-root"] == nil then
    local discovered = discover(parsed.flags)
    if discovered.ok then
      repository = discovered.value
    end
  end
  return require("review.health").report({
    repository = repository,
    storage_root = parsed.flags["storage-root"],
  })
end

function COMMANDS.migrate(parsed)
  if parsed.flags.session == nil then
    return contracts.err("invalid_request", "migrate requires --session")
  end
  local repository = nil
  if parsed.flags.repo ~= nil or parsed.flags["storage-root"] == nil then
    local discovered = discover(parsed.flags)
    if not discovered.ok then
      return discovered
    end
    repository = discovered.value
  end
  return run_async(function(spec, done)
    return store.migrate_session(spec, done)
  end, {
    repository = repository,
    storage_root = parsed.flags["storage-root"],
    session_id = parsed.flags.session,
  }, 30000)
end

function COMMANDS.export(parsed)
  local context = resolve_context(parsed)
  if not context.ok then
    return context
  end
  if parsed.flags.bundle then
    return require("review.export.bundle").write({
      session = context.value.session.id,
      storage_root = context.value.root,
      repository = context.value.repository,
      out = parsed.flags.out,
    })
  end
  return api.export({
    session = context.value.session.id,
    storage_root = context.value.root,
    resolution = parsed.flags.resolution or (parsed.flags["include-resolved"] and "all") or "open",
    include_deleted = parsed.flags["include-deleted"] == true,
    path = parsed.flags.path,
  })
end

function COMMANDS.restore(parsed)
  local path = parsed.positionals[2]
  if path == nil then
    return contracts.err("invalid_request", "restore requires a bundle path")
  end
  local repository = nil
  if parsed.flags.repo ~= nil or parsed.flags["storage-root"] == nil then
    local discovered = discover(parsed.flags)
    if not discovered.ok then
      return discovered
    end
    repository = discovered.value
  end
  return run_async(function(spec, done)
    return require("review.export.bundle").restore(spec, done)
  end, {
    path = path,
    repository = repository,
    storage_root = parsed.flags["storage-root"],
    session_id = parsed.flags.session,
    merge = parsed.flags.merge == true,
  }, 30000)
end

local function emit(value, flags)
  if flags.md and value.markdown then
    io.stdout:write(value.markdown)
    if value.markdown:sub(-1) ~= "\n" then
      io.stdout:write("\n")
    end
  else
    io.stdout:write(vim.json.encode(value))
    io.stdout:write("\n")
  end
end

function M.main(argv)
  local parsed, parse_error = parse(argv or {})
  if not parsed then
    io.stderr:write(vim.json.encode({ ok = false, error = { code = "invalid_request", message = parse_error } }) .. "\n")
    return 2
  end
  local command = parsed.positionals[1]
  if command == nil then
    io.stderr:write(vim.json.encode({ ok = false, error = { code = "invalid_request", message = "missing command" } }) .. "\n")
    return 2
  end
  local handler = COMMANDS[command]
  if handler == nil then
    io.stderr:write(vim.json.encode({ ok = false, error = { code = "invalid_request", message = "unknown command " .. command } }) .. "\n")
    return 2
  end
  local result = handler(parsed)
  if not result.ok then
    io.stderr:write(vim.json.encode({ ok = false, error = result.error }) .. "\n")
    return 1
  end
  if command == "export" then
    if parsed.flags.bundle then
      io.stdout:write(vim.json.encode({ ok = true, value = result.value }))
      io.stdout:write("\n")
    elseif parsed.flags.md then
      io.stdout:write(result.value.markdown)
      if result.value.markdown:sub(-1) ~= "\n" then
        io.stdout:write("\n")
      end
    else
      io.stdout:write(result.value.json)
      io.stdout:write("\n")
    end
  elseif command == "sessions" or command == "list" or command == "show" then
    io.stdout:write(vim.json.encode(result.value))
    io.stdout:write("\n")
  else
    io.stdout:write(vim.json.encode({ ok = true, value = result.value }))
    io.stdout:write("\n")
  end
  return 0
end

local this = debug.getinfo(1, "S").source:sub(2)
if _G.arg
  and _G.arg[0]
  and vim.fn.fnamemodify(_G.arg[0], ":p") == vim.fn.fnamemodify(this, ":p")
then
  local code = M.main(_G.arg)
  io.stdout:flush()
  io.stderr:flush()
  os.exit(code)
end

return M
