-- Clean-headless test executable.
--
-- Run from anywhere:
--   nvim --clean --headless -l <PLUGIN_ROOT>/tests/run.lua [--filter <substring>]

local script = debug.getinfo(1, "S").source:sub(2)
local root = vim.fn.fnamemodify(script, ":p:h:h")

package.path = table.concat({
  root .. "/lua/?.lua",
  root .. "/lua/?/init.lua",
  root .. "/tests/?.lua",
  root .. "/?.lua",
  package.path,
}, ";")

vim.opt.runtimepath:prepend(root)

local runner = require("tests.runner")
local code = runner.main(_G.arg or {})

io.stdout:flush()
io.stderr:flush()
os.exit(code)
