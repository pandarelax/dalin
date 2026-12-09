-- EFW-038 coverage: off/virtual_text/virtual_lines previews, signs/resolved
-- toggles, expanded bodies, render bounds, teardown, and option preservation.

local commands = require("review.commands")
local lifecycle = require("review.lifecycle")
local preview = require("review.render.preview")
local extmarks = require("review.render.extmarks")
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
    type = "issue",
    path = "a.txt",
    start_line = opts.start_line or 2,
    end_line = opts.end_line or 2,
    scope = "line",
    resolution = opts.resolution or "open",
    anchor_state = opts.anchor_state or "exact",
    availability = "saved",
    disposition = opts.disposition,
    current = {
      state = opts.anchor_state or "exact",
      start_line = opts.start_line or 2,
      end_line = opts.end_line or 2,
    },
    original = { selected_lines = { "two" }, context_before = {}, context_after = {} },
    comments = opts.comments or {
      { author = { name = "reviewer" }, body = "first comment body" },
    },
    reports = opts.reports or {},
    deleted = opts.deleted == true,
  }, opts.extra or {})
end

local function details(bufnr, namespace)
  local values = vim.api.nvim_buf_get_extmarks(bufnr, namespace, 0, -1, { details = true })
  return values
end

return {
  {
    name = "preview off is usable, signs toggle independently, and virtual text is optional",
    tags = { "EFW-038", "M6" },
    run = function(ctx)
      with_cleanup(function(defer)
        defer(function()
          preview.configure({ mode = "off", signs = true, show_resolved = true, max_lines = 20000 })
          extmarks.set_signs_enabled(true)
          lifecycle.disable()
        end)
        review.setup()
        ctx.eq(preview.mode(), "virtual_lines", "review setup defaults to virtual_lines")
        local bufnr = vim.api.nvim_create_buf(false, true)
        defer(function()
          if vim.api.nvim_buf_is_valid(bufnr) then
            vim.api.nvim_buf_delete(bufnr, { force = true })
          end
        end)
        vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, { "one", "two", "three", "four" })
        preview.configure({ mode = "off", signs = true, show_resolved = true })
        local off = preview.render(bufnr, { entry({}) })
        ctx.truthy(off.ok)
        ctx.eq(off.value.rendered, 0)
        ctx.eq(#details(bufnr, preview.namespace()), 0, "off creates no preview decorations")

        extmarks.set_signs_enabled(false)
        ctx.truthy(extmarks.project(bufnr, entry({})))
        local without_sign = details(bufnr, extmarks.namespace())
        ctx.eq(#without_sign, 1)
        ctx.eq(without_sign[1][4].sign_text, nil, "signs can be disabled independently")
        ctx.eq(without_sign[1][4].hl_group, "Visual")
        extmarks.set_signs_enabled(true)
        extmarks.clear(bufnr)
        ctx.truthy(extmarks.project(bufnr, entry({})))
        local with_sign = details(bufnr, extmarks.namespace())
        ctx.eq(vim.trim(with_sign[1][4].sign_text), "!")

        preview.configure({ mode = "virtual_text" })
        local text = preview.render(bufnr, {
          entry({ disposition = "addressed", reports = { { state = "addressed" } } }),
          entry({ id = "t_2", anchor_state = "ambiguous", start_line = 3 }),
          entry({ id = "t_3", resolution = "resolved", start_line = 4 }),
        })
        ctx.truthy(text.ok)
        ctx.eq(text.value.rendered, 2, "ambiguous anchors are not projected")
        local virtual = details(bufnr, preview.namespace())
        ctx.eq(#virtual, 2)
        local rendered = table.concat(vim.tbl_map(function(item)
          return item[4].virt_text[1][1]
        end, virtual), "\n")
        ctx.match(rendered, "reviewer: first comment body")
        preview.configure({ show_resolved = false })
        local hidden = preview.render(bufnr, {
          entry({ id = "t_3", resolution = "resolved", start_line = 4 }),
          entry({ id = "t_4", start_line = 2 }),
        })
        ctx.eq(hidden.value.rendered, 1, "resolved cards hidden")
        preview.toggle("resolved")
        local shown = preview.render(bufnr, {
          entry({ id = "t_3", resolution = "resolved", start_line = 4 }),
          entry({ id = "t_4", start_line = 2 }),
        })
        ctx.eq(shown.value.rendered, 2, "resolved toggle restores cards")
        ctx.truthy(commands.dispatch("toggle signs").ok, "toggle command is registered")
      end)
    end,
  },

  {
    name = "virtual lines show full bodies only when expanded and preserve source/undo/cursor/statuscolumn",
    tags = { "EFW-038", "M6" },
    run = function(ctx)
      with_cleanup(function(defer)
        defer(function()
          preview.configure({ mode = "off", signs = true, show_resolved = true, max_lines = 20000 })
          lifecycle.disable()
        end)
        local bufnr = vim.api.nvim_create_buf(false, true)
        defer(function()
          if vim.api.nvim_buf_is_valid(bufnr) then
            vim.api.nvim_buf_delete(bufnr, { force = true })
          end
        end)
        vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, { "one", "two", "three", "four" })
        vim.api.nvim_set_current_buf(bufnr)
        local changedtick = vim.api.nvim_buf_get_changedtick(bufnr)
        local undo_before = #vim.fn.undotree().entries
        vim.wo.statuscolumn = "%l"
        vim.api.nvim_win_set_cursor(0, { 3, 1 })
        preview.configure({ mode = "virtual_lines" })
        local line_entry = entry({
          comments = {
            { author = { name = "reviewer" }, body = "first\nsecond\nthird" },
          },
          reports = { { state = "addressed" } },
        })
        local collapsed = preview.render(bufnr, { line_entry })
        ctx.truthy(collapsed.ok)
        local lines = details(bufnr, preview.namespace())
        ctx.eq(#lines, 1)
        local collapsed_text = table.concat(vim.tbl_map(function(virt)
          return virt[1][1]
        end, lines[1][4].virt_lines), "\n")
        ctx.match(collapsed_text, "first")
        ctx.falsy(collapsed_text:find("second", 1, true), "unexpanded body is bounded")
        local expanded = preview.render(bufnr, { line_entry }, { expanded_ids = { line_entry.id } })
        ctx.truthy(expanded.ok)
        local expanded_lines = details(bufnr, preview.namespace())
        local expanded_text = table.concat(vim.tbl_map(function(virt)
          return virt[1][1]
        end, expanded_lines[1][4].virt_lines), "\n")
        ctx.match(expanded_text, "second")
        ctx.match(expanded_text, "third")
        ctx.falsy(expanded_text:find("issue", 1, true), "header/location is not shown in the card")
        ctx.eq(vim.api.nvim_buf_get_changedtick(bufnr), changedtick, "source bytes untouched")
        ctx.eq(#vim.fn.undotree().entries, undo_before, "undo state untouched")
        ctx.eq(vim.api.nvim_win_get_cursor(0)[1], 3, "cursor preserved")
        ctx.eq(vim.api.nvim_win_get_cursor(0)[2], 1)
        ctx.eq(vim.wo.statuscolumn, "%l", "custom statuscolumn preserved")
        local cycled = preview.toggle("preview")
        ctx.eq(cycled.value.mode, "off")
        ctx.eq(preview.toggle("preview").value.mode, "virtual_text")
        ctx.eq(preview.toggle("preview").value.mode, "virtual_lines")
      end)
    end,
  },

  {
    name = "large previews respect configured bounds and disable clears every owned decoration",
    tags = { "EFW-038", "M6" },
    run = function(ctx)
      with_cleanup(function(defer)
        defer(function()
          preview.configure({ mode = "off", signs = true, show_resolved = true, max_lines = 20000 })
          lifecycle.disable()
        end)
        local bufnr = vim.api.nvim_create_buf(false, true)
        defer(function()
          if vim.api.nvim_buf_is_valid(bufnr) then
            vim.api.nvim_buf_delete(bufnr, { force = true })
          end
        end)
        local source = {}
        for index = 1, 200 do
          source[index] = "line " .. index
        end
        vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, source)
        preview.configure({ mode = "virtual_lines", max_lines = 12 })
        local entries = {}
        for index = 1, 100 do
          entries[index] = entry({
            id = "t_" .. index,
            start_line = index,
            comments = {
              { author = { name = "reviewer" }, body = "body " .. index .. "\nsecond " .. index },
            },
          })
        end
        local rendered = preview.render(bufnr, entries)
        ctx.truthy(rendered.ok)
        ctx.eq(rendered.value.truncated, true, "bounded render reports truncation")
        ctx.truthy(rendered.value.rendered < 100)
        ctx.truthy(rendered.value.lines <= 12)
        local decorations = details(bufnr, preview.namespace())
        ctx.truthy(#decorations > 0)
        extmarks.set_signs_enabled(true)
        for index = 1, 10 do
          extmarks.project(bufnr, entries[index])
        end
        ctx.truthy(#details(bufnr, extmarks.namespace()) > 0)
        lifecycle.disable()
        ctx.eq(#details(bufnr, preview.namespace()), 0, "preview namespace cleared")
        ctx.eq(#details(bufnr, extmarks.namespace()), 0, "sign namespace cleared")
        ctx.truthy(vim.api.nvim_buf_is_valid(bufnr), "source buffer retained")
        ctx.eq(vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)[1], "line 1")
      end)
    end,
  },
}
