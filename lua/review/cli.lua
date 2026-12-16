-- Headless bin/review-notes CLI over the shared review modules.
local this_file = debug.getinfo(1, "S").source:sub(2)
local plugin_root = vim.fn.fnamemodify(this_file, ":p:h:h:h")
package.path = table.concat({
  plugin_root .. "/lua/?.lua",
  plugin_root .. "/lua/?/init.lua",
  plugin_root .. "/?.lua",
  package.path,
}, ";")
vim.opt.runtimepath:prepend(plugin_root)
local anchor = require("review.anchor")
local export = require("review.export")
local git = require("review.git")
local store = require("review.store")
local threads = require("review.threads")
local M = {}
local SPECS = {
  sessions = { repo = "str", ["storage-root"] = "str" },
  list = { repo = "str", ["storage-root"] = "str", session = "str", path = "str", type = "str", all = "bool" },
  show = { repo = "str", ["storage-root"] = "str", session = "str", id = "str" },
  add = {
    repo = "str", ["storage-root"] = "str", session = "str", path = "str", ["start-line"] = "str",
    ["end-line"] = "str", file = "bool", type = "str", body = "str", ["body-file"] = "str",
    actor = "str", ["actor-kind"] = "str",
  },
  reply = {
    repo = "str", ["storage-root"] = "str", session = "str", id = "str", body = "str",
    ["body-file"] = "str", actor = "str", ["actor-kind"] = "str",
  },
  report = {
    repo = "str", ["storage-root"] = "str", session = "str", id = "str", state = "str", body = "str",
    ["body-file"] = "str", actor = "str", ["actor-kind"] = "str",
  },
  export = {
    repo = "str", ["storage-root"] = "str", session = "str", out = "str", path = "str",
    id = "str", ids = "str", json = "bool", md = "bool", prompt = "bool", all = "bool",
  },
}
local function absolute(path)
  local result = vim.fn.fnamemodify(path, ":p")
  return #result > 1 and result:gsub("/+$", "") or result
end
local function usage_error(message) return nil, message, 2 end
local function parse(command, argv)
  local spec = SPECS[command]
  if not spec then return nil, "unknown command: " .. tostring(command), 2 end
  local flags, index = {}, 2
  while index <= #argv do
    local token = argv[index]
    if token == "--" then
      index = index + 1
      if index <= #argv then return usage_error("unexpected argument: " .. tostring(argv[index])) end
    elseif token:sub(1, 2) == "--" then
      local name, value = token:match("^%-%-([^=]+)=(.*)$")
      local has_eq = name ~= nil
      if not name then name = token:sub(3) end
      local kind = spec[name]
      if not kind then return usage_error("unknown flag for " .. command .. ": --" .. name) end
      if kind == "bool" then
        if has_eq then
          if value ~= "true" and value ~= "false" then return usage_error("flag --" .. name .. " does not take a value") end
          flags[name] = value == "true"
        else flags[name] = true end
        index = index + 1
      else
        if not has_eq then
          value = argv[index + 1]
          if value == nil then return usage_error("--" .. name .. " requires a value") end
          index = index + 2
        else index = index + 1 end
        flags[name] = value
      end
    else
      return usage_error("unexpected argument: " .. tostring(token))
    end
  end
  return flags, nil, nil
end
local function resolve_context(flags)
  local storage_root = flags["storage-root"] and absolute(flags["storage-root"]) or nil
  local cwd = flags.repo and absolute(flags.repo) or vim.fn.getcwd()
  local info
  if storage_root == nil or flags.repo ~= nil then
    local info_err
    info, info_err = git.discover_sync(cwd)
    if not info then
      if flags.repo then return nil, "could not discover repository: " .. tostring(info_err) end
      if storage_root == nil then return nil, "not inside a git repository" end
    end
  end
  local root = storage_root
  if not root then
    local root_err
    root, root_err = store.resolve_root({ repository = info })
    if not root then return nil, root_err end
  end
  local session_id = flags.session
  if not session_id then
    if not info then return nil, "provide --session or --repo" end
    local session = store.current_session(root, info.checkout_id)
    if not session then return nil, "no active session for this checkout" end
    session_id = session.id
  end
  local session, read_err = store.read_session(root, session_id)
  if not session then return nil, read_err end
  return {
    session = session, root = root,
    repo_root = session.source and session.source.root or (info and info.root),
  }, nil
end
local function body_for(flags, optional)
  local has_body, has_file = flags.body ~= nil, flags["body-file"] ~= nil
  if has_body and has_file then return nil, "provide only one of --body or --body-file" end
  if has_body then return flags.body end
  if has_file then
    if flags["body-file"] == "-" then
      local data = io.stdin:read("*a")
      if data == nil then return nil, "could not read stdin" end
      return data
    end
    local bytes, err = store.read_bytes(absolute(flags["body-file"]))
    if not bytes then return nil, "could not read --body-file: " .. tostring(err) end
    return bytes
  end
  if optional then return "" end
  return nil, "provide --body or --body-file"
