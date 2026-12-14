-- GitHub PR locator resolution, read-only ref fetch, GraphQL import, and merge.
local git = require("review.git")
local store = require("review.store")
local M = {}
local THREADS_QUERY = "query($owner:String!,$repo:String!,$number:Int!,$cursor:String){repository(owner:$owner,name:$repo){pullRequest(number:$number){id number title state headRefName baseRefName headRefOid baseRefOid reviewThreads(first:100,after:$cursor){pageInfo{hasNextPage endCursor} nodes{id isResolved isOutdated path line originalLine startLine originalStartLine diffSide subjectType comments(first:100){pageInfo{hasNextPage endCursor} nodes{id databaseId body url createdAt updatedAt author{login}}}}} reviews(first:100){nodes{id databaseId state body submittedAt author{login}}}}}}"
local NODE_COMMENTS_QUERY = "query($threadId:ID!,$cursor:String){node(id:$threadId){... on PullRequestReviewThread{comments(first:100,after:$cursor){pageInfo{hasNextPage endCursor} nodes{id databaseId body url createdAt updatedAt author{login}}}}}}"
function M.parse_target(arg)
  if type(arg) ~= "string" or arg == "" then return nil, "PR target is required" end
  if arg:match("^https?://") then return { url = arg }, nil end
  local number = tonumber(arg:match("^#?(%d+)$"))
  if not number then return nil, "invalid PR target: " .. arg end
  return { number = number }, nil
end
local function parse_pr_url(url)
  local host, owner, repo, number = url:match("^https?://([^/]+)/([^/]+)/([^/]+)/pull/(%d+)")
  if not host then return nil, "invalid PR URL: " .. tostring(url) end
  return { hostname = host:lower(), owner = owner, repo = repo:gsub("%.git$", ""), number = tonumber(number) }, nil
end
local function discover_repository(opts)
  if type(opts.repository) == "table" then return opts.repository, nil end
  return git.discover_sync(opts.repo or opts.cwd or vim.fn.getcwd())
end
local function configured_storage_root()
  local ok, review = pcall(require, "review")
  if ok and review.is_configured and review.is_configured() then return review.config().storage.root end
  return nil
end
local function resolve_store_root(opts, info)
  return store.resolve_root({ storage_root = opts.storage_root or configured_storage_root(), repository = info })
end
function M.resolve_locator(opts, cb)
  opts = opts or {}
  local url = opts.url
  if not url and type(opts.arg) == "string" and opts.arg:match("^https?://") then url = opts.arg end
  if url then
    local locator, err = parse_pr_url(url)
    if not locator then return cb(nil, err) end
    locator.remote_url = opts.remote_url
    return cb(locator, nil)
  end
  local number = opts.number
  if not number and opts.arg then
    local target, target_err = M.parse_target(opts.arg)
    if not target then return cb(nil, target_err) end
    number = target.number
  end
  number = tonumber(number)
  if not number then return cb(nil, "PR number is required") end
  local cwd = opts.repo or opts.cwd or vim.fn.getcwd()
  git.remotes(cwd, function(remotes, err)
    if not remotes then return cb(nil, err) end
    local chosen
    if opts.remote then
      chosen = remotes[opts.remote]
      if not chosen then return cb(nil, "remote not found: " .. tostring(opts.remote)) end
    else
      chosen = remotes.upstream or remotes.origin
      if not chosen then
        local names = vim.tbl_keys(remotes)
        if #names == 1 then chosen = remotes[names[1]] end
      end
    end
    if not chosen then return cb(nil, "could not determine remote; use --remote <name>") end
    if not chosen.hostname or not chosen.owner or not chosen.repo then return cb(nil, "remote URL is not a supported GitHub URL") end
    cb({ hostname = chosen.hostname, owner = chosen.owner, repo = chosen.repo, number = number,
      remote = chosen.name, remote_url = opts.remote_url or chosen.url }, nil)
  end)
