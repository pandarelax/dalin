-- Regenerate the lean-patch schema-v1 compatibility fixtures.
-- Run from the plugin root:
--   nvim --clean --headless -l tests/fixtures/lean_generate.lua

local this = debug.getinfo(1, "S").source:sub(2)
local root = vim.fn.fnamemodify(this, ":p:h:h:h")
package.path = table.concat({
  root .. "/lua/?.lua",
  root .. "/lua/?/init.lua",
  root .. "/?.lua",
  package.path,
}, ";")
vim.opt.runtimepath:prepend(root)

local fixtures = require("tests.fixtures.lean_compat")
local out = root .. "/tests/fixtures/lean"
vim.fn.mkdir(out, "p")

for _, name in ipairs({ "local_session", "pr" }) do
  local value = fixtures[name]()
  local path = out .. "/" .. value.name .. ".json"
  vim.fn.writefile({ vim.json.encode(value.document) }, path)
  print("wrote " .. path)
end