end
local function actor_for(flags, default_kind)
  local kind = flags["actor-kind"] or default_kind or "agent"
  if kind ~= "human" and kind ~= "agent" then return nil, "--actor-kind must be human or agent", 2 end
  local name = flags.actor or (kind == "human" and "reviewer" or "agent")
  return { name = name, kind = kind }, nil, nil
end
local function positive_int(value, flag)
  if value == nil then return nil, nil end
  local number = tonumber(value)
  if not number or number ~= math.floor(number) or number < 1 then return nil, "--" .. flag .. " must be a positive integer", 2 end
  return number, nil, nil
end
local function id_list(raw, flag)
  local ids = {}
  for part in tostring(raw or ""):gmatch("[^,]+") do
    local id = part:gsub("^%s+", ""):gsub("%s+$", "")
    if id ~= "" then ids[#ids + 1] = id end
  end
  if #ids == 0 then return nil, "--" .. flag .. " requires at least one thread id", 2 end
  return ids, nil, nil
end
local COMMANDS = {}
function COMMANDS.sessions(argv)
  local flags, err, code = parse("sessions", argv)
  if not flags then return nil, err, code end
  local root = flags["storage-root"] and absolute(flags["storage-root"]) or nil
  if not root then
    local cwd = flags.repo and absolute(flags.repo) or vim.fn.getcwd()
    local info, info_err = git.discover_sync(cwd)
    if not info then return nil, "could not discover repository: " .. tostring(info_err) end
    root, err = store.resolve_root({ repository = info })
    if not root then return nil, err end
  end
  local summaries, list_err = store.list_sessions(root)
  if not summaries then return nil, list_err end
  return { sessions = summaries, count = #summaries, value = summaries }, nil, nil
end
function COMMANDS.list(argv)
  local flags, err, code = parse("list", argv)
  if not flags then return nil, err, code end
  local ctx, ctx_err = resolve_context(flags)
  if not ctx then return nil, ctx_err end
  local list = threads.list(ctx.session, {
    resolution = flags.all and "all" or "open", path = flags.path, type = flags.type,
  })
  return { session_id = ctx.session.id, threads = list, count = #list,
    value = { session_id = ctx.session.id, threads = list, count = #list } }, nil, nil
end
function COMMANDS.show(argv)
  local flags, err, code = parse("show", argv)
  if not flags then return nil, err, code end
  if not flags.id then return usage_error("show requires --id") end
  local ctx, ctx_err = resolve_context(flags)
  if not ctx then return nil, ctx_err end
  local thread = threads.find(ctx.session, flags.id)
  if not thread then return nil, "thread not found: " .. flags.id end
  return { thread = thread, value = thread }, nil, nil
end
function COMMANDS.add(argv)
  local flags, err, code = parse("add", argv)
  if not flags then return nil, err, code end
  if not flags.path then return usage_error("add requires --path") end
  local ctx, ctx_err = resolve_context(flags)
  if not ctx then return nil, ctx_err end
  local body, body_err = body_for(flags, false)
  if not body then return nil, body_err end
  local actor, actor_err, actor_code = actor_for(flags)
  if not actor then return nil, actor_err, actor_code end
  local start_line, start_err, start_code = positive_int(flags["start-line"], "start-line")
  if start_err then return nil, start_err, start_code end
  local end_line, end_err, end_code = positive_int(flags["end-line"], "end-line")
  if end_err then return nil, end_err, end_code end
  local repo_root = ctx.repo_root
  if not repo_root then return nil, "session has no repository root" end
  if not flags.file and not start_line then return usage_error("add requires --file or --start-line") end
  local anchor_obj, _, cap_err = anchor.capture_file(repo_root, flags.path, {
    file = flags.file == true, start_line = start_line, end_line = end_line or start_line,
    context_lines = 3, store_root = ctx.root,
  })
  if not anchor_obj then return nil, cap_err end
  local saved, result, update_err = store.update_session(ctx.root, ctx.session.id, function(doc)
    local thread, comment = threads.add(doc, {
      anchor = anchor_obj, body = body, type = flags.type or "issue", actor = actor,
    })
    if not thread then return nil, comment end
    return { thread = thread, comment = comment }
  end)
  if not saved then return nil, update_err end
  return { thread = result.thread, comment = result.comment,
    value = { thread = result.thread, comment = result.comment } }, nil, nil
end
function COMMANDS.reply(argv)
  local flags, err, code = parse("reply", argv)
  if not flags then return nil, err, code end
  if not flags.id then return usage_error("reply requires --id") end
  local ctx, ctx_err = resolve_context(flags)
  if not ctx then return nil, ctx_err end
  local body, body_err = body_for(flags, false)
  if not body then return nil, body_err end
  local actor, actor_err, actor_code = actor_for(flags)
  if not actor then return nil, actor_err, actor_code end
  local saved, result, update_err = store.update_session(ctx.root, ctx.session.id, function(doc)
    local comment, reply_err = threads.reply(doc, flags.id, { body = body, actor = actor })
    if not comment then return nil, reply_err end
    return { comment = comment, thread = threads.find(doc, flags.id) }
  end)
  if not saved then return nil, update_err end
  return { comment = result.comment, thread = result.thread, value = result.comment }, nil, nil
end
function COMMANDS.report(argv)
  local flags, err, code = parse("report", argv)
  if not flags then return nil, err, code end
  if not flags.id then return usage_error("report requires --id") end
  if not flags.state then return usage_error("report requires --state") end
  if flags.state ~= "addressed" and flags.state ~= "needs_clarification" and flags.state ~= "declined" then
    return usage_error("report --state must be addressed, needs_clarification, or declined")
  end
  local ctx, ctx_err = resolve_context(flags)
  if not ctx then return nil, ctx_err end
  local body, body_err = body_for(flags, true)
  if not body then return nil, body_err end
  local actor, actor_err, actor_code = actor_for(flags, "agent")
  if not actor then return nil, actor_err, actor_code end
  local saved, result, update_err = store.update_session(ctx.root, ctx.session.id, function(doc)
    local report, report_err = threads.add_report(doc, flags.id, {
      state = flags.state, body = body, actor = actor, revision = doc.revision,
    })
    if not report then return nil, report_err end
    return { report = report, thread = threads.find(doc, flags.id) }
  end)
  if not saved then return nil, update_err end
  return { report = result.report, thread = result.thread, value = result.report }, nil, nil
end
function COMMANDS.export(argv)
  local flags, err, code = parse("export", argv)
  if not flags then return nil, err, code end
  local format_count = (flags.json and 1 or 0) + (flags.md and 1 or 0) + (flags.prompt and 1 or 0)
  if format_count > 1 then return usage_error("provide only one of --json, --md, or --prompt") end
  if flags.id and flags.ids then return usage_error("provide either --id or --ids, not both") end
  local ids
  local raw_id, raw_flag = flags.id, "id"
  if flags.ids then raw_id, raw_flag = flags.ids, "ids" end
  if raw_id then
    local parsed, id_err, id_code = id_list(raw_id, raw_flag)
    if not parsed then return nil, id_err, id_code end
    ids = parsed
  end
  local ctx, ctx_err = resolve_context(flags)
  if not ctx then return nil, ctx_err end
  local format = flags.prompt and "prompt" or (flags.md and "md" or "json")
  local resolution = flags.all and "all" or (not ids and "open" or nil)
  local opts = {
    resolution = resolution, path = flags.path, out = flags.out, format = format, ids = ids,
  }
  local result, export_err = export.run(ctx.session, opts)
  if not result then return nil, export_err end
  if flags.out then
    local value = { out = flags.out, format = format, count = result.envelope.count }
    return { out = value.out, format = value.format, count = value.count, value = value }, nil, nil
  end
  local payload = format == "prompt" and result.prompt
    or format == "md" and result.markdown or result.json
  return { __raw = payload }, nil, nil
end
local function write_json(stream, value) stream:write(vim.json.encode(value) .. "\n"); stream:flush() end
function M.main(argv)
  argv = argv or {}
  local command = argv[1]
  if command == nil or command == "-h" or command == "--help" then
    write_json(io.stderr, { ok = false, error = "usage: review-notes <sessions|list|show|add|reply|report|export> [flags]" })
    return 2
  end
  local handler = COMMANDS[command]
  if not handler then write_json(io.stderr, { ok = false, error = "unknown command: " .. tostring(command) }); return 2 end
  local result, err, code = handler(argv)
  if err then write_json(io.stderr, { ok = false, error = tostring(err) }); return code or 1 end
  if result.__raw then
    io.stdout:write(result.__raw)
    if result.__raw:sub(-1) ~= "\n" then io.stdout:write("\n") end
    io.stdout:flush()
    return 0
  end
  result.ok = true
  write_json(io.stdout, result)
  return 0
end
M.COMMANDS = COMMANDS
if _G.arg and _G.arg[0] == this_file then
  io.stdout:flush()
  io.stderr:flush()
  os.exit(M.main(_G.arg or {}))
end
return M
