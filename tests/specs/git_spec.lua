local git = require("review.git")

local function diff(t, opts)
  local res, err = t.await(function(done)
    git.diff(opts, function(value, failure)
      done(value, failure)
    end)
  end, 5000)
  return res, err
end

local function by_path(files)
  local map = {}
  for _, file in ipairs(files) do
    map[file.path] = file
  end
  return map
end

local function run_git(cwd, args)
  local result = vim.system(vim.list_extend({ "git", "-C", cwd }, args), { text = true }):wait()
  if result.code ~= 0 then
    error(result.stderr or ("git failed: " .. table.concat(args, " ")))
  end
  return result.stdout or ""
end

return {
  {
    name = "discover normal, nested, detached, and unborn repositories",
    run = function(t)
      local repo = t.make_git_repo({ ["src/a.lua"] = "one\ntwo\n" })
      local real = vim.uv.fs_realpath(repo.dir)
      local info, err = git.discover_sync(repo.dir)
      t.falsy(err)
      t.eq(info.root, real)
      t.eq(info.branch, "main")
      t.eq(info.detached, false)
      t.eq(info.unborn, false)
      t.match(info.head_oid, "^[0-9a-f]+$")
      t.eq(#info.checkout_id, 16)
      t.eq(info.common_dir, real .. "/.git")

      local nested = git.discover_sync(repo.dir .. "/src")
      t.eq(nested.root, real)
      t.eq(nested.checkout_id, info.checkout_id)

      local async_info = t.await(function(done)
        git.discover(repo.dir, function(value, failure)
          done({ info = value, err = failure })
        end)
      end, 5000)
      t.falsy(async_info.err)
      t.eq(async_info.info.root, real)

      repo.git({ "checkout", "-q", "--detach", "HEAD" })
      local detached = git.discover_sync(repo.dir)
      t.eq(detached.detached, true)
      t.eq(detached.branch, nil)
      t.truthy(detached.head_oid)

      local unborn_dir = t.temp_dir("unborn")
      run_git(unborn_dir, { "init", "-q", "-b", "main" })
      local unborn = git.discover_sync(unborn_dir)
      t.eq(unborn.unborn, true)
      t.eq(unborn.branch, "main")
      t.eq(unborn.detached, false)
      t.eq(unborn.head_oid, nil)
      t.eq(unborn.root, vim.uv.fs_realpath(unborn_dir))
    end,
  },
  {
    name = "worktree diff covers modifications, deletes, renames, binaries, and untracked files",
    run = function(t)
      local repo = t.make_git_repo({
        ["a.txt"] = "a\nb\nc\n",
        ["old.txt"] = "x\ny\n",
        ["del.txt"] = "to be deleted\n",
        ["bin.dat"] = "\0\1\2",
      })
      repo.write("a.txt", "a\nB\nc\n")
      repo.git({ "rm", "-q", "del.txt" })
      repo.git({ "mv", "old.txt", "new.txt" })
      repo.write("untracked.txt", "new\nfile\n")
      repo.write("bin.dat", "\0\3\4")

      local result, err = diff(t, { root = repo.dir, content_source = "worktree" })
      t.falsy(err)
      t.match(result.base_oid, "^[0-9a-f]+$")
      t.eq(result.head_oid, nil)
      local files = by_path(result.files)
      t.eq(files["a.txt"].status, "modified")
      t.eq(files["a.txt"].path_old, "a.txt")
      t.eq(files["a.txt"].path_new, "a.txt")
      t.eq(#files["a.txt"].hunks, 1)
      t.eq(files["a.txt"].hunks[1].old_start, 1)
      t.eq(files["a.txt"].hunks[1].rows[2].kind, "deletion")
      t.eq(files["a.txt"].hunks[1].rows[2].text, "b")
      t.eq(files["a.txt"].hunks[1].rows[3].kind, "addition")
      t.eq(files["a.txt"].hunks[1].rows[3].text, "B")
      t.eq(files["del.txt"].status, "deleted")
      t.eq(files["del.txt"].path_old, "del.txt")
      t.eq(files["del.txt"].path_new, nil)
      t.eq(files["new.txt"].status, "renamed")
      t.eq(files["new.txt"].path_old, "old.txt")
      t.eq(files["new.txt"].path_new, "new.txt")
      t.eq(files["bin.dat"].status, "binary")
      t.eq(files["bin.dat"].binary, true)
      t.eq(files["untracked.txt"].status, "untracked")
      t.eq(files["untracked.txt"].hunks[1].rows[1].text, "new")
      t.eq(files["untracked.txt"].hunks[1].rows[1].new_line, 1)
      t.eq(files["untracked.txt"].hunks[1].rows[2].new_line, 2)
    end,
  },
  {
    name = "index diff only includes staged changes and unborn repos use the empty tree",
    run = function(t)
      local repo = t.make_git_repo({ ["staged.txt"] = "one\ntwo\n" })
      repo.write("staged.txt", "one\nTWO\n")
      repo.git({ "add", "staged.txt" })
      repo.write("unstaged.txt", "ignored in index\n")
      local indexed, idx_err = diff(t, { root = repo.dir, content_source = "index" })
      t.falsy(idx_err)
      local files = by_path(indexed.files)
      t.truthy(files["staged.txt"])
      t.falsy(files["unstaged.txt"])

      local unborn_dir = t.temp_dir("unborn-diff")
      run_git(unborn_dir, { "init", "-q", "-b", "main" })
      t.write_file(unborn_dir .. "/first.txt", "hello\n")
      local unborn_diff, unborn_err = diff(t, { root = unborn_dir, content_source = "worktree" })
      t.falsy(unborn_err)
      t.eq(unborn_diff.base_oid, git.EMPTY_TREE)
      local first = by_path(unborn_diff.files)["first.txt"]
      t.truthy(first)
      t.eq(first.status, "untracked")
      t.eq(first.hunks[1].rows[1].text, "hello")
    end,
  },
  {
    name = "commit comparison supports direct and merge-base policies",
    run = function(t)
      local repo = t.make_git_repo({ ["f.txt"] = "base\n" })
      local initial = repo.git({ "rev-parse", "HEAD" }).stdout:gsub("%s", "")
      repo.git({ "checkout", "-q", "-b", "feature" })
      repo.write("f.txt", "feature\n")
      repo.git({ "commit", "-qam", "feature" })
      repo.git({ "checkout", "-q", "main" })
      repo.write("f.txt", "main-change\n")
      repo.git({ "commit", "-qam", "main" })
      local main_head = repo.git({ "rev-parse", "HEAD" }).stdout:gsub("%s", "")

      local direct, direct_err = diff(t, {
        root = repo.dir, content_source = "commit", base_ref = "main", head_ref = "feature", policy = "direct",
      })
      t.falsy(direct_err)
      t.eq(direct.base_oid, main_head)
      t.match(direct.head_oid, "^[0-9a-f]+$")
      local direct_rows = by_path(direct.files)["f.txt"].hunks[1].rows
      t.truthy(vim.tbl_contains(vim.tbl_map(function(r) return r.text end, direct_rows), "main-change"))
      t.truthy(vim.tbl_contains(vim.tbl_map(function(r) return r.text end, direct_rows), "feature"))

      local merged, merged_err = diff(t, {
        root = repo.dir, content_source = "pr", base_ref = "main", head_ref = "feature", policy = "merge-base",
      })
      t.falsy(merged_err)
      t.eq(merged.base_oid, initial)
      local merged_rows = by_path(merged.files)["f.txt"].hunks[1].rows
      t.truthy(vim.tbl_contains(vim.tbl_map(function(r) return r.text end, merged_rows), "base"))
    end,
  },
  {
    name = "remote URL parsing, read-only fetch, and show_file",
    run = function(t)
      local repo = t.make_git_repo({ ["hello.txt"] = "hello\n" })
      repo.git({ "remote", "add", "origin", "https://github.com/Owner/Repo.git" })
      repo.git({ "remote", "add", "upstream", "git@github.com:Org/Other.git" })
      repo.git({ "remote", "add", "ssh", "ssh://git@gitlab.com:2222/team/proj.git" })
      local remotes = t.await(function(done)
        git.remotes(repo.dir, function(value, err)
          done({ value = value, err = err })
        end)
      end, 5000)
      t.falsy(remotes.err)
      t.eq(remotes.value.origin.hostname, "github.com")
      t.eq(remotes.value.origin.owner, "Owner")
      t.eq(remotes.value.origin.repo, "Repo")
      t.eq(remotes.value.upstream.hostname, "github.com")
      t.eq(remotes.value.upstream.owner, "Org")
      t.eq(remotes.value.upstream.repo, "Other")
      t.eq(remotes.value.ssh.hostname, "gitlab.com")
      t.eq(remotes.value.ssh.owner, "team")
      t.eq(remotes.value.ssh.repo, "proj")

      local target = t.make_git_repo({ ["target.txt"] = "target\n" })
      local sha = repo.head_oid or repo.git({ "rev-parse", "HEAD" }).stdout:gsub("%s", "")
      local fetched = t.await(function(done)
        git.fetch_ref(target.dir, repo.dir, sha, "refs/efiew/pr/1/head", function(value, err)
          done({ value = value, err = err })
        end)
      end, 10000)
      t.falsy(fetched.err)
      t.eq(vim.trim(run_git(target.dir, { "rev-parse", "refs/efiew/pr/1/head" })), sha)

      local bytes, show_err = git.show_file(target.dir, sha, "hello.txt")
      t.falsy(show_err)
      t.eq(bytes, "hello\n")
      local missing, missing_err = git.show_file(target.dir, sha, "nope.txt")
      t.falsy(missing)
      t.truthy(missing_err)
    end,
  },
}
