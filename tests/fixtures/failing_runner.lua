-- Deliberately failing suite used by EFW-001's subprocess self-check.
-- The runner must return a nonzero status for failed assertions.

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

local runner = require("tests.runner")
local code = runner.run_cases({
  {
    name = "intentional assertion failure",
    tags = { "__FIXTURE_FAIL__" },
    run = function()
      error("intentional failure")
    end,
  },
})

io.stdout:flush()
os.exit(code)
