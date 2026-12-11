-- LP-08: final behavior/size audit and regression-probe promotion.

local lean = require("tests.fixtures.lean")
local schema = require("review.schema")

local function plugin_root()
  local source = debug.getinfo(1, "S").source:sub(2)
  return vim.fn.fnamemodify(source, ":p:h:h:h")
end

local function read(path)
  return table.concat(vim.fn.readfile(plugin_root() .. "/" .. path), "\n")
end

return {
  {
    name = "the lean pass removes copied fixtures and obsolete placeholder paths",
    tags = { "LP-08" },
    run = function(ctx)
      lean.with_cleanup(function()
        local files = vim.fn.glob(plugin_root() .. "/tests/cases/*.lua", false, true)
        for _, path in ipairs(files) do
          local text = table.concat(vim.fn.readfile(path), "\n")
          ctx.falsy(text:find("local function " .. "with_cleanup(fn)", 1, true),
            "copied cleanup helper remains in " .. path)
        end
        local production = table.concat(vim.fn.glob(plugin_root() .. "/lua/review/**/*.lua", false, true), "\n")
        for _, path in ipairs(vim.fn.glob(plugin_root() .. "/lua/review/**/*.lua", false, true)) do
          production = production .. "\n" .. table.concat(vim.fn.readfile(path), "\n")
        end
        ctx.falsy(production:find("not wired yet", 1, true), "obsolete UI placeholder removed")
        ctx.falsy(production:find("EFW-010", 1, true), "ticket-era placeholder removed")
        ctx.falsy(production:find("EFW-013", 1, true), "ticket-era placeholder removed")
        ctx.truthy(vim.fn.filereadable(plugin_root() .. "/docs/lean-final-audit.md") == 1)
      end)
    end,
  },
  {
    name = "schema-v1 compatibility fixtures and the fresh-process regression probe pass",
    tags = { "LP-08" },
    run = function(ctx)
      lean.with_cleanup(function()
        for _, name in ipairs({ "compat-local", "compat-pr" }) do
          local path = plugin_root() .. "/tests/fixtures/lean/" .. name .. ".json"
          local value = vim.json.decode(table.concat(vim.fn.readfile(path), "\n"))
          local valid = schema.validate_session(value)
          ctx.truthy(valid.ok, name .. " fixture: " .. vim.inspect(valid.error))
        end
        local result = ctx.run_system({
          "nvim",
          "--clean",
          "--headless",
          "-l",
          plugin_root() .. "/tests/regressions/lean_probe.lua",
        }, {
          cwd = plugin_root(),
          text = true,
          timeout = 60000,
        })
        ctx.eq(result.code, 0, "regression probe exits cleanly: " .. tostring(result.stderr))
        local output = (result.stdout or "") .. (result.stderr or "")
        ctx.match(output, "LP%-05 GraphQL variables: expected typed variables or JSON stdin; observed typed")
        ctx.match(output, "LP%-05 review%-create binding: expected acknowledged/bound comment identity; observed acknowledged")
        ctx.match(output, "LP%-01 CLI explicit session discovery: expected discover store from repo; observed discovered")
        ctx.match(output, "LP%-01 suggestion composer: expected one persisted suggestion; observed persisted")
        ctx.match(output, "LP%-02 unstored unchanged anchor: expected bundle contains referenced object; observed bundle ok")
        ctx.falsy(output:find("observed missing_response_binding", 1, true))
        ctx.falsy(output:find("observed invalid_config", 1, true))
        ctx.falsy(output:find("observed missing_object", 1, true))
      end)
    end,
  },
}
