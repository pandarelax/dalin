-- EFW-030 coverage: authorized provider writes, batch/file/reply/edit/resolve
-- endpoint shapes, identity binding, errors, and ID-family separation.

local contracts = require("review.contracts")
local github_write = require("review.providers.github_write")

local function with_cleanup(fn)
  local cleanups = {}
  local function defer(cleanup)
    cleanups[#cleanups + 1] = cleanup
  end
  local ok, err = xpcall(function()
    fn(defer)
  end, debug.traceback)
  for index = #cleanups, 1, -1 do
    pcall(cleanups[index])
  end
  if not ok then
    error(err, 0)
  end
end

local function context(opts)
  opts = opts or {}
  return {
    authorized = opts.authorized ~= false,
    hostname = "github.com",
    owner = "base",
    repo = "repo",
    number = 1,
    head_oid = "head-sha",
    account = "me",
    event = "COMMENT",
  }
end

local function fake_transport(handler)
  local calls = {}
  local transport = {}
  function transport.rest_write(method, path, body, opts, callback)
    calls[#calls + 1] = { kind = "rest", method = method, path = path, body = body, opts = opts }
    callback(handler("rest", method, path, body))
    return { cancel = function() return true end }
  end
  function transport.graphql(query, variables, opts, callback)
    calls[#calls + 1] = { kind = "graphql", query = query, variables = variables, opts = opts }
    callback(handler("graphql", query, variables))
    return { cancel = function() return true end }
  end
  return transport, calls
end

local function op(id, kind, payload)
  return { id = id, kind = kind, payload = payload, payload_hash = "sha256:" .. id }
end

local function await(fn)
  local done = false
  local result = nil
  fn(function(value)
    result = value
    done = true
  end)
  vim.wait(5000, function()
    return done
  end, 10)
  return result
end

return {
  {
    name = "batch inline reviews bind each returned identity and expose ambiguous responses",
    tags = { "EFW-030", "M5" },
    run = function(ctx)
      local operations = {
        op("o1", "inline_comment", { path = "a.txt", body = "one", line = 3, side = "RIGHT", commit_id = "head-sha" }),
        op("o2", "inline_comment", { path = "a.txt", body = "two", start_line = 2, line = 3, side = "RIGHT" }),
      }
      local transport, calls = fake_transport(function(kind)
        if kind == "rest" then
          return contracts.ok({
            data = {
              id = 111,
              node_id = "PRR_review",
              state = "COMMENTED",
              comments = {
                { id = 1001, node_id = "PRRC_1", path = "a.txt", body = "one", html_url = "url1" },
                { id = 1002, node_id = "PRRC_2", path = "a.txt", body = "two", html_url = "url2" },
              },
            },
          })
        end
        return contracts.ok({ data = {} })
      end)
      local result = await(function(done)
        return github_write.send_batch(operations, context(), transport, done)
      end)
      ctx.truthy(result.ok, "batch")
      ctx.eq(result.value.review.rest_id, "111")
      ctx.eq(result.value.bindings[1].operation_id, "o1")
      ctx.eq(result.value.bindings[1].remote.rest_id, "1001")
      ctx.eq(result.value.bindings[1].remote.node_id, "PRRC_1")
      ctx.eq(result.value.bindings[2].remote.rest_id, "1002")
      local call = calls[1]
      ctx.eq(call.method, "POST")
      ctx.eq(call.path, "/repos/base/repo/pulls/1/reviews")
      ctx.eq(call.body.commit_id, "head-sha")
      ctx.eq(call.body.comments[1].line, 3)
      ctx.eq(call.body.comments[1].side, "RIGHT")
      ctx.eq(call.body.comments[2].start_line, 2)

      local ambiguous_transport = fake_transport(function()
        return contracts.ok({
          data = {
            id = 112,
            comments = {
              { id = 2001, path = "a.txt", body = "one" },
            },
          },
        })
      end)
      local ambiguous = await(function(done)
        return github_write.send_batch(operations, context(), ambiguous_transport, done)
      end)
      ctx.eq(ambiguous.value.bindings[1].acknowledged, true)
      ctx.eq(ambiguous.value.bindings[2].acknowledged, false)
      ctx.eq(ambiguous.value.bindings[2].uncertain, true)
      ctx.eq(ambiguous.value.bindings[2].reason, "missing_response_binding")
      ctx.eq(ambiguous.value.bindings[2].remote, nil)
    end,
  },

  {
    name = "file/reply/edit/resolve use the right endpoints and never swap ID families",
    tags = { "EFW-030", "M5" },
    run = function(ctx)
      local transport, calls = fake_transport(function(kind, method, path)
        if kind == "graphql" then
          return contracts.ok({
            data = {
              resolveReviewThread = {
                thread = { id = "PRRT_thread", isResolved = true },
              },
            },
          })
        end
        return contracts.ok({
          data = {
            id = 3001,
            node_id = "PRRC_new",
            html_url = "url",
            body = "body",
          },
        })
      end)

      local file_comment = op("o-file", "file_comment", {
        path = "a.txt",
        body = "file subject",
        commit_id = "head-sha",
      })
      local file = await(function(done)
        return github_write.send_operation(file_comment, context(), transport, done)
      end)
      ctx.truthy(file.ok, "file comment")
      ctx.eq(calls[1].kind, "rest")
      ctx.eq(calls[1].path, "/repos/base/repo/pulls/1/comments")
      ctx.eq(calls[1].body.subject_type, "file")

      local reply = await(function(done)
        return github_write.send_operation(op("o-reply", "reply", {
          thread_node_id = "PRRT_thread",
          comment_rest_id = "444",
          body = "reply body",
        }), context(), transport, done)
      end)
      ctx.truthy(reply.ok, "reply")
      ctx.eq(calls[2].path, "/repos/base/repo/pulls/1/comments/444/replies")
      ctx.eq(calls[2].body.body, "reply body")
      ctx.neq(calls[2].variables, "PRRT_thread")

      local missing_rest = await(function(done)
        return github_write.send_operation(op("o-missing", "reply", {
          thread_node_id = "PRRT_thread",
          body = "no rest id",
        }), context(), transport, done)
      end)
      ctx.eq(missing_rest.error.code, "id_family_mismatch")

      local edit = await(function(done)
        return github_write.send_operation(op("o-edit", "edit_comment", {
          comment_node_id = "PRRC_node",
          comment_rest_id = "555",
          body = "edited",
        }), context(), transport, done)
      end)
      ctx.truthy(edit.ok, "edit")
      ctx.eq(calls[3].method, "PATCH")
      ctx.eq(calls[3].path, "/repos/base/repo/pulls/comments/555")
      ctx.eq(calls[3].body.body, "edited")

      local edit_missing = await(function(done)
        return github_write.send_operation(op("o-edit-missing", "edit_comment", {
          comment_node_id = "PRRC_node",
          body = "edited",
        }), context(), transport, done)
      end)
      ctx.eq(edit_missing.error.code, "id_family_mismatch")

      local resolve = await(function(done)
        return github_write.send_operation(op("o-resolve", "resolve_thread", {
          thread_node_id = "PRRT_thread",
          resolved = true,
        }), context(), transport, done)
      end)
      ctx.truthy(resolve.ok, "resolve")
      ctx.eq(calls[4].kind, "graphql")
      ctx.match(calls[4].query, "resolveReviewThread")
      ctx.eq(calls[4].variables.threadId, "PRRT_thread")

      local unresolve = await(function(done)
        return github_write.send_operation(op("o-unresolve", "resolve_thread", {
          thread_node_id = "PRRT_thread",
          resolved = false,
        }), context(), transport, done)
      end)
      ctx.truthy(unresolve.ok, "unresolve")
      ctx.match(calls[5].query, "unresolveReviewThread")
    end,
  },

  {
    name = "writes require an explicit authorized context and propagate provider errors",
    tags = { "EFW-030", "M5" },
    run = function(ctx)
      local transport, calls = fake_transport(function()
        return contracts.err("permission_denied", "denied", { status = 403 })
      end)
      local unauthorized = await(function(done)
        return github_write.send_batch({
          op("o1", "inline_comment", { path = "a.txt", body = "one", line = 1, side = "RIGHT" }),
        }, context({ authorized = false }), transport, done)
      end)
      ctx.eq(unauthorized.error.code, "authorization_required")
      ctx.eq(#calls, 0, "no transport call when unauthorized")

      local denied = await(function(done)
        return github_write.send_operation(op("o-reply", "reply", {
          thread_node_id = "PRRT",
          comment_rest_id = "1",
          body = "x",
        }), context(), transport, done)
      end)
      ctx.eq(denied.error.code, "permission_denied")
      ctx.eq(denied.error.details.status, 403)

      local cancelled_transport = fake_transport(function()
        return contracts.err("cancelled", "cancelled", { uncertain = true, in_flight = true })
      end)
      local cancelled = await(function(done)
        return github_write.send_file_comment(
          op("o-file", "file_comment", { path = "a.txt", body = "x" }),
          context(),
          cancelled_transport,
          done
        )
      end)
      ctx.eq(cancelled.error.code, "cancelled")
      ctx.eq(cancelled.error.details.uncertain, true)
    end,
  },
}
