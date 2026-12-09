-- Recording process fake. Replaces the editor's process entry points with
-- deterministic recorders so tests can prove setup performs no subprocess or
-- network work. Restore in pcall/finally paths; restore() is idempotent.

local M = {}

local function fake_handle(response)
  return {
    wait = function()
      return vim.deepcopy(response)
    end,
    kill = function() end,
    is_closing = function()
      return false
    end,
    pid = 0,
  }
end

function M.record(options)
  options = options or {}

  local original = {
    system = vim.system,
    fn_system = vim.fn.system,
    fn_jobstart = vim.fn.jobstart,
  }

  local state = {
    calls = {},
    pending = {},
    restored = false,
  }

  local function record(kind, command, opts)
    local entry = {
      kind = kind,
      command = vim.deepcopy(command),
      opts = vim.deepcopy(opts),
    }
    state.calls[#state.calls + 1] = entry
    return entry
  end

  vim.system = function(command, opts, on_exit)
    local entry = record("vim.system", command, opts)
    if options.defer then
      entry.on_exit = on_exit
      entry.killed = false
      entry.signal = nil
      state.pending[#state.pending + 1] = entry
      return {
        wait = function()
          return { code = 0, signal = 0, stdout = "", stderr = "" }
        end,
        kill = function(_, signal)
          entry.killed = true
          entry.signal = signal
        end,
        is_closing = function()
          return false
        end,
        pid = 0,
      }
    end

    local response = { code = 0, signal = 0, stdout = "", stderr = "" }
    if type(on_exit) == "function" then
      on_exit(response)
    end
    return fake_handle(response)
  end

  vim.fn.system = function(command)
    record("vim.fn.system", command, nil)
    return ""
  end

  vim.fn.jobstart = function(command, opts)
    record("vim.fn.jobstart", command, opts)
    return 1
  end

  function state.restore()
    if state.restored then
      return
    end
    state.restored = true
    vim.system = original.system
    vim.fn.system = original.fn_system
    vim.fn.jobstart = original.fn_jobstart
  end

  return state
end

return M
