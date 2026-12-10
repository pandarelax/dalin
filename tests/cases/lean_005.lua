-- LP-05: typed GraphQL input and documented review-create binding.

local contracts = require("review.contracts")
local lean = require("tests.fixtures.lean")
local write = require("review.providers.github_write")
local transport_mod = require("review.providers.github_transport")

local function context()
  return {
    authorized = true,
    hostname = "github.com",
    owner = "base",
    repo = "repo",
    number = 1,
    head_oid = "head",
    event = "COMMENT",
  }
end

local function operation(id, body)
  return {
    id = id,
    kind = "inline_comment",
    payload = {
      path = "a.txt",
      body = body,
      line = 3,
      side = "RIGHT",
    },
  }
end

return {
  {
    name = "GraphQL uses a typed JSON request body and surfaces GraphQL errors",
    tags = { "LP-05" },
    run = function(ctx)
      lean.with_cleanup(function()
        local captured = nil
        local transport = transport_mod.new({
          exec = function(command, opts, on_exit)
            captured = { command = command, opts = opts }
            on_exit({ code = 0, stdout = '{"data":{"viewer":{"login":"me"}}}', stderr = "" })
            return { kill = function() end }
          end,
        })
        local result = lean.await(ctx, function(opts, done)
          return transport.graphql(
            "query($threadId: ID!) { node(id: $threadId) { id } }",
            { threadId = "PRRT_1", input = { body = "line one\nline two" } },
            {},
            done
          )
        end)
        ctx.truthy(result.ok, vim.inspect(result.error))
        ctx.truthy(vim.tbl_contains(captured.command, "--input"))
        local body = vim.json.decode(captured.opts.stdin)
        ctx.eq(body.query, "query($threadId: ID!) { node(id: $threadId) { id } }")
        ctx.eq(body.variables.threadId, "PRRT_1")
        ctx.eq(body.variables.input.body, "line one\nline two")

        local errored = transport_mod.new({
          exec = function(_, _, on_exit)
            on_exit({ code = 0, stdout = '{"errors":[{"message":"bad query"}]}', stderr = "" })
            return { kill = function() end }
          end,
        })
        local failure = lean.await(ctx, function(opts, done)
          return errored.graphql("query { viewer { login } }", {}, {}, done)
        end)
        ctx.eq(failure.error.code, "provider_error")
        ctx.eq(failure.error.details.errors[1].message, "bad query")
      end)
    end,
  },
  {
    name = "documented review response without comments binds through a separate comment listing",
    tags = { "LP-05" },
    run = function(ctx)
      lean.with_cleanup(function()
        local calls = { writes = {}, reads = {} }
        local transport = {
          rest_write = function(method, path, body, opts, callback)
            calls.writes[#calls.writes + 1] = { method = method, path = path, body = body }
            callback(contracts.ok({
              data = { id = 42, node_id = "PRR_42", state = "COMMENTED", html_url = "review-url" },
            }))
          end,
          rest_get = function(path, opts, callback)
            calls.reads[#calls.reads + 1] = { path = path, opts = opts }
            callback(contracts.ok({
              data = {
                {
                  id = 1001,
                  node_id = "PRRC_1001",
                  path = "a.txt",
                  body = "first body",
                  line = 3,
                  side = "RIGHT",
                  html_url = "comment-url",
                },
              },
            }))
          end,
        }
        local result = lean.await(ctx, function(opts, done)
          return write.send_batch({
            operation("o_00000000000000000000000000000001", "first body"),
          }, context(), transport, done)
        end)
        ctx.truthy(result.ok, vim.inspect(result.error))
        ctx.eq(result.value.review.rest_id, "42")
        ctx.eq(result.value.bindings[1].acknowledged, true)
        ctx.eq(result.value.bindings[1].remote.rest_id, "1001")
        ctx.eq(result.value.bindings[1].remote.node_id, "PRRC_1001")
        ctx.eq(calls.writes[1].body.comments[1].line, 3)
        ctx.eq(
          calls.reads[1].path,
          "/repos/base/repo/pulls/1/reviews/42/comments?per_page=100"
        )
      end)
    end,
  },
  {
    name = "missing review identity or comment listing failure stays explicitly uncertain",
    tags = { "LP-05" },
    run = function(ctx)
      lean.with_cleanup(function()
        local missing_id = {
          rest_write = function(_, _, _, _, callback)
            callback(contracts.ok({ data = { node_id = "PRR_no_id", state = "COMMENTED" } }))
          end,
          rest_get = function()
            error("should not list without a review id")
          end,
        }
        local missing = lean.await(ctx, function(opts, done)
          return write.send_batch({
            operation("o_00000000000000000000000000000002", "missing id"),
          }, context(), missing_id, done)
        end)
        ctx.truthy(missing.ok)
        ctx.eq(missing.value.bindings[1].acknowledged, false)
        ctx.eq(missing.value.bindings[1].uncertain, true)
        ctx.eq(missing.value.bindings[1].reason, "comment_listing_failed")

        local failed_listing = {
          rest_write = function(_, _, _, _, callback)
            callback(contracts.ok({ data = { id = 43, node_id = "PRR_43" } }))
          end,
          rest_get = function(_, _, callback)
            callback(contracts.err("provider_error", "listing failed"))
          end,
        }
        local failed = lean.await(ctx, function(opts, done)
          return write.send_batch({
            operation("o_00000000000000000000000000000003", "listing failure"),
          }, context(), failed_listing, done)
        end)
        ctx.truthy(failed.ok)
        ctx.eq(failed.value.bindings[1].uncertain, true)
        ctx.eq(failed.value.bindings[1].reason, "comment_listing_failed")
      end)
    end,
  },
}
