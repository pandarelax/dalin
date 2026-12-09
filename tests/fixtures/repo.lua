-- Isolated temporary Git repository fixtures. Everything lives under the
-- system temporary directory; fixtures never touch a real repository, its
-- review store, credentials, or a plugin-manager installation.

local H = require("tests.harness")

local M = {}

local function git(repo, args)
  local command = vim.list_extend({ "git", "-C", repo.dir }, args)
  local result = H.run_system(command, { cwd = repo.dir })
  if result.code ~= 0 then
    error(("git %s failed (%d): %s"):format(table.concat(args, " "), result.code, result.stderr))
  end
  return result
end

function M.init(prefix)
  local dir = H.temp_dir(prefix or "repo")
  local repo = { dir = dir }

  repo.git = function(args)
    return git(repo, args)
  end

  repo.path = function(relative)
    return dir .. "/" .. relative
  end

  repo.write = function(relative, lines)
    local path = repo.path(relative)
    vim.fn.mkdir(vim.fn.fnamemodify(path, ":h"), "p")
    local ok = vim.fn.writefile(lines, path)
    if ok ~= 0 then
      error("could not write fixture file: " .. path)
    end
    return path
  end

  repo.write_bytes = function(relative, bytes)
    local path = repo.path(relative)
    vim.fn.mkdir(vim.fn.fnamemodify(path, ":h"), "p")
    local fd, open_error = vim.uv.fs_open(path, "w", 420)
    if not fd then
      error("could not open fixture file for writing: " .. tostring(open_error))
    end
    vim.uv.fs_write(fd, bytes, 0)
    vim.uv.fs_close(fd)
    return path
  end

  repo.read_bytes = function(relative)
    local path = repo.path(relative)
    local fd = vim.uv.fs_open(path, "r", 438)
    if not fd then
      return nil
    end
    local stat = vim.uv.fs_fstat(fd)
    local bytes = stat and stat.size > 0 and vim.uv.fs_read(fd, stat.size, 0) or ""
    vim.uv.fs_close(fd)
    return bytes
  end

  repo.symlink = function(relative, target)
    local path = repo.path(relative)
    vim.fn.mkdir(vim.fn.fnamemodify(path, ":h"), "p")
    local ok, link_error = vim.uv.fs_symlink(target, path)
    if not ok then
      error("could not create fixture symlink: " .. tostring(link_error))
    end
    return path
  end

  repo.chmod = function(relative, mode)
    local ok, chmod_error = vim.uv.fs_chmod(repo.path(relative), mode)
    if not ok then
      error("could not chmod fixture file: " .. tostring(chmod_error))
    end
  end

  repo.exists = function(relative)
    return vim.uv.fs_lstat(repo.path(relative)) ~= nil
  end

  repo.read = function(relative)
    return vim.fn.readfile(repo.path(relative))
  end

  repo.status = function()
    return repo.git({ "status", "--porcelain" }).stdout
  end

  repo.head = function()
    return vim.trim(repo.git({ "rev-parse", "HEAD" }).stdout)
  end

  repo.cleanup = function()
    H.rmrf(dir)
  end

  repo.git({ "init", "-q", "-b", "main" })
  repo.git({ "config", "user.email", "efiew-tests@example.invalid" })
  repo.git({ "config", "user.name", "efiew tests" })
  repo.write("README.md", { "# fixture", "" })
  repo.git({ "add", "--", "." })
  repo.git({ "commit", "-q", "-m", "initial commit" })

  return repo
end

return M
