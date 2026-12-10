-- Journal-controlled GitHub write adapter. It never runs unless the caller
-- supplies an explicit authorized publication execution context, and it only
-- sends provider API calls (no Git checkout/push/retarget operations).

local contracts = require("review.contracts")

local M = {}

local function authorized(context)
  if type(context) ~= "table" or context.authorized ~= true then
    return contracts.err("authorization_required", "publication write context is not authorized")
  end
  if type(context.hostname) ~= "string" or type(context.owner) ~= "string"
    or type(context.repo) ~= "string" or type(context.number) ~= "number"
  then
    return contracts.err("invalid_request", "publication destination is incomplete")
  end
  return nil
end

local function base_path(context)
  return ("/repos/%s/%s/pulls/%d"):format(context.owner, context.repo, context.number)
end

local function rest_id(value)
  if type(value) == "string" then
    return value
  end
  if type(value) == "number" then
    return string.format("%.0f", value)
  end
  return nil
end

local function bind_comment(data)
  if type(data) ~= "table" then
    return nil
  end
  return {
    rest_id = rest_id(data.id),
    node_id = data.node_id,
    url = data.html_url,
  }
end

local function comment_payload(operation, context)
  local payload = operation.payload or {}
  local value = {
    path = payload.path,
    body = payload.body,
    line = payload.line,
    side = payload.side or "RIGHT",
    commit_id = payload.commit_id or context.head_oid,
  }
  if payload.start_line ~= nil and payload.start_line ~= payload.line then
    value.start_line = payload.start_line
    value.start_side = payload.side or "RIGHT"
  end
  return value
end

local function comment_matches(operation, comment)
  local payload = operation.payload or {}
  if comment.path ~= payload.path or comment.body ~= payload.body then
    return false
  end
  if comment.line ~= nil and payload.line ~= nil and comment.line ~= payload.line then
    return false
  end
  if comment.side ~= nil and payload.side ~= nil and comment.side ~= payload.side then
    return false
  end
  return true
end

local function bind_operations(operations, returned, review_id)
  local bindings = {}
  local used = {}
  for _, operation in ipairs(operations) do
    local match = nil
    local matches = 0
    for index, comment in ipairs(returned or {}) do
      if not used[index] and comment_matches(operation, comment) then
        match = comment
        matches = matches + 1
      end
    end
    if matches == 1 then
      for index, comment in ipairs(returned or {}) do
        if comment == match then
          used[index] = true
        end
      end
      bindings[#bindings + 1] = {
        operation_id = operation.id,
        acknowledged = true,
        remote = bind_comment(match),
        review_id = review_id,
      }
    else
      bindings[#bindings + 1] = {
        operation_id = operation.id,
        acknowledged = false,
        uncertain = true,
        reason = matches > 1 and "ambiguous_response_binding" or "missing_response_binding",
        review_id = review_id,
      }
    end
  end
  return bindings
end

