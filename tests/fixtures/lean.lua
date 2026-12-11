-- Shared builders for lean-patch regression and compatibility tests.

local contracts = require("review.contracts")
local repo_fixture = require("tests.fixtures.repo")
local snapshot = require("review.snapshot")

local M = {}

function M.with_cleanup(fn)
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

function M.await(ctx, fn, opts, timeout)
  return ctx.await(function(done)
    return fn(opts, done)
  end, timeout or 30000)
end

function M.request(document, root, request_id, extra)
  local value = {
    session = document.id,
    storage_root = root,
    actor = { name = "reviewer", kind = "human" },
    request_id = request_id,
  }
  for key, item in pairs(extra or {}) do
    value[key] = item
  end
  return value
end

function M.repo(prefix)
  local repo = repo_fixture.init(prefix)
  repo.write("a.txt", { "one", "two", "three", "four" })
  repo.git({ "add", "--", "." })
  repo.git({ "commit", "-q", "-m", "fixture" })
  return repo
end

function M.file_snapshot(repo, path, opts)
  return snapshot.read_file(repo.path(path or "a.txt"), {
    source = "worktree",
    path = path or "a.txt",
    max_bytes = opts and opts.max_bytes,
  })
end

function M.anchor(revision_id, snapshot_id, opts)
  opts = opts or {}
  local start_line = opts.start_line or 2
  local end_line = opts.end_line or start_line
  local selected = opts.selected_lines or { "two" }
  return {
    scope = opts.scope or (start_line == end_line and "line" or "range"),
    side = opts.side or "content",
    original = {
      revision_id = revision_id,
      path = opts.path or "a.txt",
      source = opts.source or "worktree",
      snapshot_id = snapshot_id,
      start_line = opts.scope == "file" and nil or start_line,
      end_line = opts.scope == "file" and nil or end_line,
      selected_lines = opts.scope == "file" and nil or selected,
      context_before = {},
      context_after = {},
      availability = opts.availability or "saved",
    },
    current = {
      revision_id = revision_id,
      path = opts.path or "a.txt",
      snapshot_id = snapshot_id,
      state = opts.state or "exact",
      start_line = opts.scope == "file" and nil or start_line,
      end_line = opts.scope == "file" and nil or end_line,
      availability = opts.availability or "saved",
    },
  }
end

function M.local_session(ctx, repo, opts)
  opts = opts or {}
  local repository = M.await(ctx, function(cwd, done)
    return require("review.git").discover({ cwd = cwd }, done)
  end, repo.dir).value
  local file = M.file_snapshot(repo).value
  local schema = require("review.schema")
  local store = require("review.store")
  local session = require("review.session")
  local revision = schema.new_revision({
    content_source = "worktree",
    base_ref = "main",
    base_oid = repo.head(),
    head_oid = repo.head(),
    policy = "direct",
    files = { { path = "a.txt", side = "content", snapshot_id = file.id } },
  }).value
  local document = schema.new_session({
    name = opts.name or "Lean local session",
    source = {
      kind = "local",
      content_source = "worktree",
      checkout_id = repository.checkout_id,
      root = repo.dir,
    },
    comparison = {
      content_source = "worktree",
      base_ref = "main",
      base_oid = revision.base_oid,
      head_oid = revision.head_oid,
      policy = "direct",
    },
    revisions = { revision },
    current_revision_id = revision.id,
  }).value
  local root = store.resolve_root({ repository = repository }).value
  local stored = M.await(ctx, function(spec, done)
    return store.transaction(spec, done)
  end, {
    storage_root = root,
    session_id = document.id,
    initial_document = document,
    mutate = function(value)
      return require("review.contracts").ok({ document = value })
    end,
  })
  assert(stored.ok, vim.inspect(stored.error))
  local selected = M.await(ctx, function(spec, done)
    return session.select(spec, done)
  end, { repository = repository, session_id = document.id })
  assert(selected.ok, vim.inspect(selected.error))
  return repository, stored.value.document, root, revision, file
end

function M.pr_session(ctx, repo, opts)
  opts = opts or {}
  local repository = M.await(ctx, function(cwd, done)
    return require("review.git").discover({ cwd = cwd }, done)
  end, repo.dir).value
  local schema = require("review.schema")
  local store = require("review.store")
  local session = require("review.session")
  local revision = schema.new_revision({
    content_source = "pr",
    source_head_oid = opts.head or "head",
    base_ref = "main",
    base_oid = opts.base or "base",
    head_oid = opts.head or "head",
    policy = "merge-base",
    files = opts.files or {},
  }).value
  local document = schema.new_session({
    name = opts.name or "Lean PR session",
    source = {
      kind = "pr",
      content_source = "pr",
      provider = { hostname = "github.com", owner = "base", repo = "repo", number = opts.number or 1 },
      root = repo.dir,
    },
    comparison = {
      content_source = "pr",
      base_ref = "main",
      base_oid = revision.base_oid,
      head_oid = revision.head_oid,
      policy = "merge-base",
    },
    revisions = { revision },
    current_revision_id = revision.id,
  }).value
  local root = store.resolve_root({ repository = repository }).value
  local stored = M.await(ctx, function(spec, done)
    return store.transaction(spec, done)
  end, {
    storage_root = root,
    session_id = document.id,
    initial_document = document,
    mutate = function(value)
      return require("review.contracts").ok({ document = value })
    end,
  })
  assert(stored.ok, vim.inspect(stored.error))
  local selected = M.await(ctx, function(spec, done)
    return session.select(spec, done)
  end, { repository = repository, session_id = document.id })
  assert(selected.ok, vim.inspect(selected.error))
  return repository, stored.value.document, root, revision
end

function M.fake_transport(handler)
  local calls = { reads = {}, writes = {}, graphql = {} }
  local transport = {}
  function transport.rest_get(path, opts, callback)
    calls.reads[#calls.reads + 1] = { path = path, opts = opts }
    callback(handler("read", "GET", path, nil, nil))
    return { cancel = function() return true end }
  end
  function transport.rest_write(method, path, body, opts, callback)
    calls.writes[#calls.writes + 1] = { method = method, path = path, body = body, opts = opts }
    callback(handler("write", method, path, body, nil))
    return { cancel = function() return true end }
  end
  function transport.graphql(query, variables, opts, callback)
    calls.graphql[#calls.graphql + 1] = { query = query, variables = variables, opts = opts }
    callback(handler("graphql", "POST", nil, variables, query))
    return { cancel = function() return true end }
  end
  return transport, calls
end

function M.ok(value)
  return contracts.ok(value)
end

function M.err(code, message, details)
  return contracts.err(code, message, details)
end

return M
