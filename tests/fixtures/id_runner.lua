-- Independent ID generator used to prove process-independent uniqueness.
--
--   nvim --clean --headless -l tests/fixtures/id_runner.lua <prefix> <count>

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

local ids = require("review.id")
local prefix = (_G.arg and _G.arg[1]) or "t"
local count = tonumber((_G.arg and _G.arg[2]) or "10")

for _ = 1, count do
  print(ids.new(prefix))
end

io.stdout:flush()
os.exit(0)
