local commands = require("review.commands")
local picker = require("review.picker")
local render = require("review.render")
local store = require("review.store")

local function find_buffer(pred)
  for _, bufnr in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_valid(bufnr) and pred(bufnr) then return bufnr end
  end
  return nil
end

local function render_ns()
  return vim.api.nvim_get_namespaces()["efiew_review"]
end

local function extmarks(bufnr)
  local ns = render_ns()
  if not ns or not vim.api.nvim_buf_is_valid(bufnr) then return {} end
  return vim.api.nvim_buf_get_extmarks(bufnr, ns, 0, -1, { details = true })
end

local function press(key)
  local encoded = vim.api.nvim_replace_termcodes(key, true, false, true)
  vim.api.nvim_feedkeys(encoded, "x", false)
end

local function composer_buffer()
  local composer = require("review.ui.composer")
  return find_buffer(function(bufnr) return composer.is_composer(bufnr) end)
end

local function wait(pred, label)
  local ok = vim.wait(2000, pred, 10)
  if not ok then error("timed out waiting for " .. (label or "condition")) end
end

return {
  {
    name = "full interactive local review loop",
    run = function(t)
      local review = require("review")
      review.stop()
      local old_cwd = vim.fn.getcwd()
      t.cleanup(function()
        pcall(review.stop)
        vim.fn.chdir(old_cwd)
        pcall(vim.cmd, "silent! %bwipeout!")
      end)

      local lines = {}
      for i = 1, 8 do lines[i] = "line" .. i end
      local repo = t.make_git_repo({
        ["src/app.lua"] = table.concat(lines, "\n") .. "\n",
        ["src/other.lua"] = "other1\nother2\nother3\n",
      })
      local cfg, setup_err = review.setup({
        ui = { preview = "virtual_lines", signs = true, picker = "native" },
        context_lines = 2,
        actor = { name = "reviewer", kind = "human" },
      })
      t.falsy(setup_err)
      t.eq(cfg.context_lines, 2)
      vim.fn.chdir(repo.dir)

      vim.cmd("edit " .. vim.fn.fnameescape(repo.path("src/app.lua")))
      local app_buf = vim.api.nvim_get_current_buf()
      local app_win = vim.api.nvim_get_current_win()
      vim.api.nvim_win_set_cursor(app_win, { 4, 0 })

      local session, start_err = commands.dispatch("start")
      t.falsy(start_err)
      t.truthy(session)
      t.eq(review.active(), true)
      t.eq(vim.api.nvim_get_current_buf(), app_buf)

      local _, comment_err = commands.dispatch('comment --body "Please improve this"', { line1 = 4, line2 = 5 })
      t.falsy(comment_err)
      local st = review.state()
      local stored, read_err = store.read_session(st.store_root, st.session_id)
      t.falsy(read_err)
      t.eq(#stored.threads, 1)
      local first_thread = stored.threads[1]
      t.eq(first_thread.anchor.original.selected_lines, { "line4", "line5" })
      t.eq(first_thread.anchor.original.context_before, { "line2", "line3" })
      t.eq(first_thread.anchor.original.context_after, { "line6", "line7" })
      t.truthy(#extmarks(app_buf) > 0, "comment renders extmarks immediately")
      local status = commands.dispatch("status")
      t.match(status, "%(main%)")
      t.match(status, "1 open, 0 addressed, 0 resolved")

      vim.cmd("edit " .. vim.fn.fnameescape(repo.path("src/other.lua")))
      local other_buf = vim.api.nvim_get_current_buf()
      vim.api.nvim_win_set_cursor(0, { 2, 0 })
      local _, other_comment_err = commands.dispatch('comment --body "other note"', { line1 = 2, line2 = 2 })
      t.falsy(other_comment_err)
      t.truthy(#extmarks(other_buf) > 0)
      vim.cmd("edit " .. vim.fn.fnameescape(repo.path("src/app.lua")))
      render.clear_buffer(other_buf)
      t.eq(#extmarks(other_buf), 0)
      vim.cmd("edit " .. vim.fn.fnameescape(repo.path("src/other.lua")))
      t.truthy(#extmarks(other_buf) > 0, "BufEnter renders comments on opened file")

      local open_result, open_err = commands.dispatch("thread --id " .. first_thread.id)
      t.falsy(open_err)
      local thread_buf = open_result.bufnr
      local thread_win = open_result.win
      t.truthy(thread_buf)
      t.eq(vim.bo[thread_buf].buftype, "nofile")
      t.eq(vim.bo[thread_buf].filetype, "markdown")
      local thread_text = table.concat(vim.api.nvim_buf_get_lines(thread_buf, 0, -1, false), "\n")
      t.match(thread_text, "# %[issue%] src/app%.lua:4%-5 %(open%)")
      t.match(thread_text, "r reply · e edit")
      t.match(thread_text, "Please improve this")

      vim.api.nvim_set_current_win(thread_win)
      press("r")
      local reply_buf = composer_buffer()
      t.truthy(reply_buf, "reply composer opens from thread split")
      local composer = require("review.ui.composer")
      composer.set_body(reply_buf, "reply one")
      composer.save(reply_buf)
      stored = store.read_session(st.store_root, st.session_id)
      t.eq(#stored.threads[1].comments, 2)
      t.eq(stored.threads[1].comments[2].body, "reply one")
      t.match(table.concat(vim.api.nvim_buf_get_lines(thread_buf, 0, -1, false), "\n"), "reply one")

      local thread_lines = vim.api.nvim_buf_get_lines(thread_buf, 0, -1, false)
      local header_row
      for i, line in ipairs(thread_lines) do
        if line == "**reviewer**" then header_row = i break end
      end
      t.truthy(header_row)
      vim.api.nvim_set_current_win(thread_win)
      vim.api.nvim_win_set_cursor(thread_win, { header_row, 0 })
      press("e")
      local edit_buf = composer_buffer()
      t.truthy(edit_buf, "edit composer opens")
      t.eq(composer.body(edit_buf), "Please improve this")
      composer.set_body(edit_buf, "edited comment")
      composer.save(edit_buf)
      stored = store.read_session(st.store_root, st.session_id)
      t.eq(stored.threads[1].comments[1].body, "edited comment")
      t.truthy(stored.threads[1].comments[1].edited_at)
      t.match(table.concat(vim.api.nvim_buf_get_lines(thread_buf, 0, -1, false), "\n"), "edited comment")

      vim.api.nvim_set_current_win(thread_win)
      press("x")
      stored = store.read_session(st.store_root, st.session_id)
      t.eq(stored.threads[1].resolution, "resolved")
      t.eq(#extmarks(app_buf), 0, "resolved thread hidden in source buffer")
      t.match(table.concat(vim.api.nvim_buf_get_lines(thread_buf, 0, -1, false), "\n"), "%(resolved%)")
      vim.api.nvim_set_current_win(thread_win)
      press("x")
      stored = store.read_session(st.store_root, st.session_id)
      t.eq(stored.threads[1].resolution, "open")
      t.truthy(#extmarks(app_buf) > 0, "reopened thread renders in source buffer")

      vim.api.nvim_set_current_win(thread_win)
      press("q")
      vim.cmd("edit " .. vim.fn.fnameescape(repo.path("src/app.lua")))
      vim.api.nvim_win_set_cursor(0, { 4, 0 })
      local _, suggest_err = commands.dispatch('suggest --body "replacement line"', { line1 = 4, line2 = 5 })
      t.falsy(suggest_err)
      stored = store.read_session(st.store_root, st.session_id)
      local suggestion_thread
      for _, thread in ipairs(stored.threads) do
        if thread.type == "suggestion" then suggestion_thread = thread end
      end
      t.truthy(suggestion_thread)
      t.eq(suggestion_thread.comments[1].suggestion.original_lines, { "line4", "line5" })

      local before_apply = vim.api.nvim_buf_get_lines(app_buf, 0, -1, false)
      local _, apply_err = commands.dispatch("apply --id " .. suggestion_thread.id)
      t.falsy(apply_err)
      local after_apply = vim.api.nvim_buf_get_lines(app_buf, 0, -1, false)
      t.eq(after_apply[4], "replacement line")
      t.eq(#after_apply, #before_apply - 1)
      stored = store.read_session(st.store_root, st.session_id)
      local applied = require("review.threads").find(stored, suggestion_thread.id)
      t.eq(applied.resolution, "open")
      t.eq(applied.comments[1].suggestion.applied_at ~= nil, true)
      t.eq(applied.reports[#applied.reports].state, "addressed")
      vim.cmd("silent undo")
      t.eq(vim.api.nvim_buf_get_lines(app_buf, 0, -1, false), before_apply)

      repo.write("src/app.lua", table.concat({
        "line1", "line2", "line3", "changed on disk", "line5", "line6", "line7", "line8",
      }, "\n") .. "\n")
      local _, diff_err = commands.dispatch("diff")
      t.falsy(diff_err)
      wait(function()
        return find_buffer(function(bufnr) return vim.b[bufnr].efiew_diff end) ~= nil
      end, "diff buffer")
      local diff_buf = find_buffer(function(bufnr) return vim.b[bufnr].efiew_diff end)
      local diff_lines = vim.api.nvim_buf_get_lines(diff_buf, 0, -1, false)
      local diff_text = table.concat(diff_lines, "\n")
      t.match(diff_text, "### src/app%.lua %[modified%]")
      t.falsy(diff_text:find("sha256:", 1, true))
      t.falsy(diff_text:find("-- old:", 1, true))
      local diff_ui = require("review.ui.diff")
      local header_row, changed_row
      for i, line in ipairs(diff_lines) do
        if line:match("^### ") then header_row = i end
        if line == "+changed on disk" then changed_row = i end
      end
      local selection, select_err = diff_ui.resolve_selection(diff_buf, changed_row, changed_row, "new")
      t.falsy(select_err)
      t.eq(selection.path, "src/app.lua")
      t.eq(selection.side, "new")
      t.eq(selection.start_line, 4)
      local bad_selection, bad_err = diff_ui.resolve_selection(diff_buf, header_row, header_row, "new")
      t.falsy(bad_selection)
      t.match(bad_err, "header")
      diff_ui.close(diff_buf)

      local state = commands.dispatch("toggle preview")
      t.eq(state.mode, "virtual_text")
      render.render_buffer(app_buf, store.read_session(st.store_root, st.session_id).threads)
      local has_virtual_text = false
      for _, mark in ipairs(extmarks(app_buf)) do
        if mark[4] and mark[4].virt_text then has_virtual_text = true end
      end
      t.truthy(has_virtual_text, "virtual_text preview renders")
      state = commands.dispatch("toggle preview")
      t.eq(state.mode, "off")
      commands.dispatch("toggle signs")
      t.eq(render.state().signs, false)
      t.eq(#extmarks(app_buf), 0, "preview off and signs off clears marks")
      commands.dispatch("toggle signs")
      commands.dispatch("toggle preview")
      t.eq(render.state().mode, "virtual_lines")

      local reopened, reopen_err = commands.dispatch("thread --id " .. first_thread.id)
      t.falsy(reopen_err)
      local scratch_thread = reopened.bufnr
      vim.api.nvim_set_current_win(app_win)
      local _, open_composer_err = commands.dispatch("comment")
      t.falsy(open_composer_err)
      local pending_composer = composer_buffer()
      t.truthy(pending_composer)

      local _, stop_err = commands.dispatch("stop")
      t.falsy(stop_err)
      t.eq(review.active(), false)
      t.falsy(vim.api.nvim_buf_is_valid(scratch_thread))
      t.falsy(vim.api.nvim_buf_is_valid(pending_composer))
      t.truthy(vim.api.nvim_buf_is_valid(app_buf))
      t.eq(vim.api.nvim_buf_get_lines(app_buf, 0, -1, false), before_apply)
      t.eq(#extmarks(app_buf), 0)
      local group_ok = pcall(vim.api.nvim_get_autocmds, { group = "efiew_review" })
      if group_ok then
        t.eq(#vim.api.nvim_get_autocmds({ group = "efiew_review" }), 0)
      end
      local stopped = commands.dispatch("status")
      t.eq(stopped, "inactive")
    end,
  },
  {
    name = "picker fallback and fake snacks forwarding",
    run = function(t)
      local review = require("review")
      review.stop()
      review.setup({ ui = { picker = "native" } })
      t.cleanup(function()
        package.loaded["snacks"] = nil
        vim.ui.select = nil
        vim.notify = nil
      end)
      local items = {
        { id = "t1", text = "src/app.lua:4 [issue] hello", thread = { id = "t1" } },
        { id = "t2", text = "src/app.lua:8 [issue] bye", thread = { id = "t2" } },
      }
      local original_select = vim.ui.select
      local original_notify = vim.notify
      local selected_item
      local seen_items, seen_format
      vim.ui.select = function(select_items, opts, on_choice)
        seen_items = select_items
        seen_format = opts and opts.format_item
        on_choice(select_items[1])
      end
      picker.select(items, { picker = "native", title = "Choose" }, function(item) selected_item = item end)
      t.eq(seen_items, items)
      t.eq(seen_format(items[1]), items[1].text)
      t.eq(selected_item, items[1])

      local captured_config, fake_picker
      local fake_item
      package.loaded["snacks"] = {
        picker = {
          pick = function(config)
            captured_config = config
            fake_picker = { closed = false }
            function fake_picker:close() self.closed = true end
            return fake_picker
          end,
        },
      }
      picker.select(items, { picker = "snacks", title = "Snacks" }, function(item) fake_item = item end)
      t.truthy(captured_config)
      t.eq(captured_config.items, items)
      local chunks = captured_config.format(items[1])
      t.eq(chunks, { { items[1].text, "Normal" } })
      captured_config.confirm(fake_picker, items[2])
      t.eq(fake_item, items[2])
      t.eq(fake_picker.closed, true)

      local second_picker
      package.loaded["snacks"].picker.pick = function()
        second_picker = { closed = false }
        function second_picker:close() self.closed = true end
        return second_picker
      end
      picker.select(items, { picker = "snacks" }, function() end)
      picker.close_all()
      t.eq(second_picker.closed, true)

      package.loaded["snacks"] = nil
      local warnings = 0
      vim.notify = function(message, level)
        if level == vim.log.levels.WARN and tostring(message):find("snacks", 1, true) then warnings = warnings + 1 end
      end
      vim.ui.select = function() end
      picker.select(items, { picker = "snacks" }, function() end)
      picker.select(items, { picker = "snacks" }, function() end)
      t.eq(warnings, 1, "missing snacks warns once")
      vim.ui.select = original_select
      vim.notify = original_notify
    end,
  },
}
