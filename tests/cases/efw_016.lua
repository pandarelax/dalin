-- EFW-016 coverage: complete pagination, independent resolved/outdated flags,
-- lossless identities, activity summaries, and incomplete traversal metadata.

local conversations = require("review.providers.github_conversations")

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

local function comment(id, index, extra)
  local value = {
    id = "graphql_" .. id,
    databaseId = tostring(100000 + index),
    body = "comment " .. index,
    createdAt = "2026-12-09T10:00:00Z",
    updatedAt = "2026-12-09T10:00:00Z",
    path = "src/file.lua",
    line = index,
    originalLine = index,
    diffSide = "RIGHT",
    author = { login = "reviewer" },
    originalCommit = { oid = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa" },
    commit = { oid = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb" },
  }
  for key, entry in pairs(extra or {}) do
    value[key] = entry
  end
  return value
end

local function big_comments()
  local nodes = {}
  for index = 1, 100 do
    nodes[index] = comment("t1c" .. index, index)
  end
  return {
    pageInfo = { hasNextPage = true, endCursor = "comment-page-2" },
    nodes = nodes,
  }
end

local function thread(id, index, extra)
  local value = {
    id = "thread_" .. id,
    isResolved = false,
    isOutdated = false,
    path = "src/file.lua",
    diffSide = "RIGHT",
    startDiffSide = "RIGHT",
    line = index,
    startLine = index,
    originalLine = index,
    originalStartLine = index,
    comments = {
      pageInfo = { hasNextPage = false, endCursor = nil },
      nodes = { comment(id, index) },
    },
  }
  for key, entry in pairs(extra or {}) do
    value[key] = entry
  end
  return value
end

local function fake_transport(options)
  options = options or {}
  local transport = {}
  function transport.graphql(query, variables, _, callback)
    if query == conversations.THREADS_QUERY then
      if variables.cursor == nil then
        local nodes = {}
        for index = 1, 100 do
          local node = thread("t" .. index, index, options.thread_overrides and options.thread_overrides[index])
          if index == 1
            and not (options.thread_overrides and options.thread_overrides[1] and options.thread_overrides[1].comments)
          then
            node.comments = big_comments()
          end
          nodes[#nodes + 1] = node
        end
        callback({
          ok = true,
          value = {
            data = {
              repository = {
                pullRequest = {
                  title = "Paged PR",
                  state = "OPEN",
                  headRefOid = "head",
                  baseRefOid = "base",
                  reviewThreads = {
                    pageInfo = { hasNextPage = true, endCursor = "thread-page-2" },
                    nodes = nodes,
                  },
                  reviews = {
                    nodes = {
                      {
                        id = "review_1",
                        state = "APPROVED",
                        body = "Looks good",
                        submittedAt = "2026-12-09T11:00:00Z",
                        author = { login = "senior" },
                        commit = { oid = "head" },
                      },
                      {
                        id = "review_2",
                        state = "COMMENTED",
                        body = "question",
                        submittedAt = "2026-12-09T11:05:00Z",
                        author = nil,
                        commit = { oid = "head" },
                      },
                    },
                  },
                },
              },
            },
          },
        })
      elseif variables.cursor == "thread-page-2" then
        if options.fail_threads_second_page then
          callback({ ok = false, error = { code = "permission_denied", message = "denied" } })
          return
        end
        callback({
          ok = true,
          value = {
            data = {
              repository = {
                pullRequest = {
                  reviewThreads = {
                    pageInfo = { hasNextPage = false, endCursor = nil },
                    nodes = { thread("t101", 101) },
                  },
                },
              },
            },
          },
        })
      end
    else
      if variables.threadId == "thread_t1" and variables.cursor ~= "comment-page-2" then
        local nodes = {}
        for index = 1, 100 do
          nodes[#nodes + 1] = comment("t1c" .. index, index)
        end
        callback({
          ok = true,
          value = {
            data = {
              node = {
                comments = {
                  pageInfo = { hasNextPage = true, endCursor = "comment-page-2" },
                  nodes = nodes,
                },
              },
            },
          },
        })
      elseif variables.threadId == "thread_t1" and variables.cursor == "comment-page-2" then
        if options.fail_comments_second_page then
          callback({ ok = false, error = { code = "permission_denied", message = "denied" } })
          return
        end
        callback({
          ok = true,
          value = {
            data = {
              node = {
                comments = {
                  pageInfo = { hasNextPage = false, endCursor = nil },
                  nodes = { comment("t1c101", 101) },
                },
              },
            },
          },
        })
      else
        callback({
          ok = true,
          value = {
            data = {
              node = {
                comments = {
                  pageInfo = { hasNextPage = false, endCursor = nil },
                  nodes = {},
                },
              },
            },
          },
        })
      end
    end
  end
  return transport
end

local function import(ctx, transport)
  return ctx.await(function(done)
    return conversations.fetch_all(transport, {
      hostname = "github.com",
      owner = "base",
      repo = "repo",
      number = 1,
    }, done)
  end, 30000)
end

return {
  {
    name = "more than 100 threads and 100 nested replies are normalized without duplicates",
    tags = { "EFW-016", "M2" },
    run = function(ctx)
      local transport = fake_transport({
        thread_overrides = {
          [1] = {
            comments = {
              pageInfo = { hasNextPage = true, endCursor = "comment-page-2" },
              nodes = (function()
                local nodes = {}
                for index = 1, 100 do
                  nodes[index] = comment("t1c" .. index, index)
                end
                return nodes
              end)(),
            },
          },
          [2] = { isResolved = true, isOutdated = true },
          [3] = {
            comments = {
              pageInfo = { hasNextPage = false },
              nodes = {
                (function()
                  local value = comment("t3", 3)
                  value.author = nil
                  return value
                end)(),
              },
            },
          },
          [4] = { subjectType = "FILE", line = 5, startLine = nil },
          [5] = {
            line = 20,
            startLine = 20,
            originalLine = 10,
            originalStartLine = 10,
            comments = {
              pageInfo = { hasNextPage = false },
              nodes = {
                (function()
                  local value = comment("t5", 5, {
                    line = 20,
                    originalLine = 10,
                    databaseId = "123456789012345678901234567890",
                  })
                  value.originalCommit = nil
                  return value
                end)(),
              },
            },
          },
          [6] = {
            comments = {
              pageInfo = { hasNextPage = false },
              nodes = {
                comment("t6", 6, {
                  body = "```suggestion\nlocal x = 1\n```",
                  databaseId = "99999999999999999999",
                }),
              },
            },
          },
        },
      })
      local result = import(ctx, transport)
      ctx.truthy(result.ok, "import: " .. vim.inspect(result.error))
      ctx.eq(#result.value.threads, 101)
      ctx.eq(result.value.complete, true)
      ctx.eq(result.value.threads_complete, true)
      local by_id = {}
      for _, thread in ipairs(result.value.threads) do
        ctx.falsy(by_id[thread.remote_id], "duplicate thread")
        by_id[thread.remote_id] = thread
      end
      ctx.eq(#by_id["thread_t1"].comments, 101, "nested comments complete")
      ctx.eq(result.value.comments_complete["thread_t1"], true)
      ctx.eq(by_id["thread_t2"].resolved, true)
      ctx.eq(by_id["thread_t2"].outdated, true)
      ctx.eq(by_id["thread_t3"].comments[1].author.name, "ghost")
      ctx.eq(by_id["thread_t3"].comments[1].author_unavailable, true)
      ctx.eq(by_id["thread_t4"].scope, "file")
      ctx.eq(by_id["thread_t4"].start_line, nil)
      ctx.eq(by_id["thread_t5"].path, "src/file.lua")
      ctx.eq(by_id["thread_t5"].original_start_line, 10)
      ctx.eq(by_id["thread_t5"].start_line, 20)
      ctx.eq(by_id["thread_t5"].original_availability, "unavailable")
      ctx.eq(by_id["thread_t5"].comments[1].rest_id, "123456789012345678901234567890")
      ctx.neq(by_id["thread_t5"].comments[1].remote_id, by_id["thread_t5"].comments[1].rest_id)
      ctx.eq(by_id["thread_t6"].comments[1].body, "```suggestion\nlocal x = 1\n```")
      ctx.eq(by_id["thread_t6"].comments[1].rest_id, "99999999999999999999")

      ctx.eq(result.value.activity[1].kind, "pr_metadata")
      ctx.eq(result.value.activity[1].title, "Paged PR")
      ctx.eq(result.value.activity[2].kind, "review")
      ctx.eq(result.value.activity[2].state, "APPROVED")
      ctx.eq(result.value.activity[3].author.name, "ghost")
      for _, entry in ipairs(result.value.activity) do
        ctx.neq(entry.kind, "thread")
      end
    end,
  },

  {
    name = "incomplete pagination is explicit and never implies unseen comments were deleted",
    tags = { "EFW-016", "M2" },
    run = function(ctx)
      local comments_failed = import(ctx, fake_transport({ fail_comments_second_page = true }))
      ctx.truthy(comments_failed.ok, "partial comments batch")
      ctx.eq(comments_failed.value.complete, false)
      ctx.eq(comments_failed.value.threads_complete, true)
      ctx.eq(comments_failed.value.comments_complete["thread_t1"], false)
      ctx.eq(#comments_failed.value.threads, 101)
      local t1 = nil
      for _, thread in ipairs(comments_failed.value.threads) do
        if thread.remote_id == "thread_t1" then
          t1 = thread
        end
      end
      ctx.eq(#t1.comments, 100, "unseen comment not fabricated")
      ctx.truthy(#comments_failed.value.errors >= 1, "incomplete reason")

      local threads_failed = import(ctx, fake_transport({ fail_threads_second_page = true }))
      ctx.truthy(threads_failed.ok, "partial threads batch")
      ctx.eq(threads_failed.value.complete, false)
      ctx.eq(threads_failed.value.threads_complete, false)
      ctx.eq(#threads_failed.value.threads, 100)
      ctx.truthy(#threads_failed.value.errors >= 1)
    end,
  },
}
