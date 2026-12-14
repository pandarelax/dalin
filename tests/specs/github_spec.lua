local anchor = require("review.anchor")
local git = require("review.git")
local pr_mod = require("review.github.pr")
local publish = require("review.github.publish")
local store = require("review.store")
local threads = require("review.threads")
local transport_mod = require("review.github.transport")

local function await(t, start, timeout)
  local value, err = t.await(function(done)
    start(function(v, e) done(v, e) end)
  end, timeout or 5000)
  return value, err
end

local function fake_transport(handlers)
  local tr = { calls = {} }
  local function record(entry)
    tr.calls[#tr.calls + 1] = entry
  end
  function tr.rest_get(path, opts, cb)
    if type(opts) == "function" then cb, opts = opts, {} end
    record({ kind = "rest_get", path = path, opts = opts })
    local value, err = handlers.rest_get(path, opts, tr)
    if err then return cb(nil, err) end
    cb(value, nil)
  end
  function tr.rest_write(method, path, body, opts, cb)
    if type(opts) == "function" then cb, opts = opts, {} end
    record({ kind = "rest_write", method = method, path = path, body = vim.deepcopy(body) })
    local value, err = handlers.rest_write(method, path, body, opts, tr)
    if err then return cb(nil, err) end
    cb(value, nil)
  end
  function tr.graphql(query, variables, opts, cb)
    if type(opts) == "function" then cb, opts = opts, {} end
    record({ kind = "graphql", query = query, variables = vim.deepcopy(variables) })
    local value, err = handlers.graphql(query, variables, opts, tr)
    if err then return cb(nil, err) end
    cb(value, nil)
  end
  return tr
end

local function test_anchor(path, start_line, end_line, opts)
  opts = opts or {}
  return {
    scope = opts.file and "file" or (start_line == end_line and "line" or "range"),
    side = opts.side or "content",
    original = {
      path = path, start_line = start_line, end_line = end_line or start_line,
      selected_lines = opts.selected or {}, context_before = {}, context_after = {}, buffer_only = false,
    },
    current = {
      path = path, start_line = start_line, end_line = end_line or start_line,
      state = opts.state or "exact", reason = opts.reason,
    },
  }
end

local function press(key)
  local encoded = vim.api.nvim_replace_termcodes(key, true, false, true)
  vim.api.nvim_feedkeys(encoded, "x", false)
end

return {
  {
    name = "transport sends JSON stdin, redacts tokens, and classifies errors",
    run = function(t)
      local captured
      local tr = transport_mod.new({
        exec = function(cmd, opts, cb)
          captured = { cmd = cmd, opts = opts }
          cb({ code = 0, stdout = vim.json.encode({ data = { ok = true } }), stderr = "" })
        end,
      })
      local data, err = await(t, function(done)
        tr.graphql("query($n:Int!){x(n:$n)}", { n = 5, nested = { a = 1 } }, { hostname = "github.com" }, done)
      end)
      t.falsy(err)
      t.eq(data.ok, true)
      t.truthy(vim.tbl_contains(captured.cmd, "graphql"))
      t.truthy(vim.tbl_contains(captured.cmd, "--hostname"))
      t.truthy(vim.tbl_contains(captured.cmd, "github.com"))
      local stdin = vim.json.decode(captured.opts.stdin)
      t.eq(stdin.query, "query($n:Int!){x(n:$n)}")
      t.eq(type(stdin.variables), "table")
      t.eq(stdin.variables.n, 5)
      t.eq(type(stdin.variables.nested), "table")
      t.eq(stdin.variables.nested.a, 1)
      t.eq(captured.opts.env.GH_PROMPT_DISABLED, "1")

      local write_cmd
      local write_tr = transport_mod.new({
        exec = function(cmd, opts, cb)
          write_cmd = { cmd = cmd, opts = opts }
          cb({ code = 0, stdout = "{}", stderr = "" })
        end,
      })
      local write_result = await(t, function(done)
        write_tr.rest_write("POST", "/repos/o/r/pulls/1/reviews", { a = 1 }, { hostname = "github.com" }, done)
      end)
      t.truthy(write_result)
      t.truthy(vim.tbl_contains(write_cmd.cmd, "POST"))
      t.truthy(vim.tbl_contains(write_cmd.cmd, "--input"))
      t.eq(vim.json.decode(write_cmd.opts.stdin), { a = 1 })

      local cases = {
        { { code = 1, stderr = "token ghp_ABC123SECRET leaked" }, "REDACTED" },
        { { code = 1, stderr = "github_pat_SECRETVALUE" }, "REDACTED" },
        { { code = 1, stderr = "gh auth login required" }, "gh auth login required" },
        { { code = 1, stderr = "HTTP 403 Forbidden" }, "permission denied" },
        { { code = 1, stderr = "HTTP 404 Not Found" }, "not found" },
        { { code = 1, stderr = "HTTP 422 Unprocessable Entity" }, "validation error" },
        { { code = 1, stderr = "HTTP 429 rate limit" }, "rate limited" },
        { { code = 127, stderr = "" }, "gh not installed" },
        { { code = 1, stderr = "could not resolve host" }, "network error" },
      }
      for _, case in ipairs(cases) do
        local error_tr = transport_mod.new({
          exec = function(_, _, cb) cb(case[1]) end,
        })
        local value, call_err = await(t, function(done) error_tr.rest_get("/x", {}, done) end)
        t.falsy(value)
        t.truthy(call_err)
        t.match(call_err, case[2])
        t.falsy(call_err:find("SECRET", 1, true))
      end
    end,
  },
  {
    name = "PR open/import fetch read-only refs, paginate, merge, and preserve local edits",
    run = function(t)
      local source = t.make_git_repo({ ["src/app.lua"] = "base\n" })
      local base_sha = source.head()
      source.git({ "checkout", "-q", "-b", "feature" })
      source.write("src/app.lua", "base\nfeature\n")
      source.git({ "commit", "-qam", "feature" })
      local head_sha = source.head()
      local target = t.make_git_repo({ ["README.md"] = "target\n" })
      local info = git.discover_sync(target.dir)
      local root = store.resolve_root({ repository = info })
      local before_head = target.head()
      local before_status = target.status()

      local c1 = {
        id = "C_1", databaseId = 101, body = "first comment", url = "https://x/1",
        createdAt = "2026-01-01T00:00:00Z", updatedAt = "2026-01-01T00:00:00Z", author = { login = "alice" },
      }
      local c2 = {
        id = "C_2", databaseId = 102, body = "second comment", url = "https://x/2",
        createdAt = "2026-01-02T00:00:00Z", updatedAt = "2026-01-02T00:00:00Z", author = { login = "alice" },
      }
      local c3 = {
        id = "C_3", databaseId = 103, body = "file comment", url = "https://x/3",
        createdAt = "2026-01-03T00:00:00Z", updatedAt = "2026-01-03T00:00:00Z", author = { login = "carol" },
      }
      local pr_meta = {
        number = 42, title = "Add feature", state = "open",
        head = { sha = head_sha, ref = "feature" }, base = { sha = base_sha, ref = "main" },
      }
      local function mysql_data(thread1_comments, thread1_extra)
        local thread1 = vim.tbl_extend("force", {
          id = "THREAD_1", isResolved = false, isOutdated = false, path = "src/app.lua",
          line = 5, originalLine = 5, startLine = 5, originalStartLine = 5,
          diffSide = "RIGHT", subjectType = "LINE",
          comments = { pageInfo = { hasNextPage = true, endCursor = "comment_cursor_1" }, nodes = { thread1_comments[1] } },
        }, thread1_extra or {})
        local thread2 = {
          id = "THREAD_2", isResolved = true, isOutdated = true, path = "README.md",
          line = nil, originalLine = nil, startLine = nil, originalStartLine = nil,
          diffSide = "RIGHT", subjectType = "FILE",
          comments = { pageInfo = { hasNextPage = false }, nodes = { c3 } },
        }
        return thread1, thread2
      end
      local function make_conversation_transport(state)
        return fake_transport({
          rest_get = function(path)
            if path == "/repos/acme/widget/pulls/42" then return vim.deepcopy(state.pr) end
            return nil, "unexpected rest_get " .. path
          end,
          rest_write = function() return {}, nil end,
          graphql = function(query, variables)
            if variables.threadId then
              local connection = state.more_comments[variables.threadId .. ":" .. tostring(variables.cursor)]
              return { node = { comments = connection or { pageInfo = { hasNextPage = false }, nodes = {} } } }
            end
            if variables.cursor == nil then
              return { repository = { pullRequest = state.page1 } }
            end
            local page = state.pages and state.pages[variables.cursor]
            if page then return { repository = { pullRequest = page } } end
            return nil, "unexpected graphql cursor"
          end,
        })
      end

      local thread1_a, thread2_a = mysql_data({ c1 }, {})
      local state1 = {
        pr = pr_meta,
        page1 = {
          id = "PR_42", number = 42, title = "Add feature", state = "OPEN",
          headRefName = "feature", baseRefName = "main", headRefOid = head_sha, baseRefOid = base_sha,
          reviewThreads = { pageInfo = { hasNextPage = true, endCursor = "thread_cursor_1" }, nodes = { thread1_a } },
          reviews = { nodes = { { id = "REV_1", databaseId = 11, state = "COMMENTED", body = "review", author = { login = "bob" } } } },
        },
        pages = {
          thread_cursor_1 = {
            reviewThreads = { pageInfo = { hasNextPage = false }, nodes = { thread2_a } },
          },
        },
        more_comments = {
          ["THREAD_1:comment_cursor_1"] = { pageInfo = { hasNextPage = false }, nodes = { c2 } },
        },
      }
      local tr1 = make_conversation_transport(state1)
      local opened, open_err = await(t, function(done)
        pr_mod.open({
          url = "https://github.com/acme/widget/pull/42", repository = info,
          transport = tr1, remote_url = source.dir,
        }, done)
      end, 10000)
      t.falsy(open_err)
      local session = opened.session
      t.eq(session.source.kind, "pr")
      t.eq(session.source.pr.number, 42)
      t.eq(session.source.pr.title, "Add feature")
      t.eq(session.source.pr.head_oid, head_sha)
      t.eq(session.source.pr.base_oid, base_sha)
      t.eq(session.source.pr.fetched_head_ref, "refs/efiew/pr/42/head")
      t.eq(session.source.pr.fetched_base_ref, "refs/efiew/pr/42/base")
      t.eq(#session.threads, 2)
      local t1, t2
      for _, thread in ipairs(session.threads) do
        if thread.remote and thread.remote.node_id == "THREAD_1" then t1 = thread end
        if thread.remote and thread.remote.node_id == "THREAD_2" then t2 = thread end
      end
      t.truthy(t1)
      t.truthy(t2)
      t.eq(t1.anchor.original.path, "src/app.lua")
      t.eq(t1.anchor.original.start_line, 5)
      t.eq(t1.anchor.current.state, "exact")
      t.eq(#t1.comments, 2)
      t.eq(t1.comments[1].remote.node_id, "C_1")
      t.eq(t1.comments[2].remote.node_id, "C_2")
      t.eq(t2.anchor.scope, "file")
      t.eq(t2.anchor.current.state, "outdated")
      t.eq(t2.resolution, "resolved")
      t.eq(t2.remote.last_observed_resolution, "resolved")
      local graphql_calls = 0
      for _, call in ipairs(tr1.calls) do
        if call.kind == "graphql" then graphql_calls = graphql_calls + 1 end
      end
      t.truthy(graphql_calls >= 3)

      t.eq(target.head(), before_head)
      t.eq(target.status(), before_status)
      t.eq(vim.trim(target.git({ "rev-parse", "refs/efiew/pr/42/head" }).stdout), head_sha)
      t.eq(vim.trim(target.git({ "rev-parse", "refs/efiew/pr/42/base" }).stdout), base_sha)
      local saved = store.read_session(root, session.id)
      t.truthy(saved)
      t.eq(store.find_pr_session(root, { hostname = "github.com", owner = "acme", repo = "widget", number = 42 }).id, session.id)

      store.update_session(root, session.id, function(doc)
        local thread = doc.threads[1]
        local draft = threads.reply(doc, thread.id, { body = "local draft", actor = { name = "reviewer", kind = "human" } })
        draft.remote = nil
        threads.edit_comment(doc, thread.comments[1].id, "locally edited")
        threads.set_resolution(doc, thread.id, "resolved")
        return true
      end)

      local c4 = {
        id = "C_4", databaseId = 104, body = "third comment", url = "https://x/4",
        createdAt = "2026-01-04T00:00:00Z", updatedAt = "2026-01-04T00:00:00Z", author = { login = "dave" },
      }
      local c1_remote = vim.deepcopy(c1)
      c1_remote.body = "remote updated"
      local c2_remote = vim.deepcopy(c2)
      c2_remote.body = "second remote changed"
      local thread1_b, thread2_b = mysql_data({ c1_remote, c2_remote, c4 }, {
        comments = {
          pageInfo = { hasNextPage = false },
          nodes = { c1_remote, c2_remote, c4 },
        },
      })
      local state2 = {
        pr = vim.tbl_extend("force", pr_meta, { title = "Add feature v2" }),
        page1 = {
          id = "PR_42", number = 42, title = "Add feature v2", state = "OPEN",
          headRefName = "feature", baseRefName = "main", headRefOid = head_sha, baseRefOid = base_sha,
          reviewThreads = { pageInfo = { hasNextPage = false }, nodes = { thread1_b, thread2_b } },
          reviews = { nodes = {} },
        },
        more_comments = {},
      }
      local tr2 = make_conversation_transport(state2)
      local imported, imp_err = await(t, function(done)
        pr_mod.import({
          session_id = session.id, store_root = root, repository = info,
          transport = tr2, remote_url = source.dir,
        }, done)
      end, 10000)
      t.falsy(imp_err)
      t.eq(imported.merge.created, 0)
      t.truthy(imported.merge.updated >= 1)
      t.eq(imported.merge.conflicts, 1)
      local after = store.read_session(root, session.id)
      t.eq(after.source.pr.title, "Add feature v2")
      local after_t1
      for _, thread in ipairs(after.threads) do
        if thread.remote and thread.remote.node_id == "THREAD_1" then after_t1 = thread end
      end
      t.eq(after_t1.resolution, "resolved")
      t.eq(after_t1.remote.last_observed_resolution, "open")
      t.eq(after_t1.comments[1].body, "locally edited")
      t.truthy(after_t1.comments[1].remote.conflict)
      t.eq(after_t1.comments[1].remote.conflict.remote_body, "remote updated")
      local by_remote = {}
      local drafts = {}
      for _, comment in ipairs(after_t1.comments) do
        if comment.remote then by_remote[comment.remote.node_id] = comment end
        if comment.remote == nil then drafts[#drafts + 1] = comment end
      end
      t.eq(by_remote.C_2.body, "second remote changed")
      t.eq(by_remote.C_2.remote.last_observed_body, "second remote changed")
      t.truthy(by_remote.C_4)
      t.eq(#drafts, 1)
      t.eq(drafts[1].body, "local draft")

      local tr3 = make_conversation_transport(state2)
      local again, again_err = await(t, function(done)
        pr_mod.import({
          session_id = session.id, store_root = root, repository = info,
          transport = tr3, remote_url = source.dir,
        }, done)
      end, 10000)
      t.falsy(again_err)
      t.eq(again.merge.created, 0)
      t.eq(again.merge.updated, 0)
      t.eq(again.merge.conflicts, 0)

      local cached, cached_err = await(t, function(done)
        pr_mod.open({
          cached = true, url = "https://github.com/acme/widget/pull/42",
          repository = info, storage_root = root,
        }, done)
      end)
      t.falsy(cached_err)
      t.eq(cached.session.id, session.id)
      t.eq(cached.store_root, root)
    end,
  },
  {
    name = "publish build_plan validates diff eligibility and builds all operation kinds",
    run = function(t)
      local session = store.new_session({ name = "pr", source = { kind = "pr", root = "/repo" } })
      local inline = threads.add(session, {
        anchor = test_anchor("src/app.lua", 2, 2, { selected = { "old line" } }),
        body = "inline comment", actor = { name = "reviewer", kind = "human" },
      })
      local sug = threads.add(session, {
        anchor = test_anchor("src/app.lua", 2, 2, {}),
        body = "",
        suggestion = threads.make_suggestion({ "old" }, { "new" }),
        actor = { name = "reviewer", kind = "human" },
      })
      local off = threads.add(session, {
        anchor = test_anchor("src/app.lua", 9, 9, {}),
        body = "off diff comment",
      })
      local old_sug = threads.add(session, {
        anchor = test_anchor("src/app.lua", 1, 1, { side = "old" }),
        body = "",
        suggestion = threads.make_suggestion({ "old" }, { "new" }),
      })
      local file_thread = threads.add(session, {
        anchor = test_anchor("README.md", nil, nil, { file = true }),
        body = "file note",
      })
      local remote = threads.add(session, {
        anchor = test_anchor("src/app.lua", 1, 1, {}),
        body = "old remote",
      })
      remote.remote = { node_id = "THREAD_R", rest_id = 900, last_observed_resolution = "open" }
      remote.comments[1].remote = { node_id = "C_R1", rest_id = 901, last_observed_body = "old remote" }
      remote.comments[1].edited_at = store.now()
      remote.comments[1].body = "edited remote"
      threads.reply(session, remote.id, { body = "local reply", actor = { name = "reviewer", kind = "human" } })
      threads.set_resolution(session, remote.id, "resolved")

      local ctx = {
        locator = { hostname = "github.com", owner = "acme", repo = "widget", number = 7 },
        head_sha = "HEADSHA", base_sha = "BASESHA",
        diff_files = {
          ["src/app.lua"] = {
            new_lines = { [1] = true, [2] = true, [3] = true },
            old_lines = { [1] = true, [2] = true },
          },
        },
      }
      local plan = publish.build_plan(session, ctx, { body = "Looks good" })
      t.eq(plan.event, "COMMENT")
      t.eq(plan.pending, false)
      t.eq(plan.review_body, "Looks good")
      local by_kind = {}
      for _, op in ipairs(plan.operations) do
        by_kind[op.kind] = by_kind[op.kind] or {}
        table.insert(by_kind[op.kind], op)
      end
      t.eq(#by_kind.inline_comment, 2)
      t.eq(#by_kind.file_comment, 1)
      t.eq(#by_kind.reply, 1)
      t.eq(#by_kind.edit_comment, 1)
      t.eq(#by_kind.resolve_thread, 1)
      t.eq(#plan.blocked, 2)
      local reasons = vim.tbl_map(function(item) return item.reason end, plan.blocked)
      t.truthy(vim.tbl_contains(reasons, "off_diff"))
      t.truthy(vim.tbl_contains(reasons, "old_side_suggestion"))

      local plain_inline, suggestion_inline
      for _, op in ipairs(by_kind.inline_comment) do
        if op.comment_id == inline.comments[1].id then plain_inline = op end
        if op.comment_id == sug.comments[1].id then suggestion_inline = op end
      end
      t.eq(plain_inline.payload.path, "src/app.lua")
      t.eq(plain_inline.payload.side, "RIGHT")
      t.eq(plain_inline.payload.start_line, 2)
      t.eq(plain_inline.payload.line, 2)
      t.eq(plain_inline.payload.commit_id, "HEADSHA")
      t.match(suggestion_inline.payload.body, "```suggestion")
      t.eq(by_kind.file_comment[1].payload.path, "README.md")
      t.eq(by_kind.reply[1].payload.root_id, 900)
      t.eq(by_kind.edit_comment[1].payload.comment_id, 901)
      t.eq(by_kind.resolve_thread[1].payload.thread_node_id, "THREAD_R")
      t.eq(by_kind.resolve_thread[1].payload.resolve, true)

      local pending_plan = publish.build_plan(session, ctx, { approve = true, pending = true })
      t.eq(pending_plan.event, "PENDING")
      t.eq(pending_plan.pending, true)
    end,
  },
  {
    name = "publish execute batches inline comments, binds fallback IDs, and persists remote fields",
    run = function(t)
      local info = t.make_git_repo({ ["README.md"] = "x\n" })
      local discovered = git.discover_sync(info.dir)
      local root = store.resolve_root({ repository = discovered })
      local session = store.new_session({ name = "pr", source = { kind = "pr", root = discovered.root } })
      local t1 = threads.add(session, {
        anchor = test_anchor("src/app.lua", 2, 2, {}), body = "one",
        actor = { name = "reviewer", kind = "human" },
      })
      local t2 = threads.add(session, {
        anchor = test_anchor("src/app.lua", 3, 3, {}), body = "two",
        actor = { name = "reviewer", kind = "human" },
      })
      local t3 = threads.add(session, {
        anchor = test_anchor("README.md", nil, nil, { file = true }), body = "file body",
        actor = { name = "reviewer", kind = "human" },
      })
      local t4 = threads.add(session, {
        anchor = test_anchor("src/app.lua", 1, 1, {}), body = "old remote",
      })
      t4.remote = { node_id = "THREAD_R", rest_id = 900, last_observed_resolution = "open" }
      t4.comments[1].remote = { node_id = "C_R1", rest_id = 901, last_observed_body = "old remote" }
      t4.comments[1].edited_at = store.now()
      t4.comments[1].body = "edited remote"
      local reply_comment = threads.reply(session, t4.id, {
        body = "reply body", actor = { name = "reviewer", kind = "human" },
      })
      threads.set_resolution(session, t4.id, "resolved")
      store.save_session(root, session)

      local ctx = {
        locator = { hostname = "github.com", owner = "acme", repo = "widget", number = 7 },
        head_sha = "HEADSHA", base_sha = "BASESHA",
        diff_files = {
          ["src/app.lua"] = {
            new_lines = { [1] = true, [2] = true, [3] = true },
            old_lines = { [1] = true },
          },
        },
      }
      local plan = publish.build_plan(session, ctx, { body = "Review summary" })
      local ids = vim.tbl_map(function(op) return op.id end, plan.operations)
      t.eq(#ids, 6)

      local review_request
      local log = {}
      local tr = fake_transport({
        rest_get = function(path)
          if path:match("/reviews/700/comments$") then
            local returned = {}
            for index, payload in ipairs(review_request.comments) do
              returned[#returned + 1] = {
                id = 810 - index, node_id = "NODE_" .. tostring(810 - index),
                path = payload.path, line = payload.line, body = payload.body,
                html_url = "https://x/comment/" .. tostring(810 - index),
              }
            end
            -- reverse order to ensure matching by path/body, not call order
            local reversed = {}
            for index = #returned, 1, -1 do reversed[#reversed + 1] = returned[index] end
            return reversed
          end
          return nil, "unexpected rest_get " .. path
        end,
        rest_write = function(method, path, body)
          log[#log + 1] = { method = method, path = path, body = vim.deepcopy(body) }
          if path:match("/pulls/7/reviews$") then
            review_request = body
            return { id = 700, state = "COMMENTED" }
          end
          if path:match("/pulls/7/comments$") then
            return { id = 850, node_id = "NODE_850", html_url = "https://x/file" }
          end
          if path:match("/pulls/7/comments/900/replies$") then
            return { id = 860, node_id = "NODE_860", html_url = "https://x/reply" }
          end
          if path:match("/pulls/comments/901$") then
            return { id = 901, node_id = "NODE_C_R1", html_url = "https://x/edit" }
          end
          return nil, "unexpected rest_write " .. method .. " " .. path
        end,
        graphql = function(query)
          if query:find("resolveReviewThread", 1, true) then
            return { resolveReviewThread = { thread = { id = "THREAD_R", isResolved = true } } }
          end
          return nil, "unexpected graphql"
        end,
      })
      local result, exec_err = await(t, function(done)
        publish.execute(plan, ids, ctx, tr, root, session.id, done)
      end, 10000)
      t.falsy(exec_err)
      t.eq(result.sent, 6)
      t.eq(#result.failed, 0)
      t.eq(result.review.id, 700)
      t.truthy(review_request)
      t.eq(review_request.event, "COMMENT")
      t.eq(review_request.body, "Review summary")
      t.eq(#review_request.comments, 2)
      t.eq(review_request.comments[1].side, "RIGHT")
      t.eq(review_request.comments[1].start_line, 2)
      t.eq(review_request.comments[1].commit_id, "HEADSHA")
      local saw_file, saw_reply, saw_edit, saw_resolve = false, false, false, false
      for _, entry in ipairs(tr.calls) do
        if entry.kind == "rest_write" and entry.path:match("/pulls/7/comments$") then
          saw_file = entry.body.subject_type == "file"
        end
        if entry.kind == "rest_write" and entry.path:match("/comments/900/replies$") then saw_reply = true end
        if entry.kind == "rest_write" and entry.method == "PATCH" and entry.path:match("/pulls/comments/901$") then saw_edit = true end
        if entry.kind == "graphql" and entry.variables.id == "THREAD_R" then saw_resolve = true end
      end
      t.truthy(saw_file)
      t.truthy(saw_reply)
      t.truthy(saw_edit)
      t.truthy(saw_resolve)

      local stored = store.read_session(root, session.id)
      local stored_t1 = threads.find(stored, t1.id)
      local stored_t2 = threads.find(stored, t2.id)
      local stored_t3 = threads.find(stored, t3.id)
      local stored_t4 = threads.find(stored, t4.id)
      t.truthy(stored_t1.comments[1].remote.rest_id)
      t.truthy(stored_t2.comments[1].remote.rest_id)
      t.eq(stored_t1.comments[1].remote.rest_id ~= stored_t2.comments[1].remote.rest_id, true)
      t.eq(stored_t3.comments[1].remote.rest_id, 850)
      local stored_reply
      for _, comment in ipairs(stored_t4.comments) do
        if comment.id == reply_comment.id then stored_reply = comment end
      end
      t.eq(stored_reply.remote.rest_id, 860)
      t.eq(stored_t4.comments[1].remote.last_observed_body, "edited remote")
      t.eq(stored_t4.comments[1].remote.conflict, nil)
      t.eq(stored_t4.remote.last_observed_resolution, "resolved")
      t.eq(stored_t4.remote.is_resolved, true)

      local replan = publish.build_plan(stored, ctx, { body = "" })
      t.eq(#replan.operations, 0)
      t.eq(#replan.blocked, 0)

      threads.reply(stored, stored_t4.id, { body = "second reply", actor = { name = "reviewer", kind = "human" } })
      store.save_session(root, stored)
      local failing_plan = publish.build_plan(store.read_session(root, session.id), ctx, {})
      local failing_id = failing_plan.operations[1].id
      local failing_tr = fake_transport({
        rest_get = function() return nil, "unexpected" end,
        rest_write = function(_, path)
          if path:match("/replies$") then return nil, "permission denied" end
          return {}, nil
        end,
        graphql = function() return {} end,
      })
      local partial = await(t, function(done)
        publish.execute(failing_plan, { failing_id }, ctx, failing_tr, root, session.id, done)
      end)
      t.eq(partial.sent, 0)
      t.eq(#partial.failed, 1)
      t.match(partial.failed[1].err, "permission denied")
      local after_fail = store.read_session(root, session.id)
      local after_t4 = threads.find(after_fail, t4.id)
      local unsent = 0
      for _, comment in ipairs(after_t4.comments) do
        if comment.remote == nil then unsent = unsent + 1 end
      end
      t.eq(unsent, 1)

      local pending_session = store.new_session({ name = "pending", source = { kind = "pr", root = discovered.root } })
      local p1 = threads.add(pending_session, {
        anchor = test_anchor("src/app.lua", 2, 2, {}), body = "pending inline",
        actor = { name = "reviewer", kind = "human" },
      })
      store.save_session(root, pending_session)
      local pending_plan = publish.build_plan(pending_session, ctx, { pending = true, body = "Pending body" })
      local pending_request
      local pending_tr = fake_transport({
        rest_get = function() return nil, "unexpected rest_get" end,
        rest_write = function(_, path, body)
          if path:match("/pulls/7/reviews$") then
            pending_request = body
            return { id = 990, comments = {
              { id = 991, node_id = "NODE_991", path = "src/app.lua", line = 2, body = "pending inline", html_url = "u" },
            } }
          end
          return nil, "unexpected"
        end,
        graphql = function() return {} end,
      })
      local pending_result = await(t, function(done)
        publish.execute(pending_plan, nil, ctx, pending_tr, root, pending_session.id, done)
      end)
      t.eq(pending_result.sent, 1)
      t.eq(pending_request.event, nil)
      t.eq(pending_request.body, "Pending body")
      t.eq(#pending_request.comments, 1)
      local pending_stored = store.read_session(root, pending_session.id)
      t.eq(threads.find(pending_stored, p1.id).comments[1].remote.rest_id, 991)
    end,
  },
  {
    name = "publish preview toggles selection, cancels cleanly, and submits only checked ops",
    run = function(t)
      t.cleanup(function()
        pcall(function() require("review.ui.publish").close_all() end)
        pcall(vim.cmd, "silent! %bwipeout!")
      end)
      local ui = require("review.ui.publish")
      local plan = {
        event = "COMMENT", pending = false, review_body = "",
        operations = {
          { id = "op1", kind = "inline_comment", label = "inline a.lua:2" },
          { id = "op2", kind = "inline_comment", label = "inline a.lua:3" },
        },
        blocked = { { label = "off diff", reason = "off_diff" } },
      }
      local locator = { owner = "acme", repo = "widget", number = 7 }
      local cancelled_submit = false
      local bufnr, win = ui.open(plan, {
        locator = locator,
        on_submit = function() cancelled_submit = true; return true end,
      })
      local lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
      local text = table.concat(lines, "\n")
      t.match(text, "# Publish to acme/widget#7")
      t.match(text, "Mode: COMMENT")
      t.match(text, "%[x%] inline a%.lua:2")
      t.match(text, "off diff %(off_diff%)")
      press("q")
      t.falsy(vim.api.nvim_buf_is_valid(bufnr))
      t.eq(cancelled_submit, false)

      local submitted
      bufnr, win = ui.open(plan, {
        locator = locator,
        on_submit = function(ids)
          submitted = ids
          return true
        end,
      })
      press("n")
      lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
      for _, line in ipairs(lines) do
        t.falsy(line:match("^%[x%]"))
      end
      local target_row
      for index, line in ipairs(lines) do
        if line == "[ ] inline a.lua:2" then target_row = index end
      end
      t.truthy(target_row)
      vim.api.nvim_win_set_cursor(win, { target_row, 0 })
      press(" ")
      lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
      t.eq(lines[target_row], "[x] inline a.lua:2")
      press("s")
      t.eq(#submitted, 1)
      t.eq(submitted[1], "op1")
      t.falsy(vim.api.nvim_buf_is_valid(bufnr))

      local approve_plan = { event = "APPROVE", pending = false, review_body = "", operations = {}, blocked = {} }
      local confirmed
      local original_select = vim.ui.select
      local prompt_text
      vim.ui.select = function(_, opts, cb)
        prompt_text = opts.prompt
        -- leave confirmation pending
        confirmed = cb
      end
      local approve_ui, approve_win = ui.open(approve_plan, {
        locator = locator,
        on_submit = function(ids)
          t.eq(#ids, 0)
          return true
        end,
      })
      press("s")
      t.match(prompt_text, "without inline comments")
      t.falsy(vim.api.nvim_buf_is_valid(approve_ui) == false)
      if confirmed then confirmed("Submit") end
      t.falsy(vim.api.nvim_buf_is_valid(approve_ui))
      vim.ui.select = original_select
    end,
  },
}
