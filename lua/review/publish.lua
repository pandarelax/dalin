-- Immutable GitHub publication plans. This module performs read-only provider
-- context fetching and never sends mutations or pushes branches.

local contracts = require("review.contracts")
local export_json = require("review.export.json")
local ids = require("review.id")
local schema = require("review.schema")
local store = require("review.store")
local suggestion = require("review.suggestion")

local M = {}

local function hash(value)
  return "sha256:" .. vim.fn.sha256(export_json.encode(value))
end

local function parse_patch(patch)
  local new_lines = {}
  local old_lines = {}
  local old_line = nil
  local new_line = nil
  for line in (patch or ""):gmatch("[^\n]+") do
    local old_start, new_start = line:match("^@@ %-(%d+),?%d* %+(%d+),?%d* @@")
    if old_start then
      old_line = tonumber(old_start)
      new_line = tonumber(new_start)
    elseif old_line ~= nil and new_line ~= nil then
      local marker = line:sub(1, 1)
      if marker == " " then
        new_lines[new_line] = true
        old_lines[old_line] = true
        new_line = new_line + 1
        old_line = old_line + 1
      elseif marker == "+" then
        new_lines[new_line] = true
        new_line = new_line + 1
      elseif marker == "-" then
        old_lines[old_line] = true
        old_line = old_line + 1
      end
    end
  end
  return { new_lines = new_lines, old_lines = old_lines }
end

function M.fetch_context(transport, locator, opts, callback)
  opts = opts or {}
  transport.rest_get(("/repos/%s/%s/pulls/%d"):format(
    locator.owner,
    locator.repo,
    locator.number
  ), { hostname = locator.hostname }, function(metadata)
    if not metadata.ok then
      callback(metadata)
      return
    end
    transport.rest_get(("/repos/%s/%s/pulls/%d/files?per_page=100"):format(
      locator.owner,
      locator.repo,
      locator.number
    ), { hostname = locator.hostname, paginate = true }, function(files)
      if not files.ok then
        callback(files)
        return
      end
      transport.rest_get("/user", { hostname = locator.hostname }, function(user)
        local account = user.ok and user.value.data and user.value.data.login or opts.account
        local context = {
          hostname = locator.hostname,
          owner = locator.owner,
          repo = locator.repo,
          number = locator.number,
          head_oid = metadata.value.data.head and metadata.value.data.head.sha,
          base_oid = metadata.value.data.base and metadata.value.data.base.sha,
          account = account,
          capabilities = {
            can_review = true,
            can_reply = true,
            can_file_comments = opts.can_file_comments ~= false,
            can_resolve = true,
            can_edit = true,
          },
          diff_files = {},
        }
        local list = files.value.data or {}
        for _, file in ipairs(list) do
          local parsed = parse_patch(file.patch)
          context.diff_files[file.filename] = {
            path = file.filename,
            previous_path = file.previous_filename,
            status = file.status,
            new_lines = parsed.new_lines,
            old_lines = parsed.old_lines,
          }
        end
        callback(contracts.ok(context))
      end)
    end)
  end)
end

local function contains_range(set, start_line, end_line)
  if start_line == nil or end_line == nil then
    return false
  end
  for line = start_line, end_line do
    if not set[line] then
      return false
    end
  end
  return true
end

local function comment_body(comment)
  local body = comment.body or ""
  if comment.suggestion then
    local encoded = suggestion.encode(comment.suggestion.replacement_lines)
    if type(encoded) == "string" then
      body = body .. "\n\n" .. encoded
    end
  end
  return body
end

local function operation(kind, payload, visibility, extra)
  local value = {
    id = ids.new("o"),
    kind = kind,
    payload = payload,
    payload_hash = hash(payload),
    visibility = visibility,
    eligible = true,
  }
  for key, item in pairs(extra or {}) do
    value[key] = item
  end
  return value
end

local function blocked(kind, reason, detail)
  return {
    kind = kind,
    eligible = false,
    reason = reason,
    detail = detail,
  }
end

