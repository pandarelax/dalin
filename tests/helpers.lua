-- Shared assertion, fixture, and bounded-async helpers for the headless suite.

local M = {}

M.plugin_root = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h")

local function fail(message, level)
  error(message, (level or 1) + 1)
end

function M.fail(message, level)
  fail(message, (level or 1) + 1)
end

function M.eq(actual, expected, label)
  if not vim.deep_equal(actual, expected) then
    fail(
      ("%sexpected %s, got %s"):format(
        label and (label .. ": ") or "",
        vim.inspect(expected),
        vim.inspect(actual)
      ),
      2
    )
  end
end

function M.neq(actual, unexpected, label)
  if vim.deep_equal(actual, unexpected) then
    fail(
      ("%sdid not expect %s"):format(label and (label .. ": ") or "", vim.inspect(unexpected)),
      2
    )
  end
end

function M.truthy(value, label)
  if not value then
    fail(("%sexpected a truthy value, got %s"):format(label and (label .. ": ") or "", vim.inspect(value)), 2)
  end
end

function M.falsy(value, label)
  if value then
    fail(("%sexpected a falsy value, got %s"):format(label and (label .. ": ") or "", vim.inspect(value)), 2)
  end
end

function M.match(value, pattern, label)
  if type(value) ~= "string" or not value:match(pattern) then
    fail(
      ("%sexpected %q to match %q"):format(label and (label .. ": ") or "", tostring(value), pattern),
      2
    )
  end
end

-- Bounded wait for an asynchronous completion callback. The callback must be
-- invoked exactly once; a timeout or duplicate invocation raises.
function M.await(start, timeout)
  timeout = timeout or 1000
  local done = false
  local value, value_err
  local duplicate = false

  local function complete(result, err)
    if done then
      duplicate = true
      error("async completion callback invoked more than once", 2)
    end
    done = true
    value, value_err = result, err
  end

  local ok, start_err = pcall(start, complete)
  if not ok then
    error("async start failed: " .. tostring(start_err), 2)
  end

  if not done then
    local finished = vim.wait(timeout, function()
      return done
    end, 10)
    if not finished then
      error(("async completion timed out after %d ms"):format(timeout), 2)
    end
  end

  if duplicate then
    error("async completion callback invoked more than once", 2)
  end
  return value, value_err
end

function M.wait_for(predicate, timeout, label)
  timeout = timeout or 1000
  local ok = vim.wait(timeout, predicate, 10)
  if not ok then
    error(("%s timed out after %d ms"):format(label or "condition", timeout), 2)
  end
  return ok
end

local tracked = {}

