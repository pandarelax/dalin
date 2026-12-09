-- Independent store reader used by the EFW-006 foundation walkthrough.
--
--   nvim --clean --headless -l tests/fixtures/session_read_runner.lua \
--     <storage-root> <session-id>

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

local store = require("review.store")

local storage_root = _G.arg[1]
local session_id = _G.arg[2]
local result = store.read_session({ storage_root = storage_root, session_id = session_id })

if not result.ok then
  print(vim.json.encode({ ok = false, error = result.error }))
  io.stderr:flush()
  os.exit(1)
end

local document = result.value
local thread = document.threads and document.threads[1]
print(vim.json.encode({
  ok = true,
  session = document.id,
  generation = document.generation,
  revision = document.current_revision_id,
  thread = thread and {
    id = thread.id,
    state = thread.anchor.current.state,
    start_line = thread.anchor.current.start_line,
    end_line = thread.anchor.current.end_line,
  } or nil,
}))
io.stderr:flush()
os.exit(0)
