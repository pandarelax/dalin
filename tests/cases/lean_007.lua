-- LP-07: native panel/diff actions and thread apply target the verified source.

local api = require("review.api")
local composer = require("review.ui.composer")
local contracts = require("review.contracts")
local diff_ui = require("review.ui.diff")
local git = require("review.git")
local lean = require("tests.fixtures.lean")
local lifecycle = require("review.lifecycle")
local local_review = require("review.local")
local store = require("review.store")
local thread_view = require("review.ui.thread")

local function buffer_mapping(bufnr, lhs)
  for _, mapping in ipairs(vim.api.nvim_buf_get_keymap(bufnr, "n")) do
    if mapping.lhs == lhs then
      return mapping.callback
    end
  end
  return nil
end

local function submit_composer(ctx, body)
  ctx.wait_for(function()
    return composer.is_composer(vim.api.nvim_get_current_buf())
  end, 5000, "composer opens")
  local bufnr = vim.api.nvim_get_current_buf()
  composer.set_body(bufnr, body)
  composer.save(bufnr)
end

return {
  {
    name = "start keeps the source view and diff comment actions create feedback without injected handlers",
    tags = { "LP-07" },
    run = function(ctx)
      lean.with_cleanup(function(defer)
        local repo = lean.repo("lean007-native")
        defer(repo.cleanup)
        defer(function()
          lifecycle.disable()
        end)
        vim.cmd.edit(repo.path("a.txt"))
        vim.api.nvim_win_set_cursor(0, { 2, 0 })
        local started = lean.await(ctx, function(opts, done)
          return local_review.start(opts, done)
        end, { cwd = repo.dir })
        ctx.truthy(started.ok, vim.inspect(started.error))
        ctx.eq(started.value.panel, nil, "start does not open the actions panel")
        local document = started.value.session
        local repository = lean.await(ctx, function(cwd, done)
          return git.discover({ cwd = cwd }, done)
        end, repo.dir).value
        local root = store.resolve_root({ repository = repository }).value

        repo.write("a.txt", { "one", "two changed", "three", "four" })
        vim.cmd.edit(repo.path("a.txt"))
        local diff = lean.await(ctx, function(opts, done)
          return local_review.open_diff(opts, done)
        end, { cwd = repo.dir, session_id = document.id })
        ctx.truthy(diff.ok, vim.inspect(diff.error))
        local diff_buf = diff.value.bufnr
        local target_row = nil
        for row, value in pairs(diff.value.row_map) do
          if value.new_line ~= nil then
            target_row = row
            break
          end
        end
        ctx.truthy(target_row, "diff has a commentable row")
        vim.api.nvim_set_current_win(diff.value.win)
        vim.api.nvim_win_set_cursor(diff.value.win, { target_row, 0 })
        local diff_comment = buffer_mapping(diff_buf, "c")
        ctx.truthy(diff_comment, "diff c handler")
        diff_comment()
        submit_composer(ctx, "diff comment")
        ctx.wait_for(function()
          local entries = api.entries({ session = document.id, storage_root = root })
          return entries.ok and entries.value.count == 1
        end, 20000, "diff comment persists")
      end)
    end,
  },
  {
    name = "thread apply opens the verified source file instead of applying to the scratch conversation",
    tags = { "LP-07" },
    run = function(ctx)
      lean.with_cleanup(function(defer)
        local repo = lean.repo("lean007-apply")
        defer(repo.cleanup)
        defer(function()
          lifecycle.disable()
        end)
        local _, document, root, revision, file = lean.local_session(ctx, repo, { name = "LP-07 apply" })
        local entry = lean.await(ctx, function(opts, done)
          return api.add_thread(opts, done)
        end, lean.request(document, root, "lean07-suggestion", {
          anchor = lean.anchor(revision.id, file.id),
          body = "apply suggestion",
          suggestion = {
            original_snapshot_id = file.id,
            start_line = 2,
            end_line = 2,
            original_lines = { "two" },
            original_hash = "sha256:two",
            replacement_lines = { "two improved" },
          },
          snapshots = { [file.id] = file.bytes },
        })).value.entry
        vim.cmd.edit(repo.path("a.txt"))
        local opened = lean.await(ctx, function(opts, done)
          return local_review.open_thread(opts, done)
        end, { cwd = repo.dir, id = entry.id })
        ctx.truthy(opened.ok, vim.inspect(opened.error))
        ctx.truthy(thread_view.is_thread(opened.value.bufnr), "thread buffer")
        local apply = buffer_mapping(opened.value.bufnr, "a")
        ctx.truthy(apply, "thread apply mapping")
        apply()
        ctx.wait_for(function()
          return vim.fn.fnamemodify(vim.api.nvim_buf_get_name(0), ":p")
            == vim.fn.fnamemodify(repo.path("a.txt"), ":p")
        end, 5000, "apply opens source file")
        ctx.wait_for(function()
          return vim.api.nvim_buf_get_lines(0, 1, 2, false)[1] == "two improved"
        end, 10000, "suggestion applied in source")
        local latest = store.read_session({ storage_root = root, session_id = document.id }).value
        ctx.truthy(#latest.threads[1].applications >= 1, "application receipt stored")
      end)
    end,
  },
  {
    name = "start command notifies efiew started and opens no panel window",
    tags = { "LP-07" },
    run = function(ctx)
      lean.with_cleanup(function(defer)
        local repo = lean.repo("lean007-start-notify")
        defer(repo.cleanup)
        defer(function()
          lifecycle.disable()
        end)
        local previous = vim.fn.getcwd()
        vim.fn.chdir(repo.dir)
        defer(function()
          vim.fn.chdir(previous)
        end)
        require("review").setup()
        vim.cmd.edit(repo.path("a.txt"))
        local windows = #vim.api.nvim_list_wins()
        local notifications = {}
        local original = vim.notify
        vim.notify = function(message, level)
          notifications[#notifications + 1] = { message = message, level = level }
        end
        defer(function()
          vim.notify = original
        end)
        local commands = require("review.commands")
        local dispatched = commands.dispatch("start")
        ctx.truthy(dispatched.ok, "start command dispatched")
        ctx.wait_for(function()
          for _, item in ipairs(notifications) do
            if item.message == "efiew: started" then
              return true
            end
          end
          return false
        end, 20000, "start notification")
        ctx.eq(#vim.api.nvim_list_wins(), windows, "no panel window opened")
      end)
    end,
  },

}
