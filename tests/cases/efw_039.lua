-- EFW-039 coverage: lazy Snacks adapter, native fallback, action conformance,
-- filtering/targets, explicit unavailable explanation, and disable cleanup.

local lifecycle = require("review.lifecycle")
local pickers = require("review.pickers")
local contracts = require("review.contracts")
local review = require("review")

local function with_cleanup(fn)
  local cleanups = {}
  local function defer(cleanup)
    cleanups[#cleanups + 1] = cleanup
  end
  local ok, err = xpcall(function()
    fn(defer)
  end, debug.traceback)
  for index = #cleanups, 1, -1 do
    pcall(cleanups[index])
  end
  if not ok then
    error(err, 0)
  end
end

local function entry(opts)
  return vim.tbl_extend("force", {
    id = opts.id or "t_1",
    display_label = opts.display_label or "issue a.txt:2 (open)",
    path = opts.path or "a.txt",
    type = opts.type or "issue",
    resolution = opts.resolution or "open",
    has_draft = opts.has_draft == true,
    start_line = opts.start_line or 2,
    current = { start_line = opts.start_line or 2, state = "exact" },
    actions = opts.actions or {
      { id = "reply", enabled = true },
      { id = "apply", enabled = false, disabled_reason = "no_suggestion" },
    },
  }, opts.extra or {})
end

local function capture_select(fn)
  local original = vim.ui.select
  local captured = {}
  vim.ui.select = function(items, opts, callback)
    captured.items = items
    captured.opts = opts
    callback(items[1], 1)
  end
  local ok, value = pcall(fn)
  vim.ui.select = original
  if not ok then
    error(value, 0)
  end
  return value, captured
end

return {
  {
    name = "setup and native selection never load Snacks and core review remains usable",
    tags = { "EFW-039", "M6" },
    run = function(ctx)
      with_cleanup(function(defer)
        local previous_snacks = package.loaded["snacks"]
        package.loaded["snacks"] = nil
        defer(function()
          package.loaded["snacks"] = previous_snacks
        end)
        local snapshot = ctx.editor_snapshot()
        review.setup()
        ctx.eq(package.loaded["snacks"], nil, "setup does not load Snacks")
        ctx.eq(pickers.configured_adapter(), "native")
        ctx.assert_no_editor_resources(snapshot, ctx.editor_snapshot(), "picker setup")
        local items = pickers.items({ entry({}) })
        local selected = nil
        local result, captured = capture_select(function()
          return pickers.select(items, { adapter = "native", prompt = "Pick" }, function(value)
            selected = value
          end)
        end)
        ctx.eq(result.adapter, "native")
        ctx.eq(selected.id, "t_1")
        ctx.eq(captured.items[1].text, "issue a.txt:2 (open)")
        ctx.falsy(package.loaded["snacks"], "native selection does not load Snacks")
      end)
    end,
  },

  {
    name = "explicit unavailable or incompatible Snacks requests fall back with an explanation",
    tags = { "EFW-039", "M6" },
    run = function(ctx)
      with_cleanup(function(defer)
        local previous = package.loaded["snacks"]
        local previous_adapter = package.loaded["review.pickers.snacks"]
        defer(function()
          package.loaded["snacks"] = previous
          package.loaded["review.pickers.snacks"] = previous_adapter
        end)
        package.loaded["snacks"] = nil
        package.loaded["review.pickers.snacks"] = nil
        local selected = nil
        local result = capture_select(function()
          return pickers.select(pickers.items({ entry({}) }), {
            adapter = "snacks",
            warn = false,
          }, function(value)
            selected = value
          end)
        end)
        ctx.eq(result.adapter, "native")
        ctx.eq(result.fallback_reason.code, "picker_unavailable")
        ctx.match(result.fallback_reason.message, "native picker")
        ctx.eq(selected.id, "t_1")

        package.loaded["snacks"] = { picker = {} }
        local incompatible = capture_select(function()
          return pickers.select(pickers.items({ entry({}) }), {
            adapter = "snacks",
            warn = false,
          }, function() end)
        end)
        ctx.eq(incompatible.adapter, "native")
        ctx.eq(incompatible.fallback_reason.code, "picker_unavailable")
      end)
    end,
  },

  {
    name = "the Snacks adapter consumes normalized items and closes owned pickers",
    tags = { "EFW-039", "M6" },
    run = function(ctx)
      with_cleanup(function(defer)
        local previous = package.loaded["snacks"]
        local previous_adapter = package.loaded["review.pickers.snacks"]
        defer(function()
          package.loaded["snacks"] = previous
          package.loaded["review.pickers.snacks"] = previous_adapter
          lifecycle.disable()
        end)
        local captured = nil
        local closed = false
        local selected = nil
        package.loaded["snacks"] = {
          picker = {
            pick = function(spec)
              captured = spec
              return { close = function() closed = true end }
            end,
          },
        }
        package.loaded["review.pickers.snacks"] = nil
        local items = pickers.items({
          entry({ id = "t_1" }),
          entry({ id = "t_2", path = "b.txt", start_line = 7 }),
        })
        local result = pickers.select(items, { adapter = "snacks", prompt = "Threads" }, function(value)
          selected = value
        end)
        ctx.eq(result.adapter, "snacks")
        ctx.truthy(result.handle)
        ctx.eq(captured.title, "Threads")
        ctx.eq(#captured.items, 2)
        local formatted = captured.format(items[1])
        ctx.eq(type(formatted), "table", "Snacks format returns highlight chunks")
        ctx.eq(formatted[1][1], "issue a.txt:2 (open)")
        captured.confirm({}, items[2])
        ctx.eq(selected.id, "t_2")
        lifecycle.disable()
        ctx.eq(closed, true, "disable closes owned picker")
      end)
    end,
  },

  {
    name = "picker filtering, targets, and actions mirror domain entries and guards",
    tags = { "EFW-039", "M6" },
    run = function(ctx)
      with_cleanup(function()
        local entries = {
          entry({ id = "t_1", path = "a.txt", resolution = "open", has_draft = true }),
          entry({ id = "t_2", path = "b.txt", resolution = "resolved", start_line = 9, type = "note" }),
          entry({ id = "t_3", path = "a.txt", resolution = "open", start_line = 5 }),
        }
        local filtered = pickers.items(entries, { resolution = "open", draft_only = true })
        ctx.eq(#filtered, 1)
        ctx.eq(filtered[1].id, "t_1")
        ctx.eq(filtered[1].target.path, "a.txt")
        ctx.eq(filtered[1].target.line, 2)
        local all = pickers.items(entries, { path = "a.txt" })
        ctx.eq(#all, 2)

        local actions = pickers.actions(entries[1])
        ctx.eq(#actions.enabled, 1)
        ctx.eq(actions.enabled[1], "reply")
        ctx.eq(actions.disabled[1].id, "apply")
        ctx.eq(actions.disabled[1].reason, "no_suggestion")

        local called = nil
        local invoked = pickers.invoke(entries[1], "reply", {
          reply = function(value, action, done)
            called = { value.id, action.id }
            done(contracts.ok(true))
            return contracts.ok(true)
          end,
        }, function() end)
        ctx.truthy(invoked.ok)
        ctx.eq(called[1], "t_1")
        ctx.eq(called[2], "reply")
        local disabled = pickers.invoke(entries[1], "apply", {
          apply = function() error("must not run") end,
        })
        ctx.eq(disabled.error.code, "invalid_action")
        ctx.eq(disabled.error.details.reason, "no_suggestion")
        local missing = pickers.invoke(entries[1], "reply", {})
        ctx.eq(missing.error.code, "invalid_action")
        ctx.eq(entries[1].resolution, "open", "picker actions never mutate entry state")
      end)
    end,
  },
}
