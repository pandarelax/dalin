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

local initial_cwd = vim.fn.getcwd()
local default_notify = vim.notify
local default_select = vim.ui.select

local function reset_review_export_state()
  local review = require("review")
  pcall(review.stop)
  package.loaded["snacks"] = nil
  package.loaded["sidekick.cli"] = nil
  if type(vim.notify) ~= "function" then vim.notify = default_notify end
  if type(vim.ui.select) ~= "function" then vim.ui.select = default_select end
  vim.fn.chdir(initial_cwd)
  pcall(vim.cmd, "silent! %bwipeout!")
  pcall(review.setup, {
    storage = { root = nil },
    ui = { signs = true, preview = "virtual_lines", picker = "native" },
    actor = { name = "reviewer", kind = "human" },
    export = { target = "clipboard", format = "prompt" },
    context_lines = 3,
    max_render_lines = 20000,
  })
end

local function setup_export_fixture(t, opts)
  reset_review_export_state()
  local review = require("review")
  local lines = {}
  for i = 1, 10 do lines[i] = "line" .. i end
  local repo = t.make_git_repo({
    ["src/app.lua"] = table.concat(lines, "\n") .. "\n",
    ["src/other.lua"] = "other1\nother2\nother3\n",
  })
  local cfg, setup_err = review.setup(opts or {})
  if setup_err then error("setup failed: " .. tostring(setup_err)) end
  vim.fn.chdir(repo.dir)
  vim.cmd("edit " .. vim.fn.fnameescape(repo.path("src/app.lua")))
  local app_buf = vim.api.nvim_get_current_buf()
  local session, start_err = commands.dispatch("start")
  if start_err then error("start failed: " .. tostring(start_err)) end
  vim.api.nvim_win_set_cursor(0, { 2, 0 })
  local _, first_err = commands.dispatch('comment --body "first comment"', { line1 = 2, line2 = 2 })
  if first_err then error(first_err) end
  vim.api.nvim_win_set_cursor(0, { 5, 0 })
  local _, second_err = commands.dispatch('comment --body "second comment"', { line1 = 5, line2 = 6 })
  if second_err then error(second_err) end
  local st = review.state()
  local stored = store.read_session(st.store_root, st.session_id)
  return {
    repo = repo, review = review, state = st, session = stored, app_buf = app_buf,
    first = stored.threads[1], second = stored.threads[2], config = cfg,
  }
end

