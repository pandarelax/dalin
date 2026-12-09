# efiew.nvim implementation contracts

Status: bootstrap contracts established by EFW-001. This document records the
shared shapes documented in the [executor guide](design/efiew-implementation/README.md#executor-guide).
The product specification remains authoritative: [design/efiew.md](design/efiew.md).

The machine-checked helpers for these contracts live in
[`lua/review/contracts.lua`](../lua/review/contracts.lua); configuration
validation lives in [`lua/review/config.lua`](../lua/review/config.lua).

## 1. Result and error

Synchronous operations return one of:

```lua
{ ok = true, value = <any> }
{ ok = false, error = { code = "stable_code", message = "actionable text", details = <any|nil> } }
```

Rules:

- `code` and `message` are mandatory non-empty strings.
- `details` is optional, machine-readable context (field, action, path, IDs).
- Never return an empty success for unavailable functionality.
- Errors retain the last valid state; mutation failures never publish partial
  edits.
- Use `contracts.ok(value)`, `contracts.err(code, message, details)`, and
  `contracts.is_result(value)`.

Stable codes established here:

| Code | Meaning |
| --- | --- |
| `invalid_request` | Mutation request shape or expected-version field is invalid. |
| `invalid_config` | Setup/configuration value is invalid. |
| `invalid_range` | Domain range is not one-based inclusive whole lines. |
| `invalid_source` | Source/comparison descriptor is incomplete or inconsistent. |
| `invalid_event` | Event name/payload violates the event contract. |
| `invalid_actor` | Actor name/kind is missing or unsupported. |
| `missing_action` | `:Review` was invoked without an action. |
| `unknown_action` | `:Review` action is not part of the command surface. |
| `not_implemented` | Action is known but its owning ticket has not landed. |
| `conflict` | Optimistic concurrency or publication conflict. |
| `anchor_ambiguous` | Anchor resolution found multiple plausible matches. |
| `source_modified` | Content changed after it was inspected. |
| `provider_ineligible` | Feedback cannot be published inline for this provider. |
| `unsupported_schema` | Persisted schema is newer than the reader supports. |
| `not_a_worktree` | Repository discovery was requested outside a Git worktree. |
| `missing_object` | Git object is unavailable offline; no fetch was attempted. |
| `git_failed` | Git exited unsuccessfully for another reason. |
| `git_timeout` | A bounded Git invocation timed out. |
| `git_parse_failed` | Machine-readable Git output did not match the expected shape. |
| `cancelled` | The caller cancelled the asynchronous operation. |

## 2. Completion callbacks and cancellation

Operations involving processes or bounded lock waits:

- accept an exactly-once completion callback;
- return a cancellation handle;
- never block rendering code on a subprocess.

`contracts.once(fn)` wraps a completion callback and raises if it is invoked a
second time. `contracts.cancel_handle()` returns:

```lua
handle.cancel()          -- idempotent; true on the first call, false afterwards
handle.is_cancelled()
handle.on_cancel(fn)     -- fires now if already cancelled, otherwise on cancel
```

Tests must await asynchronous work with a bounded timeout (the harness
`ctx.await(start, timeout_ms)` helper). A missing callback, duplicate callback,
or timeout is a test failure and makes the runner exit nonzero.

## 3. Mutation request

Mutation requests carry:

```lua
{
  session = "s_<id>",              -- required
  actor = { name = "reviewer", kind = "human" }, -- required; kind is human|agent
  request_id = "<opaque>",         -- required; retry deduplication
  expected_generation = 12,        -- optional non-negative integer
  expected_file_hash = "sha256:…", -- optional non-empty string
}
```

`contracts.request(spec)` validates the base shape and returns a normalized
copy. Retry IDs and expected-version semantics are checked inside the shared
transaction service, not by callers reimplementing them.

Attribution is provenance, not authentication. Imported or agent-authored
content remains attributed to its author.

## 4. Source and comparison descriptors

Repository/source/comparison descriptors keep these concerns separate:

```lua
{
  kind = "local" | "commit" | "pr",
  content_source = "worktree" | "index" | "commit" | "pr",
  checkout_id = "<per-worktree identity>", -- local sources
  oid = "<commit OID>",                    -- commit sources; PR head when pinned
  provider = { hostname, owner, repo, number }, -- PR sources
  path = "src/parser.lua",                 -- optional per-file descriptor
  comparison = {
    base_ref = "main",
    base_oid = "<OID>",
    head_oid = "<OID>",
    policy = "direct" | "merge-base",
  },
}
```

`contracts.source(spec)` validates kind-specific fields and comparison policy.
Descriptors never encode a mutable branch name as the session identity.

## 5. Domain ranges

- Domain ranges are one-based, inclusive, whole-line ranges.
- Neovim coordinates are converted only at editor boundaries.
- File anchors have null line fields; they do not fabricate `1`.
- Visual selections expand to whole lines and show the expansion before
  saving.
- `contracts.range(start_line, end_line)` validates a line/range anchor.

## 6. Normalized entries and actions

Later tickets expose normalized entries containing:

- stable identity (session/thread/comment IDs);
- version-aware location (revision, path, side, range, state, availability);
- a navigation fallback separate from canonical coordinates;
- state dimensions (resolution, anchor state, content availability, agent
  disposition, publication state);
- allowed actions with disabled reasons.

Labels and rendered rows are never identifiers. A feature module returns the
same entries to the editor UI, exports, and CLI.

## 7. Events

After a committed domain mutation, emit session-scoped `User` events:

| Event | Payload minimum |
| --- | --- |
| `ReviewSessionOpened` | `session`, `generation` |
| `ReviewSessionClosed` | `session`, `generation` |
| `ReviewRevisionChanged` | `session`, `generation`, `revision_id` |
| `ReviewThreadChanged` | `session`, `generation`, `entry_id` |

`contracts.event(name, payload)` validates the `Review<Name>` convention.
Editor events are scheduled through the lifecycle service; the headless CLI
does not create UI just to mutate a thread.

## 8. Git repository and comparison contracts

Established by EFW-002 in `lua/review/git.lua` and `lua/review/diff.lua`.

### 8.1 Repository descriptor

`git.discover({ cwd = <path> }, callback)` resolves from any directory inside a
worktree and returns:

```lua
{
  root = "/abs/worktree",
  git_dir = "/abs/worktree/.git",              -- per-checkout
  common_dir = "/abs/worktree/.git",           -- shared by linked worktrees
  cwd = "/abs/start/dir",
  checkout_id = "co_<sha256 of canonical git_dir>",
  repository_id = "repo_<sha256 of canonical common_dir>",
  is_bare = false,
  is_worktree = true,
  object_format = "sha1",                      -- or "sha256"
  context = {
    head_oid = "<oid or nil>",
    branch = "main",                           -- nil when detached
    detached = false,
    unborn = false,
  },
}
```

Linked worktrees share `repository_id`/`common_dir` while retaining distinct
`checkout_id`/`root`. Discovery outside a worktree returns `not_a_worktree`.
Calls from subdirectories resolve the repository root and never narrow the
comparison to that subdirectory.

### 8.2 Comparison request and result

`git.compare(request, callback)` accepts:

```lua
{
  cwd = "/abs/start/dir",        -- or repository = <descriptor>
  content_source = "worktree",   -- worktree | index | commit
  base = "main",                 -- requested base ref; nil means the default
  head = "<oid-or-ref>",         -- required for content_source = "commit"
  policy = "merge-base",         -- direct | merge-base; nil uses the default
}
```

Defaults preserve the content source:

| Content source | New-side content | Default base | Default policy |
| --- | --- | --- | --- |
| `worktree` | Saved tracked files plus nonignored untracked files | `HEAD` | `direct` |
| `index` | Index content, excluding later unstaged edits | `HEAD` | `direct` |
| `commit` | Immutable commit tree | First parent, or the empty tree for a root commit | `direct` |

An explicit base other than `HEAD` defaults to `merge-base` for worktree/index.
Changing the base never changes `content_source`. Endpoints are resolved once
to OIDs before the diff runs.

A successful comparison returns:

```lua
{
  repository = <descriptor>,
  comparison = {
    content_source = "worktree",
    base_ref = "HEAD" | nil,
    base_oid = "<resolved old-side OID>",
    head_oid = "<HEAD or reviewed commit OID; nil when unborn>",
    policy = "direct" | "merge-base",
  },
  files = { <file descriptors> },
  summary = { files, hunks, additions, deletions, unsupported },
}
```

The empty-tree OID is used for unborn/parentless baselines. Missing objects
return `missing_object`; no lazy fetch is attempted.

### 8.3 File, hunk, and row descriptors

Each file descriptor contains:

```lua
{
  id = "f_<short hash>",
  status = "added" | "deleted" | "modified" | "renamed" | "copied"
        | "type_changed" | "conflicted" | "untracked",
  kind = "text" | "binary" | "submodule" | "symlink" | "special",
  path_old = "src/old.lua",       -- nil for additions/untracked
  path_new = "src/new.lua",       -- nil for deletions
  display_path = "src/new.lua",
  old_mode = "100644",            -- nil when the old side has no file
  new_mode = "100755",
  old_version = "git:<oid>",      -- nil when absent
  new_version = "sha256:<hash>",  -- worktree/untracked, or "git:<oid>" for index/commit
  mode_only = false,
  unsupported = nil,              -- reason string, see below
  hunks = { <hunk descriptors> },
}
```

Support reasons are `binary`, `submodule`, `conflict`, `unsafe_symlink`,
`unreadable`, and `unsupported_type`. Unsupported entries are retained with
metadata (never silently dropped) and expose no hunks, so later tickets cannot
apply a suggestion to them.

Hunk descriptors carry `id`, `old_start`, `old_count`, `new_start`,
`new_count`, `heading`, and `rows`. Rows use the product row-map fields:
`kind` (`context|addition|deletion`), `text`, `path_old`, `path_new`,
`old_line`, `new_line`, `old_version`, `new_version`, and `hunk_id`. Row numbers
are source coordinates, not display row numbers.

### 8.4 Asynchronous Git invocation

`git.exec({ cwd, args, env?, timeout? }, callback)` runs `git` with:

- an argument array and explicit working directory;
- `GIT_OPTIONAL_LOCKS=0`, `GIT_TERMINAL_PROMPT=0`, `GIT_NO_LAZY_FETCH=1`,
  `GIT_PAGER=cat`, and `LC_ALL=C`;
- completion delivered in main-loop context with exactly-once semantics;
- a cancellable handle that returns `cancelled` once and kills the process.

Diff commands use `--no-ext-diff`, `--no-textconv`, `--find-renames`, and
`--ignore-submodules=none`. Path metadata comes from NUL-delimited raw output;
patch hunks are parsed independently. External diff/textconv drivers and
network entry points never run during offline comparisons.

## 9. Persistence and network boundaries

- Persisted original evidence and immutable revisions are never overwritten by
  a UI refresh.
- Feature modules use store/domain operations; they do not write JSON directly.
- Network transport is injectable and disabled in ordinary tests.
- Only explicit PR/import/publish/PR-create workflows may opt into provider
  calls. Offline/cached modes must prove they make none.
- `setup`, `enable`, health, listing, and read-only inspection do not create
  storage.

EFW-001 intentionally creates no storage. `require("review")` and
`review.setup()` register `:Review` only.

## 10. Editor lifecycle

`require("review").setup(opts)`:

- validates and stores configuration once, merging later calls over it;
- registers `:Review` idempotently;
- creates no namespaces, mappings, autocommands, windows, files, jobs, or
  network requests.

A call without options keeps the current configuration, so the plugin entry
point cannot overwrite user configuration that was applied first. A failed
setup raises and leaves the previous valid configuration intact.

All feature actions currently return a `not_implemented` result with
`details.action`; they do not pretend to succeed.

## 11. Headless harness

Run from any current directory:

```bash
nvim --clean --headless -l <PLUGIN_ROOT>/tests/run.lua --ticket EFW-001
nvim --clean --headless -l <PLUGIN_ROOT>/tests/run.lua --phase M0
nvim --clean --headless -l <PLUGIN_ROOT>/tests/run.lua --all
nvim --clean --headless -l <PLUGIN_ROOT>/tests/run.lua --list
```

Runner rules:

- `--ticket` and `--phase` may be combined; cases must carry every selected
  tag.
- `--all` runs every discovered case.
- `--list` prints discovered cases without running them.
- Unknown arguments, missing selector values, zero matches, empty selections,
  failed assertions, and async timeouts exit nonzero.
- Tests run with user configuration disabled (`--clean`), isolated temporary
  repositories, explicit temporary storage roots, and no network.

Test files in `tests/cases/*.lua` return a list of:

```lua
{
  name = "human-readable case name",
  tags = { "EFW-001", "M0" },
  run = function(ctx) ... end,
}
```

Every ticket tags its cases with both the ticket ID and phase ID. The context
provides `eq`, `neq`, `truthy`, `falsy`, `match`, `fail`, `await`, `wait_for`,
`temp_dir`, `rmrf`, `run_system`, `editor_snapshot`, and
`assert_no_editor_resources`.

Fixture helpers:

- `tests/fixtures/repo.lua` creates a clean temporary Git repository and
  removes it on cleanup.
- `tests/fixtures/process.lua` records and fakes `vim.system`,
  `vim.fn.system`, and `vim.fn.jobstart`; `restore()` is idempotent.

Manual entry point:

```bash
nvim --clean -u <PLUGIN_ROOT>/tests/manual/init.lua
```

It loads the plugin from the checkout, prints bootstrap status, and creates no
files or windows.