function M.temp_dir(prefix)
  local dir = vim.fn.tempname()
  if prefix then
    dir = dir .. "-" .. prefix:gsub("[^%w_.-]", "_")
  end
  if vim.fn.mkdir(dir, "p") ~= 1 and vim.fn.isdirectory(dir) ~= 1 then
    error("could not create temporary directory: " .. dir, 2)
  end
  tracked[#tracked + 1] = dir
  return dir
end

function M.rmrf(dir)
  if type(dir) == "string" and dir ~= "" and dir ~= "/" and vim.fn.isdirectory(dir) == 1 then
    vim.fn.delete(dir, "rf")
  end
end

-- Run an optional teardown function, then remove all temp directories created
-- via temp_dir(). Propagates teardown errors.
function M.cleanup(fn)
  if type(fn) == "string" then
    M.rmrf(fn)
    return
  end
  local ok, err = true, nil
  if type(fn) == "function" then
    ok, err = pcall(fn)
  end
  for _, dir in ipairs(tracked) do
    M.rmrf(dir)
  end
  tracked = {}
  if not ok then
    error(err, 2)
  end
end

function M.write_file(path, content)
  if type(content) == "table" then
    content = table.concat(content, "\n")
  end
  local parent = vim.fn.fnamemodify(path, ":h")
  if parent ~= "" and vim.fn.isdirectory(parent) ~= 1 then
    vim.fn.mkdir(parent, "p")
  end
  local ok, err = vim.uv.fs_open(path, "w", 420)
  if not ok then
    error("could not write file " .. path .. ": " .. tostring(err), 2)
  end
  if content and #content > 0 then
    vim.uv.fs_write(ok, content, 0)
  end
  vim.uv.fs_close(ok)
  return path
end

function M.run_system(cmd, opts)
  opts = vim.tbl_extend("force", {
    cwd = M.plugin_root,
    text = true,
    timeout = 30000,
  }, opts or {})
  return vim.system(cmd, opts):wait()
end

local function git(repo, args)
  local result = M.run_system(vim.list_extend({ "git", "-C", repo.dir }, args), { cwd = repo.dir })
  if result.code ~= 0 then
    error(("git %s failed (%d): %s"):format(table.concat(args, " "), result.code, result.stderr))
  end
  return result
end

-- Create a temporary git repository. `files` maps relative paths to string or
-- line-list content; an initial commit is created when files are supplied.
function M.make_git_repo(files)
  local repo = { dir = M.temp_dir("repo") }
  repo.path = function(relative)
    return repo.dir .. "/" .. relative
  end
  repo.write = function(relative, content)
    return M.write_file(repo.path(relative), content)
  end
  repo.read = function(relative)
    return table.concat(vim.fn.readfile(repo.path(relative)), "\n")
  end
  repo.git = function(args)
    return git(repo, args)
  end
  repo.head = function()
    return vim.trim(repo.git({ "rev-parse", "HEAD" }).stdout)
  end
  repo.status = function()
    return repo.git({ "status", "--porcelain" }).stdout
  end
  repo.cleanup = function()
    M.rmrf(repo.dir)
  end

  repo.git({ "init", "-q", "-b", "main" })
  repo.git({ "config", "user.email", "efiew-tests@example.invalid" })
  repo.git({ "config", "user.name", "efiew tests" })
  if files then
    for relative, content in pairs(files) do
      repo.write(relative, content)
    end
    repo.git({ "add", "--", "." })
  end
  repo.git({ "commit", "-q", "--allow-empty", "-m", "initial commit" })
  return repo
end

-- Snapshot editor resources that setup must not create or accumulate.
function M.editor_snapshot()
  local mappings = {}
  for _, mode in ipairs({ "n", "x", "s", "o", "i", "l", "c", "t", "v" }) do
    mappings[mode] = #vim.api.nvim_get_keymap(mode)
  end
  local namespaces = vim.tbl_keys(vim.api.nvim_get_namespaces())
  table.sort(namespaces)
  local cwd = vim.fn.getcwd()
  local cwd_entries = vim.fn.readdir(cwd)
  table.sort(cwd_entries)
  return {
    namespaces = namespaces,
    mappings = mappings,
    autocmds = #vim.api.nvim_get_autocmds({}),
    windows = #vim.api.nvim_list_wins(),
    buffers = #vim.api.nvim_list_bufs(),
    cwd = cwd,
    cwd_entries = cwd_entries,
  }
end

function M.assert_no_editor_resources(before, after, label)
  local prefix = label and (label .. ": ") or ""
  M.eq(after.namespaces, before.namespaces, prefix .. "namespaces")
  M.eq(after.mappings, before.mappings, prefix .. "mappings")
  M.eq(after.autocmds, before.autocmds, prefix .. "autocommands")
  M.eq(after.windows, before.windows, prefix .. "windows")
  M.eq(after.buffers, before.buffers, prefix .. "buffers")
  M.eq(after.cwd, before.cwd, prefix .. "cwd")
  M.eq(after.cwd_entries, before.cwd_entries, prefix .. "cwd entries")
end

function M.context(case)
  return {
    case = case,
    plugin_root = M.plugin_root,
    eq = M.eq,
    neq = M.neq,
    truthy = M.truthy,
    falsy = M.falsy,
    match = M.match,
    fail = M.fail,
    await = M.await,
    wait_for = M.wait_for,
    temp_dir = M.temp_dir,
    rmrf = M.rmrf,
    cleanup = M.cleanup,
    write_file = M.write_file,
    make_git_repo = M.make_git_repo,
    run_system = M.run_system,
    editor_snapshot = M.editor_snapshot,
    assert_no_editor_resources = M.assert_no_editor_resources,
  }
end

return M
