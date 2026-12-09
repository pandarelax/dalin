-- EFW-002 coverage: repository discovery, offline comparisons, diff metadata,
-- path handling, and cancellation.

local H = require("tests.harness")
local git = require("review.git")
local diff = require("review.diff")
local repo_fixture = require("tests.fixtures.repo")
local process_fixture = require("tests.fixtures.process")

local EMPTY_SHA1 = "4b825dc642cb6eb9a060e54bf8d69288fbee4904"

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

local function discover(ctx, cwd)
  return ctx.await(function(done)
    return git.discover({ cwd = cwd }, done)
  end, 15000)
end

local function compare(ctx, request)
  return ctx.await(function(done)
    return git.compare(request, done)
  end, 20000)
end

local function by_display(result)
  local map = {}
  for _, entry in ipairs(result.value.files) do
    map[entry.display_path] = entry
  end
  return map
end

local function has_text(entry, needle)
  for _, hunk in ipairs(entry.hunks) do
    for _, row in ipairs(hunk.rows) do
      if row.text == needle then
        return true
      end
    end
  end
  return false
end

return {
  {
    name = "repository discovery resolves subdirectories, linked worktrees, detached and unborn checkouts",
    tags = { "EFW-002", "M0" },
    run = function(ctx)
      with_cleanup(function(defer)
        local repo = repo_fixture.init("efw002-discover")
        defer(repo.cleanup)

        local nested = repo.path("deep/sub")
        vim.fn.mkdir(nested, "p")

        local root = discover(ctx, repo.dir)
        ctx.truthy(root.ok, "root discovery")
        local root_repo = root.value
        ctx.eq(root_repo.root, vim.uv.fs_realpath(repo.dir), "repository root")
        ctx.eq(root_repo.context.branch, "main")
        ctx.eq(root_repo.context.head_oid, repo.head())
        ctx.eq(root_repo.context.detached, false)
        ctx.eq(root_repo.context.unborn, false)
        ctx.eq(root_repo.object_format, "sha1")
        ctx.match(root_repo.checkout_id, "^co_%x+$")
        ctx.match(root_repo.repository_id, "^repo_%x+$")

        local sub = discover(ctx, nested)
        ctx.truthy(sub.ok, "subdirectory discovery")
        ctx.eq(sub.value.root, root_repo.root, "subdirectory root")
        ctx.eq(sub.value.checkout_id, root_repo.checkout_id, "subdirectory checkout")
        ctx.eq(sub.value.repository_id, root_repo.repository_id, "subdirectory repository")

        local linked_parent = ctx.temp_dir("efw002-linked")
        defer(function()
          ctx.rmrf(linked_parent)
        end)
        local linked_path = linked_parent .. "/wt"
        repo.git({ "worktree", "add", "-q", linked_path, "-b", "linked" })
        defer(function()
          pcall(repo.git, { "worktree", "remove", "--force", linked_path })
        end)

        local linked = discover(ctx, linked_path)
        ctx.truthy(linked.ok, "linked worktree discovery")
        ctx.eq(linked.value.repository_id, root_repo.repository_id, "shared repository identity")
        ctx.eq(linked.value.common_dir, root_repo.common_dir, "shared common directory")
        ctx.neq(linked.value.checkout_id, root_repo.checkout_id, "distinct linked checkout identity")
        ctx.eq(linked.value.root, vim.uv.fs_realpath(linked_path), "linked root")
        ctx.eq(linked.value.context.branch, "linked")

        local bare = ctx.temp_dir("efw002-bare")
        defer(function()
          ctx.rmrf(bare)
        end)
        local bare_init = H.run_system({ "git", "init", "-q", "--bare", bare }, { cwd = bare })
        ctx.eq(bare_init.code, 0, "bare fixture init")
        local bare_result = discover(ctx, bare)
        ctx.falsy(bare_result.ok, "bare repository discovery")
        ctx.eq(bare_result.error.code, "not_a_worktree")

        local detached_repo = repo_fixture.init("efw002-detached")
        defer(detached_repo.cleanup)
        detached_repo.git({ "checkout", "-q", "--detach", "HEAD" })
        local detached = discover(ctx, detached_repo.dir)
        ctx.truthy(detached.ok, "detached discovery")
        ctx.eq(detached.value.context.detached, true)
        ctx.eq(detached.value.context.branch, nil)
        ctx.eq(detached.value.context.head_oid, detached_repo.head())

        local unborn_dir = ctx.temp_dir("efw002-unborn-discover")
        defer(function()
          ctx.rmrf(unborn_dir)
        end)
        local unborn_init = H.run_system({ "git", "init", "-q", "-b", "main" }, { cwd = unborn_dir })
        ctx.eq(unborn_init.code, 0, "unborn fixture init")
        local unborn = discover(ctx, unborn_dir)
        ctx.truthy(unborn.ok, "unborn discovery")
        ctx.eq(unborn.value.context.unborn, true)
        ctx.eq(unborn.value.context.head_oid, nil)
        ctx.eq(unborn.value.context.branch, "main")
      end)
    end,
  },

  {
    name = "saved worktree comparison represents text, untracked, rename, delete, mode, binary, symlink, and special paths",
    tags = { "EFW-002", "M0" },
    run = function(ctx)
      with_cleanup(function(defer)
        local repo = repo_fixture.init("efw002-worktree")
        defer(repo.cleanup)

        repo.write("keep.txt", { "one", "two", "three" })
        repo.write("del.txt", { "delete me" })
        repo.write("rename-old.txt", { "rename me", "same" })
        repo.write("mode.sh", { "echo hi" })
        repo.write_bytes("bin.dat", "bin\0ary\n")
        repo.symlink("link.txt", "keep.txt")
        repo.write("space name.txt", { "space" })
        repo.write("üñï.txt", { "unicode" })
        repo.write("tracked\nnewline.txt", { "newline" })
        repo.git({ "add", "--", "." })
        repo.git({ "commit", "-q", "-m", "worktree fixture" })
        local head = repo.head()
        repo.git({ "update-index", "--add", "--cacheinfo", "160000," .. head .. ",submod" })

        repo.write("keep.txt", { "one", "TWO", "three", "four" })
        vim.uv.fs_unlink(repo.path("del.txt"))
        repo.git({ "mv", "rename-old.txt", "rename-new.txt" })
        repo.chmod("mode.sh", 493)
        repo.write_bytes("bin.dat", "bin2\0ary\n")
        vim.uv.fs_unlink(repo.path("link.txt"))
        repo.symlink("link.txt", "/etc/passwd")
        repo.write("space name.txt", { "space2" })
        repo.write("üñï.txt", { "unicode2" })
        repo.write("tracked\nnewline.txt", { "newline2" })

        repo.write("untracked.txt", { "untracked" })
        repo.write_bytes("untracked.bin", "u\0bin")
        repo.symlink("untracked-link", "keep.txt")
        repo.symlink("unsafe-link", "../outside")
        repo.write("untracked space.txt", { "u space" })
        repo.write("üñï-untracked.txt", { "u uni" })
        repo.write("untracked\nnewline.txt", { "u newline" })

        local status_before = repo.git({ "status", "--porcelain=v2", "-z" }).stdout
        local head_before = repo.head()
        local branch_before = vim.trim(repo.git({ "symbolic-ref", "--short", "HEAD" }).stdout)
        local index_before = repo.read_bytes(".git/index")
        local keep_before = repo.read_bytes("keep.txt")

        local result = compare(ctx, { cwd = repo.dir, content_source = "worktree" })
        ctx.truthy(result.ok, "worktree comparison: " .. vim.inspect(result.error))
        local files = by_display(result)

        ctx.eq(result.value.comparison.content_source, "worktree")
        ctx.eq(result.value.comparison.base_ref, "HEAD")
        ctx.eq(result.value.comparison.policy, "direct")
        ctx.eq(result.value.comparison.base_oid, head)
        ctx.eq(result.value.comparison.head_oid, head)
        ctx.truthy(result.value.summary.files >= 15, "summary file count")
        ctx.truthy(result.value.summary.unsupported >= 3, "summary unsupported count")

        local keep = files["keep.txt"]
        ctx.truthy(keep, "keep.txt entry")
        ctx.eq(keep.status, "modified")
        ctx.eq(keep.kind, "text")
        ctx.truthy(#keep.hunks > 0, "keep.txt hunks")
        ctx.truthy(has_text(keep, "TWO") and has_text(keep, "four"), "keep.txt rows")
        ctx.match(keep.new_version, "^sha256:")
        ctx.match(keep.old_version, "^git:")

        local deleted = files["del.txt"]
        ctx.truthy(deleted, "deleted entry")
        ctx.eq(deleted.status, "deleted")
        ctx.eq(deleted.path_old, "del.txt")
        ctx.eq(deleted.path_new, nil)
        ctx.eq(deleted.new_version, nil)
        ctx.truthy(has_text(deleted, "delete me"), "deleted row text")

        local renamed = files["rename-new.txt"]
        ctx.truthy(renamed, "renamed entry")
        ctx.eq(renamed.status, "renamed")
        ctx.eq(renamed.path_old, "rename-old.txt")
        ctx.eq(renamed.path_new, "rename-new.txt")

        local mode = files["mode.sh"]
        ctx.truthy(mode, "mode entry")
        ctx.eq(mode.status, "modified")
        ctx.eq(mode.mode_only, true)
        ctx.eq(mode.old_mode, "100644")
        ctx.eq(mode.new_mode, "100755")
        ctx.eq(#mode.hunks, 0)

        local binary = files["bin.dat"]
        ctx.truthy(binary, "binary entry")
        ctx.eq(binary.kind, "binary")
        ctx.eq(binary.unsupported, "binary")
        ctx.eq(#binary.hunks, 0)

        local index_result = compare(ctx, { cwd = repo.dir, content_source = "index" })
        ctx.truthy(index_result.ok, "index comparison with submodule")
        local submodule = by_display(index_result)["submod"]
        ctx.truthy(submodule, "submodule entry")
        ctx.eq(submodule.kind, "submodule")
        ctx.eq(submodule.unsupported, "submodule")
        ctx.eq(#submodule.hunks, 0)

        local tracked_link = files["link.txt"]
        ctx.truthy(tracked_link, "tracked symlink entry")
        ctx.eq(tracked_link.kind, "symlink")
        ctx.eq(tracked_link.unsupported, "unsafe_symlink")
        ctx.eq(tracked_link.new_mode, "120000")

        for _, path in ipairs({ "space name.txt", "üñï.txt", "tracked\nnewline.txt" }) do
          local entry = files[path]
          ctx.truthy(entry, "special tracked path: " .. path)
          ctx.eq(entry.status, "modified")
          ctx.truthy(#entry.hunks > 0, "special tracked path hunks: " .. path)
        end

        local untracked = files["untracked.txt"]
        ctx.truthy(untracked, "untracked entry")
        ctx.eq(untracked.status, "untracked")
        ctx.eq(untracked.path_old, nil)
        ctx.eq(untracked.new_mode, "100644")
        ctx.truthy(has_text(untracked, "untracked"), "untracked row text")

        local untracked_binary = files["untracked.bin"]
        ctx.truthy(untracked_binary, "untracked binary entry")
        ctx.eq(untracked_binary.kind, "binary")
        ctx.eq(untracked_binary.unsupported, "binary")

        local safe_link = files["untracked-link"]
        ctx.truthy(safe_link, "safe untracked symlink entry")
        ctx.eq(safe_link.kind, "symlink")
        ctx.eq(safe_link.unsupported, nil)
        ctx.truthy(has_text(safe_link, "keep.txt"), "safe symlink target row")

        local unsafe_link = files["unsafe-link"]
        ctx.truthy(unsafe_link, "unsafe untracked symlink entry")
        ctx.eq(unsafe_link.kind, "symlink")
        ctx.eq(unsafe_link.unsupported, "unsafe_symlink")

        for _, path in ipairs({ "untracked space.txt", "üñï-untracked.txt", "untracked\nnewline.txt" }) do
          local entry = files[path]
          ctx.truthy(entry, "special untracked path: " .. path)
          ctx.eq(entry.status, "untracked")
          ctx.truthy(#entry.hunks > 0, "special untracked path hunks: " .. path)
        end

        local nested = repo.path("deep/sub")
        vim.fn.mkdir(nested, "p")
        local from_subdirectory = compare(ctx, { cwd = nested, content_source = "worktree" })
        ctx.truthy(from_subdirectory.ok, "comparison from subdirectory")
        ctx.eq(from_subdirectory.value.repository.root, result.value.repository.root)
        ctx.truthy(
          by_display(from_subdirectory)["untracked.txt"],
          "subdirectory comparison includes repository-root untracked file"
        )

        local status_after = repo.git({ "status", "--porcelain=v2", "-z" }).stdout
        local index_after = repo.read_bytes(".git/index")
        ctx.eq(repo.head(), head_before, "HEAD unchanged")
        ctx.eq(vim.trim(repo.git({ "symbolic-ref", "--short", "HEAD" }).stdout), branch_before, "branch unchanged")
        ctx.eq(status_after, status_before, "repository status unchanged")
        ctx.eq(index_after, index_before, "index bytes unchanged")
        ctx.eq(repo.read_bytes("keep.txt"), keep_before, "worktree bytes unchanged")
        ctx.eq(repo.exists(".git/review"), false, "no review store created")
      end)
    end,
  },

  {
    name = "index and worktree comparisons keep their content source when the base changes",
    tags = { "EFW-002", "M0" },
    run = function(ctx)
      with_cleanup(function(defer)
        local repo = repo_fixture.init("efw002-sources")
        defer(repo.cleanup)

        repo.write("f.txt", { "base" })
        repo.write("g.txt", { "base" })
        repo.git({ "add", "--", "." })
        repo.git({ "commit", "-q", "-m", "base" })
        local base_oid = repo.head()
        repo.git({ "tag", "base-tag" })

        repo.write("f.txt", { "index" })
        repo.git({ "add", "--", "f.txt" })
        repo.write("f.txt", { "worktree" })
        repo.write("g.txt", { "unstaged" })

        local index_head = compare(ctx, { cwd = repo.dir, content_source = "index" })
        ctx.truthy(index_head.ok, "index HEAD comparison")
        local index_files = by_display(index_head)
        ctx.eq(index_head.value.comparison.content_source, "index")
        ctx.eq(index_head.value.comparison.policy, "direct")
        ctx.eq(index_head.value.comparison.base_oid, base_oid)
        ctx.truthy(index_files["f.txt"], "index f entry")
        ctx.truthy(has_text(index_files["f.txt"], "index"), "staged content")
        ctx.falsy(has_text(index_files["f.txt"], "worktree"), "unstaged content excluded from index")
        ctx.falsy(index_files["g.txt"], "unstaged file excluded from index")

        local worktree_head = compare(ctx, { cwd = repo.dir, content_source = "worktree" })
        ctx.truthy(worktree_head.ok, "worktree HEAD comparison")
        local worktree_files = by_display(worktree_head)
        ctx.eq(worktree_head.value.comparison.content_source, "worktree")
        ctx.truthy(has_text(worktree_files["f.txt"], "worktree"), "worktree content")
        ctx.truthy(worktree_files["g.txt"], "unstaged file in worktree")

        repo.git({ "add", "-A" })
        repo.git({ "commit", "-q", "-m", "second" })
        local second_oid = repo.head()
        repo.write("f.txt", { "after-commit" })

        local index_base = compare(ctx, {
          cwd = repo.dir,
          content_source = "index",
          base = "base-tag",
        })
        ctx.truthy(index_base.ok, "index base comparison")
        local index_base_files = by_display(index_base)
        ctx.eq(index_base.value.comparison.content_source, "index")
        ctx.eq(index_base.value.comparison.policy, "merge-base")
        ctx.eq(index_base.value.comparison.base_oid, base_oid)
        ctx.eq(index_base.value.comparison.head_oid, second_oid)
        ctx.truthy(has_text(index_base_files["f.txt"], "worktree"), "index base keeps staged content")
        ctx.falsy(has_text(index_base_files["f.txt"], "after-commit"), "index base excludes unstaged content")
        ctx.truthy(index_base_files["g.txt"], "index base includes committed change")

        local worktree_base = compare(ctx, {
          cwd = repo.dir,
          content_source = "worktree",
          base = "base-tag",
        })
        ctx.truthy(worktree_base.ok, "worktree base comparison")
        local worktree_base_files = by_display(worktree_base)
        ctx.eq(worktree_base.value.comparison.content_source, "worktree")
        ctx.eq(worktree_base.value.comparison.policy, "merge-base")
        ctx.eq(worktree_base.value.comparison.base_oid, base_oid)
        ctx.truthy(has_text(worktree_base_files["f.txt"], "after-commit"), "worktree base includes unstaged content")
        ctx.truthy(worktree_base_files["g.txt"], "worktree base includes committed change")

        local direct_base = compare(ctx, {
          cwd = repo.dir,
          content_source = "worktree",
          base = "base-tag",
          policy = "direct",
        })
        ctx.truthy(direct_base.ok, "direct policy override")
        ctx.eq(direct_base.value.comparison.policy, "direct")
        ctx.eq(direct_base.value.comparison.base_oid, base_oid)
      end)
    end,
  },

  {
    name = "commit comparisons resolve explicit and default bases and use the empty tree for root commits",
    tags = { "EFW-002", "M0" },
    run = function(ctx)
      with_cleanup(function(defer)
        local repo = repo_fixture.init("efw002-commit")
        defer(repo.cleanup)

        repo.write("a.txt", { "A1" })
        repo.write("del.txt", { "delete" })
        repo.write("old.txt", { "old" })
        repo.git({ "add", "--", "." })
        repo.git({ "commit", "-q", "-m", "A" })
        local base_oid = repo.head()

        repo.write("a.txt", { "A2" })
        vim.uv.fs_unlink(repo.path("del.txt"))
        repo.git({ "mv", "old.txt", "new.txt" })
        repo.git({ "add", "-A" })
        repo.git({ "commit", "-q", "-m", "B" })
        local head_oid = repo.head()

        local explicit = compare(ctx, {
          cwd = repo.dir,
          content_source = "commit",
          head = head_oid,
          base = base_oid,
        })
        ctx.truthy(explicit.ok, "explicit commit base")
        local files = by_display(explicit)
        ctx.eq(explicit.value.comparison.content_source, "commit")
        ctx.eq(explicit.value.comparison.base_oid, base_oid)
        ctx.eq(explicit.value.comparison.head_oid, head_oid)
        ctx.eq(explicit.value.comparison.policy, "direct")
        ctx.eq(files["a.txt"].status, "modified")
        ctx.eq(files["del.txt"].status, "deleted")
        ctx.eq(files["new.txt"].status, "renamed")
        ctx.eq(files["new.txt"].path_old, "old.txt")

        local default_base = compare(ctx, {
          cwd = repo.dir,
          content_source = "commit",
          head = head_oid,
        })
        ctx.truthy(default_base.ok, "default commit base")
        ctx.eq(default_base.value.comparison.base_oid, base_oid)

        repo.git({ "checkout", "-q", "-b", "feature", base_oid })
        repo.write("feature.txt", { "feature" })
        repo.git({ "add", "-A" })
        repo.git({ "commit", "-q", "-m", "feature" })
        local feature_oid = repo.head()

        local merge_base = compare(ctx, {
          cwd = repo.dir,
          content_source = "commit",
          head = feature_oid,
          base = head_oid,
          policy = "merge-base",
        })
        ctx.truthy(merge_base.ok, "commit merge-base comparison")
        ctx.eq(merge_base.value.comparison.base_oid, base_oid)
        ctx.eq(merge_base.value.comparison.policy, "merge-base")
        ctx.eq(by_display(merge_base)["feature.txt"].status, "added")

        local worktree_merge = compare(ctx, {
          cwd = repo.dir,
          content_source = "worktree",
          base = head_oid,
        })
        ctx.truthy(worktree_merge.ok, "worktree merge-base comparison")
        ctx.eq(worktree_merge.value.comparison.base_oid, base_oid)
        ctx.eq(worktree_merge.value.comparison.policy, "merge-base")

        local root_repo = repo_fixture.init("efw002-root")
        defer(root_repo.cleanup)
        local root_oid = root_repo.head()
        local root = compare(ctx, {
          cwd = root_repo.dir,
          content_source = "commit",
          head = root_oid,
        })
        ctx.truthy(root.ok, "root commit comparison")
        ctx.eq(root.value.comparison.base_oid, EMPTY_SHA1)
        ctx.eq(by_display(root)["README.md"].status, "added")
      end)
    end,
  },

  {
    name = "merge conflicts are retained as metadata-only entries",
    tags = { "EFW-002", "M0" },
    run = function(ctx)
      with_cleanup(function(defer)
        local repo = repo_fixture.init("efw002-conflict")
        defer(repo.cleanup)

        repo.write("f.txt", { "base" })
        repo.git({ "add", "--", "f.txt" })
        repo.git({ "commit", "-q", "-m", "base" })
        repo.git({ "checkout", "-q", "-b", "side" })
        repo.write("f.txt", { "side" })
        repo.git({ "commit", "-q", "-am", "side" })
        repo.git({ "checkout", "-q", "main" })
        repo.write("f.txt", { "main" })
        repo.git({ "commit", "-q", "-am", "main" })
        pcall(repo.git, { "merge", "side" })

        local result = compare(ctx, { cwd = repo.dir, content_source = "worktree" })
        ctx.truthy(result.ok, "conflicted worktree comparison")
        local conflict = by_display(result)["f.txt"]
        ctx.truthy(conflict, "conflicted file entry")
        ctx.eq(conflict.status, "conflicted")
        ctx.eq(conflict.unsupported, "conflict")
        ctx.eq(#conflict.hunks, 0)
      end)
    end,
  },

  {
    name = "unborn repositories compare against the empty tree without a HEAD commit",
    tags = { "EFW-002", "M0" },
    run = function(ctx)
      with_cleanup(function(defer)
        local dir = ctx.temp_dir("efw002-unborn-compare")
        defer(function()
          ctx.rmrf(dir)
        end)

        local init = H.run_system({ "git", "init", "-q", "-b", "main" }, { cwd = dir })
        ctx.eq(init.code, 0)
        vim.fn.writefile({ "staged" }, dir .. "/staged.txt")
        vim.fn.writefile({ "untracked" }, dir .. "/untracked.txt")
        local added = H.run_system({ "git", "add", "--", "staged.txt" }, { cwd = dir })
        ctx.eq(added.code, 0, "stage file in unborn repository")

        local repo = discover(ctx, dir)
        ctx.truthy(repo.ok, "unborn discovery")
        ctx.eq(repo.value.context.unborn, true)
        ctx.eq(repo.value.context.head_oid, nil)
        ctx.eq(repo.value.context.branch, "main")

        local worktree = compare(ctx, { cwd = dir, content_source = "worktree" })
        ctx.truthy(worktree.ok, "unborn worktree comparison")
        local worktree_files = by_display(worktree)
        ctx.eq(worktree.value.comparison.base_oid, EMPTY_SHA1)
        ctx.eq(worktree.value.comparison.head_oid, nil)
        ctx.eq(worktree.value.comparison.policy, "direct")
        ctx.eq(worktree_files["staged.txt"].status, "added")
        ctx.eq(worktree_files["untracked.txt"].status, "untracked")

        local index = compare(ctx, { cwd = dir, content_source = "index" })
        ctx.truthy(index.ok, "unborn index comparison")
        local index_files = by_display(index)
        ctx.eq(index.value.comparison.base_oid, EMPTY_SHA1)
        ctx.eq(index_files["staged.txt"].status, "added")
        ctx.falsy(index_files["untracked.txt"], "untracked excluded from index comparison")
      end)
    end,
  },

  {
    name = "offline comparisons never run external diff/textconv and report missing objects",
    tags = { "EFW-002", "M0" },
    run = function(ctx)
      with_cleanup(function(defer)
        local repo = repo_fixture.init("efw002-offline")
        defer(repo.cleanup)
        local trap_dir = ctx.temp_dir("efw002-traps")
        defer(function()
          ctx.rmrf(trap_dir)
        end)

        local external_marker = trap_dir .. "/external-ran"
        local external_script = trap_dir .. "/external.sh"
        vim.fn.writefile({
          "#!/bin/sh",
          ("echo ext >> %s"):format(external_marker),
        }, external_script)
        vim.uv.fs_chmod(external_script, 493)
        repo.git({ "config", "diff.external", external_script })
        repo.write("README.md", { "external trap change" })

        local external_result = compare(ctx, { cwd = repo.dir, content_source = "worktree" })
        ctx.truthy(external_result.ok, "comparison with external diff configured")
        ctx.eq(vim.uv.fs_stat(external_marker), nil, "external diff did not run")

        local textconv_marker = trap_dir .. "/textconv-ran"
        local textconv_script = trap_dir .. "/textconv.sh"
        vim.fn.writefile({
          "#!/bin/sh",
          ("echo tc >> %s"):format(textconv_marker),
          'cat "$1"',
        }, textconv_script)
        vim.uv.fs_chmod(textconv_script, 493)
        repo.git({ "config", "diff.trap.textconv", textconv_script })
        repo.write(".gitattributes", { "*.md diff=trap" })

        local textconv_result = compare(ctx, { cwd = repo.dir, content_source = "worktree" })
        ctx.truthy(textconv_result.ok, "comparison with textconv configured")
        ctx.eq(vim.uv.fs_stat(textconv_marker), nil, "textconv did not run")

        local missing_repo = repo_fixture.init("efw002-missing")
        defer(missing_repo.cleanup)
        local missing_oid = vim.trim(missing_repo.git({ "rev-parse", "HEAD:README.md" }).stdout)
        missing_repo.write("README.md", { "changed" })
        local object_path = missing_repo.path(
          ".git/objects/" .. missing_oid:sub(1, 2) .. "/" .. missing_oid:sub(3)
        )
        ctx.truthy(vim.uv.fs_stat(object_path), "loose object before removal")
        vim.uv.fs_unlink(object_path)

        local missing = compare(ctx, { cwd = missing_repo.dir, content_source = "worktree" })
        ctx.falsy(missing.ok, "missing object comparison")
        ctx.eq(missing.error.code, "missing_object")
        ctx.eq(vim.uv.fs_stat(object_path), nil, "missing object was not fetched")
        ctx.eq(missing_repo.exists(".git/review"), false, "no review store created")
      end)
    end,
  },

  {
    name = "git invocations and comparisons are cancellable with exactly-once completion",
    tags = { "EFW-002", "M0" },
    run = function(ctx)
      with_cleanup(function(defer)
        local repo = repo_fixture.init("efw002-cancel")
        defer(repo.cleanup)
        local temp = ctx.temp_dir("efw002-cancel-temp")
        defer(function()
          ctx.rmrf(temp)
        end)

        local recorder = process_fixture.record({ defer = true })
        defer(recorder.restore)

        local exec_results = {}
        local exec_handle = git.exec({ args = { "status" }, cwd = temp }, function(result)
          exec_results[#exec_results + 1] = result
        end)
        ctx.eq(#recorder.pending, 1, "deferred git process")
        ctx.truthy(exec_handle.cancel(), "first exec cancel")
        ctx.falsy(exec_handle.cancel(), "second exec cancel")
        ctx.eq(#exec_results, 1, "exec completion count")
        ctx.eq(exec_results[1].error.code, "cancelled")
        ctx.eq(recorder.pending[1].killed, true, "exec process killed")
        ctx.eq(recorder.pending[1].signal, 15, "exec kill signal")

        recorder.pending[1].on_exit({ code = 0, signal = 0, stdout = "", stderr = "" })
        ctx.eq(#exec_results, 1, "late exec completion ignored")

        recorder.restore()

        local compare_recorder = process_fixture.record({ defer = true })
        defer(compare_recorder.restore)
        local compare_results = {}
        local compare_handle = git.compare({ cwd = repo.dir, content_source = "worktree" }, function(result)
          compare_results[#compare_results + 1] = result
        end)
        ctx.eq(#compare_recorder.pending, 1, "deferred comparison process")
        ctx.truthy(compare_handle.cancel(), "comparison cancel")
        ctx.eq(#compare_results, 1, "comparison completion count")
        ctx.eq(compare_results[1].error.code, "cancelled")
        ctx.eq(compare_recorder.pending[1].killed, true, "comparison process killed")
      end)
    end,
  },

  {
    name = "diff parsers preserve NUL-delimited paths and hunk coordinates",
    tags = { "EFW-002", "M0" },
    run = function(ctx)
      local old_oid = string.rep("a", 40)
      local new_oid = string.rep("b", 40)
      local raw = table.concat({
        ":100644 100755 " .. old_oid .. " " .. new_oid .. " M",
        "space name.txt",
        ":100644 100644 " .. old_oid .. " " .. new_oid .. " R100",
        "old.txt",
        "new\nname.txt",
        "",
      }, "\0")

      local parsed = diff.parse_raw(raw)
      ctx.truthy(parsed.ok, "raw parse")
      ctx.eq(#parsed.value, 2)
      ctx.eq(parsed.value[1].path_old, "space name.txt")
      ctx.eq(parsed.value[1].path_new, "space name.txt")
      ctx.eq(parsed.value[1].status_code, "M")
      ctx.eq(parsed.value[2].path_old, "old.txt")
      ctx.eq(parsed.value[2].path_new, "new\nname.txt")
      ctx.eq(parsed.value[2].status_code, "R")

      local copy_raw = table.concat({
        ":100644 100644 " .. old_oid .. " " .. new_oid .. " C75",
        "source.txt",
        "copy.txt",
        "",
      }, "\0")
      local copy = diff.parse_raw(copy_raw)
      ctx.truthy(copy.ok, "copy parse")
      ctx.eq(copy.value[1].status_code, "C")
      ctx.eq(copy.value[1].path_old, "source.txt")
      ctx.eq(copy.value[1].path_new, "copy.txt")

      ctx.eq(diff.split_nul("a\0b\0"), { "a", "b" })
      ctx.eq(diff.split_nul(""), {})

      local patch = table.concat({
        "diff --git a/f.txt b/f.txt",
        "index 1111111..2222222 100644",
        "--- a/f.txt",
        "+++ b/f.txt",
        "@@ -1,2 +1,3 @@ function load",
        " context",
        "-old",
        "+new",
        "+extra",
        "\\ No newline at end of file",
        "",
      }, "\n")

      local parsed_patch = diff.parse_patch(patch)
      ctx.truthy(parsed_patch.ok, "patch parse")
      ctx.eq(#parsed_patch.value, 1)
      local hunk = parsed_patch.value[1].hunks[1]
      ctx.truthy(hunk, "hunk")
      ctx.eq(hunk.old_start, 1)
      ctx.eq(hunk.old_count, 2)
      ctx.eq(hunk.new_start, 1)
      ctx.eq(hunk.new_count, 3)
      ctx.eq(hunk.heading, "function load")
      ctx.eq(#hunk.rows, 4)
      ctx.eq(hunk.rows[1].kind, "context")
      ctx.eq(hunk.rows[1].old_line, 1)
      ctx.eq(hunk.rows[1].new_line, 1)
      ctx.eq(hunk.rows[2].kind, "deletion")
      ctx.eq(hunk.rows[2].old_line, 2)
      ctx.eq(hunk.rows[2].new_line, nil)
      ctx.eq(hunk.rows[3].kind, "addition")
      ctx.eq(hunk.rows[3].new_line, 2)
      ctx.eq(hunk.rows[4].kind, "addition")
      ctx.eq(hunk.rows[4].new_line, 3)

      local mismatch = diff.build_comparison({
        raw = raw,
        patch = patch,
        unmerged = "",
        untracked = "",
        content_source = "commit",
        root = "/tmp",
        repository = {},
        base_ref = nil,
        base_oid = old_oid,
        head_oid = new_oid,
        policy = "direct",
      })
      ctx.falsy(mismatch.ok, "raw/patch count mismatch")
      ctx.eq(mismatch.error.code, "git_parse_failed")
    end,
  },
}
