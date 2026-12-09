-- EFW-040 release-gate coverage: documentation/command audit, all handlers
-- registered, and an honest blocked live/manual evidence verdict.

local commands = require("review.commands")
local review = require("review")

local function read(path)
  local full = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h:h") .. "/" .. path
  return table.concat(vim.fn.readfile(full), "\n")
end

return {
  {
    name = "every command has a registered handler and the docs cover the full action surface",
    tags = { "EFW-040", "M6" },
    run = function(ctx)
      review.setup()
      local actions = commands.actions()
      local registered = commands.registered_actions()
      local set = {}
      for _, action in ipairs(registered) do
        set[action] = true
      end
      for _, action in ipairs(actions) do
        ctx.truthy(set[action], "missing handler for :Review " .. action)
      end
      local help = read("doc/efiew.txt")
      ctx.match(help, "\\*efiew%-commands\\*")
      for _, action in ipairs(actions) do
        ctx.truthy(help:find(action, 1, true) ~= nil, "help documents action " .. action)
      end
      ctx.match(help, "publish %-%-submit")
      ctx.match(help, "publish %-%-reconcile")
      ctx.match(help, "pr%-create")
      ctx.match(help, "restore")
      ctx.match(help, "gc")
      ctx.match(help, "picker = \"snacks\"")
      ctx.match(help, "blocked")
    end,
  },

  {
    name = "release evidence is explicit about automated passes and blocked live/manual checks",
    tags = { "EFW-040", "M6" },
    run = function(ctx)
      local evidence = read("docs/release-evidence.md")
      ctx.match(evidence, "Status: %*%*BLOCKED")
      ctx.match(evidence, "Automated evidence")
      ctx.match(evidence, "Manual evidence")
      ctx.match(evidence, "Live%-provider evidence")
      ctx.match(evidence, "blocked: no assigned destination")
      ctx.match(evidence, "Release verdict")
      ctx.match(evidence, "%*%*BLOCK%*%*")
      ctx.falsy(evidence:find("live smoke passed", 1, true), "does not claim an unrun live smoke")
      ctx.match(evidence, "not run in this session")

      local contracts = read("docs/contracts.md")
      ctx.match(contracts, "12%.25 Optional Snacks picker adapter")
      ctx.match(contracts, "12%.23 Explicit PR creation")
      ctx.match(contracts, "12%.20 Portable bundles")

      local readme = read("README.md")
      ctx.match(readme, "require%(\"review\"%)%.setup")
      ctx.match(readme, "docs/release%-evidence%.md")
      ctx.match(readme, "Automated tests use isolated")
      ctx.match(readme, "never pushes")
    end,
  },
}
