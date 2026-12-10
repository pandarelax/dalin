-- LP-00 standalone red-regression probes. Not discovered by tests/run.lua.
-- Run: nvim --clean --headless -l tests/regressions/lean_probe.lua
-- These print EXPECTED-FAIL for the behaviors the lean patches must fix.

local this = debug.getinfo(1, "S").source:sub(2)
local root = vim.fn.fnamemodify(this, ":p:h:h:h")
package.path = table.concat({
  root .. "/lua/?.lua",
  root .. "/lua/?/init.lua",
  root .. "/?.lua",
  package.path,
}, ";")
vim.opt.runtimepath:prepend(root)

local api = require("review.api")
local bundle = require("review.export.bundle")
local contracts = require("review.contracts")
local composer = require("review.ui.composer")
local git = require("review.git")
local lean = require("tests.fixtures.lean")
local lifecycle = require("review.lifecycle")
local local_review = require("review.local")
local pr = require("review.pr")
local schema = require("review.schema")
local session = require("review.session")
local snapshot = require("review.snapshot")
local store = require("review.store")
local transport_mod = require("review.providers.github_transport")
local write = require("review.providers.github_write")

local cleanups = {}
local function defer(fn)
  cleanups[#cleanups + 1] = fn
end
local function cleanup()
  for index = #cleanups, 1, -1 do
    pcall(cleanups[index])
  end
end

local function await(fn, opts)
  local done = false
  local value = nil
  fn(opts, function(result)
    value = result
    done = true
  end)
  vim.wait(30000, function()
    return done
  end, 10)
  return value
end

local function report(name, expected, observed)
  print(("%s: expected %s; observed %s"):format(name, expected, observed))
end

local function setup_session(ctx)
  local repo = lean.repo("lean-probe")
  defer(repo.cleanup)
  local repository = await(function(opts, done)
    return git.discover({ cwd = opts.cwd }, done)
  end, { cwd = repo.dir }).value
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
    name = "Lean probe",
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
  local root_result = store.resolve_root({ repository = repository }).value
  local created = await(function(spec, done)
    return store.transaction(spec, done)
  end, {
    storage_root = root_result,
    session_id = document.id,
    initial_document = document,
    mutate = function(value)
      return contracts.ok({ document = value })
    end,
  })
  await(function(opts, done)
    return session.select({ repository = opts, session_id = document.id }, done)
  end, repository)
  return repo, repository, created.value.document, root_result, revision, file
end

-- LP-05: GraphQL request argv wraps typed variables into a string field.
do
  local captured = nil
  local transport = transport_mod.new({
    exec = function(command, opts, on_exit)
      captured = command
      on_exit({ code = 0, stdout = "{}", stderr = "" })
      return { kill = function() end }
    end,
  })
  transport.graphql("query($threadId: ID!) { viewer { login } }", { threadId = "PRRT_1" }, {}, function() end)
  local command = table.concat(captured or {}, " ")
  local wrapped = command:find("variables=", 1, true) ~= nil
  report("LP-05 GraphQL variables", "typed variables or JSON stdin", wrapped and "variables=<encoded string>" or "typed")
end

-- LP-05: a documented review response without data.comments cannot bind.
do
  local operation = {
    id = "o_00000000000000000000000000000001",
    kind = "inline_comment",
    payload = { path = "a.txt", body = "body", line = 1, side = "RIGHT" },
  }
  local transport = {
    rest_write = function(_, _, _, _, callback)
      callback(contracts.ok({ data = { id = 42, node_id = "PRR_42", state = "COMMENTED" } }))
    end,
    rest_get = function(_, _, callback)
      callback(contracts.ok({
        data = { { id = 420, node_id = "PRRC_420", path = "a.txt", body = "body", line = 1, side = "RIGHT" } },
      }))
    end,
  }
  local result = await(function(opts, done)
    return write.send_batch({ operation }, {
      authorized = true,
      hostname = "github.com",
      owner = "base",
      repo = "repo",
      number = 1,
      head_oid = "head",
      event = "COMMENT",
    }, transport, done)
  end)
  local binding = result.ok and result.value.bindings[1] or nil
  report(
    "LP-05 review-create binding",
    "acknowledged/bound comment identity",
    binding and (binding.acknowledged and "acknowledged" or binding.reason) or "error"
  )
end

-- LP-01: CLI/session discovery when --session is supplied from a repository.
do
  local repo = lean.repo("lean-probe-cli")
  defer(repo.cleanup)
  local cli = require("review.cli")
  local original_out, original_err = io.stdout, io.stderr
  local stderr = {}
  io.stdout = { write = function() end }
  io.stderr = { write = function(_, value) stderr[#stderr + 1] = value end }
  local code = cli.main({ "show", "--session", "s_00000000000000000000000000000001", "--id", "t_1" })
  io.stdout, io.stderr = original_out, original_err
  local value = table.concat(stderr)
  local discovered = value:find("invalid_config", 1, true) == nil
  report("LP-01 CLI explicit session discovery", "discover store from repo", discovered and "discovered" or "invalid_config")
end

-- LP-01: suggest composer saves against the source buffer, not the composer.
do
  local repo, _, document, root = setup_session()
  vim.cmd.edit(repo.path("a.txt"))
  vim.api.nvim_win_set_cursor(0, { 2, 0 })
  local pending = local_review.suggest({ cwd = repo.dir, range = { start_line = 2, end_line = 2 } }, function() end)
  local waited = vim.wait(5000, function()
    return composer.is_composer(vim.api.nvim_get_current_buf())
  end, 10)
  if waited then
    local composer_buf = vim.api.nvim_get_current_buf()
    composer.set_body(composer_buf, "replacement two")
    composer.save(composer_buf)
    local thread_count = 0
    vim.wait(10000, function()
      local entries = api.entries({ session = document.id, storage_root = root })
      thread_count = entries.ok and entries.value.count or 0
      return thread_count > 0
    end, 10)
    report("LP-01 suggestion composer", "one persisted suggestion", thread_count > 0 and "persisted" or "not persisted")
  else
    report("LP-01 suggestion composer", "composer opens", "did not open")
  end
  lifecycle.disable()
end

-- LP-01: import gets repository context from cwd/session selection.
do
  local repo = lean.repo("lean-probe-import")
  defer(repo.cleanup)
  local transport = lean.fake_transport(function()
    return contracts.err("invalid_request", "unexpected network")
  end)
  local result = await(function(opts, done)
    return pr.import({ cwd = repo.dir, session_id = "s_00000000000000000000000000000001", transport = transport }, done)
  end)
  report("LP-01 import context discovery", "discover repository/session", result.ok and "ok" or result.error.code)
end

-- LP-02: an unchanged-file anchor must have a stored object for bundles.
do
  local repo, _, document, root, revision, file = setup_session()
  local result = await(function(opts, done)
    return api.add_thread({
      session = document.id,
      storage_root = root,
      actor = { name = "reviewer", kind = "human" },
      request_id = "lean-probe-anchor",
      anchor = lean.anchor(revision.id, file.id),
      body = "unchanged anchor",
      snapshots = { [file.id] = file.bytes },
    }, done)
  end)
  if result.ok then
    local built = bundle.build({ session = document.id, storage_root = root })
    report("LP-02 unstored unchanged anchor", "bundle contains referenced object", built.ok and "bundle ok" or built.error.code)
  else
    report("LP-02 unstored unchanged anchor", "thread created", result.error.code)
  end
end

cleanup()
