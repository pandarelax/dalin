-- Small filesystem primitives shared by state, bindings, objects, exports, and
-- creation records. Policy-specific locking/immutability stays in its owner.

local contracts = require("review.contracts")

local M = {}

function M.ensure_dir(path)
  if type(path) ~= "string" or path == "" then
    return false
  end
  local created = vim.fn.mkdir(path, "p")
  return created == 1 or vim.fn.isdirectory(path) == 1
end

function M.read_bytes(path)
  local fd, open_error = vim.uv.fs_open(path, "r", 438)
  if not fd then
    return nil, tostring(open_error)
  end
  local stat = vim.uv.fs_fstat(fd)
  if not stat then
    vim.uv.fs_close(fd)
    return nil, "could not stat file"
  end
  local parts = {}
  local offset = 0
  local size = stat.size or 0
  while offset < size do
    local chunk, read_error = vim.uv.fs_read(fd, size - offset, offset)
    if not chunk then
      vim.uv.fs_close(fd)
      return nil, tostring(read_error)
    end
    if chunk == "" then
      break
    end
    parts[#parts + 1] = chunk
    offset = offset + #chunk
  end
  vim.uv.fs_close(fd)
  return table.concat(parts)
end

function M.write_all(fd, data, start_offset)
  local offset = start_offset or 0
  while offset < #data do
    local written, write_error = vim.uv.fs_write(fd, data, offset)
    if not written or written <= 0 then
      return nil, tostring(write_error or "short write")
    end
    offset = offset + written
  end
  return true
end

function M.write_atomic(path, data, opts)
  opts = opts or {}
  local directory = vim.fn.fnamemodify(path, ":h")
  if not M.ensure_dir(directory) then
    return contracts.err("store_io_error", "could not create parent directory", { path = directory })
  end
  local token = opts.token or string.format("%d.%d", vim.uv.hrtime(), vim.uv.os_getpid())
  local temp = path .. ".tmp." .. token
  local fd, open_error = vim.uv.fs_open(temp, "w", opts.mode or 420)
  if not fd then
    return contracts.err("store_io_error", "could not create temporary file", {
      path = temp,
      error = tostring(open_error),
    })
  end
  local written, write_error = M.write_all(fd, data)
  if not written then
    vim.uv.fs_close(fd)
    vim.uv.fs_unlink(temp)
    return contracts.err("store_io_error", "could not write temporary file", {
      path = temp,
      error = write_error,
    })
  end
  local fsync_ok, fsync_error = vim.uv.fs_fsync(fd)
  vim.uv.fs_close(fd)
  if not fsync_ok then
    vim.uv.fs_unlink(temp)
    return contracts.err("store_io_error", "could not flush temporary file", {
      path = temp,
      error = tostring(fsync_error),
    })
  end
  local renamed, rename_error = vim.uv.fs_rename(temp, path)
  if not renamed then
    vim.uv.fs_unlink(temp)
    return contracts.err("store_io_error", "could not publish file atomically", {
      path = path,
      error = tostring(rename_error),
    })
  end
  return contracts.ok({ path = path, bytes = #data })
end

return M
