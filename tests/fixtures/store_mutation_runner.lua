-- Independent store mutation process used by EFW-004 concurrency tests.
--
--   nvim --clean --headless -l tests/fixtures/store_mutation_runner.lua \
--     <storage-root> <session-id> <request-id> <marker>

local script = debug.getinfo(1, "S").source:sub(2)
local root = vim.fn.fnamemodify(script, ":p:h:h:h")

package.path = table.concat({
  root .. "/lua/?.lua",
  root .. "/lua/?/init.lua",
  root .. "/tests/?.lua",
  root .. "/?.lua",
  package.path,
}, ";")

vim.opt.runtimepath:prepend(root)

local contracts = require("review.contracts")
local store = require("review.store")

local storage_root = _G.arg[1]
local session_id = _G.arg[2]
local request_id = _G.arg[3]
local marker = _G.arg[4]

local done = false
local outcome = nil

store.transaction({
  storage_root = storage_root,
  session_id = session_id,
  request_id = request_id,
  timeout_ms = 10000,
  mutate = function(document)
    document.remote_activity = document.remote_activity or {}
    document.remote_activity[#document.remote_activity + 1] = { marker = marker }
    vim.wait(30)
    return contracts.ok({ document = document, value = { marker = marker } })
  end,
}, function(result)
  outcome = result
  done = true
end)

if not done then
  vim.wait(15000, function()
    return done
  end, 10)
end

if not done then
  print("error:timeout")
  io.stderr:flush()
  os.exit(2)
end

if outcome.ok then
  print("ok:" .. tostring(outcome.value.generation) .. ":" .. tostring(outcome.value.duplicate == true))
  io.stderr:flush()
  os.exit(0)
end

print("error:" .. outcome.error.code)
io.stderr:flush()
os.exit(1)