local function add_comment_at(fx, line, body)
  vim.api.nvim_set_current_buf(fx.app_buf)
  vim.api.nvim_win_set_cursor(0, { line, 0 })
  local _, err = commands.dispatch('comment --body "' .. body .. '"', { line1 = line, line2 = line })
  if err then error(err) end
  local st = fx.review.state()
  local stored = store.read_session(st.store_root, st.session_id)
  return stored.threads[#stored.threads]
end

local function rendered_contains(bufnr, needle)
  for _, mark in ipairs(extmarks(bufnr)) do
    local details = mark[4] or {}
    if details.virt_lines then
      for _, row in ipairs(details.virt_lines) do
        for _, chunk in ipairs(row) do
          if tostring(chunk[1]):find(needle, 1, true) then return true end
        end
      end
    end
    if details.virt_text then
      for _, chunk in ipairs(details.virt_text) do
        if tostring(chunk[1]):find(needle, 1, true) then return true end
      end
    end
  end
  return false
end

local function choice_labels(choices)
  return vim.tbl_map(function(item) return item.label end, choices)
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
  {
    name = "export delivers prompt to clipboard with all, current, id, and ids scopes",
    run = function(t)
      local fx = setup_export_fixture(t, {
        ui = { preview = "off", signs = false, picker = "native" },
      })
      vim.fn.setreg("+", "sentinel")
      local result, err = commands.dispatch("export")
      t.falsy(err)
      t.eq(result.envelope.count, 2)
      t.eq(result.target, "clipboard")
      t.eq(result.format, "prompt")
      local text = vim.fn.getreg("+")
      t.eq(text, result.text)
      t.eq(text, "@src/app.lua\nL2: first comment\nL5-6: second comment")
      t.falsy(text:find("[issue]", 1, true))
      t.falsy(text:find("# Review feedback", 1, true))
      t.falsy(text:find(":2%-2", 1, true))

      vim.api.nvim_set_current_buf(fx.app_buf)
      vim.api.nvim_win_set_cursor(0, { 5, 0 })
      local current, current_err = commands.dispatch("export --current")
      t.falsy(current_err)
      t.eq(current.envelope.count, 1)
      t.eq(current.envelope.threads[1].id, fx.second.id)
      t.eq(vim.fn.getreg("+"), "@src/app.lua:5-6\nsecond comment")

      local single, single_err = commands.dispatch("export --id " .. fx.first.id)
      t.falsy(single_err)
      t.eq(single.envelope.count, 1)
      t.eq(single.envelope.threads[1].id, fx.first.id)
      t.eq(vim.fn.getreg("+"), "@src/app.lua:2\nfirst comment")

      local selected, selected_err = commands.dispatch(
        "export --ids " .. fx.second.id .. "," .. fx.first.id
      )
      t.falsy(selected_err)
      t.eq(selected.envelope.count, 2)
      local ids = vim.tbl_map(function(thread) return thread.id end, selected.envelope.threads)
      t.eq(ids, { fx.first.id, fx.second.id })
      t.eq(selected.text, "@src/app.lua\nL2: first comment\nL5-6: second comment")
      t.eq(vim.fn.getreg("+"), selected.text)

      local _, resolve_err = commands.dispatch("resolve --id " .. fx.first.id)
      t.falsy(resolve_err)
      local open_only, open_err = commands.dispatch("export")
      t.falsy(open_err)
      t.eq(open_only.envelope.count, 1)
      local all_export, all_err = commands.dispatch("export --all")
      t.falsy(all_err)
      t.eq(all_export.envelope.count, 2)
      reset_review_export_state()
    end,
  },
  {
    name = "export to sidekick is lazy and zero matches never deliver",
    run = function(t)
      local fx = setup_export_fixture(t, {
        ui = { preview = "off", signs = false, picker = "native" },
      })
      t.truthy(fx.first)
      package.loaded["sidekick.cli"] = nil
      local absent, absent_err = commands.dispatch("export --to sidekick")
      t.falsy(absent)
      t.truthy(absent_err)
      t.match(absent_err, "sidekick")

      local sent
      package.loaded["sidekick.cli"] = { send = function(opts) sent = opts end }
      local result, err = commands.dispatch("export --to sidekick --prompt")
      t.falsy(err)
      t.eq(result.target, "sidekick")
      t.truthy(sent)
      t.eq(sent.msg, result.text)
      t.eq(sent.msg, "@src/app.lua\nL2: first comment\nL5-6: second comment")

      sent = nil
      vim.fn.setreg("+", "keep")
      local empty, empty_err = commands.dispatch("export --to sidekick --path missing.lua")
      t.falsy(empty_err)
      t.eq(empty.envelope.count, 0)
      t.falsy(sent, "empty export must not call sidekick")
      local empty_clip, clip_err = commands.dispatch("export --path missing.lua")
      t.falsy(clip_err)
      t.eq(empty_clip.envelope.count, 0)
      t.eq(vim.fn.getreg("+"), "keep")
      reset_review_export_state()
    end,
  },
  {
    name = "export select uses snacks multi-select and native checklist fallback",
    run = function(t)
      local fx = setup_export_fixture(t, {
        ui = { preview = "off", signs = false, picker = "snacks" },
      })
      t.truthy(fx.first)
      local captured_config, confirm_picker
      package.loaded["snacks"] = {
        picker = {
          pick = function(config)
            captured_config = config
            local fake = { closed = false }
            function fake:selected()
              return { captured_config.items[2], captured_config.items[1] }
            end
            function fake:close() self.closed = true end
            confirm_picker = fake
            return fake
          end,
        },
      }
      vim.fn.setreg("+", "sentinel")
      local result, err = commands.dispatch("export --select --prompt")
      t.falsy(err)
      t.truthy(result.bufnr)
      t.truthy(captured_config)
      t.match(captured_config.title, "Select threads")
      captured_config.confirm(confirm_picker, nil)
      t.eq(confirm_picker.closed, true)
      local reg = vim.fn.getreg("+")
      t.eq(reg, "@src/app.lua\nL2: first comment\nL5-6: second comment")
      t.falsy(reg:find("sentinel", 1, true))

      package.loaded["snacks"] = nil
      local cfx = setup_export_fixture(t, {
        ui = { preview = "off", signs = false, picker = "native" },
      })
      t.truthy(cfx.first)
      vim.fn.setreg("+", "sentinel")
      local native_result, native_err = commands.dispatch("export --select --prompt")
      t.falsy(native_err)
      local sel_buf = native_result.bufnr
      t.truthy(sel_buf)
      t.truthy(vim.api.nvim_buf_is_valid(sel_buf))
      t.eq(vim.b[sel_buf].efiew_select, true)
      local lines = vim.api.nvim_buf_get_lines(sel_buf, 0, -1, false)
      t.match(lines[1], "^%[ %] src/app%.lua:2")
      t.match(lines[2], "^%[ %] src/app%.lua:5")
      t.match(table.concat(lines, "\n"), "<Space> toggle · a all · n none · <CR> confirm · q cancel")
      local sel_win = vim.api.nvim_get_current_win()
      t.eq(vim.api.nvim_win_get_buf(sel_win), sel_buf)
      vim.api.nvim_win_set_cursor(sel_win, { 2, 0 })
      press("<Space>")
      lines = vim.api.nvim_buf_get_lines(sel_buf, 0, -1, false)
      t.match(lines[1], "^%[ %] src/app%.lua:2")
      t.match(lines[2], "^%[x%] src/app%.lua:5")
      press("<CR>")
      t.falsy(vim.api.nvim_buf_is_valid(sel_buf))
      reg = vim.fn.getreg("+")
      t.eq(reg, "@src/app.lua:5-6\nsecond comment")

      vim.fn.setreg("+", "sentinel")
      local fallback_result, fallback_err = commands.dispatch("export --select --prompt")
      t.falsy(fallback_err)
      local fallback_buf = fallback_result.bufnr
      pcall(vim.api.nvim_win_set_cursor, 0, { 1, 0 })
      press("<CR>")
      t.falsy(vim.api.nvim_buf_is_valid(fallback_buf))
      reg = vim.fn.getreg("+")
      t.eq(reg, "@src/app.lua:2\nfirst comment")
      reset_review_export_state()
    end,
  },
  {
    name = "find key actions export multi-selected threads to clipboard and sidekick",
    run = function(t)
      local fx = setup_export_fixture(t, {
        ui = { preview = "off", signs = false, picker = "snacks" },
      })
      t.truthy(fx.first)
      local captured_config, fake_picker
      package.loaded["snacks"] = {
        picker = {
          pick = function(config)
            captured_config = config
            fake_picker = { closed = false }
            function fake_picker:selected() return { config.items[1], config.items[2] } end
            function fake_picker:close() self.closed = true end
            return fake_picker
          end,
        },
      }
      local find_result, find_err = commands.dispatch("find")
      t.falsy(find_err)
      t.truthy(find_result.items)
      t.truthy(captured_config.win and captured_config.win.input and captured_config.win.input.keys)
      local keys = captured_config.win.input.keys
      t.eq(keys["<c-y>"][1], "efiew_copy")
      t.eq(keys["<c-y>"].mode, { "n", "i" })
      t.eq(keys["<a-a>"][1], "efiew_send")
      t.eq(keys["<c-x>"][1], "efiew_resolve")
      t.eq(keys["<c-d>"][1], "efiew_delete")
      t.truthy(captured_config.actions.efiew_copy)
      t.truthy(captured_config.actions.efiew_send)
      t.truthy(captured_config.actions.efiew_resolve)
      t.truthy(captured_config.actions.efiew_delete)

      local sent
      package.loaded["sidekick.cli"] = { send = function(opts) sent = opts end }
      vim.fn.setreg("+", "sentinel")
      local copy_picker = {
        closed = false,
        selected = function() return { captured_config.items[1], captured_config.items[2] } end,
      }
      copy_picker.close = function(self) self.closed = true end
      captured_config.actions.efiew_copy(copy_picker, nil)
      t.eq(copy_picker.closed, true)
      local reg = vim.fn.getreg("+")
      t.eq(reg, "@src/app.lua\nL2: first comment\nL5-6: second comment")

      local send_picker = {
        closed = false,
        selected = function() return { captured_config.items[1], captured_config.items[2] } end,
      }
      send_picker.close = function(self) self.closed = true end
      captured_config.actions.efiew_send(send_picker, nil)
      t.eq(send_picker.closed, true)
      t.truthy(sent)
      t.eq(sent.msg, "@src/app.lua\nL2: first comment\nL5-6: second comment")

      local fallback_picker = {
        closed = false,
        selected = function() return {} end,
      }
      fallback_picker.close = function(self) self.closed = true end
      vim.fn.setreg("+", "sentinel")
      captured_config.actions.efiew_copy(fallback_picker, captured_config.items[1])
      t.eq(fallback_picker.closed, true)
      t.eq(vim.fn.getreg("+"), "@src/app.lua:2\nfirst comment")

      local resolve_picker = {
        closed = false,
        selected = function() return { captured_config.items[1], captured_config.items[2] } end,
      }
      resolve_picker.close = function(self) self.closed = true end
      captured_config.actions.efiew_resolve(resolve_picker, nil)
      t.eq(resolve_picker.closed, true)
      local stored = store.read_session(fx.state.store_root, fx.state.session_id)
      local threads_mod = require("review.threads")
      t.eq(threads_mod.find(stored, fx.first.id).resolution, "resolved")
      t.eq(threads_mod.find(stored, fx.second.id).resolution, "resolved")

      local delete_picker = {
        closed = false,
        selected = function() return { captured_config.items[1], captured_config.items[2] } end,
      }
      delete_picker.close = function(self) self.closed = true end
      captured_config.actions.efiew_delete(delete_picker, nil)
      t.eq(delete_picker.closed, true)
      stored = store.read_session(fx.state.store_root, fx.state.session_id)
      t.truthy(threads_mod.find(stored, fx.first.id).deleted_at)
      t.truthy(threads_mod.find(stored, fx.second.id).deleted_at)
      local restored, undo_err = commands.dispatch("undo")
      t.falsy(undo_err)
      t.eq(#restored, 2)
      stored = store.read_session(fx.state.store_root, fx.state.session_id)
      t.falsy(threads_mod.find(stored, fx.first.id).deleted_at)
      t.falsy(threads_mod.find(stored, fx.second.id).deleted_at)
      reset_review_export_state()
    end,
  },
  {
    name = "thread split y copies and S sends single thread",
    run = function(t)
      local fx = setup_export_fixture(t, {
        ui = { preview = "off", signs = false, picker = "native" },
      })
      local opened, open_err = commands.dispatch("thread --id " .. fx.first.id)
      t.falsy(open_err)
      local thread_buf, thread_win = opened.bufnr, opened.win
      local text = table.concat(vim.api.nvim_buf_get_lines(thread_buf, 0, -1, false), "\n")
      t.match(text, "y copy · S send")
      vim.api.nvim_set_current_win(thread_win)
      vim.fn.setreg("+", "sentinel")
      press("y")
      local reg = vim.fn.getreg("+")
      t.eq(reg, "@src/app.lua:2\nfirst comment")

      local sent
      package.loaded["sidekick.cli"] = { send = function(opts) sent = opts end }
      press("S")
      t.truthy(sent)
      t.eq(sent.msg, "@src/app.lua:2\nfirst comment")
      reset_review_export_state()
    end,
  },
  {
    name = "snacks picker preview shows comment markdown for select and pick_many",
    run = function(t)
      local fx = setup_export_fixture(t, {
        ui = { preview = "off", signs = false, picker = "snacks" },
      })
      t.truthy(fx.first)
      local configs = {}
      package.loaded["snacks"] = {
        picker = {
          pick = function(config)
            configs[#configs + 1] = config
            local fake = { closed = false }
            function fake:selected() return config.items end
            function fake:close() self.closed = true end
            return fake
          end,
        },
      }
      local find_result, find_err = commands.dispatch("find")
      t.falsy(find_err)
      t.truthy(find_result.items)
      t.truthy(configs[1])
      t.eq(configs[1].preview, "preview")
      t.match(find_result.items[1].preview.text, "^@src/app%.lua:2")
      t.match(find_result.items[1].preview.text, "first comment")
      t.falsy(find_result.items[1].preview.text:find("line1", 1, true))
      t.match(find_result.items[2].preview.text, "second comment")

      local resolve_result, resolve_err = commands.dispatch("resolve --select")
      t.falsy(resolve_err)
      t.truthy(resolve_result.bufnr)
      t.truthy(configs[2])
      t.eq(configs[2].preview, "preview")
      t.match(configs[2].title, "Resolve threads")

      local picker_mod = require("review.picker")
      local suggestion_thread = {
        id = "t_suggestion",
        type = "suggestion",
        anchor = {
          scope = "line",
          original = { path = "src/x.lua", start_line = 1, end_line = 1 },
          current = { path = "src/x.lua", start_line = 1, end_line = 1, state = "exact" },
        },
        comments = {
          {
            id = "c_suggestion",
            author = { name = "alice", kind = "human" },
            body = "",
            suggestion = { original_lines = { "old" }, replacement_lines = { "new" } },
          },
        },
      }
      local suggestion_item = picker_mod.format_thread_item(suggestion_thread, fx.repo.dir)
      t.match(suggestion_item.preview.text, "^@src/x%.lua:1")
      t.match(suggestion_item.preview.text, "%*%*alice%*%*\n```diff")
      t.falsy(suggestion_item.preview.text:find("**alice**\n\n", 1, true))
      reset_review_export_state()
    end,
  },
  {
    name = "close popup offers current, selected, and all actions and resolves current thread",
    run = function(t)
      local fx = setup_export_fixture(t, {
        ui = { preview = "virtual_lines", signs = true, picker = "native" },
      })
      vim.api.nvim_set_current_buf(fx.app_buf)
      vim.api.nvim_win_set_cursor(0, { 5, 0 })
      local original_select = vim.ui.select
      local captured_choices, captured_prompt
      vim.ui.select = function(items, opts, on_choice)
        captured_choices = items
        captured_prompt = opts and opts.prompt
        local chosen
        for _, item in ipairs(items) do
          if item.label == "Resolve current thread" then chosen = item end
        end
        on_choice(chosen)
      end
      local result, err = commands.dispatch("close")
      t.falsy(err)
      t.truthy(result.items)
      t.eq(captured_prompt, "Close / remove comments")
      t.eq(choice_labels(captured_choices), {
        "Resolve current thread",
        "Delete current thread",
        "Resolve selected threads…",
        "Delete selected threads…",
        "Resolve all open threads (2)",
        "Delete all open threads (2)",
      })
      local stored = store.read_session(fx.state.store_root, fx.state.session_id)
      local threads_mod = require("review.threads")
      t.eq(threads_mod.find(stored, fx.second.id).resolution, "resolved")
      t.eq(threads_mod.find(stored, fx.first.id).resolution, "open")
      t.falsy(rendered_contains(fx.app_buf, "second comment"))
      t.truthy(rendered_contains(fx.app_buf, "first comment"))
      vim.ui.select = original_select
      reset_review_export_state()
    end,
  },
  {
    name = "close popup omits current options off comments and deletes selected batch with undo",
    run = function(t)
      local fx = setup_export_fixture(t, {
        ui = { preview = "off", signs = false, picker = "snacks" },
      })
      local third = add_comment_at(fx, 8, "third comment")
      vim.api.nvim_set_current_buf(fx.app_buf)
      vim.api.nvim_win_set_cursor(0, { 1, 0 })
      local original_select = vim.ui.select
      local captured_choices, captured_config, fake_picker
      package.loaded["snacks"] = {
        picker = {
          pick = function(config)
            captured_config = config
            fake_picker = { closed = false }
            function fake_picker:selected() return { config.items[1], config.items[3] } end
            function fake_picker:close() self.closed = true end
            return fake_picker
          end,
        },
      }
      vim.ui.select = function(items, opts, on_choice)
        captured_choices = items
        local chosen
        for _, item in ipairs(items) do
          if item.id == "delete_selected" then chosen = item end
        end
        on_choice(chosen)
      end
      local result, err = commands.dispatch("close")
      t.falsy(err)
      t.truthy(result.items)
      t.eq(choice_labels(captured_choices), {
        "Resolve selected threads…",
        "Delete selected threads…",
        "Resolve all open threads (3)",
        "Delete all open threads (3)",
      })
      t.truthy(captured_config)
      t.eq(captured_config.preview, "preview")
      captured_config.confirm(fake_picker, nil)
      local stored = store.read_session(fx.state.store_root, fx.state.session_id)
      local threads_mod = require("review.threads")
      t.truthy(threads_mod.find(stored, fx.first.id).deleted_at)
      t.falsy(threads_mod.find(stored, fx.second.id).deleted_at)
      t.truthy(threads_mod.find(stored, third.id).deleted_at)
      local restored, undo_err = commands.dispatch("undo")
      t.falsy(undo_err)
      t.eq(#restored, 2)
      stored = store.read_session(fx.state.store_root, fx.state.session_id)
      t.falsy(threads_mod.find(stored, fx.first.id).deleted_at)
      t.falsy(threads_mod.find(stored, third.id).deleted_at)
      vim.ui.select = original_select
      reset_review_export_state()
    end,
  },
  {
    name = "batch resolve and delete support select, all, native fallback, and reject conflicts",
    run = function(t)
      local fx = setup_export_fixture(t, {
        ui = { preview = "off", signs = false, picker = "native" },
      })
      for _, line in ipairs({
        "resolve --id " .. fx.first.id .. " --all",
        "resolve --select --all",
        "delete --id " .. fx.first.id .. " --select",
        "delete --select --all",
      }) do
        local value, err = commands.dispatch(line)
        t.falsy(value)
        t.truthy(err)
        t.match(err, "only one")
      end

      local result, err = commands.dispatch("resolve --select")
      t.falsy(err)
      local sel_buf = result.bufnr
      t.truthy(sel_buf)
      vim.api.nvim_win_set_cursor(0, { 1, 0 })
      press("<Space>")
      press("<CR>")
      local stored = store.read_session(fx.state.store_root, fx.state.session_id)
      local threads_mod = require("review.threads")
      t.eq(threads_mod.find(stored, fx.first.id).resolution, "resolved")
      t.eq(threads_mod.find(stored, fx.second.id).resolution, "open")

      local deleted, delete_err = commands.dispatch("delete --all")
      t.falsy(delete_err)
      t.eq(#deleted, 1)
      stored = store.read_session(fx.state.store_root, fx.state.session_id)
      t.truthy(threads_mod.find(stored, fx.second.id).deleted_at)
      t.falsy(threads_mod.find(stored, fx.first.id).deleted_at)
      local undone, undo_err = commands.dispatch("undo")
      t.falsy(undo_err)
      t.eq(undone.id, fx.second.id)

      result, err = commands.dispatch("delete --select")
      t.falsy(err)
      t.truthy(result.bufnr)
      vim.api.nvim_win_set_cursor(0, { 1, 0 })
      press("<Space>")
      press("<CR>")
      stored = store.read_session(fx.state.store_root, fx.state.session_id)
      t.truthy(threads_mod.find(stored, fx.second.id).deleted_at)
      commands.dispatch("undo")

      local resolved, resolve_all_err = commands.dispatch("resolve --all")
      t.falsy(resolve_all_err)
      t.eq(#resolved, 1)
      stored = store.read_session(fx.state.store_root, fx.state.session_id)
      t.eq(threads_mod.find(stored, fx.second.id).resolution, "resolved")
      local none, none_err = commands.dispatch("resolve --all")
      t.falsy(none_err)
      t.eq(#none.threads, 0)

      local sfx = setup_export_fixture(t, {
        ui = { preview = "off", signs = false, picker = "snacks" },
      })
      local captured, fake
      package.loaded["snacks"] = {
        picker = {
          pick = function(config)
            captured = config
            fake = { closed = false }
            function fake:selected() return config.items end
            function fake:close() self.closed = true end
            return fake
          end,
        },
      }
      local snacks_resolve, snacks_resolve_err = commands.dispatch("resolve --select")
      t.falsy(snacks_resolve_err)
      t.truthy(snacks_resolve.bufnr)
      t.truthy(captured)
      t.eq(captured.preview, "preview")
      captured.confirm(fake, nil)
      stored = store.read_session(sfx.state.store_root, sfx.state.session_id)
      t.eq(threads_mod.find(stored, sfx.first.id).resolution, "resolved")
      t.eq(threads_mod.find(stored, sfx.second.id).resolution, "resolved")

      package.loaded["snacks"] = nil
      local dfx = setup_export_fixture(t, {
        ui = { preview = "off", signs = false, picker = "snacks" },
      })
      captured, fake = nil, nil
      package.loaded["snacks"] = {
        picker = {
          pick = function(config)
            captured = config
            fake = { closed = false }
            function fake:selected() return config.items end
            function fake:close() self.closed = true end
            return fake
          end,
        },
      }
      local snacks_delete, snacks_delete_err = commands.dispatch("delete --select")
      t.falsy(snacks_delete_err)
      t.truthy(snacks_delete.bufnr)
      t.truthy(captured)
      captured.confirm(fake, nil)
      stored = store.read_session(dfx.state.store_root, dfx.state.session_id)
      t.truthy(threads_mod.find(stored, dfx.first.id).deleted_at)
      t.truthy(threads_mod.find(stored, dfx.second.id).deleted_at)
      local restored, batch_undo_err = commands.dispatch("undo")
      t.falsy(batch_undo_err)
      t.eq(#restored, 2)
      reset_review_export_state()
    end,
  },
  {
    name = "edit updates focused comments inline, from thread split, and exact body lines",
    run = function(t)
      local fx = setup_export_fixture(t, {
        ui = { preview = "virtual_lines", signs = true, picker = "native" },
      })
      vim.api.nvim_set_current_buf(fx.app_buf)
      vim.api.nvim_win_set_cursor(0, { 2, 0 })
      local _, edit_err = commands.dispatch("edit")
      t.falsy(edit_err)
      local composer_buf = composer_buffer()
      t.truthy(composer_buf)
      local composer = require("review.ui.composer")
      t.eq(composer.body(composer_buf), "first comment")
      composer.set_body(composer_buf, "updated first comment")
      composer.save(composer_buf)
      local stored = store.read_session(fx.state.store_root, fx.state.session_id)
      local threads_mod = require("review.threads")
      local first = threads_mod.find(stored, fx.first.id)
      t.eq(first.comments[1].body, "updated first comment")
      t.truthy(first.comments[1].edited_at)
      t.truthy(rendered_contains(fx.app_buf, "updated first comment"))

      vim.api.nvim_set_current_buf(fx.app_buf)
      vim.api.nvim_win_set_cursor(0, { 5, 0 })
      local _, inline_err = commands.dispatch(
        'edit --id ' .. fx.second.id .. ' --body "inline update"'
      )
      t.falsy(inline_err)
      t.falsy(composer_buffer())
      stored = store.read_session(fx.state.store_root, fx.state.session_id)
      local second = threads_mod.find(stored, fx.second.id)
      t.eq(second.comments[1].body, "inline update")
      t.truthy(second.comments[1].edited_at)

      vim.api.nvim_set_current_buf(fx.app_buf)
      vim.api.nvim_win_set_cursor(0, { 2, 0 })
      local _, comment_err = commands.dispatch('comment --body "another thread"', { line1 = 2, line2 = 2 })
      t.falsy(comment_err)
      stored = store.read_session(fx.state.store_root, fx.state.session_id)
      t.eq(#stored.threads, 3)
      t.eq(threads_mod.find(stored, fx.first.id).comments[1].body, "updated first comment")
      local found_new = false
      for _, thread in ipairs(stored.threads) do
        if thread.comments[1].body == "another thread" then found_new = true end
      end
      t.truthy(found_new)
      reset_review_export_state()
    end,
  },
  {
    name = "thread split edit resolves body lines and commands target the open thread",
    run = function(t)
      local fx = setup_export_fixture(t, {
        ui = { preview = "off", signs = false, picker = "native" },
      })
      local _, reply_err = commands.dispatch('reply --id ' .. fx.first.id .. ' --body "first reply"')
      t.falsy(reply_err)
      local opened, open_err = commands.dispatch("thread --id " .. fx.first.id)
      t.falsy(open_err)
      local thread_buf, thread_win = opened.bufnr, opened.win
      local lines = vim.api.nvim_buf_get_lines(thread_buf, 0, -1, false)
      local body_row
      for index, line in ipairs(lines) do
        if line == "first comment" then body_row = index break end
      end
      t.truthy(body_row)
      vim.api.nvim_set_current_win(thread_win)
      vim.api.nvim_win_set_cursor(thread_win, { body_row, 0 })
      press("e")
      local edit_buf = composer_buffer()
      t.truthy(edit_buf)
      local composer = require("review.ui.composer")
      t.eq(composer.body(edit_buf), "first comment")
      composer.set_body(edit_buf, "body-line edit")
      composer.save(edit_buf)
      local stored = store.read_session(fx.state.store_root, fx.state.session_id)
      local threads_mod = require("review.threads")
      local thread = threads_mod.find(stored, fx.first.id)
      t.eq(thread.comments[1].body, "body-line edit")
      t.eq(thread.comments[2].body, "first reply")

      lines = vim.api.nvim_buf_get_lines(thread_buf, 0, -1, false)
      local edited_row
      for index, line in ipairs(lines) do
        if line == "body-line edit" then edited_row = index break end
      end
      t.truthy(edited_row)
      vim.api.nvim_set_current_win(thread_win)
      vim.api.nvim_win_set_cursor(thread_win, { edited_row, 0 })
      local _, split_edit_err = commands.dispatch('edit --body "split command edit"')
      t.falsy(split_edit_err)
      stored = store.read_session(fx.state.store_root, fx.state.session_id)
      thread = threads_mod.find(stored, fx.first.id)
      t.eq(thread.comments[1].body, "split command edit")
      t.eq(thread.comments[2].body, "first reply")

      local _, resolve_err = commands.dispatch("resolve")
      t.falsy(resolve_err)
      stored = store.read_session(fx.state.store_root, fx.state.session_id)
      t.eq(threads_mod.find(stored, fx.first.id).resolution, "resolved")
      local _, reopen_err = commands.dispatch("reopen")
      t.falsy(reopen_err)
      stored = store.read_session(fx.state.store_root, fx.state.session_id)
      t.eq(threads_mod.find(stored, fx.first.id).resolution, "open")
      local _, delete_err = commands.dispatch("delete")
      t.falsy(delete_err)
      stored = store.read_session(fx.state.store_root, fx.state.session_id)
      t.truthy(threads_mod.find(stored, fx.first.id).deleted_at)
      t.falsy(vim.api.nvim_buf_is_valid(thread_buf))
      reset_review_export_state()
    end,
  },
}
