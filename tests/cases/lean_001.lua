-- LP-01: one captured context across suggestion composer, CLI, import, and
-- selected-session activation.

local api = require("review.api")
local cli = require("review.cli")
local composer = require("review.ui.composer")
local contracts = require("review.contracts")
local git = require("review.git")
local lean = require("tests.fixtures.lean")
local lifecycle = require("review.lifecycle")
local local_review = require("review.local")
local pr = require("review.pr")
local schema = require("review.schema")
local session = require("review.session")
local store = require("review.store")

local function create_local(ctx, repo)
  local repository = lean.await(ctx, function(opts, done)
    return git.discover({ cwd = opts }, done)
  end, repo.dir).value
  local file = lean.file_snapshot(repo).value
  local revision = schema.new_revision({
    content_source = "worktree",
    base_ref = "main",
    base_oid = repo.head(),
    head_oid = repo.head(),
    policy = "direct",
    files = { { path = "a.txt", side = "content", snapshot_id = file.id } },
  }).value
  local document = schema.new_session({
    name = "LP-01 local",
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
  local stored = lean.await(ctx, function(spec, done)
    return store.transaction(spec, done)
  end, {
    storage_root = root,
    session_id = document.id,
    initial_document = document,
    mutate = function(value)
      return contracts.ok({ document = value })
    end,
  })
  assert(stored.ok, vim.inspect(stored.error))
  local selected = lean.await(ctx, function(spec, done)
    return session.select(spec, done)
  end, { repository = repository, session_id = document.id })
  assert(selected.ok, vim.inspect(selected.error))
  return repository, stored.value.document, root, revision, file
end

local function create_pr(ctx, repo, repository)
  local revision = schema.new_revision({
    content_source = "pr",
    source_head_oid = "head",
    base_ref = "main",
    base_oid = "base",
    head_oid = "head",
    policy = "merge-base",
    files = {},
  }).value
  local document = schema.new_session({
    name = "LP-01 PR",
    source = {
      kind = "pr",
      content_source = "pr",
      provider = { hostname = "github.com", owner = "base", repo = "repo", number = 1 },
      root = repo.dir,
    },
    comparison = {
      content_source = "pr",
      base_ref = "main",
      base_oid = "base",
      head_oid = "head",
      policy = "merge-base",
    },
    revisions = { revision },
    current_revision_id = revision.id,
  }).value
  local root = store.resolve_root({ repository = repository }).value
  local stored = lean.await(ctx, function(spec, done)
    return store.transaction(spec, done)
  end, {
    storage_root = root,
    session_id = document.id,
    initial_document = document,
    mutate = function(value)
      return contracts.ok({ document = value })
    end,
  })
  assert(stored.ok, vim.inspect(stored.error))
  return stored.value.document, root
end

local function capture_io(fn)
  local stdout, stderr = {}, {}
  local original_out, original_err = io.stdout, io.stderr
  io.stdout = { write = function(_, value) stdout[#stdout + 1] = value end }
  io.stderr = { write = function(_, value) stderr[#stderr + 1] = value end }
  local ok, code = pcall(fn)
  io.stdout, io.stderr = original_out, original_err
  if not ok then
    error(code, 0)
  end
  return code, table.concat(stdout), table.concat(stderr)
end

return {
  {
    name = "suggestion composer saves against the captured source buffer and persists one thread",
    tags = { "LP-01" },
    run = function(ctx)
      lean.with_cleanup(function(defer)
        local repo = lean.repo("lean001-suggest")
        defer(repo.cleanup)
        defer(function()
          lifecycle.disable()
        end)
        local _, document, root = create_local(ctx, repo)
        vim.cmd.edit(repo.path("a.txt"))
        vim.api.nvim_win_set_cursor(0, { 2, 0 })
        local source_before = repo.read_bytes("a.txt")
        local pending = local_review.suggest({
          cwd = repo.dir,
          range = { start_line = 2, end_line = 2 },
        }, function() end)
        ctx.truthy(pending, "suggest starts")
        ctx.wait_for(function()
          return composer.is_composer(vim.api.nvim_get_current_buf())
        end, 5000, "suggestion composer opens")
        local composer_buf = vim.api.nvim_get_current_buf()
        composer.set_body(composer_buf, "replacement two")
        composer.save(composer_buf)
        ctx.wait_for(function()
          local entries = api.entries({ session = document.id, storage_root = root })
          return entries.ok and entries.value.count == 1
        end, 20000, "suggestion persists")
        local entry = api.entries({ session = document.id, storage_root = root }).value.entries[1]
        ctx.eq(entry.comments[1].kind, "suggestion")
        ctx.eq(entry.comments[1].suggestion.replacement_lines[1], "replacement two")
        ctx.eq(repo.read_bytes("a.txt"), source_before, "source bytes unchanged")
      end)
    end,
  },
  {
    name = "CLI show discovers the store from the repository for an explicit session ID",
    tags = { "LP-01" },
    run = function(ctx)
      lean.with_cleanup(function(defer)
        local repo = lean.repo("lean001-cli")
        defer(repo.cleanup)
        local _, document, root, revision, file = create_local(ctx, repo)
        local created = lean.await(ctx, function(opts, done)
          return api.add_thread(opts, done)
        end, lean.request(document, root, "lean-cli-thread", {
          anchor = lean.anchor(revision.id, file.id),
          body = "CLI visible comment",
        }))
        ctx.truthy(created.ok, vim.inspect(created.error))
        local thread_id = created.value.entry.id
        local previous = vim.fn.getcwd()
        vim.fn.chdir(repo.dir)
        defer(function()
          vim.fn.chdir(previous)
        end)
        local code, stdout, stderr = capture_io(function()
          return cli.main({ "show", "--session", document.id, "--id", thread_id })
        end)
        ctx.eq(code, 0, "CLI exits cleanly: " .. stderr)
        local decoded = vim.json.decode(stdout)
        ctx.eq(decoded.id, thread_id)
      end)
    end,
  },
  {
    name = "import discovers repository/session context before an explicit provider attempt",
    tags = { "LP-01" },
    run = function(ctx)
      lean.with_cleanup(function(defer)
        local repo = lean.repo("lean001-import")
        defer(repo.cleanup)
        local repository = lean.await(ctx, function(opts, done)
          return git.discover({ cwd = opts }, done)
        end, repo.dir).value
        local document = create_pr(ctx, repo, repository)
        local transport = lean.fake_transport(function()
          return contracts.err("provider_error", "offline fake")
        end)
        local result = lean.await(ctx, function(opts, done)
          return pr.import(opts, done)
        end, {
          cwd = repo.dir,
          session_id = document.id,
          transport = transport,
        })
        ctx.eq(result.error.code, "provider_error", "import got through context discovery")
      end)
    end,
  },
  {
    name = "selecting another session rebinds lifecycle to that session",
    tags = { "LP-01" },
    run = function(ctx)
      lean.with_cleanup(function(defer)
        local repo = lean.repo("lean001-select")
        defer(repo.cleanup)
        defer(function()
          lifecycle.disable()
        end)
        local _, first = create_local(ctx, repo)
        local repository = lean.await(ctx, function(opts, done)
          return git.discover({ cwd = opts }, done)
        end, repo.dir).value
        local second = schema.new_session({
          name = "LP-01 second",
          source = {
            kind = "local",
            content_source = "worktree",
            checkout_id = repository.checkout_id,
            root = repo.dir,
          },
          comparison = {
            content_source = "worktree",
            base_ref = "main",
            base_oid = "base",
            head_oid = "head",
            policy = "direct",
          },
          revisions = {},
        }).value
        local root = store.resolve_root({ repository = repository }).value
        local stored = lean.await(ctx, function(spec, done)
          return store.transaction(spec, done)
        end, {
          storage_root = root,
          session_id = second.id,
          initial_document = second,
          mutate = function(value)
            return contracts.ok({ document = value })
          end,
        })
        ctx.truthy(stored.ok, vim.inspect(stored.error))
        local selected = lean.await(ctx, function(opts, done)
          return local_review.sessions_command(opts, done)
        end, { cwd = repo.dir, id = second.id })
        ctx.truthy(selected.ok, vim.inspect(selected.error))
        ctx.eq(lifecycle.status().session_id, second.id)
        ctx.neq(lifecycle.status().session_id, first.id)
      end)
    end,
  },
}
