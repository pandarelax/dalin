local config = require("review.config")
local store = require("review.store")

return {
  {
    name = "config defaults, overrides, and invalid options",
    run = function(t)
      local defaults = config.defaults()
      t.eq(defaults.ui.preview, "virtual_lines")
      t.eq(defaults.context_lines, 3)
      local cfg, err = config.resolve()
      t.falsy(err)
      t.eq(cfg.actor.kind, "human")

      local overridden, override_err = config.resolve({
        ui = { preview = "off", picker = "snacks" },
        actor = { name = "bot", kind = "agent" },
        context_lines = 5,
      })
      t.falsy(override_err)
      t.eq(overridden.ui.preview, "off")
      t.eq(overridden.ui.picker, "snacks")
      t.eq(overridden.actor.name, "bot")
      t.eq(overridden.context_lines, 5)

      local _, bad_preview = config.resolve({ ui = { preview = "bogus" } })
      t.truthy(bad_preview)
      local _, bad_picker = config.resolve({ ui = { picker = "bogus" } })
      t.truthy(bad_picker)
      local _, relative = config.resolve({ storage = { root = "relative/path" } })
      t.truthy(relative)
      local _, unknown = config.resolve({ nope = true })
      t.truthy(unknown)
      local _, bad_context = config.resolve({ context_lines = 0 })
      t.truthy(bad_context)
      local _, bad_actor = config.resolve({ actor = { name = "" } })
      t.truthy(bad_actor)
    end,
  },
  {
    name = "store objects are content addressed and idempotent",
    run = function(t)
      local root = store.resolve_root({ storage_root = t.temp_dir("store") })
      local id, err = store.put_object(root, "hello world\n")
      t.falsy(err)
      t.match(id, "^sha256:[0-9a-f]+$")
      t.eq(id, store.sha256("hello world\n"))

      local same_id, again_err = store.put_object(root, "hello world\n")
      t.falsy(again_err)
      t.eq(same_id, id)

      local bytes, read_err = store.get_object(root, id)
      t.falsy(read_err)
      t.eq(bytes, "hello world\n")

      local missing, missing_err = store.get_object(root, store.sha256("missing"))
      t.falsy(missing)
      t.truthy(missing_err)
    end,
  },
  {
    name = "sessions save, read, update, and list atomically",
    run = function(t)
      local root = store.resolve_root({ storage_root = t.temp_dir("store") })
      local first = store.new_session({
        name = "first",
        root = "/repo",
        checkout_id = "abc123",
        branch = "main",
      })
      t.eq(first.schema, 2)
      t.eq(first.revision, 1)
      t.eq(#first.threads, 0)
      local saved, save_err = store.save_session(root, first)
      t.falsy(save_err)
      t.truthy(saved.updated_at)

      local loaded, read_err = store.read_session(root, first.id)
      t.falsy(read_err)
      t.eq(loaded.name, "first")
      t.eq(loaded.source.branch, "main")

      local updated, result, update_err = store.update_session(root, first.id, function(doc)
        doc.revision = doc.revision + 1
        table.insert(doc.threads, { id = "t_1" })
        return "ok"
      end)
      t.falsy(update_err)
      t.eq(result, "ok")
      t.eq(updated.revision, 2)
      local reloaded = store.read_session(root, first.id)
      t.eq(reloaded.revision, 2)
      t.eq(#reloaded.threads, 1)

      local _, _, failed_update = store.update_session(root, first.id, function()
        return nil, "stop"
      end)
      t.eq(failed_update, "stop")
      t.eq(store.read_session(root, first.id).revision, 2)

      vim.uv.sleep(1050)
      local second = store.new_session({ name = "second", root = "/repo", branch = "dev" })
      store.save_session(root, second)
      local summaries, list_err = store.list_sessions(root)
      t.falsy(list_err)
      t.eq(#summaries, 2)
      t.eq(summaries[1].id, second.id)
      t.eq(summaries[2].id, first.id)
    end,
  },
  {
    name = "bindings, current session lookup, and PR session matching",
    run = function(t)
      local root = store.resolve_root({ storage_root = t.temp_dir("store") })
      local local_session = store.new_session({
        name = "local",
        root = "/repo",
        checkout_id = "checkout1",
        branch = "main",
      })
      store.save_session(root, local_session)
      local binding, bind_err = store.write_binding(root, "checkout1", {
        session_id = local_session.id,
        branch = "main",
        detached = false,
        root = "/repo",
      })
      t.falsy(bind_err)
      t.truthy(binding.updated_at)
      local current, read_binding, current_err = store.current_session(root, "checkout1")
      t.falsy(current_err)
      t.eq(current.id, local_session.id)
      t.eq(read_binding.session_id, local_session.id)

      local pr_session = store.new_session({
        name = "PR #7",
        source = {
          kind = "pr",
          root = "/repo",
          branch = "feature",
          pr = {
            hostname = "github.com",
            owner = "Org",
            repo = "Repo",
            number = 7,
          },
        },
      })
      store.save_session(root, pr_session)
      local found = store.find_pr_session(root, {
        hostname = "github.com",
        owner = "org",
        repo = "repo",
        number = "7",
      })
      t.truthy(found)
      t.eq(found.id, pr_session.id)
      t.falsy(store.find_pr_session(root, {
        hostname = "github.com",
        owner = "org",
        repo = "repo",
        number = 8,
      }))
    end,
  },
  {
    name = "corrupt and wrong-schema sessions fail cleanly",
    run = function(t)
      local root = store.resolve_root({ storage_root = t.temp_dir("store") })
      t.write_file(root .. "/sessions/s_corrupt.json", "{not json")
      local corrupt, corrupt_err = store.read_session(root, "s_corrupt")
      t.falsy(corrupt)
      t.truthy(corrupt_err)

      t.write_file(
        root .. "/sessions/s_old.json",
        vim.json.encode({ schema = 1, id = "s_old" })
      )
      local old, old_err = store.read_session(root, "s_old")
      t.falsy(old)
      t.match(old_err, "schema")

      t.write_file(root .. "/sessions/s_wrong.json", vim.json.encode({
        schema = 2,
        id = "different",
      }))
      local wrong, wrong_err = store.read_session(root, "s_wrong")
      t.falsy(wrong)
      t.truthy(wrong_err)

      local summaries, list_err = store.list_sessions(root)
      t.falsy(list_err)
      t.eq(type(summaries), "table")
      t.eq(#summaries, 0)

      local _, root_err = store.resolve_root({ storage_root = "relative" })
      t.truthy(root_err)
    end,
  },
}