end
local function normalize_comment(comment)
  local author_login = comment.author and comment.author.login or comment.author_login or "unknown"
  local body = comment.body or ""
  return {
    remote = { node_id = comment.id or comment.node_id, rest_id = comment.databaseId or comment.rest_id,
      url = comment.url, author_login = author_login, created_at = comment.createdAt or comment.created_at,
      updated_at = comment.updatedAt or comment.updated_at, last_observed_body = body },
    body = body, author = { name = author_login, kind = "human" },
    created_at = comment.createdAt or comment.created_at or store.now(),
    updated_at = comment.updatedAt or comment.updated_at,
  }
end
local function normalize_thread(node, comments_raw)
  local comments = {}
  local raw = comments_raw or (node.comments and node.comments.nodes) or {}
  for _, comment in ipairs(raw) do comments[#comments + 1] = normalize_comment(comment) end
  local is_file = node.subjectType == "FILE"
  local line = is_file and nil or node.line
  local original_line = is_file and nil or (node.originalLine or node.line)
  local start_line = is_file and nil or (node.startLine or node.originalStartLine or line)
  local original_start_line = is_file and nil or (node.originalStartLine or node.startLine or original_line)
  local is_resolved, is_outdated = node.isResolved == true, node.isOutdated == true
  return {
    path = node.path, is_resolved = is_resolved, is_outdated = is_outdated,
    subject_type = node.subjectType or "LINE", diff_side = node.diffSide,
    line = line, original_line = original_line, start_line = start_line, original_start_line = original_start_line,
    comments = comments,
    remote = { node_id = node.id, is_resolved = is_resolved, is_outdated = is_outdated, path = node.path,
      line = line, original_line = original_line, start_line = start_line,
      original_start_line = original_start_line, subject_type = node.subjectType or "LINE", diff_side = node.diffSide },
  }
end
local function normalize_review(review)
  local login = review.author and review.author.login or "unknown"
  return {
    remote = { node_id = review.id, rest_id = review.databaseId, state = review.state, body = review.body,
      submitted_at = review.submittedAt, author_login = login },
    state = review.state, body = review.body, author = { name = login, kind = "human" },
  }
end
function M.fetch_conversations(transport, locator, cb)
  local observation, seen_reviews = { threads = {}, reviews = {}, metadata = {} }, {}
  local function finish(err) if err then return cb(nil, err) end cb(observation, nil) end
  local function append_reviews(reviews)
    for _, review in ipairs(reviews or {}) do
      local key = review.id or review.databaseId or review.state .. tostring(#observation.reviews)
      if not seen_reviews[key] then
        seen_reviews[key] = true
        observation.reviews[#observation.reviews + 1] = normalize_review(review)
      end
    end
  end
  local function fetch_more_comments(thread_node, comments, cursor, done)
    transport.graphql(NODE_COMMENTS_QUERY, { threadId = thread_node.id, cursor = cursor }, { hostname = locator.hostname }, function(data, err)
      if not data then return done(nil, err) end
      local connection = data.node and data.node.comments or {}
      for _, comment in ipairs(connection.nodes or {}) do comments[#comments + 1] = comment end
      local page = connection.pageInfo or {}
      if page.hasNextPage and page.endCursor then return fetch_more_comments(thread_node, comments, page.endCursor, done) end
      done(comments, nil)
    end)
  end
  local function process_threads(nodes, index, done)
    if index > #nodes then return done(nil) end
    local node = nodes[index]
    local connection = node.comments or {}
    local raw = {}
    for _, comment in ipairs(connection.nodes or {}) do raw[#raw + 1] = comment end
    local page = connection.pageInfo or {}
    local function collect(err)
      if err then return done(err) end
      observation.threads[#observation.threads + 1] = normalize_thread(node, raw)
      process_threads(nodes, index + 1, done)
    end
    if page.hasNextPage and page.endCursor then
      fetch_more_comments(node, raw, page.endCursor, function(_, err) collect(err) end)
    else collect(nil) end
  end
  local function fetch_threads(cursor)
    local variables = { owner = locator.owner, repo = locator.repo, number = locator.number, cursor = cursor }
    transport.graphql(THREADS_QUERY, variables, { hostname = locator.hostname }, function(data, err)
      if not data then return finish(err) end
      local pull = data.repository and data.repository.pullRequest
      if not pull then return finish("PR not found in GraphQL response") end
      if not observation.metadata.id then
        observation.metadata = { id = pull.id, number = pull.number or locator.number, title = pull.title,
          state = pull.state, head_oid = pull.headRefOid, base_oid = pull.baseRefOid,
          head_ref = pull.headRefName, base_ref = pull.baseRefName }
      end
      if cursor == nil then append_reviews(pull.reviews and pull.reviews.nodes) end
      local connection = pull.reviewThreads or {}
      local page = connection.pageInfo or {}
      process_threads(connection.nodes or {}, 1, function(thread_err)
        if thread_err then return finish(thread_err) end
        if page.hasNextPage and page.endCursor then return fetch_threads(page.endCursor) end
        finish(nil)
      end)
    end)
  end
  fetch_threads(nil)
end
local function obs_thread_fields(thread)
  local remote = thread.remote or {}
  local is_resolved = thread.is_resolved
  if is_resolved == nil then is_resolved = remote.is_resolved end
  if is_resolved == nil then is_resolved = thread.isResolved == true end
  local is_outdated = thread.is_outdated
  if is_outdated == nil then is_outdated = remote.is_outdated end
  if is_outdated == nil then is_outdated = thread.isOutdated == true end
  local path = thread.path or remote.path
  local subject_type = thread.subject_type or remote.subject_type or thread.subjectType or "LINE"
  local line = thread.line or remote.line
  local original_line = thread.original_line or remote.original_line or line
  local start_line = thread.start_line or remote.start_line or line
  local original_start_line = thread.original_start_line or remote.original_start_line or original_line
  return {
    node_id = remote.node_id or thread.node_id or thread.id, path = path, subject_type = subject_type,
    is_resolved = is_resolved == true, is_outdated = is_outdated == true, line = line,
    original_line = original_line, start_line = start_line, original_start_line = original_start_line,
    diff_side = thread.diff_side or remote.diff_side,
  }
end
local function obs_comment_fields(comment)
  local remote = comment.remote or {}
  local body = comment.body
  if body == nil then body = remote.last_observed_body end
  local author
  if type(comment.author) == "table" then author = { name = comment.author.name or "unknown", kind = comment.author.kind or "human" }
  elseif type(comment.author) == "string" then author = { name = comment.author, kind = "human" }
  else author = { name = remote.author_login or comment.author_login or "unknown", kind = "human" } end
  return {
    node_id = remote.node_id or comment.node_id or comment.id,
    rest_id = remote.rest_id or comment.rest_id or comment.databaseId,
    body = body or "", author = author, url = comment.url or remote.url,
    created_at = comment.created_at or comment.createdAt or remote.created_at,
    updated_at = comment.updated_at or comment.updatedAt or remote.updated_at,
  }
end
local function build_remote_anchor(fields)
  local is_file, outdated = fields.subject_type == "FILE", fields.is_outdated
  local original_start = is_file and nil or fields.original_start_line
  local original_end = is_file and nil or (fields.original_line or fields.original_start_line)
  local current_start = is_file and nil or (fields.start_line or fields.line)
  local current_end = is_file and nil or (fields.line or fields.start_line)
  return {
    scope = is_file and "file" or (original_start == original_end and "line" or "range"),
    side = fields.diff_side == "LEFT" and "old" or "content",
    original = { path = fields.path, snapshot_id = nil, start_line = original_start, end_line = original_end,
      selected_lines = {}, context_before = {}, context_after = {}, buffer_only = false },
    current = { path = fields.path, start_line = current_start, end_line = current_end,
      state = outdated and "outdated" or "exact", reason = outdated and "outdated" or nil },
  }
end
local function remote_comment_record(comment)
  return {
    id = store.new_id("c"), author = comment.author, body = comment.body,
    created_at = comment.created_at or store.now(),
    remote = { node_id = comment.node_id, rest_id = comment.rest_id, url = comment.url,
      author_login = comment.author.name, last_observed_body = comment.body },
  }
end
function M.merge_conversations(session, observation)
  session.threads = session.threads or {}
  local created, updated, conflicts = 0, 0, 0
  local now = store.now()
  local function find_thread(node_id)
    for _, thread in ipairs(session.threads) do
      if thread.remote and node_id and thread.remote.node_id == node_id then return thread end
    end
  end
  local function find_comment(comments, node_id, rest_id)
    for _, comment in ipairs(comments or {}) do
      local remote = comment.remote
      if remote and ((node_id and remote.node_id == node_id) or (rest_id and remote.rest_id == rest_id)) then return comment end
    end
  end
  for _, obs_thread in ipairs(observation.threads or {}) do
    local fields = obs_thread_fields(obs_thread)
    local obs_comments = {}
    for _, comment in ipairs(obs_thread.comments or {}) do obs_comments[#obs_comments + 1] = obs_comment_fields(comment) end
    local existing = fields.node_id and find_thread(fields.node_id) or nil
    local changed = false
    if not existing then
      local comments = {}
      for _, comment in ipairs(obs_comments) do comments[#comments + 1] = remote_comment_record(comment) end
      local resolution = fields.is_resolved and "resolved" or "open"
      session.threads[#session.threads + 1] = {
        id = store.new_id("t"), type = "issue", resolution = resolution,
        created_at = comments[1] and comments[1].created_at or now, updated_at = now,
        anchor = build_remote_anchor(fields), comments = comments, reports = {},
        remote = { node_id = fields.node_id, is_resolved = fields.is_resolved, is_outdated = fields.is_outdated,
          path = fields.path, last_observed_resolution = resolution, pending_resolution = nil },
      }
      created = created + 1
      changed = true
    else
      existing.comments = existing.comments or {}
      existing.remote = existing.remote or {}
      local remote = existing.remote
      if fields.is_outdated and not remote.is_outdated then
        existing.anchor = existing.anchor or {}
        existing.anchor.current = { path = fields.path, start_line = nil, end_line = nil, state = "outdated", reason = "outdated" }
        changed = true
      end
      if remote.is_resolved ~= fields.is_resolved or remote.is_outdated ~= fields.is_outdated or remote.path ~= fields.path then
        remote.is_resolved, remote.is_outdated, remote.path = fields.is_resolved, fields.is_outdated, fields.path
        changed = true
      end
      for _, comment in ipairs(obs_comments) do
        local local_comment = find_comment(existing.comments, comment.node_id, comment.rest_id)
        if not local_comment then
          existing.comments[#existing.comments + 1] = remote_comment_record(comment)
          changed = true
        else
          local c_remote = local_comment.remote or {}
          local old_body = c_remote.last_observed_body or ""
          local local_changed = local_comment.edited_at ~= nil and local_comment.body ~= old_body
          local remote_changed = comment.body ~= old_body
          if local_changed and remote_changed then
            c_remote.conflict = { local_body = local_comment.body, remote_body = comment.body, at = now }
            c_remote.last_observed_body = comment.body
            conflicts = conflicts + 1
            changed = true
          elseif remote_changed then
            local_comment.body = comment.body
            c_remote.last_observed_body = comment.body
            changed = true
          end
          if c_remote.node_id ~= comment.node_id or c_remote.rest_id ~= comment.rest_id or c_remote.url ~= comment.url then
            c_remote.node_id, c_remote.rest_id, c_remote.url = comment.node_id, comment.rest_id, comment.url
            changed = true
          end
          local_comment.remote = c_remote
        end
      end
      local observed_resolution = fields.is_resolved and "resolved" or "open"
      local local_resolution = existing.resolution or "open"
      local last_resolution = remote.last_observed_resolution or "open"
      if remote.pending_resolution then existing.resolution = remote.pending_resolution
      elseif local_resolution ~= last_resolution then existing.resolution = local_resolution
      elseif local_resolution ~= observed_resolution then
        existing.resolution = observed_resolution
        remote.last_observed_resolution = observed_resolution
        changed = true
      else remote.last_observed_resolution = observed_resolution end
      if changed then existing.updated_at = now; updated = updated + 1 end
    end
  end
  if created > 0 or updated > 0 then
    session.updated_at = now
    session.revision = (session.revision or 0) + 1
  end
  return { created = created, updated = updated, conflicts = conflicts }
end
local function do_fetch_refs(repository, opts, locator, pr, cb)
  local prefix = "refs/efiew/pr/" .. tostring(locator.number)
  local head_local, base_local = prefix .. "/head", prefix .. "/base"
  local remote_url = opts.remote_url or locator.remote_url
    or ("https://" .. tostring(locator.hostname) .. "/" .. locator.owner .. "/" .. locator.repo .. ".git")
  local function fetch_one(sha, ref, done)
    if type(opts.fetch_ref) == "function" then return opts.fetch_ref(repository.root, remote_url, sha, ref, done) end
    return git.fetch_ref(repository.root, remote_url, sha, ref, done)
  end
  fetch_one(pr.head.sha, head_local, function(ok, err)
    if not ok then return cb(nil, err) end
    fetch_one(pr.base.sha, base_local, function(ok2, err2)
      if not ok2 then return cb(nil, err2) end
      cb({ head_ref = head_local, base_ref = base_local }, nil)
    end)
  end)
end
local function pr_metadata(locator, pr, refs)
  return {
    hostname = locator.hostname, owner = locator.owner, repo = locator.repo, number = locator.number,
    title = pr.title, state = pr.state, head_oid = pr.head.sha, base_oid = pr.base.sha,
    head_ref = pr.head.ref, base_ref = pr.base.ref,
    fetched_head_ref = refs.head_ref, fetched_base_ref = refs.base_ref,
  }
end
function M.open(opts, cb)
  opts = opts or {}
  local info, info_err = discover_repository(opts)
  if not info then return cb(nil, info_err or "not inside a git repository") end
  local store_root, root_err = resolve_store_root(opts, info)
  if not store_root then return cb(nil, root_err) end
  local function with_locator(locator)
    if opts.cached then
      local session = store.find_pr_session(store_root, locator)
      if not session then
        return cb(nil, ("no cached PR session for %s/%s#%s"):format(locator.owner, locator.repo, tostring(locator.number)))
      end
      return cb({ session = session, repository = info, store_root = store_root }, nil)
    end
    local transport = opts.transport or require("review.github.transport").new({ exec = opts.gh_exec })
    local path = ("/repos/%s/%s/pulls/%d"):format(locator.owner, locator.repo, locator.number)
    transport.rest_get(path, { hostname = locator.hostname }, function(pr, pr_err)
      if not pr then return cb(nil, pr_err) end
      if not (pr.head and pr.head.sha and pr.base and pr.base.sha) then return cb(nil, "PR metadata is missing head/base commits") end
      do_fetch_refs(info, opts, locator, pr, function(refs, refs_err)
        if not refs then return cb(nil, refs_err) end
        M.fetch_conversations(transport, locator, function(observation, conv_err)
          if not observation then return cb(nil, conv_err) end
          local session = store.find_pr_session(store_root, locator)
          local meta = pr_metadata(locator, pr, refs)
          if not session then
            session = store.new_session({ name = opts.name, source = {
              kind = "pr", root = info.root, checkout_id = info.checkout_id, branch = pr.head.ref,
              detached = false, content_source = "pr", base_ref = pr.base.ref, policy = "direct", pr = meta,
            } })
          else
            session.source = session.source or { kind = "pr" }
            session.source.kind, session.source.root, session.source.checkout_id = "pr", info.root, info.checkout_id
            session.source.branch, session.source.detached, session.source.content_source = pr.head.ref, false, "pr"
            session.source.base_ref, session.source.policy, session.source.pr = pr.base.ref, "direct", meta
          end
          local merge = M.merge_conversations(session, observation)
          local saved, save_err = store.save_session(store_root, session)
          if not saved then return cb(nil, save_err) end
          local binding, bind_err = store.write_binding(store_root, info.checkout_id, {
            session_id = session.id, branch = session.source.branch, detached = false, root = info.root,
          })
          if not binding then return cb(nil, bind_err) end
          cb({ session = session, repository = info, store_root = store_root, merge = merge }, nil)
        end)
      end)
    end)
  end
  M.resolve_locator(opts, function(locator, locator_err)
    if not locator then return cb(nil, locator_err) end
    with_locator(locator)
  end)
end
function M.import(opts, cb)
  opts = opts or {}
  local store_root, session = opts.store_root, nil
  if opts.session_id then
    if not store_root then return cb(nil, "store_root is required with session_id") end
    local read_err
    session, read_err = store.read_session(store_root, opts.session_id)
    if not session then return cb(nil, read_err) end
  elseif type(opts.session) == "table" then session = opts.session end
  if not session then return cb(nil, "PR session is required") end
  local info
  if type(opts.repository) == "table" then info = opts.repository
  else
    local cwd = opts.repo or opts.cwd or (session.source and session.source.root)
    if not cwd then return cb(nil, "repository is required") end
    local info_err
    info, info_err = git.discover_sync(cwd)
    if not info then return cb(nil, info_err or "not inside a git repository") end
  end
  if not store_root then
    local root_err
    store_root, root_err = resolve_store_root(opts, info)
    if not store_root then return cb(nil, root_err) end
    local read_err
    session, read_err = store.read_session(store_root, session.id)
    if not session then return cb(nil, read_err) end
  end
  local source = session.source or {}
  local pr_source = source.pr
  if source.kind ~= "pr" or type(pr_source) ~= "table" then return cb(nil, "active session is not a PR review session") end
  local locator = { hostname = pr_source.hostname, owner = pr_source.owner, repo = pr_source.repo,
    number = pr_source.number, remote_url = opts.remote_url }
  local transport = opts.transport or require("review.github.transport").new({ exec = opts.gh_exec })
  local path = ("/repos/%s/%s/pulls/%d"):format(locator.owner, locator.repo, locator.number)
  transport.rest_get(path, { hostname = locator.hostname }, function(pr, pr_err)
    if not pr then return cb(nil, pr_err) end
    if not (pr.head and pr.head.sha and pr.base and pr.base.sha) then return cb(nil, "PR metadata is missing head/base commits") end
    do_fetch_refs(info, opts, locator, pr, function(refs, refs_err)
      if not refs then return cb(nil, refs_err) end
      M.fetch_conversations(transport, locator, function(observation, conv_err)
        if not observation then return cb(nil, conv_err) end
        session.source.pr = vim.tbl_extend("force", pr_source, pr_metadata(locator, pr, refs))
        session.source.branch, session.source.base_ref = pr.head.ref, pr.base.ref
        local merge = M.merge_conversations(session, observation)
        local saved, save_err = store.save_session(store_root, session)
        if not saved then return cb(nil, save_err) end
        cb({ session = session, repository = info, store_root = store_root, merge = merge }, nil)
      end)
    end)
  end)
end
return M
