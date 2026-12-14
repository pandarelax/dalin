-- Clean manual entry point for interactive checks.
--
--   nvim --clean -u tests/manual/init.lua
--
-- Loads the plugin, registers `:Review`, and prints the bootstrap status.
-- Creates no files, windows, mappings, autocmds, or processes.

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

local config, err = require("review").setup({
  ui = { preview = "virtual_lines", signs = true, picker = "native" },
  context_lines = 3,
  max_render_lines = 20000,
})
if not config then
  error("efiew manual setup failed: " .. tostring(err))
end

vim.api.nvim_echo({
  { "efiew manual harness ready.\n", "Title" },
  { "  :Review <action> is registered. Try :Review start, :Review status, :Review help.\n", "None" },
  { "  Automated suite: nvim --clean --headless -l tests/run.lua\n", "None" },
}, true, {})
