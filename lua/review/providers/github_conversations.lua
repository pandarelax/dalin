-- GitHub review-conversation pagination and normalization.
--
-- Returns a complete/incomplete observation batch keyed by remote identities.
-- It never writes local session state.

local contracts = require("review.contracts")

local M = {}

M.THREADS_QUERY = [[
query ReviewThreads($owner: String!, $repo: String!, $number: Int!, $cursor: String) {
  repository(owner: $owner, name: $repo) {
    pullRequest(number: $number) {
      title
      state
      headRefOid
      baseRefOid
      reviewThreads(first: 100, after: $cursor) {
        pageInfo { hasNextPage endCursor }
        nodes {
          id isResolved isOutdated path subjectType line originalLine startLine originalStartLine diffSide startDiffSide
          comments(first: 100) {
            pageInfo { hasNextPage endCursor }
            nodes { id databaseId body createdAt updatedAt diffHunk path line originalLine position originalPosition diffSide originalCommit { oid } commit { oid } author { login } }
          }
        }
      }
      reviews(first: 100) {
        nodes { id state body submittedAt author { login } commit { oid } }
      }
    }
  }
}
]]

M.COMMENTS_QUERY = [[
query ReviewComments($threadId: ID!, $cursor: String) {
  node(id: $threadId) {
    ... on PullRequestReviewThread {
      comments(first: 100, after: $cursor) {
        pageInfo { hasNextPage endCursor }
        nodes { id databaseId body createdAt updatedAt diffHunk path line originalLine position originalPosition diffSide originalCommit { oid } commit { oid } author { login } }
      }
    }
  }
}
]]

local function to_string(value)
  if type(value) == "string" then
    return value
  end
  if type(value) == "number" then
    return string.format("%.0f", value)
  end
  return nil
end

local function side_name(value)
  if value == "RIGHT" then
    return "new"
  elseif value == "LEFT" then
    return "old"
  end
  return "content"
end

function M.normalize_comment(comment)
  local author = nil
  local author_unavailable = false
  if type(comment.author) == "table" and comment.author.login then
    author = { name = comment.author.login, kind = "human" }
  else
    author = { name = "ghost", kind = "human" }
    author_unavailable = true
  end
  local original_oid = comment.originalCommit and comment.originalCommit.oid or nil
  local current_oid = comment.commit and comment.commit.oid or nil
  return {
    remote_id = comment.id,
    rest_id = to_string(comment.databaseId),
    body = comment.body or "",
    author = author,
    author_unavailable = author_unavailable,
    created_at = comment.createdAt,
    updated_at = comment.updatedAt,
    diff_hunk = comment.diffHunk,
    path = comment.path,
    side = side_name(comment.diffSide),
    line = comment.line,
    original_line = comment.originalLine,
    position = comment.position,
    original_position = comment.originalPosition,
    original_commit_oid = original_oid,
    current_commit_oid = current_oid,
    availability = original_oid and "snapshot_only" or "unavailable",
  }
end