function M.build_plan(opts)
  opts = opts or {}
  local context = opts.context
  if type(context) ~= "table" then
    return contracts.err("invalid_request", "publication plan requires provider context")
  end
  local root = store.resolve_root(opts)
  if not root.ok then
    return root
  end
  local loaded = store.read_session({ storage_root = root.value, session_id = opts.session_id })
  if not loaded.ok then
    return loaded
  end
  local document = loaded.value
  local selected_threads = {}
  for _, id in ipairs(opts.selected_thread_ids or {}) do
    selected_threads[id] = true
  end
  local selected_comments = {}
  for _, id in ipairs(opts.selected_comment_ids or {}) do
    selected_comments[id] = true
  end
  if opts.all_candidates == true then
    for _, thread in ipairs(document.threads or {}) do
      selected_threads[thread.id] = true
    end
  end
  local include_summary = opts.include_summary == true
  local account = context.account

  local operations = {}
  local summary = {}
  local blocked_items = {}

  local function select_thread(thread)
    return selected_threads[thread.id]
  end
  local function select_comment(comment)
    return selected_threads[comment._thread_id] or selected_comments[comment.id]
  end

  local function add_inline(thread, comment, path, start_line, end_line, side)
    if comment.suggestion and side == "LEFT" then
      blocked_items[#blocked_items + 1] = blocked("inline_comment", "old_side_suggestion", {
        thread = thread.id,
        comment = comment.id,
      })
      return
    end
    local file = context.diff_files[path]
    local set = side == "LEFT" and file and file.old_lines or file and file.new_lines
    if not file or not contains_range(set, start_line, end_line) then
      if include_summary then
        local summary_op = operation("summary", {
          path = path,
          side = side,
          start_line = start_line,
          end_line = end_line,
          body = comment_body(comment),
        }, "independent", { thread_id = thread.id, comment_id = comment.id })
        summary[#summary + 1] = summary_op
        operations[#operations + 1] = summary_op
      else
        blocked_items[#blocked_items + 1] = blocked("inline_comment", "off_diff", {
          path = path,
          start_line = start_line,
          end_line = end_line,
        })
      end
      return
    end
    operations[#operations + 1] = operation("inline_comment", {
      hostname = context.hostname,
      owner = context.owner,
      repo = context.repo,
      number = context.number,
      path = path,
      body = comment_body(comment),
      side = side,
      start_line = start_line,
      line = end_line,
      commit_id = context.head_oid,
      subject_type = "line",
    }, "batch_review", {
      thread_id = thread.id,
      comment_id = comment.id,
    })
  end

  for _, thread in ipairs(document.threads or {}) do
    for _, comment in ipairs(thread.comments or {}) do
      comment._thread_id = thread.id
    end
    local thread_selected = select_thread(thread)
    for _, comment in ipairs(thread.comments or {}) do
      if select_comment(comment) and comment.remote == nil and comment.deleted_at == nil then
        if thread.remote and thread.remote.thread_node_id then
          local root_rest_id = nil
          for _, candidate in ipairs(thread.comments or {}) do
            if candidate.remote and candidate.remote.rest_id then
              root_rest_id = candidate.remote.rest_id
              break
            end
          end
          operations[#operations + 1] = operation("reply", {
            thread_node_id = thread.remote.thread_node_id,
            comment_rest_id = root_rest_id,
            body = comment_body(comment),
            hostname = context.hostname,
            owner = context.owner,
            repo = context.repo,
            number = context.number,
          }, "independent", { thread_id = thread.id, comment_id = comment.id })
        else
          local current = thread.anchor.current
          if current.availability ~= "saved" or thread.anchor.original.availability ~= "saved" then
            if include_summary then
              local summary_op = operation("summary", {
                path = current.path or thread.anchor.original.path,
                body = comment_body(comment),
              }, "independent", { thread_id = thread.id, comment_id = comment.id })
              summary[#summary + 1] = summary_op
              operations[#operations + 1] = summary_op
            else
              blocked_items[#blocked_items + 1] = blocked("inline_comment", "buffer_only", {
                thread = thread.id,
                comment = comment.id,
              })
            end
          elseif thread.anchor.scope == "file" then
            if context.capabilities and context.capabilities.can_file_comments == false then
              blocked_items[#blocked_items + 1] = blocked("file_comment", "capability_missing", {
                thread = thread.id,
              })
            else
              operations[#operations + 1] = operation("file_comment", {
                hostname = context.hostname,
                owner = context.owner,
                repo = context.repo,
                number = context.number,
                path = thread.anchor.original.path,
                body = comment_body(comment),
                commit_id = context.head_oid,
                subject_type = "file",
              }, "batch_review", { thread_id = thread.id, comment_id = comment.id })
            end
          else
            local side = thread.anchor.side == "old" and "LEFT" or "RIGHT"
            add_inline(thread, comment, current.path or thread.anchor.original.path,
              current.start_line, current.end_line, side)
          end
        end
      end

      if comment.remote and comment.remote.node_id
        and (thread_selected or selected_comments[comment.id])
        and comment.deleted_at == nil
      then
        local last = comment.remote.last_observed_body
        if last ~= nil and comment.body ~= last then
          if comment.remote.conflict then
            blocked_items[#blocked_items + 1] = blocked("edit_comment", "remote_conflict", {
              comment = comment.id,
            })
          elseif comment.remote.author and account and comment.remote.author ~= account then
            blocked_items[#blocked_items + 1] = blocked("edit_comment", "not_author", {
              comment = comment.id,
            })
          else
            operations[#operations + 1] = operation("edit_comment", {
              comment_node_id = comment.remote.node_id,
              comment_rest_id = comment.remote.rest_id,
              body = comment.body,
              hostname = context.hostname,
              owner = context.owner,
              repo = context.repo,
              number = context.number,
              last_observed_body = last,
            }, "independent", { thread_id = thread.id, comment_id = comment.id })
          end
        end
      end
    end

    if thread_selected and thread.remote and thread.remote.thread_node_id then
      local last = thread.remote.last_observed_resolution
      if last ~= nil and (thread.resolution == "resolved") ~= last then
        operations[#operations + 1] = operation("resolve_thread", {
          thread_node_id = thread.remote.thread_node_id,
          resolved = thread.resolution == "resolved",
          hostname = context.hostname,
          owner = context.owner,
          repo = context.repo,
          number = context.number,
        }, "independent", { thread_id = thread.id })
      end
    end
  end

  local plan_payload = {
    destination = {
      hostname = context.hostname,
      owner = context.owner,
      repo = context.repo,
      number = context.number,
      account = account,
    },
    revision = { head_oid = context.head_oid, base_oid = context.base_oid },
    event = opts.event or "COMMENT",
    operations = operations,
    blocked = blocked_items,
    summary = summary,
  }
  local selected_thread_ids = vim.tbl_keys(selected_threads)
  local selected_comment_ids = vim.tbl_keys(selected_comments)
  table.sort(selected_thread_ids)
  table.sort(selected_comment_ids)
  return contracts.ok({
    schema = "efiew.publication-plan/1",
    id = ids.new("p"),
    session_id = document.id,
    payload_hash = hash(plan_payload),
    destination = plan_payload.destination,
    revision = plan_payload.revision,
    event = plan_payload.event,
    operations = operations,
    blocked = blocked_items,
    summary = summary,
    selection = {
      thread_ids = selected_thread_ids,
      comment_ids = selected_comment_ids,
      include_summary = include_summary,
      all_candidates = opts.all_candidates == true,
    },
    selects_all_by_default = false,
  })
end

function M.validate_plan(plan, context)
  if plan == nil or plan.revision == nil then
    return contracts.err("invalid_request", "publication plan is missing")
  end
  if plan.revision.head_oid ~= context.head_oid or plan.revision.base_oid ~= context.base_oid then
    return contracts.err("plan_stale", "PR head/base changed after the plan was prepared", {
      planned_head = plan.revision.head_oid,
      current_head = context.head_oid,
      planned_base = plan.revision.base_oid,
      current_base = context.base_oid,
    })
  end
  return contracts.ok(true)
end

function M.plan(opts, callback)
  opts = opts or {}
  if opts.context then
    callback(M.build_plan(opts))
    return nil
  end
  if opts.transport and opts.locator then
    return M.fetch_context(opts.transport, opts.locator, opts, function(context)
      if not context.ok then
        callback(context)
        return
      end
      opts.context = context.value
      callback(M.build_plan(opts))
    end)
  end
  callback(contracts.err("invalid_request", "publication planning requires provider context or transport/locator"))
  return nil
end

function M.operation_key(operation)
  if type(operation) ~= "table" then
    return nil
  end
  local payload = operation.payload or {}
  return table.concat({
    operation.kind or "",
    tostring(operation.thread_id or ""),
    tostring(operation.comment_id or ""),
    tostring(payload.path or ""),
    tostring(payload.line or payload.start_line or ""),
    tostring(payload.side or ""),
  }, "|")
end

local function selection_set(value)
  local result = {}
  if type(value) ~= "table" then
    return result
  end
  for key, item in pairs(value) do
    if type(key) == "number" then
      if type(item) == "string" then
        result[item] = true
      end
    elseif type(key) == "string" and (item == true or item == 1) then
      result[key] = true
    end
  end
  return result
end

