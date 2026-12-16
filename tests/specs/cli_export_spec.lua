local anchor = require("review.anchor")
local git = require("review.git")
local store = require("review.store")
local threads = require("review.threads")

local function run_cli(t, args, stdin)
  local result = vim.system(
    vim.list_extend({ t.plugin_root .. "/bin/review-notes" }, args),
    { cwd = t.plugin_root, text = true, timeout = 30000, stdin = stdin or "" }
  ):wait()
  local parsed
  if result.stdout and result.stdout ~= "" then
    local ok, value = pcall(vim.json.decode, result.stdout)
    if ok then parsed = value end
  end
  return result, parsed
end

local function stderr_json(result)
  local ok, value = pcall(vim.json.decode, result.stderr or "")
  if ok then return value end
  return nil
end

return {
  {
    name = "agent CLI round trip, export, and error contracts",
    run = function(t)
      local lines = {}
      for i = 1, 10 do lines[i] = "line" .. i end
      local original = table.concat(lines, "\n") .. "\n"
      local repo = t.make_git_repo({ ["src/app.lua"] = original })
      local info = git.discover_sync(repo.dir)
      local root = store.resolve_root({ repository = info })
      local session = store.new_session({
        name = "review main",
        source = {
          kind = "local", root = info.root, checkout_id = info.checkout_id,
          branch = info.branch, detached = info.detached, content_source = "worktree",
          base_ref = "HEAD", policy = "direct",
        },
      })
      store.save_session(root, session)
      store.write_binding(root, info.checkout_id, {
        session_id = session.id, branch = info.branch, detached = false, root = info.root,
      })

      local result, sessions = run_cli(t, { "sessions", "--repo", repo.dir })
      t.eq(result.code, 0)
      t.eq(sessions.ok, true)
      t.eq(#sessions.sessions, 1)
      t.eq(sessions.sessions[1].id, session.id)

      local add_res, added = run_cli(t, {
        "add", "--repo", repo.dir, "--session", session.id, "--path", "src/app.lua",
        "--start-line", "5", "--end-line", "7", "--type", "issue", "--body", "Please refactor this",
      })
      t.eq(add_res.code, 0)
      local thread = added.thread
      t.eq(added.ok, true)
      t.eq(thread.anchor.original.selected_lines, { "line5", "line6", "line7" })
      t.eq(thread.anchor.original.context_before, { "line2", "line3", "line4" })
      t.eq(thread.anchor.original.context_after, { "line8", "line9", "line10" })
      t.match(thread.anchor.original.snapshot_id, "^sha256:")
      local snapshot = store.get_object(root, thread.anchor.original.snapshot_id)
      t.eq(snapshot, original)

      local list_res, listed = run_cli(t, { "list", "--repo", repo.dir })
      t.eq(list_res.code, 0)
      t.eq(#listed.threads, 1)
      t.eq(listed.threads[1].id, thread.id)

      local show_res, shown = run_cli(t, { "show", "--repo", repo.dir, "--id", thread.id })
      t.eq(show_res.code, 0)
      t.eq(shown.thread.anchor.original.selected_lines, { "line5", "line6", "line7" })
      t.eq(shown.thread.anchor.original.context_before, { "line2", "line3", "line4" })
      t.eq(shown.thread.anchor.original.context_after, { "line8", "line9", "line10" })

      repo.write("src/app.lua", "header1\nheader2\n" .. original)
      local reply_res, replied = run_cli(t, {
        "reply", "--repo", repo.dir, "--id", thread.id, "--body-file", "-",
      }, "Agent reply text")
      t.eq(reply_res.code, 0)
      t.eq(replied.comment.body, "Agent reply text")
      t.eq(replied.comment.author.name, "agent")
      t.eq(replied.comment.author.kind, "agent")

      local report_res, reported = run_cli(t, {
        "report", "--repo", repo.dir, "--id", thread.id, "--state", "addressed", "--body", "Fixed in commit",
      })
      t.eq(report_res.code, 0)
      t.eq(reported.report.state, "addressed")
      t.eq(reported.report.actor.kind, "agent")

      local stored = store.read_session(root, session.id)
      local stored_thread = threads.find(stored, thread.id)
      t.eq(stored_thread.resolution, "open")
      t.eq(#stored_thread.comments, 2)
      t.eq(stored_thread.comments[2].body, "Agent reply text")
      t.eq(#stored_thread.reports, 1)
      t.eq(stored_thread.reports[1].state, "addressed")

      local summary = anchor.refresh_session(stored, root, repo.dir)
      t.eq(summary.mapped, 1)
      t.eq(stored_thread.anchor.current.state, "mapped")
      t.eq(stored_thread.anchor.current.start_line, 7)
      t.eq(stored_thread.anchor.current.end_line, 9)
      threads.set_resolution(stored, thread.id, "resolved")
      store.save_session(root, stored)

      local export_res, exported = run_cli(t, { "export", "--repo", repo.dir, "--json", "--all" })
      t.eq(export_res.code, 0)
      t.eq(exported.schema, "efiew.feedback/2")
      t.eq(exported.count, 1)
      t.eq(exported.threads[1].id, thread.id)

      local md_res = run_cli(t, { "export", "--repo", repo.dir, "--md", "--all" })
      t.eq(md_res.code, 0)
      t.match(md_res.stdout, "# Review feedback: review main")
      t.match(md_res.stdout, "src/app%.lua:7%-9")
      t.match(md_res.stdout, "Agent reply text")
      t.match(md_res.stdout, "Report: addressed")

      local out_path = t.temp_dir("cli-out") .. "/feedback.json"
      local out_res, out_value = run_cli(t, {
        "export", "--repo", repo.dir, "--json", "--all", "--out", out_path,
      })
      t.eq(out_res.code, 0)
      t.eq(out_value.ok, true)
      t.eq(out_value.out, out_path)
      local written = store.read_bytes(out_path)
      t.eq(vim.json.decode(written).schema, "efiew.feedback/2")

      local bad_flag = run_cli(t, { "list", "--repo", repo.dir, "--bogus" })
      t.neq(bad_flag.code, 0)
      local bad_flag_body = stderr_json(bad_flag)
      t.eq(bad_flag_body.ok, false)
      t.match(bad_flag_body.error, "unknown flag")
      t.eq(bad_flag.code, 2)

      local missing_id = run_cli(t, { "show", "--repo", repo.dir })
      t.neq(missing_id.code, 0)
      local missing_id_body = stderr_json(missing_id)
      t.eq(missing_id_body.ok, false)
      t.match(missing_id_body.error, "--id")

      local not_found = run_cli(t, { "show", "--repo", repo.dir, "--id", "t_missing" })
      t.eq(not_found.code, 1)
      local not_found_body = stderr_json(not_found)
      t.eq(not_found_body.ok, false)
      t.match(not_found_body.error, "thread not found")

      local bad_state = run_cli(t, {
        "report", "--repo", repo.dir, "--id", thread.id, "--state", "nonsense",
      })
      t.neq(bad_state.code, 0)
      local bad_state_body = stderr_json(bad_state)
      t.eq(bad_state_body.ok, false)
    end,
  },
  {
    name = "CLI export supports prompt, single/selected ids, and mutual exclusion errors",
    run = function(t)
      local lines = {}
      for i = 1, 10 do lines[i] = "line" .. i end
      local repo = t.make_git_repo({ ["src/app.lua"] = table.concat(lines, "\n") .. "\n" })
      local info = git.discover_sync(repo.dir)
      local root = store.resolve_root({ repository = info })
      local session = store.new_session({
        name = "cli export",
        source = {
          kind = "local", root = info.root, checkout_id = info.checkout_id,
          branch = info.branch, detached = info.detached, content_source = "worktree",
          base_ref = "HEAD", policy = "direct",
        },
      })
      store.save_session(root, session)
      store.write_binding(root, info.checkout_id, {
        session_id = session.id, branch = info.branch, detached = false, root = info.root,
      })

      local add_one, first = run_cli(t, {
        "add", "--repo", repo.dir, "--session", session.id, "--path", "src/app.lua",
        "--start-line", "3", "--end-line", "3", "--type", "issue", "--body", "first cli comment",
      })
      t.eq(add_one.code, 0)
      local add_two, second = run_cli(t, {
        "add", "--repo", repo.dir, "--session", session.id, "--path", "src/app.lua",
        "--start-line", "7", "--end-line", "7", "--type", "issue", "--body", "second cli comment",
      })
      t.eq(add_two.code, 0)
      local id1, id2 = first.thread.id, second.thread.id

      local single_res = run_cli(t, {
        "export", "--repo", repo.dir, "--id", id1, "--prompt",
      })
      t.eq(single_res.code, 0)
      t.eq(single_res.stdout, "@src/app.lua:3\nfirst cli comment\n")
      t.falsy(single_res.stdout:find("second cli comment", 1, true))
      t.falsy(single_res.stdout:find(":3-3", 1, true))
      t.falsy(single_res.stdout:find("[issue]", 1, true))
      t.falsy(single_res.stdout:find("(id:", 1, true))

      local ids_res, ids_value = run_cli(t, {
        "export", "--repo", repo.dir, "--ids", " " .. id1 .. " , " .. id2, "--json",
      })
      t.eq(ids_res.code, 0)
      t.eq(ids_value.schema, "efiew.feedback/2")
      t.eq(ids_value.count, 2)
      local exported_ids = vim.tbl_map(function(thread) return thread.id end, ids_value.threads)
      t.eq(exported_ids, { id1, id2 })

      local both_formats = run_cli(t, {
        "export", "--repo", repo.dir, "--json", "--prompt",
      })
      t.eq(both_formats.code, 2)
      local both_formats_body = stderr_json(both_formats)
      t.truthy(both_formats_body)
      t.eq(both_formats_body.ok, false)
      t.match(both_formats_body.error, "only one")

      local both_ids = run_cli(t, {
        "export", "--repo", repo.dir, "--id", id1, "--ids", id2,
      })
      t.eq(both_ids.code, 2)
      local both_ids_body = stderr_json(both_ids)
      t.truthy(both_ids_body)
      t.eq(both_ids_body.ok, false)
      t.truthy(both_ids_body.error:find("not both", 1, true))
    end,
  },
}