function M.normalize_thread(node)
  local comments = {}
  for _, comment in ipairs(node.comments and node.comments.nodes or {}) do
    comments[#comments + 1] = M.normalize_comment(comment)
  end
  local file_subject = node.subjectType == "FILE"
  local start_line = node.startLine or node.line
  local end_line = node.line or node.startLine
  if start_line and end_line and start_line > end_line then
    start_line, end_line = end_line, start_line
  end
  local original_start = node.originalStartLine or node.originalLine
  local original_end = node.originalLine or node.originalStartLine
  if original_start and original_end and original_start > original_end then
    original_start, original_end = original_end, original_start
  end
  local original_available = true
  for _, comment in ipairs(comments) do
    if comment.original_commit_oid == nil then
      original_available = false
      break
    end
  end
  local out_start = start_line
  local out_end = end_line
  local out_original_start = original_start
  local out_original_end = original_end
  if file_subject then
    out_start = nil
    out_end = nil
    out_original_start = nil
    out_original_end = nil
  end
  return {
    remote_id = node.id,
    thread_node_id = node.id,
    path = node.path,
    scope = file_subject and "file" or "range",
    side = side_name(node.diffSide or node.startDiffSide),
    start_line = out_start,
    end_line = out_end,
    original_start_line = out_original_start,
    original_end_line = out_original_end,
    resolved = node.isResolved == true,
    outdated = node.isOutdated == true,
    original_availability = original_available and "snapshot_only" or "unavailable",
    comments = comments,
    complete = true,
  }
end

function M.normalize_review(review)
  local author = review.author and review.author.login
    and { name = review.author.login, kind = "human" }
    or { name = "ghost", kind = "human" }
  return {
    kind = "review",
    remote_id = review.id,
    state = review.state,
    body = review.body or "",
    author = author,
    submitted_at = review.submittedAt,
    commit_oid = review.commit and review.commit.oid or nil,
  }
end

function M.normalize_activity(pull_request)
  local activity = {
    {
      kind = "pr_metadata",
      title = pull_request.title,
      state = pull_request.state,
      head_oid = pull_request.headRefOid,
      base_oid = pull_request.baseRefOid,
    },
  }
  for _, review in ipairs(pull_request.reviews and pull_request.reviews.nodes or {}) do
    activity[#activity + 1] = M.normalize_review(review)
  end
  return activity
end

-- Fetch all thread pages, then all nested comment pages.
function M.fetch_all(transport, locator, callback)
  local threads = {}
  local seen_threads = {}
  local activity = {}
  local complete = true
  local threads_complete = true
  local errors = {}
  local page_count = 0

  local function finish()
    callback(contracts.ok({
      locator = locator,
      threads = threads,
      activity = activity,
      complete = complete,
      threads_complete = threads_complete,
      comments_complete = (function()
        local values = {}
        for _, thread in ipairs(threads) do
          values[thread.remote_id] = thread.complete
        end
        return values
      end)(),
      errors = errors,
    }))
  end

  local function fetch_comment_pages(thread, node, connection, done)
    if not (connection.pageInfo and connection.pageInfo.hasNextPage) then
      done()
      return
    end
    transport.graphql(M.COMMENTS_QUERY, {
      threadId = thread.remote_id,
      cursor = connection.pageInfo.endCursor,
    }, { hostname = locator.hostname }, function(result)
      if not result.ok then
        thread.complete = false
        complete = false
        errors[#errors + 1] = {
          scope = "comments",
          thread = thread.remote_id,
          error = result.error,
        }
        done()
        return
      end
      local next_connection = result.value.data
        and result.value.data.node
        and result.value.data.node.comments
      if not next_connection then
        thread.complete = false
        complete = false
        errors[#errors + 1] = { scope = "comments", thread = thread.remote_id, error = { code = "provider_invalid_response" } }
        done()
        return
      end
      local seen = {}
      for _, comment in ipairs(thread.comments) do
        seen[comment.remote_id] = true
      end
      for _, comment in ipairs(next_connection.nodes or {}) do
        if comment.id and not seen[comment.id] then
          seen[comment.id] = true
          thread.comments[#thread.comments + 1] = M.normalize_comment(comment)
        end
      end
      fetch_comment_pages(thread, node, next_connection, done)
    end)
  end

  local function complete_threads(index)
    if index > #threads then
      finish()
      return
    end
    local thread = threads[index]
    local node = thread._node
    fetch_comment_pages(thread, node, node.comments or {}, function()
      thread._node = nil
      complete_threads(index + 1)
    end)
  end

  local function fetch_page(cursor)
    page_count = page_count + 1
    if page_count > 1000 then
      complete = false
      threads_complete = false
      errors[#errors + 1] = { scope = "threads", error = { code = "provider_incomplete_pagination" } }
      complete_threads(1)
      return
    end
    transport.graphql(M.THREADS_QUERY, {
      owner = locator.owner,
      repo = locator.repo,
      number = locator.number,
      cursor = cursor,
    }, { hostname = locator.hostname }, function(result)
      if not result.ok then
        if #threads == 0 then
          callback(result)
          return
        end
        complete = false
        threads_complete = false
        errors[#errors + 1] = { scope = "threads", error = result.error }
        complete_threads(1)
        return
      end
      local pr = result.value.data
        and result.value.data.repository
        and result.value.data.repository.pullRequest
      local connection = pr and pr.reviewThreads
      if not connection then
        if #threads == 0 then
          callback(contracts.err("provider_invalid_response", "missing reviewThreads connection"))
          return
        end
        complete = false
        threads_complete = false
        errors[#errors + 1] = { scope = "threads", error = { code = "provider_invalid_response" } }
        complete_threads(1)
        return
      end
      if #activity == 0 and pr then
        for _, entry in ipairs(M.normalize_activity(pr)) do
          activity[#activity + 1] = entry
        end
      end
      for _, node in ipairs(connection.nodes or {}) do
        if node.id and not seen_threads[node.id] then
          seen_threads[node.id] = true
          local thread = M.normalize_thread(node)
          thread._node = node
          threads[#threads + 1] = thread
        end
      end
      if connection.pageInfo and connection.pageInfo.hasNextPage then
        if #(connection.nodes or {}) == 0
          and connection.pageInfo.endCursor == cursor
        then
          complete = false
          threads_complete = false
          errors[#errors + 1] = { scope = "threads", error = { code = "provider_incomplete_pagination" } }
          complete_threads(1)
          return
        end
        fetch_page(connection.pageInfo.endCursor)
      else
        complete_threads(1)
      end
    end)
  end

  fetch_page(nil)
end

return M