function M.selected_operations(plan, selection)
  selection = selection or {}
  local by_id = selection_set(selection.operation_ids)
  local by_key = selection_set(selection.keys)
  local selected = {}
  for _, operation in ipairs(plan.operations or {}) do
    local key = M.operation_key(operation)
    if by_id[operation.id] or by_key[key] then
      selected[#selected + 1] = operation
    end
  end
  return selected
end

function M.preview(opts, callback)
  opts = opts or {}
  local function build(context)
    local base_opts = vim.deepcopy(opts)
    base_opts.context = context
    base_opts.all_candidates = true
    base_opts.include_summary = false
    local base = M.build_plan(base_opts)
    if not base.ok then
      callback(base)
      return
    end
    local summary_opts = vim.deepcopy(base_opts)
    summary_opts.include_summary = true
    local summary = M.build_plan(summary_opts)
    callback(contracts.ok({
      plan = base.value,
      summary_plan = summary.ok and summary.value or nil,
      summary_error = summary.ok and nil or summary.error,
      context = context,
    }))
  end
  if opts.context then
    build(opts.context)
    return nil
  end
  if opts.transport and opts.locator then
    return M.fetch_context(opts.transport, opts.locator, opts, function(context)
      if not context.ok then
        callback(context)
        return
      end
      build(context.value)
    end)
  end
  callback(contracts.err("invalid_request", "publication preview requires provider context or transport/locator"))
  return nil
end

local function plan_selection(plan, selection)
  local source = plan.selection or {}
  local thread_ids = vim.deepcopy(source.thread_ids or {})
  local comment_ids = vim.deepcopy(source.comment_ids or {})
  if #thread_ids == 0 and #comment_ids == 0 then
    local seen_threads = {}
    local seen_comments = {}
    for _, operation in ipairs(plan.operations or {}) do
      if operation.thread_id and not seen_threads[operation.thread_id] then
        seen_threads[operation.thread_id] = true
        thread_ids[#thread_ids + 1] = operation.thread_id
      end
      if operation.comment_id and not seen_comments[operation.comment_id] then
        seen_comments[operation.comment_id] = true
        comment_ids[#comment_ids + 1] = operation.comment_id
      end
    end
  end
  return {
    thread_ids = thread_ids,
    comment_ids = comment_ids,
    include_summary = selection.include_summary == true or source.include_summary == true,
    all_candidates = source.all_candidates == true,
  }
end

function M.revalidate(opts)
  opts = opts or {}
  local plan = opts.plan
  local selection = opts.selection or {}
  if type(plan) ~= "table" then
    return contracts.err("invalid_request", "revalidation requires a publication plan")
  end
  local selected = M.selected_operations(plan, selection)
  if #selected == 0 then
    return contracts.err("selection_required", "select at least one feedback operation to publish")
  end
  local plan_scope = plan_selection(plan, selection)
  local rebuilt = M.build_plan({
    session_id = opts.session_id or plan.session_id,
    storage_root = opts.storage_root,
    repository = opts.repository,
    context = opts.context,
    selected_thread_ids = plan_scope.thread_ids,
    selected_comment_ids = plan_scope.comment_ids,
    include_summary = plan_scope.include_summary,
    all_candidates = plan_scope.all_candidates,
    event = opts.event or plan.event,
  })
  if not rebuilt.ok then
    return rebuilt
  end
  local fresh_plan = rebuilt.value
  if fresh_plan.destination.hostname ~= plan.destination.hostname
    or fresh_plan.destination.owner ~= plan.destination.owner
    or fresh_plan.destination.repo ~= plan.destination.repo
    or fresh_plan.destination.number ~= plan.destination.number
    or fresh_plan.destination.account ~= plan.destination.account
  then
    return contracts.err("plan_stale", "publication destination or account changed after preview", {
      reason = "destination_changed",
    })
  end
  local stale = M.validate_plan(plan, opts.context)
  if not stale.ok then
    return stale
  end
  local fresh_by_key = {}
  for _, operation in ipairs(fresh_plan.operations or {}) do
    fresh_by_key[M.operation_key(operation)] = operation
  end
  local fresh_selected = {}
  for _, operation in ipairs(selected) do
    local key = M.operation_key(operation)
    local current = fresh_by_key[key]
    if current == nil then
      return contracts.err("plan_stale", "selected feedback no longer exists in the plan", {
        reason = "operation_missing",
        operation_id = operation.id,
        key = key,
      })
    end
    if current.payload_hash ~= operation.payload_hash then
      return contracts.err("plan_stale", "selected feedback changed after preview", {
        reason = "payload_changed",
        operation_id = operation.id,
        key = key,
        planned_hash = operation.payload_hash,
        current_hash = current.payload_hash,
      })
    end
    fresh_selected[#fresh_selected + 1] = current
  end
  if #fresh_selected ~= #selected then
    return contracts.err("plan_stale", "selected feedback set changed after preview", {
      reason = "selection_changed",
    })
  end
  return contracts.ok({
    plan = fresh_plan,
    operations = selected,
    current_operations = fresh_selected,
    scope = plan_scope,
  })
end

local function find_attempt(document, attempt_id)
  for _, attempt in ipairs(document.publication_attempts or {}) do
    if attempt.id == attempt_id then
      return attempt
    end
  end
  return nil
end

local function find_operation(attempt, operation_id)
  for _, operation in ipairs(attempt.operations or {}) do
    if operation.id == operation_id then
      return operation
    end
  end
  return nil
end

local function attempt_state(attempt)
  local acknowledged = 0
  local uncertain = 0
  local failed = 0
  local pending = 0
  local deferred = 0
  for _, operation in ipairs(attempt.operations or {}) do
    if operation.state == "acknowledged" then
      acknowledged = acknowledged + 1
    elseif operation.state == "uncertain" then
      uncertain = uncertain + 1
    elseif operation.state == "failed" then
      failed = failed + 1
    elseif operation.state == "pending" then
      pending = pending + 1
    end
    if operation.deferred == true then
      deferred = deferred + 1
    end
  end
  if attempt.mode == "pending" and attempt.submitted ~= true then
    if uncertain > 0 then
      return "uncertain"
    end
    if failed > 0 then
      return "failed"
    end
    return "pending"
  end
  if acknowledged == #attempt.operations then
    return "acknowledged"
  end
  if uncertain > 0 then
    return "uncertain"
  end
  if acknowledged + failed == #attempt.operations and failed > 0 then
    return "failed"
  end
  if acknowledged > 0 or failed > 0 or pending > 0 then
    return "in_flight"
  end
  if deferred > 0 then
    return "pending"
  end
  return "planned"
end

function M.begin_attempt(plan, opts, callback)
  opts = opts or {}
  if type(plan) ~= "table" or type(plan.operations) ~= "table" then
    callback(contracts.err("invalid_request", "begin_attempt requires a plan"))
    return nil
  end
  local root = store.resolve_root(opts)
  if not root.ok then
    callback(root)
    return nil
  end
  local session_id = opts.session_id or opts.session
  local transaction = store.transaction({
    storage_root = root.value,
    session_id = session_id,
    request_id = opts.request_id or ids.new("o"),
    expected_generation = opts.expected_generation,
    mutate = function(document)
      local deferred_ids = {}
      for _, id in ipairs(opts.deferred_operation_ids or {}) do
        deferred_ids[id] = true
      end
      local attempt = {
        id = ids.new("p"),
        state = opts.mode == "pending" and "pending" or "planned",
        mode = opts.mode or "immediate",
        submitted = opts.mode ~= "pending",
        plan_id = plan.id,
        target_revision_id = document.current_revision_id,
        head_oid = plan.revision and plan.revision.head_oid,
        base_oid = plan.revision and plan.revision.base_oid,
        event = plan.event,
        intended_event = opts.intended_event or plan.event,
        review_body = opts.review_body,
        pending_review = vim.deepcopy(opts.pending_review),
        selection = vim.deepcopy(plan.selection),
        payload_hash = plan.payload_hash,
        created_at = schema.now(),
        updated_at = schema.now(),
        operations = {},
      }
      for _, operation in ipairs(plan.operations) do
        attempt.operations[#attempt.operations + 1] = {
          id = operation.id,
          kind = operation.kind,
          state = "planned",
          payload_hash = operation.payload_hash,
          visibility = operation.visibility,
          dependencies = operation.dependencies or {},
          payload = operation.payload,
          thread_id = operation.thread_id,
          comment_id = operation.comment_id,
          deferred = deferred_ids[operation.id] == true or nil,
        }
      end
      document.publication_attempts = document.publication_attempts or {}
      document.publication_attempts[#document.publication_attempts + 1] = attempt
      return contracts.ok({ document = document, value = { attempt = attempt } })
    end,
  }, function(result)
    if not result.ok then
      callback(result)
      return
    end
    callback(contracts.ok({
      attempt = vim.deepcopy(result.value.value.attempt),
      generation = result.value.generation,
    }))
  end)
  return transaction
end

function M.get_attempt(opts, callback)
  local root = store.resolve_root(opts)
  if not root.ok then
    callback(root)
    return nil
  end
  local loaded = store.read_session({
    storage_root = root.value,
    session_id = opts.session_id or opts.session,
  })
  if not loaded.ok then
    callback(loaded)
    return nil
  end
  local attempt = find_attempt(loaded.value, opts.attempt_id or opts.id)
  if not attempt then
    callback(contracts.err("attempt_not_found", "publication attempt does not exist"))
    return nil
  end
  callback(contracts.ok(vim.deepcopy(attempt)))
  return nil
end

function M.claim_operation(opts, callback)
  local root = store.resolve_root(opts)
  if not root.ok then
    callback(root)
    return nil
  end
  return store.transaction({
    storage_root = root.value,
    session_id = opts.session_id or opts.session,
    request_id = opts.request_id or ids.new("o"),
    expected_generation = opts.expected_generation,
    mutate = function(document)
      local attempt = find_attempt(document, opts.attempt_id)
      if not attempt then
        return contracts.err("attempt_not_found", "publication attempt does not exist")
      end
      local operation = find_operation(attempt, opts.operation_id)
      if not operation then
        return contracts.err("operation_not_found", "publication operation does not exist")
      end
      if operation.state == "acknowledged" then
        return contracts.ok({
          document = document,
          value = { send = false, acknowledged = true, operation = vim.deepcopy(operation) },
        })
      end
      if operation.state == "uncertain" then
        return contracts.ok({
          document = document,
          value = {
            send = false,
            uncertain = true,
            reconciliation_required = true,
            operation = vim.deepcopy(operation),
          },
        })
      end
      if operation.state == "in_flight" then
        return contracts.ok({
          document = document,
          value = { send = false, in_flight = true, operation = vim.deepcopy(operation) },
        })
      end
      operation.state = "in_flight"
      operation.in_flight_at = schema.now()
      operation.attempted_payload_hash = operation.payload_hash
      attempt.state = "in_flight"
      attempt.updated_at = schema.now()
      return contracts.ok({
        document = document,
        value = { send = true, operation = vim.deepcopy(operation) },
      })
    end,
  }, function(result)
    if not result.ok then
      callback(result)
      return
    end
    callback(contracts.ok({ generation = result.value.generation, value = result.value.value }))
  end)
end

function M.acknowledge(opts, callback)
  local root = store.resolve_root(opts)
  if not root.ok then
    callback(root)
    return nil
  end
  return store.transaction({
    storage_root = root.value,
    session_id = opts.session_id or opts.session,
    request_id = opts.request_id or ids.new("o"),
    mutate = function(document)
      local attempt = find_attempt(document, opts.attempt_id)
      if not attempt then
        return contracts.err("attempt_not_found", "publication attempt does not exist")
      end
      local operation = find_operation(attempt, opts.operation_id)
      if not operation then
        return contracts.err("operation_not_found", "publication operation does not exist")
      end
      if operation.state == "acknowledged" then
        return contracts.ok({ document = document, value = { operation = vim.deepcopy(operation) } })
      end
      if operation.state ~= "in_flight" and operation.state ~= "uncertain" then
        return contracts.err("invalid_action", "operation is not awaiting acknowledgement", {
          state = operation.state,
        })
      end
      operation.state = "acknowledged"
      operation.remote = vim.deepcopy(opts.remote or {})
      operation.acknowledged_at = schema.now()
      operation.acknowledged_body_hash = opts.body_hash
      attempt.updated_at = schema.now()
      attempt.state = attempt_state(attempt)
      return contracts.ok({ document = document, value = { operation = vim.deepcopy(operation) } })
    end,
  }, function(result)
    if not result.ok then
      callback(result)
      return
    end
    callback(contracts.ok({ generation = result.value.generation, operation = result.value.value.operation }))
  end)
end

function M.mark_failed(opts, callback)
  local root = store.resolve_root(opts)
  if not root.ok then
    callback(root)
    return nil
  end
  return store.transaction({
    storage_root = root.value,
    session_id = opts.session_id or opts.session,
    mutate = function(document)
      local attempt = find_attempt(document, opts.attempt_id)
      local operation = attempt and find_operation(attempt, opts.operation_id)
      if not operation then
        return contracts.err("operation_not_found", "publication operation does not exist")
      end
      if operation.state == "acknowledged" then
        return contracts.ok({ document = document, value = { operation = operation } })
      end
      operation.state = "failed"
      operation.error = opts.error
      operation.failed_at = schema.now()
      attempt.updated_at = schema.now()
      attempt.state = attempt_state(attempt)
      return contracts.ok({ document = document, value = { operation = vim.deepcopy(operation) } })
    end,
  }, function(result)
    if not result.ok then
      callback(result)
      return
    end
    callback(contracts.ok({ operation = result.value.value.operation }))
  end)
end

function M.mark_uncertain(opts, callback)
  local root = store.resolve_root(opts)
  if not root.ok then
    callback(root)
    return nil
  end
  return store.transaction({
    storage_root = root.value,
    session_id = opts.session_id or opts.session,
    mutate = function(document)
      local attempt = find_attempt(document, opts.attempt_id)
      local operation = attempt and find_operation(attempt, opts.operation_id)
      if not operation then
        return contracts.err("operation_not_found", "publication operation does not exist")
      end
      if operation.state == "acknowledged" then
        return contracts.ok({ document = document, value = { operation = vim.deepcopy(operation) } })
      end
      operation.state = "uncertain"
      operation.error = opts.error
      operation.uncertain_at = schema.now()
      attempt.updated_at = schema.now()
      attempt.state = attempt_state(attempt)
      return contracts.ok({ document = document, value = { operation = vim.deepcopy(operation) } })
    end,
  }, function(result)
    if not result.ok then
      callback(result)
      return
    end
    callback(contracts.ok({ operation = result.value.value.operation }))
  end)
end

-- Convert interrupted in-flight operations into uncertain state. Call on
-- restart/disable before any retry. No transport request is made here.
function M.recover_in_flight(opts, callback)
  local root = store.resolve_root(opts)
  if not root.ok then
    callback(root)
    return nil
  end
  return store.transaction({
    storage_root = root.value,
    session_id = opts.session_id or opts.session,
    mutate = function(document)
      local recovered = {}
      for _, attempt in ipairs(document.publication_attempts or {}) do
        for _, operation in ipairs(attempt.operations or {}) do
          if operation.state == "in_flight" then
            operation.state = "uncertain"
            operation.recovered_at = schema.now()
            recovered[#recovered + 1] = {
              attempt_id = attempt.id,
              operation_id = operation.id,
            }
          end
        end
        attempt.state = attempt_state(attempt)
      end
      return contracts.ok({ document = document, value = { recovered = recovered } })
    end,
  }, function(result)
    if not result.ok then
      callback(result)
      return
    end
    callback(contracts.ok({ recovered = result.value.value.recovered }))
  end)
end

function M.reconcile(opts, callback)
  local match = opts.match or {}
  if match.unambiguous ~= true or (match.candidates and #match.candidates > 1) then
    callback(contracts.ok({ reconciled = false, reason = "ambiguous" }))
    return nil
  end
  if type(match.remote_id) ~= "string" and type(match.node_id) ~= "string" then
    callback(contracts.err("invalid_request", "reconciliation requires a stable remote identity"))
    return nil
  end
  local root = store.resolve_root(opts)
  if not root.ok then
    callback(root)
    return nil
  end
  return store.transaction({
    storage_root = root.value,
    session_id = opts.session_id or opts.session,
    mutate = function(document)
      local attempt = find_attempt(document, opts.attempt_id)
      local operation = attempt and find_operation(attempt, opts.operation_id)
      if not operation then
        return contracts.err("operation_not_found", "publication operation does not exist")
      end
      if operation.state ~= "uncertain" and operation.state ~= "in_flight" then
        return contracts.err("invalid_action", "operation does not require reconciliation", {
          state = operation.state,
        })
      end
      operation.state = "acknowledged"
      operation.remote = {
        node_id = match.node_id or match.remote_id,
        remote_id = match.remote_id or match.node_id,
      }
      operation.reconciled_at = schema.now()
      operation.reconciliation_evidence = match.evidence
      attempt.updated_at = schema.now()
      attempt.state = attempt_state(attempt)
      return contracts.ok({ document = document, value = { operation = vim.deepcopy(operation) } })
    end,
  }, function(result)
    if not result.ok then
      callback(result)
      return
    end
    callback(contracts.ok({ reconciled = true, operation = result.value.value.operation }))
  end)
end

function M.list_attempts(opts, callback)
  local root = store.resolve_root(opts)
  if not root.ok then
    callback(root)
    return nil
  end
  local loaded = store.read_session({
    storage_root = root.value,
    session_id = opts.session_id or opts.session,
  })
  if not loaded.ok then
    callback(loaded)
    return nil
  end
  callback(contracts.ok(vim.deepcopy(loaded.value.publication_attempts or {})))
  return nil
end

local function write_context(context)
  local value = vim.deepcopy(context or {})
  value.authorized = true
  value.event = value.event or "COMMENT"
  return value
end

local function transport_uncertain(error)
  if type(error) ~= "table" then
    return false
  end
  local details = error.details or {}
  if details.uncertain == true or details.in_flight == true then
    return true
  end
  return error.code == "cancelled" or error.code == "network_error"
end

function M.apply_acknowledgements(opts, callback)
  local root = store.resolve_root(opts)
  if not root.ok then
    callback(root)
    return nil
  end
  return store.transaction({
    storage_root = root.value,
    session_id = opts.session_id or opts.session,
    mutate = function(document)
      local attempt = find_attempt(document, opts.attempt_id)
      if not attempt then
        return contracts.err("attempt_not_found", "publication attempt does not exist")
      end
      local bound = {}
      local pending = attempt.mode == "pending" and attempt.submitted ~= true
      for _, operation in ipairs(attempt.operations or {}) do
        if operation.state == "acknowledged" and operation.remote and not pending then
          local thread = operation.thread_id and require("review.thread").find_thread(document, operation.thread_id)
          local comment = nil
          if operation.comment_id then
            local _, found = require("review.thread").find_comment(document, operation.comment_id)
            comment = found
          end
          if operation.kind == "resolve_thread" and thread and thread.remote then
            thread.remote.last_observed_resolution = operation.remote.resolved == true
            thread.remote.resolved = operation.remote.resolved == true
            bound[#bound + 1] = operation.id
          elseif operation.kind == "summary" and comment then
            comment.remote = comment.remote or {}
            comment.remote.hostname = operation.payload and operation.payload.hostname or comment.remote.hostname
            comment.remote.node_id = operation.remote.node_id or comment.remote.node_id
            comment.remote.review_id = operation.remote.rest_id or operation.remote.review_id
            comment.visibility = "remote"
            bound[#bound + 1] = operation.id
          elseif operation.kind == "edit_comment" and comment then
            comment.remote = comment.remote or {}
            comment.remote.last_observed_body = comment.body
            comment.remote.body = comment.body
            bound[#bound + 1] = operation.id
          elseif comment and operation.remote.node_id then
            local remote = vim.deepcopy(comment.remote or {})
            remote.hostname = operation.payload and operation.payload.hostname or remote.hostname
            remote.node_id = operation.remote.node_id
            remote.rest_id = operation.remote.rest_id or remote.rest_id
            remote.url = operation.remote.url or remote.url
            remote.author = comment.author and comment.author.name or remote.author
            remote.body = comment.body
            remote.last_observed_body = comment.body
            if operation.payload and operation.payload.thread_node_id then
              remote.thread_node_id = operation.payload.thread_node_id
            end
            comment.remote = remote
            comment.visibility = "remote"
            bound[#bound + 1] = operation.id
          end
        end
      end
      return contracts.ok({ document = document, value = { bound = bound } })
    end,
  }, function(result)
    if not result.ok then
      callback(result)
      return
    end
    callback(contracts.ok({ bound = result.value.value.bound }))
  end)
end

local function execute_operations(opts, context, operations, attempt, callback)
  local context_write = write_context(context)
  local base = {
    session_id = opts.session_id or opts.plan.session_id,
    storage_root = opts.storage_root,
    repository = opts.repository,
    attempt_id = attempt.id,
  }
  local results = {
    acknowledged = {},
    uncertain = {},
    failed = {},
  }
  local aborted = nil

  local function record(kind, operation, error, done)
    local request = vim.tbl_extend("force", {}, base)
    request.operation_id = operation.id
    request.error = error
    local method = kind == "uncertain" and M.mark_uncertain or M.mark_failed
    method(request, function(result)
      if not result.ok then
        aborted = result
        callback(result)
        return
      end
      results[kind][#results[kind] + 1] = {
        operation_id = operation.id,
        kind = operation.kind,
        error = error,
      }
      done()
    end)
  end

  local function claim(list, done)
    local send = {}
    local index = 1
    local function step()
      if aborted then
        return
      end
      if index > #list then
        done(send)
        return
      end
      local operation = list[index]
      index = index + 1
      local request = vim.tbl_extend("force", {}, base)
      request.operation_id = operation.id
      M.claim_operation(request, function(result)
        if not result.ok then
          aborted = result
          callback(result)
          return
        end
        local value = result.value.value
        if value.send then
          send[#send + 1] = operation
        elseif value.acknowledged then
          results.acknowledged[#results.acknowledged + 1] = {
            operation_id = operation.id,
            kind = operation.kind,
            already = true,
          }
        elseif value.uncertain or value.in_flight then
          results.uncertain[#results.uncertain + 1] = {
            operation_id = operation.id,
            kind = operation.kind,
            reason = value.reconciliation_required and "reconciliation_required" or "in_flight",
          }
        end
        step()
      end)
    end
    step()
  end

  local run_independents
  local run_summaries

  local function done_all()
    if aborted then
      callback(aborted)
      return
    end
    M.apply_acknowledgements(base, function(applied)
      if not applied.ok then
        callback(applied)
        return
      end
      M.get_attempt(base, function(latest)
        if not latest.ok then
          callback(latest)
          return
        end
        callback(contracts.ok({
          attempt = latest.value,
          acknowledged = results.acknowledged,
          uncertain = results.uncertain,
          failed = results.failed,
          bound = applied.value.bound,
        }))
      end)
    end)
  end

  local batch = {}
  local summaries = {}
  local independents = {}
  for _, operation in ipairs(operations) do
    if operation.kind == "inline_comment" then
      batch[#batch + 1] = operation
    elseif operation.kind == "summary" then
      summaries[#summaries + 1] = operation
    else
      independents[#independents + 1] = operation
    end
  end

  local function mark_many(list, error, next_step)
    local kind = transport_uncertain(error) and "uncertain" or "failed"
    local index = 1
    local function step()
      if aborted then
        return
      end
      if index > #list then
        next_step()
        return
      end
      local operation = list[index]
      index = index + 1
      record(kind, operation, error, step)
    end
    step()
  end

  local function acknowledge_bindings(list, bindings, review_id, next_step)
    local by_operation = {}
    for _, binding in ipairs(bindings or {}) do
      by_operation[binding.operation_id] = binding
    end
    local index = 1
    local function step()
      if aborted then
        return
      end
      if index > #list then
        next_step()
        return
      end
      local operation = list[index]
      index = index + 1
      local binding = by_operation[operation.id]
      if binding == nil or binding.acknowledged ~= true or binding.remote == nil then
        record("uncertain", operation, {
          code = "provider_invalid_response",
          message = binding and binding.reason or "missing response binding",
        }, step)
        return
      end
      local remote = vim.deepcopy(binding.remote)
      remote.review_id = review_id or remote.review_id
      local request = vim.tbl_extend("force", {}, base)
      request.operation_id = operation.id
      request.remote = remote
      request.body_hash = hash(operation.payload)
      M.acknowledge(request, function(result)
        if not result.ok then
          aborted = result
          callback(result)
          return
        end
        results.acknowledged[#results.acknowledged + 1] = {
          operation_id = operation.id,
          kind = operation.kind,
          remote = remote,
        }
        step()
      end)
    end
    step()
  end

  run_independents = function(start)
    start = start or 1
    if start > #independents then
      done_all()
      return
    end
    local operation = independents[start]
    claim({ operation }, function(send)
      if aborted or send == nil then
        return
      end
      if #send == 0 then
        run_independents(start + 1)
        return
      end
      require("review.providers.github_write").send_operation(
        operation,
        context_write,
        opts.transport,
        function(result)
          if not result.ok then
            mark_many({ operation }, result.error, function()
              run_independents(start + 1)
            end)
            return
          end
          local remote = vim.deepcopy(result.value.remote or {})
          local request = vim.tbl_extend("force", {}, base)
          request.operation_id = operation.id
          request.remote = remote
          request.body_hash = hash(operation.payload)
          M.acknowledge(request, function(ack)
            if not ack.ok then
              aborted = ack
              callback(ack)
              return
            end
            results.acknowledged[#results.acknowledged + 1] = {
              operation_id = operation.id,
              kind = operation.kind,
              remote = remote,
            }
            run_independents(start + 1)
          end)
        end
      )
    end)
  end

  run_summaries = function()
    if #summaries == 0 then
      run_independents()
      return
    end
    claim(summaries, function(send)
      if aborted or send == nil then
        return
      end
      if #send == 0 then
        run_independents()
        return
      end
      require("review.providers.github_write").send_summaries(
        send,
        context_write,
        opts.transport,
        function(result)
          if not result.ok then
            mark_many(send, result.error, run_independents)
            return
          end
          acknowledge_bindings(
            send,
            result.value.bindings,
            result.value.review and result.value.review.rest_id,
            run_independents
          )
        end
      )
    end)
  end

  if #batch == 0 then
    run_summaries()
    return nil
  end
  claim(batch, function(send)
    if aborted or send == nil then
      return
    end
    if #send == 0 then
      run_summaries()
      return
    end
    require("review.providers.github_write").send_batch(
      send,
      context_write,
      opts.transport,
      function(result)
        if not result.ok then
          mark_many(send, result.error, run_summaries)
          return
        end
        acknowledge_bindings(
          send,
          result.value.bindings,
          result.value.review and result.value.review.rest_id,
          run_summaries
        )
      end
    )
  end)
  return nil
end

local function resolve_context(opts, callback)
  if type(opts.context) == "table" then
    callback(contracts.ok(opts.context))
    return nil
  end
  local locator = opts.locator
  if locator == nil and opts.plan then
    locator = opts.plan.destination
  end
  if opts.transport and locator then
    return M.fetch_context(opts.transport, locator, opts, callback)
  end
  callback(contracts.err(
    "invalid_request",
    "publication requires provider context or transport/locator"
  ))
  return nil
end

local function flatten_reviews(data)
  local list = {}
  if type(data) ~= "table" then
    return list
  end
  if data[1] ~= nil and type(data[1]) == "table" and data[1].state == nil then
    for _, page in ipairs(data) do
      for _, review in ipairs(page) do
        list[#list + 1] = review
      end
    end
  else
    list = data
  end
  return list
end

function M.list_pending_reviews(opts, callback)
  opts = opts or {}
  local locator = opts.locator or (opts.plan and opts.plan.destination)
  if opts.transport == nil or locator == nil then
    callback(contracts.err("invalid_request", "pending review discovery requires transport and locator"))
    return nil
  end
  local function read_reviews(account)
    return opts.transport.rest_get(
      ("/repos/%s/%s/pulls/%d/reviews?per_page=100"):format(
        locator.owner,
        locator.repo,
        locator.number
      ),
      { hostname = locator.hostname, paginate = true },
      function(result)
        if not result.ok then
          callback(result)
          return
        end
        local reviews = {}
        for _, review in ipairs(flatten_reviews(result.value.data)) do
          local state = tostring(review.state or ""):upper()
          local user = review.user and review.user.login
          if state == "PENDING" and (account == nil or user == account) then
            reviews[#reviews + 1] = {
              id = schema.remote_id(review.id).value or tostring(review.id),
              node_id = review.node_id,
              state = state,
              body = review.body,
              commit_id = review.commit_id,
              user = user,
              url = review.html_url,
            }
          end
        end
        callback(contracts.ok({ reviews = reviews, account = account }))
      end
    )
  end
  if opts.account ~= nil then
    return read_reviews(opts.account)
  end
  return opts.transport.rest_get("/user", { hostname = locator.hostname }, function(user)
    local account = user.ok and user.value.data and user.value.data.login or nil
    read_reviews(account)
  end)
end

local function acknowledge_pending_batch(base, send, bindings, review_id, done)
  local by_operation = {}
  for _, binding in ipairs(bindings or {}) do
    by_operation[binding.operation_id] = binding
  end
  local index = 1
  local function step()
    if index > #send then
      done()
      return
    end
    local operation = send[index]
    index = index + 1
    local binding = by_operation[operation.id]
    if binding == nil or binding.acknowledged ~= true or binding.remote == nil then
      M.mark_uncertain(vim.tbl_extend("force", {}, base, {
        operation_id = operation.id,
        error = {
          code = "provider_invalid_response",
          message = binding and binding.reason or "missing pending review response binding",
        },
      }), function()
        step()
      end)
      return
    end
    local remote = vim.deepcopy(binding.remote)
    remote.pending_review_id = tostring(review_id)
    M.acknowledge(vim.tbl_extend("force", {}, base, {
      operation_id = operation.id,
      remote = remote,
      body_hash = hash(operation.payload),
    }), function()
      step()
    end)
  end
  step()
end

function M.create_pending(opts, callback)
  opts = opts or {}
  local plan = opts.plan
  if type(plan) ~= "table" or type(plan.operations) ~= "table" then
    callback(contracts.err("invalid_request", "pending publication requires a plan"))
    return nil
  end
  return resolve_context(opts, function(context)
    if not context.ok then
      callback(context)
      return
    end
    local context_value = vim.deepcopy(context.value)
    context_value.authorized = true
    context_value.pending = true
    context_value.event = plan.event or context_value.event
    context_value.review_body = opts.review_body
    local revalidated = M.revalidate({
      plan = plan,
      selection = opts.selection,
      context = context_value,
      session_id = opts.session_id or plan.session_id,
      storage_root = opts.storage_root,
      repository = opts.repository,
      event = opts.event,
    })
    if not revalidated.ok then
      callback(revalidated)
      return
    end
    if opts.transport == nil then
      callback(contracts.err("invalid_request", "pending publication requires an explicit transport"))
      return nil
    end
    local unresolved = M.unresolved_operations({
      session_id = opts.session_id or plan.session_id,
      storage_root = opts.storage_root,
      repository = opts.repository,
    })
    if not unresolved.ok then
      callback(unresolved)
      return
    end
    if #unresolved.value > 0 then
      callback(contracts.err(
        "reconciliation_required",
        "resolve uncertain publication operations before creating another pending plan",
        { operations = unresolved.value }
      ))
      return
    end
    local selected = revalidated.value.operations
    local batch = {}
    local deferred = {}
    local deferred_ids = {}
    for _, operation in ipairs(selected) do
      if operation.kind == "inline_comment" then
        batch[#batch + 1] = operation
      else
        deferred[#deferred + 1] = operation
        deferred_ids[#deferred_ids + 1] = operation.id
      end
    end
    local locator = opts.locator or plan.destination

    local function begin(pending_review)
      local attempt_plan = vim.deepcopy(plan)
      attempt_plan.operations = selected
      M.begin_attempt(attempt_plan, {
        session_id = opts.session_id or plan.session_id,
        storage_root = opts.storage_root,
        repository = opts.repository,
        request_id = opts.request_id,
        mode = "pending",
        intended_event = plan.event,
        review_body = opts.review_body,
        pending_review = pending_review,
        selection = plan.selection,
        deferred_operation_ids = deferred_ids,
      }, function(began)
        if not began.ok then
          callback(began)
          return
        end
        local attempt = began.value.attempt
        local base = {
          session_id = opts.session_id or plan.session_id,
          storage_root = opts.storage_root,
          repository = opts.repository,
          attempt_id = attempt.id,
        }
        local function remember(review, next)
          if review == nil then
            next()
            return
          end
          store.transaction({
            storage_root = opts.storage_root,
            session_id = opts.session_id or plan.session_id,
            mutate = function(document)
              local latest = find_attempt(document, attempt.id)
              if latest == nil then
                return contracts.err("attempt_not_found", "publication attempt does not exist")
              end
              latest.pending_review = vim.deepcopy(review)
              latest.updated_at = schema.now()
              latest.state = attempt_state(latest)
              return contracts.ok({ document = document, value = { attempt = latest } })
            end,
          }, function(result)
            if not result.ok then
              callback(result)
              return
            end
            next()
          end)
        end
        local function finish(batch_ops)
          local function done(claimed)
            M.apply_acknowledgements(base, function()
              M.get_attempt(base, function(latest)
                if not latest.ok then
                  callback(latest)
                  return
                end
                callback(contracts.ok({
                  pending = true,
                  attempt = latest.value,
                  pending_review = latest.value.pending_review or pending_review,
                  deferred = deferred,
                  batch = claimed or {},
                }))
              end)
            end)
          end
          local function send_claimed(send)
            if pending_review ~= nil then
              local review_id = pending_review.id or pending_review.rest_id or pending_review.review_id
              if #send == 0 then
                done(send)
                return
              end
              return require("review.providers.github_write").send_pending_comments(
                send,
                review_id,
                context_value,
                opts.transport,
                function(result)
                  if not result.ok then
                    callback(result)
                    return
                  end
                  acknowledge_pending_batch(base, send, result.value.bindings, review_id, function()
                    done(send)
                  end)
                end
              )
            end
            return require("review.providers.github_write").send_batch(
              send,
              context_value,
              opts.transport,
              function(result)
                if not result.ok then
                  callback(result)
                  return
                end
                local review = result.value.review or {}
                remember(review, function()
                  acknowledge_pending_batch(
                    base,
                    send,
                    result.value.bindings,
                    review.rest_id,
                    function()
                      done(send)
                    end
                  )
                end)
              end
            )
          end
          local claimed = {}
          local index = 1
          local function claim_next()
            if index > #batch_ops then
              send_claimed(claimed)
              return
            end
            local operation = batch_ops[index]
            index = index + 1
            M.claim_operation(vim.tbl_extend("force", {}, base, {
              operation_id = operation.id,
            }), function(result)
              if not result.ok then
                callback(result)
                return
              end
              if result.value.value.send then
                claimed[#claimed + 1] = operation
              end
              claim_next()
            end)
          end
          claim_next()
        end
        if #batch == 0 and pending_review ~= nil then
          finish({})
          return
        end
        finish(batch)
      end)
    end

    local reuse = opts.reuse_review
    if reuse == nil and opts.reuse_review_id ~= nil then
      reuse = { id = opts.reuse_review_id }
    end
    if reuse ~= nil then
      begin(reuse)
      return
    end
    if opts.create_new == true then
      begin(nil)
      return
    end
    M.list_pending_reviews({
      transport = opts.transport,
      locator = locator,
      account = context_value.account,
    }, function(listed)
      if not listed.ok then
        callback(listed)
        return
      end
      if #listed.value.reviews > 0 then
        callback(contracts.err(
          "pending_review_exists",
          "an existing pending review must be explicitly reused or a new one explicitly requested",
          { reviews = listed.value.reviews, account = listed.value.account }
        ))
        return
      end
      begin(nil)
    end)
  end)
end

function M.submit_pending(opts, callback)
  opts = opts or {}
  local root = store.resolve_root(opts)
  if not root.ok then
    callback(root)
    return nil
  end
  local session_id = opts.session_id or opts.session
  local loaded = store.read_session({ storage_root = root.value, session_id = session_id })
  if not loaded.ok then
    callback(loaded)
    return nil
  end
  opts.session_id = session_id
  local attempt = find_attempt(loaded.value, opts.attempt_id)
  if not attempt then
    callback(contracts.err("attempt_not_found", "publication attempt does not exist"))
    return nil
  end
  if attempt.mode ~= "pending" then
    callback(contracts.err("invalid_state", "attempt is not a pending review plan", {
      attempt_id = attempt.id,
    }))
    return nil
  end
  if attempt.submitted == true then
    callback(contracts.err("invalid_state", "pending review attempt was already submitted", {
      attempt_id = attempt.id,
    }))
    return nil
  end
  return resolve_context(opts, function(context)
    if not context.ok then
      callback(context)
      return
    end
    local context_value = vim.deepcopy(context.value)
    context_value.authorized = true
    context_value.event = opts.event or attempt.intended_event or attempt.event or "COMMENT"
    context_value.review_body = attempt.review_body
    local revision_plan = {
      revision = { head_oid = attempt.head_oid, base_oid = attempt.base_oid },
    }
    local fresh = M.validate_plan(revision_plan, context_value)
    if not fresh.ok then
      callback(fresh)
      return
    end
    local scope = attempt.selection or {}
    local rebuilt = M.build_plan({
      session_id = session_id,
      storage_root = root.value,
      repository = opts.repository,
      context = context_value,
      selected_thread_ids = scope.thread_ids or {},
      selected_comment_ids = scope.comment_ids or {},
      include_summary = scope.include_summary == true,
      all_candidates = scope.all_candidates == true,
      event = attempt.intended_event or attempt.event,
    })
    if not rebuilt.ok then
      callback(rebuilt)
      return
    end
    local fresh_by_key = {}
    for _, operation in ipairs(rebuilt.value.operations or {}) do
      fresh_by_key[M.operation_key(operation)] = operation
    end
    for _, operation in ipairs(attempt.operations or {}) do
      local current = fresh_by_key[M.operation_key(operation)]
      if current == nil then
        callback(contracts.err("plan_stale", "pending feedback no longer exists in the current plan", {
          reason = "operation_missing",
          operation_id = operation.id,
        }))
        return
      end
      if current.payload_hash ~= operation.payload_hash then
        callback(contracts.err("plan_stale", "pending feedback changed after the plan was prepared", {
          reason = "payload_changed",
          operation_id = operation.id,
          planned_hash = operation.payload_hash,
          current_hash = current.payload_hash,
        }))
        return
      end
    end
    local pending_review = attempt.pending_review or {}
    local review_id = pending_review.id or pending_review.rest_id or pending_review.review_id
      or opts.review_id
    if review_id == nil then
      callback(contracts.err("invalid_state", "pending attempt has no tracked review ID", {
        attempt_id = attempt.id,
      }))
      return
    end
    if opts.transport == nil then
      callback(contracts.err("invalid_request", "pending submission requires an explicit transport"))
      return nil
    end
    return require("review.providers.github_write").submit_review(
      review_id,
      context_value,
      opts.transport,
      function(submitted_review)
        if not submitted_review.ok then
          callback(submitted_review)
          return
        end
        local transaction = store.transaction({
          storage_root = root.value,
          session_id = session_id,
          request_id = opts.request_id,
          mutate = function(document)
            local latest = find_attempt(document, attempt.id)
            if not latest then
              return contracts.err("attempt_not_found", "publication attempt does not exist")
            end
            latest.submitted = true
            latest.submitted_at = schema.now()
            latest.submission_review = vim.deepcopy(submitted_review.value.review or {})
            latest.updated_at = schema.now()
            for _, operation in ipairs(latest.operations or {}) do
              if operation.deferred == true then
                operation.deferred = nil
                operation.state = "planned"
              end
            end
            latest.state = attempt_state(latest)
            return contracts.ok({ document = document, value = { attempt = latest } })
          end,
        }, function(marked)
          if not marked.ok then
            callback(marked)
            return
          end
          execute_operations(
            opts,
            context_value,
            marked.value.value.attempt.operations,
            marked.value.value.attempt,
            callback
          )
        end)
        return transaction
      end
    )
  end)
end

function M.unresolved_operations(opts)
  opts = opts or {}
  local root = store.resolve_root(opts)
  if not root.ok then
    return root
  end
  local loaded = store.read_session({
    storage_root = root.value,
    session_id = opts.session_id or opts.session,
  })
  if not loaded.ok then
    return loaded
  end
  local unresolved = {}
  for _, attempt in ipairs(loaded.value.publication_attempts or {}) do
    for _, operation in ipairs(attempt.operations or {}) do
      if operation.state == "in_flight" or operation.state == "uncertain" then
        unresolved[#unresolved + 1] = {
          attempt_id = attempt.id,
          operation_id = operation.id,
          kind = operation.kind,
          state = operation.state,
          mode = attempt.mode,
        }
      end
    end
  end
  return contracts.ok(unresolved)
end

local function guard_unresolved(opts, callback)
  local unresolved = M.unresolved_operations(opts)
  if not unresolved.ok then
    callback(unresolved)
    return false
  end
  if #unresolved.value > 0 then
    callback(contracts.err(
      "reconciliation_required",
      "resolve uncertain publication operations before creating or sending another plan",
      { operations = unresolved.value }
    ))
    return false
  end
  return true
end

function M.submit(opts, callback)
  opts = opts or {}
  local plan = opts.plan
  if type(plan) ~= "table" or type(plan.operations) ~= "table" then
    callback(contracts.err("invalid_request", "publication submit requires a plan"))
    return nil
  end
  return resolve_context(opts, function(context)
    if not context.ok then
      callback(context)
      return
    end
    local context_value = vim.deepcopy(context.value)
    context_value.authorized = true
    context_value.event = plan.event or context_value.event
    local revalidated = M.revalidate({
      plan = plan,
      selection = opts.selection,
      context = context_value,
      session_id = opts.session_id or plan.session_id,
      storage_root = opts.storage_root,
      repository = opts.repository,
      event = opts.event,
    })
    if not revalidated.ok then
      callback(revalidated)
      return
    end
    if opts.dry_run == true then
      callback(contracts.ok({
        dry_run = true,
        plan = plan,
        operations = revalidated.value.operations,
        destination = plan.destination,
        revision = plan.revision,
        event = plan.event,
      }))
      return
    end
    if not guard_unresolved({
      session_id = opts.session_id or plan.session_id,
      storage_root = opts.storage_root,
      repository = opts.repository,
    }, callback) then
      return
    end
    if opts.transport == nil then
      callback(contracts.err("invalid_request", "publication writes require an explicit transport"))
      return
    end
    local attempt_plan = vim.deepcopy(plan)
    attempt_plan.operations = revalidated.value.operations
    M.begin_attempt(attempt_plan, {
      session_id = opts.session_id or plan.session_id,
      storage_root = opts.storage_root,
      repository = opts.repository,
      request_id = opts.request_id,
      expected_generation = opts.expected_generation,
    }, function(began)
      if not began.ok then
        callback(began)
        return
      end
      execute_operations(
        opts,
        context_value,
        revalidated.value.operations,
        began.value.attempt,
        callback
      )
    end)
  end)
end


return M
