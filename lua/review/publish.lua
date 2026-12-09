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
        }, "independent")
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
              }, "independent")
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
  return contracts.ok({
    schema = "efiew.publication-plan/1",
    id = ids.new("p"),
    payload_hash = hash(plan_payload),
    destination = plan_payload.destination,
    revision = plan_payload.revision,
    event = plan_payload.event,
    operations = operations,
    blocked = blocked_items,
    summary = summary,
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
  for _, operation in ipairs(attempt.operations or {}) do
    if operation.state == "acknowledged" then
      acknowledged = acknowledged + 1
    elseif operation.state == "uncertain" then
      uncertain = uncertain + 1
    elseif operation.state == "failed" then
      failed = failed + 1
    end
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
  if acknowledged > 0 or failed > 0 then
    return "in_flight"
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
      local attempt = {
        id = ids.new("p"),
        state = "planned",
        plan_id = plan.id,
        target_revision_id = document.current_revision_id,
        head_oid = plan.revision and plan.revision.head_oid,
        base_oid = plan.revision and plan.revision.base_oid,
        event = plan.event,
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


return M
