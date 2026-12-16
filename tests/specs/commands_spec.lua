local commands = require("review.commands")

return {
  {
    name = "parse actions, quoted flags, aliases, ranges, and strict flags",
    run = function(t)
      local parsed, err = commands.parse('start --new --name "my review" --base=main')
      t.falsy(err)
      t.eq(parsed.action, "start")
      t.eq(parsed.flags.new, true)
      t.eq(parsed.flags.name, "my review")
      t.eq(parsed.flags.base, "main")

      local alias, alias_err = commands.parse("disable")
      t.falsy(alias_err)
      t.eq(alias.action, "stop")
      local findByAlias = commands.parse("threads --all")
      t.eq(findByAlias.action, "find")
      t.eq(findByAlias.flags.all, true)

      local ranged = commands.parse('comment --body "two words" -- --not-a-flag', { line1 = 4, line2 = 2 })
      t.eq(ranged.action, "comment")
      t.eq(ranged.flags.body, "two words")
      t.eq(ranged.positionals, { "--not-a-flag" })
      t.eq(ranged.range.start_line, 2)
      t.eq(ranged.range.end_line, 4)

      local _, unknown_flag = commands.parse("status --file")
      t.truthy(unknown_flag)
      t.match(unknown_flag, "unknown flag")
      local _, missing = commands.parse("")
      t.truthy(missing)
      local _, unknown_action = commands.parse("bogus")
      t.truthy(unknown_action)
      local _, missing_value = commands.parse("reply --body")
      t.truthy(missing_value)
      local _, unterminated = commands.parse('comment --body "oops')
      t.truthy(unterminated)
      local _, bool_value = commands.parse("status --all=maybe")
      t.truthy(bool_value)
    end,
  },
  {
    name = "completion covers actions, aliases, flags, enums, and toggle targets",
    run = function(t)
      local function complete(text)
        return commands.complete(text:match("(%S*)$") or "", text, #text)
      end
      local actions = complete("Review sta")
      t.truthy(vim.tbl_contains(actions, "start"))
      t.truthy(vim.tbl_contains(complete("Review dis"), "disable"))
      local comment_flags = complete("Review comment --fi")
      t.eq(comment_flags, { "--file" })
      local enum = complete("Review comment --type is")
      t.eq(enum, { "issue" })
      local enum_eq = complete("Review comment --type=qu")
      t.eq(enum_eq, { "--type=question" })
      local source_enum = complete("Review start --source ")
      t.truthy(vim.tbl_contains(source_enum, "worktree"))
      local toggles = complete("Review toggle pr")
      t.eq(toggles, { "preview" })
      local _, status_err = commands.parse("status")
      t.falsy(status_err)
    end,
  },
  {
    name = "setup is side-effect free and help text is generated from actions",
    run = function(t)
      local review = require("review")
      review.stop()
      local before = t.editor_snapshot()
      local cfg, err = review.setup({ ui = { preview = "off", signs = false }, context_lines = 2 })
      t.falsy(err)
      t.eq(cfg.ui.preview, "off")
      t.eq(cfg.context_lines, 2)
      local after = t.editor_snapshot()
      t.assert_no_editor_resources(before, after)
      t.truthy(vim.api.nvim_get_commands({})["Review"])

      local _, bad = review.setup({ ui = { preview = "bogus" } })
      t.truthy(bad)

      local help = commands.help_text()
      t.match(help, "start")
      t.match(help, "publish")
      t.match(help, "aliases")
      local value, dispatch_err = commands.dispatch("help")
      t.falsy(dispatch_err)
      t.match(value, "efiew :Review commands")
      review.stop()
    end,
  },
  {
    name = "export flags parse, complete targets, and validate config",
    run = function(t)
      local parsed, err = commands.parse("export --current --prompt --to sidekick --out out.md")
      t.falsy(err)
      t.eq(parsed.flags.current, true)
      t.eq(parsed.flags.prompt, true)
      t.eq(parsed.flags.to, "sidekick")
      t.eq(parsed.flags.out, "out.md")

      local selected, selected_err = commands.parse("export --select --all --path src/a.lua")
      t.falsy(selected_err)
      t.eq(selected.flags.select, true)
      t.eq(selected.flags.all, true)
      t.eq(selected.flags.path, "src/a.lua")

      local by_id = commands.parse("export --id t_1 --json")
      t.eq(by_id.flags.id, "t_1")
      t.eq(by_id.flags.json, true)
      local by_ids = commands.parse("export --ids t_1,t_2 --md")
      t.eq(by_ids.flags.ids, "t_1,t_2")
      t.eq(by_ids.flags.md, true)

      local _, bad_flag = commands.parse("export --bogus")
      t.truthy(bad_flag)
      t.match(bad_flag, "unknown flag")

      local function complete(text)
        return commands.complete(text:match("(%S*)$") or "", text, #text)
      end
      t.eq(complete("Review export --to "), { "clipboard", "sidekick" })
      t.eq(complete("Review export --to cl"), { "clipboard" })

      local review = require("review")
      review.stop()
      t.cleanup(function()
        review.stop()
        review.setup({ export = { target = "clipboard", format = "prompt" } })
      end)
      local _, bad_target = review.setup({ export = { target = "bogus" } })
      t.truthy(bad_target)
      t.match(bad_target, "export%.target")
      local _, bad_format = review.setup({ export = { format = "bogus" } })
      t.truthy(bad_format)
      t.match(bad_format, "export%.format")
      local good, good_err = review.setup({ export = { target = "sidekick", format = "md" } })
      t.falsy(good_err)
      t.eq(good.export.target, "sidekick")
      t.eq(good.export.format, "md")
      review.stop()
    end,
  },
  {
    name = "close, edit, and batch resolve/delete flags parse and validate",
    run = function(t)
      local close, close_err = commands.parse("close")
      t.falsy(close_err)
      t.eq(close.action, "close")

      local edit, edit_err = commands.parse('edit --id t_1 --body "updated"')
      t.falsy(edit_err)
      t.eq(edit.flags.id, "t_1")
      t.eq(edit.flags.body, "updated")

      local resolve_select, rs_err = commands.parse("resolve --select")
      t.falsy(rs_err)
      t.eq(resolve_select.flags.select, true)
      local resolve_all, ra_err = commands.parse("resolve --all")
      t.falsy(ra_err)
      t.eq(resolve_all.flags.all, true)
      local delete_select, ds_err = commands.parse("delete --select")
      t.falsy(ds_err)
      t.eq(delete_select.flags.select, true)
      local delete_all, da_err = commands.parse("delete --all")
      t.falsy(da_err)
      t.eq(delete_all.flags.all, true)

      for _, bad in ipairs({
        "close --all",
        "edit --unknown",
        "resolve --staged",
        "delete --file",
      }) do
        local _, bad_err = commands.parse(bad)
        t.truthy(bad_err, bad .. " should be rejected")
        t.match(bad_err, "unknown flag")
      end

      local review = require("review")
      review.stop()
      local before = t.editor_snapshot()
      local _, setup_err = review.setup({})
      t.falsy(setup_err)
      t.assert_no_editor_resources(before, t.editor_snapshot())
      local help = commands.help_text()
      t.match(help, "close")
      t.match(help, "edit")
      review.stop()
    end,
  },
}
