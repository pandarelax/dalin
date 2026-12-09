-- One completion/cancellation scope for multi-step asynchronous operations.
-- Leaf processes own their process-specific cancellation; this scope guarantees
-- a single callback, cancellation propagation, and late-inner cleanup.

local contracts = require("review.contracts")

local M = {}

function M.scope(callback)
  local completed = false
  local cancelled = false
  local inner = nil
  local handle = {}

  local function finish(result)
    if completed then
      return false
    end
    completed = true
    callback(result)
    return true
  end

  function handle.finish(result)
    return finish(result)
  end

  function handle.set(value)
    if completed or cancelled then
      if type(value) == "table" and type(value.cancel) == "function" then
        pcall(value.cancel, value)
      end
      return false
    end
    inner = value
    return true
  end

  function handle.cancel()
    if completed or cancelled then
      return false
    end
    cancelled = true
    if type(inner) == "table" and type(inner.cancel) == "function" then
      pcall(inner.cancel, inner)
    end
    finish(contracts.err("cancelled", "operation cancelled", { in_flight = true }))
    return true
  end

  function handle.is_cancelled()
    return cancelled
  end

  function handle.is_done()
    return completed
  end

  return handle
end

return M
