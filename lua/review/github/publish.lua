-- GitHub PR publication plan and execution over an injectable transport.
local store = require("review.store")
local threads = require("review.threads")
local M = {}
local function flatten_files(value)
  local files = {}
  local function consume(item)
    if type(item) ~= "table" then return end
    if item.filename then files[#files + 1] = item
    elseif item[1] ~= nil then for _, child in ipairs(item) do consume(child) end
    else for _, child in pairs(item) do consume(child) end end
  end
  consume(value)
  return files
end
local function parse_patch(patch)
  local sets = { new_lines = {}, old_lines = {} }
  if type(patch) ~= "string" then return sets end
  local old_line, new_line = 0, 0
  for line in (patch .. "\n"):gmatch("(.-)\n") do
    local os, ns = line:match("^@@ %-(%d+),?%d* %+(%d+),?%d* @@")
    if os then old_line, new_line = tonumber(os), tonumber(ns)
    else
      local prefix = line:sub(1, 1)
      if prefix == " " then
        sets.old_lines[old_line], sets.new_lines[new_line] = true, true
        old_line, new_line = old_line + 1, new_line + 1
      elseif prefix == "+" then sets.new_lines[new_line], new_line = true, new_line + 1
      elseif prefix == "-" then sets.old_lines[old_line], old_line = true, old_line + 1 end
    end
  end
  return sets
end
function M.fetch_context(transport, locator, cb)
  local base = ("/repos/%s/%s/pulls/%d"):format(locator.owner, locator.repo, locator.number)
  local opts = { hostname = locator.hostname }
  transport.rest_get(base, opts, function(pr, pr_err)
    if not pr then return cb(nil, pr_err) end
    transport.rest_get(base .. "/files?per_page=100", {
      hostname = locator.hostname, paginate = true, slurp = true,
    }, function(files_value, files_err)
      if not files_value then return cb(nil, files_err) end
      transport.rest_get("/user", opts, function(user, user_err)
        if not user then return cb(nil, user_err) end
        local files, diff_files = flatten_files(files_value), {}
        for _, file in ipairs(files) do
          local path = file.filename or file.path
          if path then diff_files[path] = parse_patch(file.patch) end
        end
        cb({ pr = pr, files = files, diff_files = diff_files, login = user.login or "",
          head_sha = pr.head and pr.head.sha, base_sha = pr.base and pr.base.sha, locator = locator }, nil)
      end)
    end)
  end)
end
local function append_suggestion(body, comment)
  if not comment.suggestion then return body end
  local fence = threads.encode_suggestion_markdown(comment.suggestion.replacement_lines or {})
  return body ~= "" and (body .. "\n\n" .. fence) or fence
end
local function thread_path(thread)
  local a = thread.anchor or {}
  return (a.current and a.current.path) or (a.original and a.original.path)
end
function M.build_plan(session, ctx, opts)
  opts = opts or {}
  local pending = opts.pending == true or opts["pending"] == true
  local request_changes = opts.request_changes == true or opts["request-changes"] == true
  local event = pending and "PENDING"
    or (opts.approve and "APPROVE" or request_changes and "REQUEST_CHANGES" or "COMMENT")
  local review_body = opts.body or opts.review_body or ""
  local plan = {
    operations = {}, blocked = {}, event = event, pending = pending,
    review_body = review_body, locator = ctx.locator,
  }
  local function blocked_item(thread, comment, reason, label)
    plan.blocked[#plan.blocked + 1] = {
      id = "blocked:" .. tostring(comment and comment.id or thread.id),
      thread_id = thread.id, comment_id = comment and comment.id or nil, reason = reason, label = label or reason,
    }
  end
  local function add_file_op(thread, comment)
    local path = thread_path(thread)
    if not path then return blocked_item(thread, comment, "off_diff", "missing path") end
    local body = append_suggestion(comment.body or "", comment)
    plan.operations[#plan.operations + 1] = {
      id = "file:" .. comment.id, kind = "file_comment", thread_id = thread.id, comment_id = comment.id,
      label = "file comment " .. path, payload = { path = path, body = body, commit_id = ctx.head_sha },
    }
  end
  local function add_inline_op(thread, comment)
    local anchor = thread.anchor or {}
    local current, original = anchor.current or {}, anchor.original or {}
    local path = current.path or original.path
    local side = (anchor.side == "old" or comment.side == "old") and "LEFT" or "RIGHT"
    local start_line, line = current.start_line, current.end_line or current.start_line
    if not path or (current.state ~= "exact" and current.state ~= "mapped")
      or type(start_line) ~= "number" or type(line) ~= "number" then
      return blocked_item(thread, comment, "off_diff", "anchor is not on the live PR diff")
    end
    if comment.suggestion and side == "LEFT" then
      return blocked_item(thread, comment, "old_side_suggestion", "suggestion on old side")
    end
    local sets = ctx.diff_files and ctx.diff_files[path]
    if not sets then return blocked_item(thread, comment, "off_diff", "file is not in the PR diff") end
    local valid = side == "LEFT" and sets.old_lines or sets.new_lines
    for number = start_line, line do
      if not valid[number] then
        return blocked_item(thread, comment, "off_diff", ("line %d is outside the PR diff"):format(number))
      end
    end
    local body = append_suggestion(comment.body or "", comment)
    plan.operations[#plan.operations + 1] = {
      id = "inline:" .. comment.id, kind = "inline_comment", thread_id = thread.id, comment_id = comment.id,
      label = ("inline %s:%d"):format(path, line),
      payload = { path = path, body = body, side = side, start_line = start_line, line = line, commit_id = ctx.head_sha },
    }
  end
  for _, thread in ipairs(session.threads or {}) do
    if not thread.deleted_at then
      local remote = thread.remote
      local has_remote = type(remote) == "table"
        and (remote.node_id ~= nil or remote.rest_id ~= nil)
      local anchor = thread.anchor or {}
      if not has_remote then
        for _, comment in ipairs(thread.comments or {}) do
          if not comment.deleted_at and comment.remote == nil then
            if anchor.scope == "file" then add_file_op(thread, comment)
            else add_inline_op(thread, comment) end
          end
        end
      else
        local root_rest = remote.rest_id
          or (thread.comments and thread.comments[1] and thread.comments[1].remote
            and thread.comments[1].remote.rest_id)
        for _, comment in ipairs(thread.comments or {}) do
          if not comment.deleted_at then
            if comment.remote == nil then
              if root_rest then
                plan.operations[#plan.operations + 1] = {
                  id = "reply:" .. comment.id, kind = "reply", thread_id = thread.id, comment_id = comment.id,
                  label = "reply on thread " .. tostring(remote.node_id or root_rest),
                  payload = { root_id = root_rest, body = comment.body or "" },
                }
              else blocked_item(thread, comment, "missing_remote_root", "remote thread root is unknown") end
            elseif comment.edited_at
              and (comment.body or "") ~= ((comment.remote and comment.remote.last_observed_body) or "") then
              local rest_id = comment.remote.rest_id
              if rest_id then
                plan.operations[#plan.operations + 1] = {
                  id = "edit:" .. comment.id, kind = "edit_comment", thread_id = thread.id, comment_id = comment.id,
                  label = "edit comment " .. tostring(rest_id),
                  payload = { comment_id = rest_id, body = comment.body or "" },
                }
              else blocked_item(thread, comment, "missing_remote_id", "remote comment id is unknown") end
            end
          end
        end
        local local_resolution = thread.resolution or "open"
        local last_resolution = remote.last_observed_resolution
        if last_resolution and local_resolution ~= last_resolution then
          if remote.node_id then
            plan.operations[#plan.operations + 1] = {
              id = "resolve:" .. thread.id, kind = "resolve_thread", thread_id = thread.id,
              label = (local_resolution == "resolved" and "resolve thread " or "reopen thread ") .. tostring(remote.node_id),
              payload = { thread_node_id = remote.node_id, resolve = local_resolution == "resolved" },
            }
          else blocked_item(thread, nil, "missing_remote_id", "remote thread id is unknown") end
        end
      end
    end
  end
  return plan
end
local function selected_set(operations, selected_ids)
  if selected_ids == nil then
    local all = {}
    for _, op in ipairs(operations or {}) do all[op.id] = true end
    return all
  end
  local set = {}
  if type(selected_ids) == "table" then
    for key, value in pairs(selected_ids) do
      if type(key) == "number" and type(value) == "string" then set[value] = true
      elseif type(key) == "string" and value then set[key] = true end
    end
  end
  return set
end
local function persist_comment(store_root, session_id, comment_id, remote_updates, clear_conflict)
  local saved, _, err = store.update_session(store_root, session_id, function(doc)
    local _, comment = threads.find_comment(doc, comment_id)
    if not comment then return nil, "comment not found: " .. tostring(comment_id) end
    comment.remote = vim.tbl_extend("force", comment.remote or {}, remote_updates)
    if clear_conflict then comment.remote.conflict = nil end
    return true
  end)
  return saved ~= nil, err
end
local function persist_thread(store_root, session_id, thread_id, updater)
  local saved, _, err = store.update_session(store_root, session_id, function(doc)
    local thread = threads.find(doc, thread_id)
    if not thread then return nil, "thread not found: " .. tostring(thread_id) end
    updater(thread)
    return true
  end)
  return saved ~= nil, err
end
function M.execute(plan, selected_ids, ctx, transport, store_root, session_id, cb)
  local selected = selected_set(plan.operations, selected_ids)
  local inline_ops, sequential = {}, {}
  for _, op in ipairs(plan.operations or {}) do
    if selected[op.id] then
      if op.kind == "inline_comment" then inline_ops[#inline_ops + 1] = op
      else sequential[#sequential + 1] = op end
    end
  end
  local locator = ctx.locator
  local base = ("/repos/%s/%s/pulls/%d"):format(locator.owner, locator.repo, locator.number)
  local sent, failed, review_result = 0, {}, nil
  local function fail(op, err)
    failed[#failed + 1] = { op = type(op) == "table" and op.id or op, err = tostring(err) }
  end
  local function bind_inline(returned)
    local used = {}
    for _, op in ipairs(inline_ops) do
      local matched, matched_index
      for index, comment in ipairs(returned or {}) do
        if not used[index] then
          local line = comment.line or comment.original_line
          local payload = op.payload
          if comment.path == payload.path and comment.body == payload.body
            and (line == payload.line or line == payload.start_line) then
            matched, matched_index = comment, index
            break
          end
        end
      end
      if matched then
        used[matched_index] = true
        local ok, persist_err = persist_comment(store_root, session_id, op.comment_id, {
          node_id = matched.node_id, rest_id = matched.id,
          url = matched.html_url or matched.url, last_observed_body = op.payload.body,
        })
        if not ok then fail(op, persist_err) end
        sent = sent + 1
      else
        fail(op, "could not bind returned comment id")
      end
    end
  end
  local function send_sequential(index)
    if index > #sequential then return cb({ sent = sent, failed = failed, review = review_result }, nil) end
    local op = sequential[index]
    local function proceed() send_sequential(index + 1) end
    local function record(comment, clear)
      if comment then
        persist_comment(store_root, session_id, op.comment_id, {
          node_id = comment.node_id, rest_id = comment.id or op.payload.comment_id,
          url = comment.html_url or comment.url, last_observed_body = op.payload.body,
        }, clear)
        sent = sent + 1
      else fail(op, "operation failed") end
      proceed()
    end
    if op.kind == "file_comment" then
      local body = { path = op.payload.path, body = op.payload.body, commit_id = op.payload.commit_id, subject_type = "file" }
      transport.rest_write("POST", base .. "/comments", body, { hostname = locator.hostname }, function(comment, err)
        if not comment then fail(op, err); proceed() else record(comment, false) end
      end)
    elseif op.kind == "reply" then
      local path = base .. "/comments/" .. tostring(op.payload.root_id) .. "/replies"
      transport.rest_write("POST", path, { body = op.payload.body }, { hostname = locator.hostname }, function(comment, err)
        if not comment then fail(op, err); proceed() else record(comment, false) end
      end)
    elseif op.kind == "edit_comment" then
      local path = ("/repos/%s/%s/pulls/comments/%s"):format(locator.owner, locator.repo, tostring(op.payload.comment_id))
      transport.rest_write("PATCH", path, { body = op.payload.body }, { hostname = locator.hostname }, function(comment, err)
        if not comment then fail(op, err); proceed() else record(comment, true) end
      end)
    elseif op.kind == "resolve_thread" then
      local mutation = op.payload.resolve
        and "mutation($id:ID!){resolveReviewThread(input:{threadId:$id}){thread{id isResolved}}}"
        or "mutation($id:ID!){unresolveReviewThread(input:{threadId:$id}){thread{id isResolved}}}"
      transport.graphql(mutation, { id = op.payload.thread_node_id }, { hostname = locator.hostname }, function(data, err)
        if not data then fail(op, err); proceed() else
          persist_thread(store_root, session_id, op.thread_id, function(thread)
            thread.remote = thread.remote or {}
            thread.remote.last_observed_resolution = op.payload.resolve and "resolved" or "open"
            thread.remote.is_resolved, thread.remote.pending_resolution = op.payload.resolve, nil
          end)
          sent = sent + 1
          proceed()
        end
      end)
    else fail(op, "unknown operation kind: " .. tostring(op.kind)); proceed() end
  end
  local need_review = #inline_ops > 0 or plan.event == "APPROVE" or plan.event == "REQUEST_CHANGES"
    or ((plan.review_body or "") ~= "" and not plan.pending)
  if not need_review then return send_sequential(1) end
  local body = { commit_id = ctx.head_sha, body = plan.review_body or "" }
  if not plan.pending then body.event = plan.event or "COMMENT" end
  if #inline_ops > 0 then
    body.comments = {}
    for _, op in ipairs(inline_ops) do
      local payload = vim.deepcopy(op.payload)
      if payload.start_line and payload.line and payload.start_line ~= payload.line then
        payload.start_side = payload.side
      end
      body.comments[#body.comments + 1] = payload
    end
  end
  transport.rest_write("POST", base .. "/reviews", body, { hostname = locator.hostname }, function(review, err)
    if not review then
      if #inline_ops > 0 then
        for _, op in ipairs(inline_ops) do fail(op, err) end
      else
        fail("review", err)
      end
      return send_sequential(1)
    end
    review_result = review
    local review_id = review.id or (review.data and review.data.id)
    local returned = review.comments or (review.data and review.data.comments)
    if not returned and #inline_ops > 0 and review_id then
      local path = base .. "/reviews/" .. tostring(review_id) .. "/comments"
      transport.rest_get(path, { hostname = locator.hostname }, function(comments, list_err)
        if not comments then
          for _, op in ipairs(inline_ops) do fail(op, list_err) end
        else
          bind_inline(comments)
        end
        send_sequential(1)
      end)
      return
    end
    if #inline_ops > 0 then bind_inline(returned) else sent = sent + 1 end
    send_sequential(1)
  end)
end
return M
