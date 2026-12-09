-- Clean manual entry point for interactive checks.
--
--   nvim --clean -u tests/manual/init.lua
--
-- This only loads the plugin, registers `:Review`, and prints the bootstrap
-- status. It creates no files, windows, mappings, or processes.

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

local result = require("review").setup()
if not result.ok then
  error("efiew manual setup failed: " .. result.error.message)
end

vim.api.nvim_echo({
  { "efiew manual harness ready.\n", "Title" },
  { "  :Review <action> is registered; all feature actions are not implemented in EFW-001.\n", "None" },
  { "  Automated suite: nvim --clean --headless -l tests/run.lua --ticket EFW-001\n", "None" },
}, true, {})