function M.send_batch(operations, context, transport, callback)
  local auth_error = authorized(context)
  if auth_error then
    callback(auth_error)
    return nil
  end
  local comments = {}
  for _, operation in ipairs(operations) do
    if operation.kind ~= "inline_comment" then
      callback(contracts.err("invalid_request", "batch review can contain only inline comments"))
      return nil
    end
    comments[#comments + 1] = comment_payload(operation, context)
  end
  local review_body = {
    commit_id = context.head_oid,
    body = context.review_body or "",
    comments = comments,
  }
  if context.pending ~= true then
    review_body.event = context.event or "COMMENT"
  end
  return transport.rest_write("POST", base_path(context) .. "/reviews", review_body, {
    hostname = context.hostname,
  }, function(result)
    if not result.ok then
      callback(result)
      return
    end
    local data = result.value.data or {}
    local review_id = rest_id(data.id)
    local review = {
      rest_id = review_id,
      node_id = data.node_id,
      state = data.state,
      url = data.html_url,
    }
    local function finish(returned, listing_error)
      local bindings = bind_operations(operations, returned, review_id)
      if listing_error ~= nil then
        for _, binding in ipairs(bindings) do
          if binding.acknowledged ~= true then
            binding.reason = "comment_listing_failed"
          end
        end
      end
      callback(contracts.ok({ review = review, bindings = bindings }))
    end
    if type(data.comments) == "table" and #data.comments > 0 then
      finish(data.comments)
      return
    end
    if review_id == nil then
      finish({}, "missing_review_id")
      return
    end
    return transport.rest_get(
      base_path(context) .. "/reviews/" .. review_id .. "/comments?per_page=100",
      { hostname = context.hostname, paginate = true },
      function(listed)
        if not listed.ok then
          finish({}, listed.error)
          return
        end
        local data_list = listed.value.data or {}
        local values = data_list
        if data_list[1] ~= nil and type(data_list[1]) == "table" and data_list[1].id == nil then
          values = {}
          for _, page in ipairs(data_list) do
            for _, comment in ipairs(page) do
              values[#values + 1] = comment
            end
          end
        end
        finish(values)
      end
    )
  end)
end

function M.send_summaries(operations, context, transport, callback)
  local auth_error = authorized(context)
  if auth_error then
    callback(auth_error)
    return nil
  end
  local bodies = {}
  for _, operation in ipairs(operations) do
    if operation.kind ~= "summary" then
      callback(contracts.err("invalid_request", "summary batch can contain only summary operations"))
      return nil
    end
    bodies[#bodies + 1] = (operation.payload and operation.payload.body) or ""
  end
  return transport.rest_write("POST", base_path(context) .. "/reviews", {
    commit_id = context.head_oid,
    event = context.event or "COMMENT",
    body = table.concat(bodies, "\n\n"),
  }, {
    hostname = context.hostname,
  }, function(result)
    if not result.ok then
      callback(result)
      return
    end
    local data = result.value.data or {}
    local review_id = rest_id(data.id)
    local bindings = {}
    for _, operation in ipairs(operations) do
      bindings[#bindings + 1] = {
        operation_id = operation.id,
        acknowledged = true,
        remote = {
          node_id = data.node_id,
          rest_id = review_id,
          url = data.html_url,
        },
        review_id = review_id,
      }
    end
    callback(contracts.ok({
      review = {
        rest_id = review_id,
        node_id = data.node_id,
        state = data.state,
        url = data.html_url,
      },
      bindings = bindings,
    }))
  end)
end

function M.send_pending_comments(operations, review_id, context, transport, callback)
  local auth_error = authorized(context)
  if auth_error then
    callback(auth_error)
    return nil
  end
  local bindings = {}
  local index = 1
  local failed = nil
  local function step()
    if failed ~= nil then
      callback(failed)
      return
    end
    if index > #operations then
      callback(contracts.ok({
        review = { rest_id = tostring(review_id), pending = true },
        bindings = bindings,
      }))
      return
    end
    local operation = operations[index]
    index = index + 1
    return transport.rest_write(
      "POST",
      base_path(context) .. "/reviews/" .. tostring(review_id) .. "/comments",
      comment_payload(operation, context),
      { hostname = context.hostname },
      function(result)
        if not result.ok then
          failed = result
          step()
          return
        end
        bindings[#bindings + 1] = {
          operation_id = operation.id,
          acknowledged = true,
          remote = bind_comment(result.value.data),
          review_id = tostring(review_id),
        }
        step()
      end
    )
  end
  step()
  return nil
end

function M.submit_review(review_id, context, transport, callback)
  local auth_error = authorized(context)
  if auth_error then
    callback(auth_error)
    return nil
  end
  return transport.rest_write(
    "POST",
    base_path(context) .. "/reviews/" .. tostring(review_id) .. "/events",
    {
      event = context.event or "COMMENT",
      body = context.review_body or "",
    },
    { hostname = context.hostname },
    function(result)
      if not result.ok then
        callback(result)
        return
      end
      local data = result.value.data or {}
      callback(contracts.ok({
        review = {
          rest_id = rest_id(data.id) or tostring(review_id),
          node_id = data.node_id,
          state = data.state,
          url = data.html_url,
        },
      }))
    end
  )
end

function M.send_file_comment(operation, context, transport, callback)
  local auth_error = authorized(context)
  if auth_error then
    callback(auth_error)
    return nil
  end
  local payload = operation.payload or {}
  return transport.rest_write("POST", base_path(context) .. "/comments", {
    path = payload.path,
    body = payload.body,
    commit_id = payload.commit_id or context.head_oid,
    subject_type = "file",
  }, {
    hostname = context.hostname,
  }, function(result)
    if not result.ok then
      callback(result)
      return
    end
    callback(contracts.ok({
      operation_id = operation.id,
      acknowledged = true,
      remote = bind_comment(result.value.data),
      subject_type = "file",
    }))
  end)
end

function M.send_reply(operation, context, transport, callback)
  local auth_error = authorized(context)
  if auth_error then
    callback(auth_error)
    return nil
  end
  local payload = operation.payload or {}
  if payload.comment_rest_id == nil then
    callback(contracts.err("id_family_mismatch", "REST reply requires the root comment REST ID", {
      thread_node_id = payload.thread_node_id,
    }))
    return nil
  end
  return transport.rest_write(
    "POST",
    base_path(context) .. "/comments/" .. payload.comment_rest_id .. "/replies",
    { body = payload.body },
    { hostname = context.hostname },
    function(result)
      if not result.ok then
        callback(result)
        return
      end
      callback(contracts.ok({
        operation_id = operation.id,
        acknowledged = true,
        remote = bind_comment(result.value.data),
        thread_node_id = payload.thread_node_id,
      }))
    end
  )
end

function M.send_edit(operation, context, transport, callback)
  local auth_error = authorized(context)
  if auth_error then
    callback(auth_error)
    return nil
  end
  local payload = operation.payload or {}
  if payload.comment_rest_id == nil then
    callback(contracts.err("id_family_mismatch", "REST edit requires the comment REST ID", {
      comment_node_id = payload.comment_node_id,
    }))
    return nil
  end
  return transport.rest_write("PATCH", "/repos/" .. context.owner .. "/" .. context.repo
    .. "/pulls/comments/" .. payload.comment_rest_id, {
    body = payload.body,
  }, { hostname = context.hostname }, function(result)
    if not result.ok then
      callback(result)
      return
    end
    callback(contracts.ok({
      operation_id = operation.id,
      acknowledged = true,
      remote = bind_comment(result.value.data),
    }))
  end)
end

function M.send_resolution(operation, context, transport, callback)
  local auth_error = authorized(context)
  if auth_error then
    callback(auth_error)
    return nil
  end
  local payload = operation.payload or {}
  if payload.thread_node_id == nil then
    callback(contracts.err("id_family_mismatch", "thread resolution requires a GraphQL thread node ID"))
    return nil
  end
  local mutation = payload.resolved
      and "mutation($threadId: ID!) { resolveReviewThread(input: {threadId: $threadId}) { thread { id isResolved } } }"
    or "mutation($threadId: ID!) { unresolveReviewThread(input: {threadId: $threadId}) { thread { id isResolved } } }"
  return transport.graphql(mutation, { threadId = payload.thread_node_id }, {
    hostname = context.hostname,
  }, function(result)
    if not result.ok then
      callback(result)
      return
    end
    callback(contracts.ok({
      operation_id = operation.id,
      acknowledged = true,
      remote = {
        node_id = payload.thread_node_id,
        resolved = payload.resolved == true,
      },
    }))
  end)
end

function M.send_operation(operation, context, transport, callback)
  if operation.kind == "file_comment" then
    return M.send_file_comment(operation, context, transport, callback)
  elseif operation.kind == "reply" then
    return M.send_reply(operation, context, transport, callback)
  elseif operation.kind == "edit_comment" then
    return M.send_edit(operation, context, transport, callback)
  elseif operation.kind == "resolve_thread" then
    return M.send_resolution(operation, context, transport, callback)
  elseif operation.kind == "summary" then
    callback(contracts.err("invalid_request", "summary operations must be sent as a batch"))
    return nil
  elseif operation.kind == "inline_comment" then
    callback(contracts.err("invalid_request", "inline comments must be sent as a review batch"))
    return nil
  end
  callback(contracts.err("invalid_request", "unsupported publication operation", {
    kind = operation.kind,
  }))
  return nil
end

return M
