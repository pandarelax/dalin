-- Deliberately timed-out callback used by EFW-001's subprocess self-check.
-- The runner must return a nonzero status when a bounded async wait expires.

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
    name = "intentional callback timeout",
    tags = { "__FIXTURE_TIMEOUT__" },
    run = function(ctx)
      ctx.await(function()
        -- never invokes the completion callback
      end, 20)
    end,
  },
})

io.stdout:flush()
os.exit(code)
