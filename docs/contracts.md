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
| `invalid_schema` | Document shape, field, or timestamp violates schema v1. |
| `duplicate_id` | A stable ID appears more than once in one document. |
| `invalid_snapshot` | Snapshot descriptor is incomplete or malformed. |
| `snapshot_mismatch` | Snapshot bytes or metadata do not match their identity/evidence. |
| `unavailable_snapshot` | Snapshot content is intentionally unavailable. |
| `unknown_snapshot` | Snapshot object is not present in a store. |
| `snapshot_read_failed` | File or buffer snapshot capture failed. |
| `selection_required` | No checkout binding; caller must choose a candidate or start new. |
| `branch_changed` | Bound session context branch/detached state no longer matches. |
| `checkout_mismatch` | Session belongs to a different checkout; explicit rebind needed. |
| `no_binding` | Checkout has no active session binding. |
| `binding_stale` | Binding references a missing/unloadable session. |
| `binding_invalid` | Binding file is malformed or has inconsistent identity. |
| `invalid_action` | Operation is not allowed in the current thread/comment state. |
| `invalid_flag` | Command flag is unknown or missing its value. |
| `no_session` | No review session context is selected for this checkout. |
| `invalid_url` | GitHub PR URL could not be parsed. |
| `gh_missing` | `gh` CLI is unavailable. |
| `auth_required` | GitHub CLI authentication is missing/expired. |
| `rate_limited` | GitHub rate limit reached. |
| `permission_denied` | GitHub permission denied. |
| `validation` | GitHub rejected the request as invalid. |
| `network_error` | GitHub network request failed. |
| `provider_error` | Provider request failed for another reason. |
| `provider_invalid_response` | Provider returned malformed JSON. |
| `repository_unresolved` | No GitHub remote destination could be resolved. |
| `repository_ambiguous` | Multiple remotes require explicit selection. |
| `provider_metadata_changed` | Provider metadata changed during a fetch race. |
| `fetch_failed` | Fetching PR objects failed. |
| `provider_incomplete_pagination` | Provider pagination did not advance or terminated early. |
| `cache_missing` | Cached/offline PR operation has no existing session data. |
| `invalid_report_revision` | Agent report references an unknown revision. |
| `unsaved_overlay` | Agent tried to certify unsaved buffer-only evidence. |
| `immutable_source` | Mutation/apply requested on a non-editable source. |
| `receipt_failed` | Code mutation succeeded but its receipt was not persisted. |
| `already_applied` | Suggestion content is already present (idempotent retry). |
| `plan_stale` | PR head/base changed after a publication plan was prepared. |
| `attempt_not_found` | Publication attempt/journal entry does not exist. |
| `operation_not_found` | Publication operation does not exist. |
| `pending_review_exists` | An existing owned pending review requires explicit reuse or new creation. |
| `invalid_bundle` | Portable bundle schema, path, object, or identity validation failed. |
| `bundle_hash_mismatch` | Portable bundle content hash does not match its payload. |
| `migration_failed` | An explicit schema migration step failed; the previous document remains. |
| `limit_exceeded` | Configured scan/snapshot/render limit would be exceeded. |
| `branch_not_pushed` | PR creation head branch is missing/diverged remotely; push explicitly first. |
| `reconciliation_required` | Uncertain in-flight operation needs explicit reconciliation. |
| `authorization_required` | Provider write invoked without an authorized publish context. |
| `id_family_mismatch` | REST/GraphQL identity families were mixed incorrectly. |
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

## 9. Schema v1, IDs, and snapshots

Established by EFW-003 in `lua/review/schema.lua`, `lua/review/id.lua`, and
`lua/review/snapshot.lua`.

### 9.1 IDs

Local IDs use `<prefix>_<32 hex>` from SHA-256 over high-resolution time,
process identity, a process-local counter, and 16 bytes of operating-system
entropy. Prefixes:

| Entity | Prefix |
| --- | --- |
| session | `s_` |
| revision | `r_` |
| thread | `t_` |
| comment | `c_` |
| addressed report | `a_` |
| publication attempt | `p_` |
| publication operation | `o_` |
| lock owner token | `l_` |
| undo entry | `u_` |

Remote IDs are opaque strings. Numeric REST IDs must be passed as strings when
they exceed 2^53; `schema.remote_id` rejects unsafe numeric input instead of
silently losing precision.

### 9.2 Snapshot descriptor

A content-addressed snapshot carries raw bytes, identity, and text metadata:

```lua
{
  id = "sha256:<hash>",
  hash = "<lowercase sha256>",
  size = 42,
  source = "worktree" | "index" | "commit" | "buffer" | "remote" | "other",
  path = "src/parser.lua",             -- optional
  availability = "saved" | "buffer_only" | "snapshot_only" | "unavailable",
  bytes = "<raw bytes>",
  text = {
    size, empty, binary, eol, mixed_eol, final_newline, line_count,
  },
  evidence = nil,                       -- required when unavailable
}
```

`text.eol` is `"\n"`, `"\r\n"`, `"\r"`, or nil. `final_newline` distinguishes
`"a"` from `"a\n"`; `empty` distinguishes `""` from `"\n"`; `line_count` counts
logical lines. `snapshot.from_bytes`/`from_text`, `read_file`, and `read_buffer`
produce descriptors. `to_bytes` round-trips available content and returns
`unavailable_snapshot` for evidence-only descriptors. `memory_store()` stores
identical content once and returns it by ID.

Unavailable remote originals keep `availability = "unavailable"` and an
`evidence` table (diff/context) instead of fabricating a full snapshot.

Validation recomputes hash and text metadata; altered bytes or metadata return
`snapshot_mismatch`.

### 9.3 Session document

`schema.new_session`, `new_revision`, `new_thread`, `new_comment`, `new_report`,
and `new_publication_attempt` validate before returning
`{ ok = true, value = document }`.

Schema v1 requires:

- `schema = 1`, non-negative `generation`, stable IDs, UTC RFC 3339 timestamps.
- `source` validated by `contracts.source`, plus a matching `comparison`
  content source and resolved endpoint fields.
- append-only `revisions` and `current_revision_id`.
- thread anchors with immutable `original` evidence and derived `current`
  resolution.
- `threads`, `reviewed`, `publication_attempts`, `remote_activity`,
  `owned_resources`, and `undo` containers.
- optional `applied_requests` entries `{ generation, at, result? }` used by the
  store for retry deduplication.

Independent dimensions remain independent:

- resolution: `open`/`resolved`
- current anchor state: `exact`/`mapped`/`ambiguous`/`missing`/`outdated`
- availability: `saved`/`buffer_only`/`snapshot_only`/`unavailable`
- agent disposition: `addressed`/`needs_clarification`/`declined`
- comment visibility: `local`/`remote`
- publication state: `planned`/`in_flight`/`acknowledged`/`uncertain`/`failed`

A resolved thread may also be outdated. A remote thread may contain local
replies. Missing/outdated non-file anchors may omit current coordinates.

File anchors use null line fields; line/range/hunk anchors use one-based
inclusive ranges. Line/range/hunk originals require `selected_lines` whose count
matches the range. Supplying snapshot bytes to `validate_anchor` verifies the
hash and selected lines, returning `snapshot_mismatch` on alteration.

Duplicate IDs, unsupported schema versions, malformed ranges, bad timestamps,
and unknown revision references return structured errors (`duplicate_id`,
`unsupported_schema`, `invalid_range`, `invalid_schema`, etc.).

### 9.4 Conservative anchor resolution

Established by EFW-006 in `lua/review/anchor.lua`.

`anchor.resolve(input, opts)` is pure and accepts:

```lua
{
  original = {
    path, side, scope,
    start_line, end_line, selected_lines,
    context_before, context_after,
    snapshot_id, snapshot_bytes, availability,
  },
  candidate = {
    path, side, snapshot_id, snapshot_bytes, availability,
  },
}
```

`opts.snapshots` may resolve an original snapshot ID to bytes, and
`opts.rename`/`opts.renames` may supply a verified path mapping.

The result keeps confidence and usability separate:

```lua
{
  state = "exact" | "mapped" | "ambiguous" | "missing" | "outdated",
  method = "snapshot_identity" | "range_diff" | "context_search" | "none",
  path, side, snapshot_id, start_line, end_line,
  availability = "saved" | "buffer_only" | "snapshot_only" | "unavailable",
  reason,
  matches = { ... },        -- possible matches when ambiguous
  navigation = { path, start_line, end_line, note }, -- hint only
  original_preserved = true,
  apply_allowed, publication_allowed,
}
```

Rules:

- Identical snapshot identity keeps the exact range.
- A changed snapshot maps through a line diff; the original range must be an
  intact contiguous equal block, and mapped neighbours must stay locally
  contiguous. Replacement/movement is not treated as a shift.
- Context search accepts a range only when selected text and available
  context uniquely match. Repeated code without disambiguating context is
  `ambiguous`, never nearest-line attachment.
- Old/new side mismatch, unverified renames, unavailable original snapshots,
  and unavailable candidates are never attached confidently. Missing original
  snapshots remain `unavailable` evidence and do not pair old line numbers with
  new content.
- `navigation` is always separate from canonical coordinates and never
  authorizes apply or publication. `apply_allowed`/`publication_allowed` are
  false for ambiguous, missing, and outdated results; snapshot-only content is
  not applicable/publishable, and buffer-only content is applicable but not
  publishable.
- Original evidence is never mutated.

`anchor.reattach(anchor, selection)` appends an attributed amendment to
`anchor.amendments`, keeps `anchor.original` byte-identical, and updates
`anchor.current` to the explicitly selected range.

## 10. Persistence and network boundaries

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

### 10.1 Store transactions

Established by EFW-004 in `lua/review/store.lua`.

Layout is rooted at `storage.root` or `<repository.common_dir>/review`:

```text
sessions/<session-id>/state.json
objects/sha256/<hash>
lock/owner.json
```

Root resolution is lazy and absolute. Read-only APIs
(`read_session`, `list_sessions`, `read_object`, `lock_status`) never lock and
never create files.

`store.transaction(spec, callback)` returns a cancellation handle and invokes
the callback exactly once:

```lua
{
  storage_root = "<absolute>" | repository = { common_dir = "..." },
  session_id = "s_...",
  initial_document = <optional schema-v1 document for creation>,
  expected_generation = <optional integer>,
  request_id = "<optional retry-deduplication ID>",
  timeout_ms = 5000,
  mutate = function(document_copy, ctx) -> Result<{ document = new_document, value = ... }> end,
}
```

Transaction guarantees:

- Acquire `<root>/lock` atomically, with a bounded asynchronous wait (default
  5s, 25ms poll). Lock ownership records token/pid/hostname/time.
- Reread the latest state inside the lock; apply the transform to a deep copy.
- Reject `expected_generation` mismatches with `conflict` and no write.
- A repeated `request_id` returns the stored generation/result with
  `duplicate = true`; it never runs the transform again.
- Immutable objects write first via `ctx.put_object(snapshot)`; then the new
  document is encoded to a unique same-directory temp file, flushed, fsynced,
  atomically renamed, and the directory fsynced where supported.
- Generation increments only on a committed mutation.
- Lock release verifies the owner token. An unrelated process cannot release or
  steal it. Age alone never proves abandonment; `lock_status` reports
  `abandoned = "unknown"`.
- On pre-commit failure the previous `state.json` remains complete and temp
  files are removed. If failure occurs after the rename, the callback reports a
  committed result with warnings so callers do not blindly duplicate work.
- Fault-injection boundaries: `before_object_write`, `after_object_write`,
  `before_state_write`, `after_state_write`, `before_fsync`, `after_fsync`,
  `before_rename`, `after_rename`, `before_lock_release`,
  `after_lock_release` (set with `store.set_fault_hook`).

No network operation ever runs under the store lock.

### 10.2 Sessions, revisions, and bindings

Established by EFW-005 in `lua/review/session.lua`.

`session.start(opts, callback)` creates or resumes a session:

```lua
{
  cwd = "/abs/start",              -- or repository = <descriptor>
  storage_root = "<override>",     -- optional
  source = "local" | "commit",
  content_source = "worktree" | "index", -- local only
  head = "<oid-or-ref>",           -- commit only
  base = "<ref>",                  -- optional comparison lens
  name = "label",                  -- optional; auto-named otherwise
  new = false,                     -- force a distinct session
  session_id = "s_...",            -- explicit selection
  resume = false,                  -- allow a changed branch/detached context
  rebind = false,                  -- allow checkout relocation
}
```

Local session source stores `checkout_id`, `repository_id`, root/git/common
directories, branch/detached context, and initial HEAD. Session IDs never embed
a branch or head SHA. Each start creates an initial immutable revision from the
Git comparison; a clean repository produces a revision with zero files.

`session.start` behavior:

- Valid checkout binding + unchanged branch/detached context → resume the bound
  session.
- `new = true` → create a distinct session and bind it.
- Binding branch/detached context changed → `branch_changed`; explicit
  `resume = true` rebinds the source context.
- Checkout identity changed (relocation) → `checkout_mismatch`; explicit
  `rebind = true` updates the source locator.
- No binding but candidate sessions exist for the checkout/repository (or a
  recorded root no longer exists) → `selection_required` with candidates; never
  select by recency or branch name.
- No candidates → create a new session.

Bindings live at `<root>/bindings/<checkout-id>.json`, one independent atomic
preference per checkout. Linked worktrees therefore select different sessions
without a global pointer. `session.read_binding`, `session.current`,
`session.select`, `session.get`, and `session.list` are available; listing is
read-only and never prunes or bumps timestamps.

Revisions are append-only manifests with content source, source head, base/head
OIDs, merge-base, policy, and file version references. `session.refresh`
rediscovers the current checkout, validates branch/checkout context, captures a
candidate revision, and appends only when endpoints or file versions changed.
Existing revisions are never rewritten. A local commit or rebase keeps the
session ID.

`session.target` changes the comparison base/policy while preserving the
session's content source (`worktree` stays worktree, `index` stays index,
`commit` keeps its frozen head). Explicit non-HEAD local targets default to
`merge-base`; `HEAD` defaults to `direct`. Uncommitted work is never discarded.

Frozen commit sessions store the resolved commit OID in `source.oid`; refresh
never follows a moved ref. Starting from a different ref creates a new session.

### 10.3 Conversation API and normalized entries

Established by EFW-007 in `lua/review/thread.lua` and `lua/review/api.lua`.

`api.add_thread`, `api.reply`, `api.edit_comment`, `api.set_resolution`
(plus `api.resolve`/`api.reopen`), `api.reanchor`, `api.delete`, and `api.undo`
all run through `store.transaction` with actor attribution, request-ID
deduplication, and optional expected generation. They return deep-copied
normalized entries, never mutable store tables.

Thread transforms support line/range/hunk/file anchors, independent thread
intent (`note|issue|suggestion|praise`) and comment kind, attributed replies,
comment edits with prior body history, reviewer resolution/reopen, explicit
anchor amendments, local soft-delete, and bounded undo (50 entries). Resolution
does not alter anchor confidence or remembered/current anchors. Delete is a
local tombstone even for remote-backed threads; undo restores it without any
network operation.

Read APIs:

- `api.sessions(opts)` — session summaries, read-only.
- `api.entries({ session, ...filters })` / `api.threads` — normalized thread
  entries.
- `api.thread({ session, id })` — one normalized entry, including deleted.

Filters include `resolution`, `disposition`, `anchor_state`, `path`, `type`,
`scope`, `include_deleted`, and `draft_only`. Default listing excludes deleted
threads. Entries are ordered by path, original start/end line (nulls last), then
ID.

An entry contains stable identity, original/current anchor copies, amendments,
normalized comments, independent state dimensions (`resolution`,
`anchor_state`, `availability`, `disposition`, `deleted`), and an `actions` list
with `enabled` plus `disabled_reason`. Apply/report actions are reserved and
explicitly disabled until their owning tickets land; ambiguous/missing anchors
disable apply with `anchor_not_confident`.

Concurrent API replies serialize through the store and preserve both writes.
Repeated request IDs return the original result with `duplicate = true`.
`api.files`, `api.hunks`, `api.report`, `api.apply_suggestion`, `api.export`,
and `api.jump` return explicit not-implemented results until their tickets
land.

## 11. Editor lifecycle and commands

Established by EFW-008 in `lua/review/commands.lua` and
`lua/review/lifecycle.lua`.

`require("review").setup(opts)` validates/stores configuration, registers
`:Review` and built-in handlers, and creates no namespaces, mappings,
autocommands, windows, files, jobs, or network requests. A call without options
keeps existing configuration; failed setup keeps the previous valid state.

### 11.1 Command parsing

`:Review` supports ranges and one parser:

- action names from the product command surface;
- value flags (`--name`, `--source`, `--base`, `--commit`, `--head`, `--id`,
  `--type`, `--session`, `--filter`, `--out`, `--pr`, `--submit`,
  `--older-than`, `--scope`, `--expected-generation`, `--storage-root`,
  `--request-id`);
- boolean flags (`--file`, `--new`, `--direct`, `--merge-base`, `--pending`,
  `--approve`, `--comment`, `--request-changes`, `--dry-run`, `--json`, `--md`,
  `--bundle`, `--all`, `--worktree`, `--cached`, `--draft-pr`, `--signs`,
  `--preview`, `--resolved`, `--resume`, `--rebind`);
- quoted values, positionals, `--` termination, and visual/Ex ranges expanded
  to one-based inclusive whole lines.

Malformed/unknown flags return `invalid_flag`; missing/unknown actions return
their existing errors. Handlers are registered explicitly with
`commands.register(action, { run, complete? })`; actions without a handler
return `not_implemented` with `details.action`. Completion offers action names
and known flags.

### 11.2 Owned resources and teardown

`require("review").activate({ repository | session_id, ... })` requires an
explicit session context. Missing context returns actionable `no_session`; it
never silently creates a session.

Activation creates/reuses an `efiew_review` namespace and augroup, optionally
attaches the current ordinary file buffer, installs opt-in `<Plug>` mappings,
and emits `ReviewSessionOpened`.

`lifecycle` tracks owned windows, buffers, mappings, options, jobs, and timers:

- `own_option` saves the original value and restores it on teardown only when
  the current value is still the plugin's value. User changes win.
- `own_mapping` removes only registered mappings.
- `own_buffer({ scratch = true, kind = "composer" })` preserves composer
  buffers; unmodified scratch buffers may be deleted. Source buffers are never
  deleted.
- `own_job`/`own_timer` are cancelled/closed on teardown.
- Namespace IDs are reused after clearing; augroups are removed.
- `disable` and `close` are idempotent, release owned editor resources, preserve
  sessions/history/source bytes, and emit `ReviewSessionClosed`. They do not
  delete review data or owned worktrees.

Normal source buffers receive no default physical mappings. Built-in
`disable`, `close`, `attach`, `detach`, `status`, and `help` handlers are
registered; feature handlers land in later tickets and previously registered
handlers remain the single dispatch path.

### 11.3 Composer and conversation split

Established by EFW-009 in `lua/review/ui/composer.lua` and
`lua/review/ui/thread.lua`.

`composer.open({ title, context, body, on_submit, ... })` creates a small
cursor-anchored floating Markdown composer with a rounded border. The buffer
contains only the body; no source context or body marker is injected. An empty
composer shows a non-editable ghost placeholder, and the float resizes with its
content. Buffer-local mappings provide `<C-s>` save plus normal-mode `q`/`Esc`
close. Insert mode is never intercepted. Closing a changed composer offers
Save/Discard/Cancel through `vim.ui.select`; cancel leaves it open, discard
closes without submitting, and save calls `on_submit(body, done)` and closes
only after a successful Result. Composer buffers are registered as preserved
owned resources; source buffers, source bytes, cursor/undo state, and window
options are never touched.

`thread_view.open(entry, { handlers })` renders a real conversation split from
a normalized API entry:

- header with type/path/range/resolution;
- read-only original context (`context_before`, selected lines,
  `context_after`) even when current location is missing/ambiguous;
- current location/state/availability and reason;
- attributed comments with edited/deleted markers;
- action list with disabled reasons.

Buffer-local keys: `q` close, `r` reply, `e` edit comment, `x` resolve,
`X` reopen, `?` help. Reply/edit open the composer with captured context.
Handlers are synchronous Results or asynchronous `done` callbacks and receive
the normalized entry/comment, never display rows. Successful operations refresh
the split immediately. `thread_view.select(entries, cb)` returns a single entry
directly, opens a chooser for overlaps, and returns nil on cancel; it never
selects one overlap silently.

### 11.4 Builtin diff and snapshot viewer

Established by EFW-010 in `lua/review/ui/diff.lua`.

`diff_ui.render(comparison)` turns comparison data into display lines plus a
parallel row map. File headers and hunk headers have no source coordinates;
context/addition/deletion rows carry old/new path, line, version, and stable
hunk IDs. `diff_ui.convert(row_map, start_row, end_row, side)` produces a
one-based source descriptor only when the selection is contiguous on one side,
within one file/version/hunk. Headers, cross-side, cross-file, cross-version,
and cross-hunk selections return `invalid_range`.

`diff_ui.open(comparison, opts)` creates a read-only scratch diff viewer with
`]h`/`[h` hunk navigation, `c` comment at cursor, visual `c` selection
conversion, and `q` close. `diff_ui.refresh` rebuilds the row map and preserves
the cursor by hunk ID. Comment hooks receive the converted source selection,
never a display row.

`diff_ui.open_snapshot({path, bytes, version})` creates a uniquely named
immutable `nofile` buffer for deleted files or full-file off-diff review. It
does not attach LSP automatically, never writes source content, and preserves
full-file readability. Metadata-only binary/submodule/mode-only entries render
explanatory states. `diff_ui.jump_local` opens an ordinary file buffer at the
converted line without changing bytes.

Viewer and snapshot buffers/windows register with the lifecycle so explicit
teardown closes owned resources.

### 11.5 Buffer overlays and offline refresh

Established by EFW-011 in `lua/review/overlay.lua` and
`lua/review/render/extmarks.lua`.

`overlay.attach(bufnr, {root, relative_path, session_id, content_source})`
tracks a buffer without writing it. `overlay.capture` deliberately snapshots
the current buffer on comment/save/refresh/export boundaries and returns an
anchor whose original evidence uses `source = "buffer"` and
`availability = "buffer_only"`; it also records the saved-file hash separately.
Unsaved coordinates are never exported as verified disk coordinates.

`overlay.resolve(bufnr, original)` re-resolves immutable original evidence
against the actual saved file. After save, `overlay.on_save` refreshes the saved
baseline and resolution can become `exact`/`saved`. After discard/reload, the
buffer-only original snapshot survives and resolves `outdated`/`missing`
against disk. `overlay.check_external` detects outside file replacement without
touching buffer bytes. Index/commit/PR sessions attached to an ordinary worktree
buffer keep the overlay labelled `buffer`/`buffer_only`; they are never
relabelled as the immutable source.

`render/extmarks.project` and `overlay.project` place live extmarks/signs for
confident current anchors. Extmarks are projections only: movement after edits
never rewrites original evidence and never authorizes apply/publication.
Lifecycle teardown clears all overlays.

`overlay.refresh` rereads the latest store generation, checks attached saved
files for external changes, and delegates to `session.refresh`. It performs no
network/provider operation, preserves concurrent CLI threads, appends revisions
for committed changes, and reports external changes instead of overwriting the
buffer.

### 11.6 Action panel, explorer, and navigation

Established by EFW-012 in `lua/review/ui/explorer.lua`,
`lua/review/pickers/vim_ui.lua`, and sign projection in `render/extmarks.lua`.

`explorer.open_panel` shows session/context, unresolved and awaiting-verification
counts, local drafts, queues, and action keys. It is useful in a clean repository
with only unchanged-code feedback. Buffer-local keys: `c` comment, `t` threads,
`f` explorer, `d` diff, `?` help, `q` close.

`explorer.open_explorer` reads normalized `api.entries` and groups files plus
queues:

- needs action;
- awaiting verification (addressed disposition);
- uncertain anchors (ambiguous/missing/outdated);
- resolved;
- local drafts.

Filters include resolution, disposition, anchor state, path, type, and scope.
Entries are ordered by path, range, then ID. Same-path/range overlaps show an
`[xN]` count. `Enter` opens the selected conversation, `]t`/`[t` navigate
entries, `q` closes. `explorer.refresh` reloads by stable IDs, keeps the
selected entry when it survives, and leaves the session usable after closing.

`pickers/vim_ui.select` is the mandatory dependency-free picker around
`vim.ui.select`; no third-party picker is required.

Signs use ASCII `!` extmark signs only in attached buffers. `extmarks.set_enabled`
supports no-sign mode. Code buffers receive no physical mappings or virtual
thread bodies; lifecycle teardown clears projections without changing source
bytes.

### 11.7 Local M1 integration and command wiring

Established by EFW-013 in `lua/review/local.lua`.

`review.setup` registers built-in lifecycle handlers plus local handlers for
`start`, `comment`, `thread`, `reply`, `resolve`, `reopen`, `delete`, `undo`,
`refresh`, `explorer`, `files`, `diff`, and `reanchor`. Handlers return an
explicit pending result and report the committed operation asynchronously;
unimplemented actions still return `not_implemented` and never a false success.

The integrated local loop:

1. `:Review start` discovers the repository, creates/resumes the session,
   activates owned UI, and opens the action panel.
2. `:Review comment` captures the current line/range/file (saved or modified
   buffer) and opens the composer; saving creates exactly one durable thread.
3. `:Review thread` resolves overlapping entries through a chooser and opens the
   conversation split; replies/resolution update the split.
4. `:Review refresh` uses the offline overlay/session refresh; `explorer` and
   `files` open the native explorer; `diff` opens the builtin viewer.
5. Delete/undo are local tombstones; closing/disabling keeps sessions/history
   and source edits.

The M0 and M1 suites both pass with real temporary repositories and no optional
picker/plugin dependency. Automated headless tests cover the loop; the manual
visual checklist (long Markdown, narrow windows, coexistence with custom
sign/statuscolumn plugins) remains a recorded release activity rather than
claimed automated evidence.

## 12. GitHub transport and destination resolution

Established by EFW-014 in `lua/review/providers/github.lua` and
`lua/review/providers/github_transport.lua`.

`github.parse_url` accepts GitHub/GHES pull-request URLs. `github.parse_remote`
handles HTTPS, SSH (`ssh://` and scp-style), and `git://` remotes.
`github.resolve({cwd, number|pr|url, remote?, hostname?, owner?, repo?})`:

- explicit URL wins over all inference;
- explicit hostname/owner/repo overrides remote inference;
- configured `upstream` wins over `origin` so fork checkouts target the base
  repository;
- `origin` is used when upstream is absent;
- multiple non-upstream/non-origin remotes return `repository_ambiguous` with
  candidates;
- no remotes return `repository_unresolved`.

The locator carries hostname/owner/repo/number, source provenance, remote name,
and URL. No network call is made during resolution.

`github_transport.new({exec?, cwd?, timeout?, env?})` exposes typed read
operations:

```lua
transport.rest_get(path, { hostname?, paginate? }, callback)
transport.graphql(query, variables, { hostname? }, callback)
```

Commands use argument arrays (`gh api`), `GH_PROMPT_DISABLED=1`, `GH_PAGER=cat`,
`NO_COLOR=1`, `GIT_TERMINAL_PROMPT=0`, and `GH_HOST` for enterprise hosts. REST
requests pin `X-GitHub-Api-Version: 2022-11-28`; pagination uses
`--paginate --slurp`. `exec` is injectable for deterministic fakes.

Errors are structured: `gh_missing`, `auth_required`, `rate_limited`,
`not_found`, `validation`, `permission_denied`, `network_error`,
`provider_error`, `provider_invalid_response`, and `cancelled`. Stderr is
redacted before reporting. Cancellation completes the callback exactly once
with `in_flight = true` and `uncertain = true`; a late process completion is
ignored, leaving uncertainty available to future write clients.

`NETWORK_ACTIONS` is limited to `pr`, `import`, `publish`, and `pr-create`.
Setup, status, health, local parsing, local navigation, export, and offline
refresh never construct or invoke a transport; tests assert zero process calls
for those paths.

### 12.1 Immutable PR snapshots

Established by EFW-015 in `providers/github.lua`.

`github.open_pr({cwd, number|url|pr, transport, ...}, callback)` resolves the
destination, reads PR metadata through the injected transport, fetches head and
base objects into owned refs
`refs/review/<session-id>/{head,base}/<sha>`, verifies each fetched OID against
metadata, computes the merge base, captures a `pr` revision, re-reads metadata
to detect fetch races, and creates or resumes the PR session.

- PR sessions are identified by hostname/owner/repo/number, not head SHA.
- Successive heads and force-pushes reuse the session ID and append immutable
  revisions while retaining old revisions and owned refs.
- Fetches use `--no-tags --no-write-fetch-head` and never check out the PR or
  change the current branch/index/worktree/untracked files.
- Metadata races return `provider_metadata_changed`; failed or missing history
  returns `fetch_failed`/`missing_object` rather than guessed revisions.
- `owned_resources` records durable git refs for later GC/reuse.
- `github.read_file({cwd, oid, path})` exposes full-file source bytes for the
  snapshot viewer.

### 12.2 PR conversation normalization

Established by EFW-016 in `providers/github_conversations.lua`.

`github_conversations.fetch_all(transport, locator, callback)` traverses every
review-thread page and every nested comment page, deduplicating by GraphQL node
ID. It returns:

```lua
{
  locator,
  threads = { normalized_threads },
  activity = { pr_metadata, normalized_reviews... },
  complete,
  threads_complete,
  comments_complete = { [thread_id] = bool },
  errors = { ... },
}
```

Normalized threads preserve path, side (`LEFT`→old, `RIGHT`→new), current and
original one-based ranges, file subjects with null line fields, and independent
`resolved`/`outdated` flags. Normalized comments preserve GraphQL node ID,
REST-compatible ID as a string, raw Markdown body (including suggestion fences),
author or explicit ghost/unavailable author, original/current commit OIDs,
diff hunk, positions, availability, and timestamps. This module never writes
local state.

Pagination is bounded and detects non-advancing cursors. A permission/transport
failure mid-traversal returns a partial batch with `complete=false`,
`threads_complete`/`comments_complete` set accurately, and error metadata; it
never implies unseen comments were deleted. PR metadata and review summaries
are activity entries, not fabricated line threads.

### 12.3 Remote observation merge

Established by EFW-017 in `providers/github_merge.lua`.

`github_merge.merge({storage_root|repository, session_id, observation,
expected_generation?, request_id?, revision_id?}, callback)` applies a
normalized observation batch inside one store transaction.

- Threads and comments match by stable remote node IDs (REST fallback only when
  no GraphQL node ID exists), never by array position, line, or timestamp.
- New remote threads receive immutable original/current anchors with
  `source="remote"` and `availability="unavailable"` unless local snapshot
  evidence exists. Original ranges and node identities are retained.
- New remote comments become local comments with `visibility="remote"` and
  remote bindings (`node_id`, `rest_id`, author, original/current commit OIDs,
  last-observed body).
- Repeated identical import is idempotent; activity entries are deduplicated.
- Local replies and local-only comments are never removed. Local edits pending
  against a changed remote body produce `comment.remote.conflict` with both
  bodies. A local resolution that differs from the last observed remote
  resolution is preserved and recorded as `pending_resolution`.
- Local tombstones (`deleted_at`) survive imports. Remote deletion/outdated
  flags are recorded as `remote.deleted_remotely`, `remote.outdated`, and
  anchor uncertainty without locally deleting history.
- Comment/thread disappearance is marked only when the thread observation and
  overall traversal are complete; incomplete pagination never marks deletion.
- The session source identity is never rewritten; local sources stay local and
  PR sources remain the same PR session.

Conflicts, capabilities, and remote deletion flags are exposed on normalized
API entries for later publication/reconciliation clients.

### 12.4 Read-only PR review integration

Established by EFW-018 in `lua/review/pr.lua`.

`pr.open` is the explicit network entry point:

1. resolve destination and fetch immutable PR refs/revision (`github.open_pr`);
2. read complete/incomplete conversation observations;
3. merge them transactionally;
4. return the PR session, repository descriptor, locator, and observation.

`pr.import` reruns the explicit fetch/normalize/merge flow for an existing PR
session. Both require an explicitly constructed transport; no GitHub write
action is registered in this phase.

`pr.open({cached=true})` uses only existing store/owned refs. A missing cache
returns `cache_missing` with the action needed to fetch; it never silently
fetches.

`pr.refresh` is offline: it rediscovers the repository, validates context, and
runs the PR revision refresh through owned refs. It creates no transport and
makes zero remote requests.

`pr.open_diff` compares the current PR revision's merge-base/head from owned
refs and opens the builtin viewer with source-aware rows. Imported threads and
local drafts remain in the same native explorer/thread UI. Local HEAD, index,
worktree, and untracked files are unchanged by PR open/import.

M2 validates this slice with a fake provider plus local disposable remotes. It
does not claim current production GitHub endpoint behavior or enable
publication/PR creation.

### 12.5 Agent reports and verification queues

Established by EFW-019 in `thread.lua`/`api.lua`.

`api.report(request, callback)` persists attributed agent reports with state
`addressed`, `needs_clarification`, or `declined`, an existing inspected
revision ID, explanation, resulting saved-content hashes, actor, and timestamp.
It never changes reviewer resolution or performs a remote mutation.

- A report against the current revision is applicable/verified; against an
  older revision it remains historical (`historical=true`,
  `applicable_to_current=false`) and cannot certify later code.
- Unknown inspected revisions return `invalid_report_revision`.
- Supplying current saved hashes that differ from claimed result hashes returns
  `source_modified`.
- Addressed reports on `buffer_only` overlays return `unsaved_overlay`;
  clarification/declined reports remain possible.
- Repeated request IDs deduplicate reports internally.

Normalized entries expose all reports plus a dynamic `disposition` from the
latest report applicable to the current revision, `historical_report_count`,
and report `verified`/`applicable_to_current` flags. Explorer queues use:
needs action for unresolved threads without an applicable addressed report;
awaiting verification for unresolved addressed threads; resolved independently.
Reports coexist with remote resolved/outdated state and are preserved across
edits, imports, and reopening.

### 12.6 Reviewed fingerprints

Established by EFW-020 in `lua/review/reviewed.lua`.

`reviewed.comparison_id(document)` hashes source kind, content source, resolved
base/head OIDs, and comparison policy. Fingerprints include:

- diff scope: old/new paths, old/new modes, old/new content versions, status,
  kind, and comparison identity;
- unchanged-file scope: path, mode, saved content hash, source kind, and
  comparison identity.

`api.set_reviewed(request, callback)` toggles a mark transactionally through the
store. `api.reviewed({session, path|entry})` returns
`{reviewed, valid, reason, mark, current}`. Validity is recomputed from the
current comparison and content/mode:

- content/version change → `content_changed`;
- mode change → `mode_changed`;
- comparison/base/head/source change → `comparison_changed`;
- rename/path change → `rename_changed` or no mark for the new path.

Unchanged annotated files can be marked without a hunk. Resolving a thread never
marks a file reviewed, and thread state is independent of reviewed state.
`reviewed` maps persist in `session.reviewed` and survive reload/refresh.
Explorer file rows display `[reviewed]` or an invalidation reason from the same
domain result used by exports. PR head/base changes invalidate marks through the
same comparison identity.

### 12.7 Feedback export

Established by EFW-021 in `lua/review/export.lua`, `export/json.lua`, and
`export/markdown.lua`.

`api.export({session, storage_root|repository, ...filters, out?, format?})`
builds a versioned envelope (`schema = "efiew.feedback/1"`) containing session
identity, generation, current revision, source/comparison, filters, filtered
normalized threads, and reviewed validity. Defaults export unresolved (`open`)
threads and exclude deleted threads; explicit filters support resolved,
deleted, path, type, scope, disposition, anchor state, or explicit IDs.

Each thread retains immutable original evidence and current resolution, comments
with author/visibility/edit-delete markers, raw Markdown, suggestion payloads,
agent reports with inspected revision + historical/applicable flags, conflicts,
remote bindings, and availability. Buffer-only and missing/ambiguous locations
are labelled explicitly. Reports/reviewed state come from the same domain
results used by UI/CLI.

JSON encoding is deterministic (recursively sorted object keys, no wall-clock
timestamp). Markdown groups by file and thread, includes IDs/context/state,
uses backtick-safe fences, and renders suggestion payloads. Exports are offline
and create no files unless an explicit `out` destination plus `json`/`markdown`
format is supplied. Portable bundle/restore remains EFW-034.

### 12.8 review-notes CLI

Established by EFW-022 in `bin/review-notes` and `lua/review/cli.lua`.

The launcher resolves the plugin runtime from its own installed path and runs
`nvim --clean --headless`, independent of cwd, user config, or plugin manager.
CLI stdout is JSON only; errors are JSON on stderr with nonzero exit.

Commands: `sessions`, `list`, `show`, `add`, `reply`, `report`, `export`.
Supported options include `--repo`, `--storage-root`, `--session`, `--body-file`
(or stdin), `--actor`/`--actor-kind`, `--request-id`, `--expected-generation`,
`--expected-file-hash`, `--file`, `--start-line`, `--end-line`, `--type`,
`--state`, `--revision`, repeated `--hash path=hash`, `--resolution`,
`--include-resolved`, `--include-deleted`, `--json`, and `--md`.

`add` captures the exact saved source it reads, validates expected file hashes,
builds line/range/file anchors, and calls `api.add_thread`. `reply`/`report`
call the same domain API and real store locks. Default session lookup uses the
current checkout binding; if ambiguous/missing the CLI requires `--session`.
Unknown flags, stale generations/hashes, invalid payloads, and missing sessions
fail without partial writes. The CLI cannot publish, apply code, resolve, delete
sessions, open UI, or invoke provider transport.

### 12.9 M3 human–agent walkthrough

Established by EFW-023, with executable fixture
`tests/fixtures/agent_round.sh`.

The gate scenario:

1. Reviewer comments on unchanged code and marks the file reviewed.
2. An agent-style subprocess edits the saved file externally, replies through
   `review-notes`, and reports `addressed` against the inspected revision.
3. The editor reopens/refreshes: original evidence remains immutable, the agent
   reply/report are visible in the thread split, the mark is invalidated with
   `content_changed`, and resolution stays `open`.
4. The reviewer explicitly resolves.
5. A second round on another thread repeats the loop while the first resolution
   remains intact.
6. Buffer-only feedback exports as `buffer_only`; the CLI rejects an `addressed`
   report with `unsaved_overlay`.
7. Concurrent CLI and editor replies both survive store locking. M2 PR import
   tests additionally retain local drafts/remote observations.

This is the M3 gate. Automated fake-agent evidence is executable; no real model
or paid service is involved. Manual native-UI visual verification remains a
recorded activity.

### 12.10 Structured suggestions

Established by EFW-024 in `lua/review/suggestion.lua`.

`suggestion.capture({root|buffer, path, start_line, end_line, replacement_lines,
side?})` captures immutable suggestion evidence: original snapshot ID, one-based
range, exact original lines, original hash, replacement lines, availability, and
path. Only `content`-side ranges are accepted; old/new/partial-column cases are
rejected explicitly.

`suggestion.preview` and `suggestion.open_preview` show original/replacement
lines in a read-only preview without modifying source buffers. `suggestion.encode`
produces GitHub-style `suggestion` fences; `{}` is deletion and `{""}` is one
blank line. Suggestions authored in replies use the same payload validation.

`suggestion.parse_markdown` conservatively finds suggestion fences, preserves the
raw comment, handles longer fences/nested backticks, and returns malformed or
missing fences as non-executable. `suggestion.from_remote(comment,
original_bytes?)` is executable only for content-side suggestions whose original
bytes are supplied and hashed; otherwise raw Markdown remains readable but can
never become an executable replacement. Export already carries the shared
payload (original/replacement lines, original hash/snapshot, fences).

### 12.11 Guarded suggestion apply

Established by EFW-025 in `suggestion.lua`/`api.lua`.

`api.apply_suggestion({session, storage_root|repository, thread_id,
comment_id?, bufnr?, expected_generation?, request_id}, callback)` applies only
to an editable local worktree:

- source must be `local` + `worktree`; PR/commit/index sources return
  `immutable_source`;
- anchor side must be `content`; old-side returns `unsupported_side`;
- current anchor must be `exact`/`mapped`, with editable availability and a
  canonical range; otherwise `anchor_ambiguous`/`invalid_action`;
- live buffer lines must match the payload's immutable `original_lines`;
  otherwise `source_modified`. External disk changes and wrong checkouts are
  detected before mutation.
- Replacement is applied to the actual buffer without writing disk, as one undo
  unit. Unsaved work outside the range is preserved and the buffer remains
  modified.
- `{}` deletes the range; `{""}` replaces it with one blank line.
- A repeated apply detects the recorded after-hash or replacement content and
  returns `already_applied` without duplicating text.

A successful apply appends an application receipt (comment, before/after hashes,
range, replacement, actor, revision, time, `saved=false`) and an addressed
report; it never changes reviewer resolution. Undo/redo changes current buffer
content but does not erase receipts. If receipt persistence fails after text
mutation, the API returns `receipt_failed` with `applied=true` and hashes; a
retry reconciles by detecting the replacement instead of applying again.

### 12.12 Owned temporary PR worktrees

Established by EFW-026 in `lua/review/worktree.lua`.

`worktree.open_or_create(session, {worktree=true, repository|storage_root},
callback)` is opt-in. It creates a detached `git worktree` at
`<store>/worktrees/<session>/<revision>` using the verified PR head, disables
hook execution (`core.hooksPath=/dev/null`), verifies the resulting HEAD, and
records `{kind="worktree", path, head_oid, revision_id, session_id}` in
`owned_resources`. The existing checkout/branch/index/files remain unchanged.

Repeated requests for the same revision resume the verified path. A new PR head
creates a new path; old dirty worktrees are never moved or deleted.

`worktree.inspect` reports existence, git dirtiness, modified buffers under the
path, and cleanup eligibility. `worktree.cleanup_eligible` is false for foreign
paths, missing/dirty worktrees, and modified buffers. `worktree.remove` is
explicit, owned-only, and rejects dirty worktrees; force removal is unsupported.
`disable`/`close` never delete worktrees.

`api.apply_suggestion` may target an owned worktree through `request.root`; the
session source remains PR while the editable checkout descriptor points at the
owned path. No dependency installation, hooks, tests, environment symlinks, or
LSP assumptions are performed.

### 12.13 M4 suggestion and editable-PR integration

Established by EFW-027.

Native `:Review suggest` composes a replacement (or accepts `body` via API),
captures the same structured payload, and creates a thread. Normalized entries
enable the `apply` action when a suggestion exists and the anchor is confidently
mapped to saved/buffer content; ambiguous/missing anchors, missing suggestions,
and immutable sources expose disabled reasons.

`:Review apply` and the conversation split `a` key call
`api.apply_suggestion` against the correct local or owned-worktree buffer.
Apply never resolves feedback or publishes remotely. Undo restores code but
keeps the receipt and addressed report; stale payloads/external edits are
rejected. Closing/disabling retains modified source buffers and owned
worktrees; only owned active UI resources are removed.

The M4 gate combines local unchanged-code suggestion apply and PR-owned-worktree
apply, dirty-buffer/worktree retention, and new-head retention demonstrated by
EFW-025/EFW-026/EFW-027 tests. No GitHub suggestion publication or automatic
push is enabled.

### 12.14 Publication eligibility and immutable plans

Established by EFW-028 in `lua/review/publish.lua`.

`publish.fetch_context(transport, locator)` performs read-only `gh` reads of PR
metadata, account, capabilities, and the provider's actual files/patch diff,
deriving per-file old/new commentable line sets. Local display context is not
used as the publication allowlist.

`publish.build_plan({session_id, storage_root|repository, context,
selected_thread_ids?, selected_comment_ids?, include_summary?, event?})`
produces `efiew.publication-plan/1` with destination, reviewed head/base,
account, capabilities, operation IDs, payload hashes, visibility boundaries,
blocked items, and summary items.

- New saved comments/ranges inside the actual diff → `inline_comment` with
  RIGHT/LEFT side, line range, head commit; file-scoped feedback →
  `file_comment`.
- Off-diff, buffer-only, uncommitted/unmapped, or otherwise ineligible inline
  feedback → blocked with a reason. With `include_summary`, it becomes an
  explicit independent `summary` operation instead of silent downgrade.
- Verified local suggestions become inline suggestion bodies; old-side
  suggestions are blocked for native publication.
- Existing remote threads use `thread_node_id` for replies/resolution; remote
  edits use comment node IDs and preserve last-observed body baselines.
  Non-author edits and remote/local conflicts are blocked with reasons.
- New inline/file comments are `batch_review`; replies, edits, resolutions, and
  summaries are `independent` operations.
- No drafts are selected by default; selection is explicit.

`publish.validate_plan(plan, context)` rejects changed PR head/base with
`plan_stale`. Planning performs no provider mutations and does not depend on a
clean local checkout. Dry-run is therefore read-only.

### 12.15 Publication journal and uncertain recovery

Established by EFW-029 in `publish.lua`.

Durable lifecycle:

- `begin_attempt(plan, opts, callback)` writes a `p_` attempt with planned
  operations carrying stable IDs, payload hashes, visibility, dependencies,
  target revision, PR head/base, and exact payloads.
- `claim_operation` performs one short transaction before any transport call:
  planned/failed → `in_flight` and `send=true`; acknowledged → `send=false`;
  in_flight → no send; uncertain → `send=false, reconciliation_required=true`.
- `acknowledge` records returned remote IDs/body hash and transitions
  in_flight/uncertain → acknowledged. It never holds a lock across transport.
- `mark_failed` records an operation error without erasing successful siblings.
- `recover_in_flight` converts interrupted in-flight operations to `uncertain`
  after restart/disable; retries remain blocked until reconciliation.
- `reconcile` requires explicit stable remote identity and unambiguous evidence.
  Ambiguous matches leave the operation uncertain; only acknowledged/reconciled
  operations may affect local visibility/bindings in later write tickets.
- `retry`/claim of an acknowledged operation is a no-op; a new comment set
  creates a new `p_` attempt/batch rather than recreating originals.
- Attempt/operation state is recomputed after transitions; partial successes
  remain acknowledged.

Tests inject ack-write failure and concurrent local comments between claim and
ack; the local comment survives and the journal remains uncertain until
reconciliation.

### 12.16 Journal-controlled GitHub writes

Established by EFW-030 in `providers/github_transport.lua` and
`providers/github_write.lua`.

Transport gains `rest_write(method, path, body, opts, callback)` using
`gh api --method <m> --input -` with JSON stdin. Writes are never invoked unless
the caller constructs an explicit authorized publication execution context
(`authorized=true`, destination, reviewed head/account). Ordinary read/import/
render paths cannot invoke writes.

Operation endpoints:

- new inline comments → batch `POST /repos/{owner}/{repo}/pulls/{n}/reviews`
  with `commit_id`, `event`, review body, and comment payloads; returned
  review/comment IDs are bound per operation by path+body. Missing or duplicate
  response matches are `uncertain`, never fabricated.
- file subjects → separate `POST /pulls/{n}/comments` with `subject_type=file`.
- replies → REST root-comment replies endpoint using `comment_rest_id`;
  GraphQL thread IDs are never substituted for REST IDs.
- edits → REST `PATCH /pulls/comments/{rest_id}` for owned comment baselines.
- resolve/unresolve → GraphQL `resolveReviewThread`/`unresolveReviewThread` with
  `threadId` node identity.

Capability/permission/validation/rate-limit/cancellation errors propagate
unchanged for journal recovery. No branch push/checkout/retarget/Git operation
is sent; the adapter only calls the provider transport.

### 12.17 Publication preview, selection, and explicit submission

Established by EFW-031 in `publish.lua`, `publication.lua`, and
`ui/publication.lua`.

`publish.preview({session_id, storage_root|repository, context|transport+locator,
...})` performs only provider reads and returns both an all-candidate `plan`
(with `include_summary=false`) and a `summary_plan` alternative. Plans carry
stable session/destination/revision/event, candidate operations with payload
hashes and visibility boundaries, blocked reasons, and the selection scope used
to build them. No candidate is selected by default.

`ui.publication` renders destination/account/head/base/event, candidate
operations, independent-operation boundaries, and blocked alternatives in a
narrow/long-safe scratch buffer. It starts with nothing selected and requires
an explicit submit; `t` toggles an operation, `S` switches to the explicit
summary fallback (off-diff/buffer-only feedback becomes summary operations
instead of silently downgrading), `s` submits, and `q` cancels without mutation.
Disable removes only the owned preview buffer/window; drafts and journal state
remain.

`publish.submit({plan, selection = {keys|operation_ids, include_summary?},
context|transport+locator, transport, dry_run?, ...})`:

- rejects empty selection with `selection_required`; there is no publish-all.
- re-fetches current provider context when given transport/locator, then checks
  destination/account, reviewed head/base, and each selected operation's
  payload hash against a freshly rebuilt plan. Any drift returns `plan_stale`
  (`payload_changed`, `operation_missing`, `destination_changed`, or changed
  head/base) before a journal attempt or write exists.
- `dry_run=true` performs the same read/validation path, returns the eligible
  selection, and creates no attempt or mutation. Offline export remains
  available.
- otherwise begins a durable `p_` attempt and claims/executes only selected
  operations: inline comments as one review batch, summary operations as one
  explicit review body, file/reply/edit/resolve operations independently.
- acknowledges returned identities, marks ambiguous/missing bindings or
  cancelled/network-uncertain writes `uncertain`, and marks definitive errors
  `failed`. Successful siblings remain acknowledged. Only acknowledged feedback
  changes local visibility to `remote`; unselected drafts and failed/uncertain
  operations remain local.

### 12.18 Tracked pending reviews and deferred operations

Established by EFW-032 in `publish.lua`, `publication.lua`,
`providers/github_write.lua`, and `ui/publication.lua`.

`publish.list_pending_reviews({transport, locator, account?})` reads existing
PENDING reviews and returns only those owned by the authenticated account.
`publish.create_pending({plan, selection, transport|context, review_body?,
create_new?, reuse_review_id?})`:

- revalidates the selected plan exactly like immediate submission;
- detects owned pending reviews unless explicitly reusing or explicitly creating
  a new one. Without a choice it returns `pending_review_exists` with candidates
  and writes nothing;
- begins a `p_` attempt with `mode="pending"`, `submitted=false`, intended
  event/body, selection scope, and `pending_review` identity;
- sends only selected inline comments, either as a new GitHub pending review
  (no `event` field) or into an explicitly reused pending review via
  `POST /pulls/{n}/reviews/{id}/comments`;
- acknowledges returned comment/review identities but keeps local visibility
  `local` and the attempt `pending`; independent operations (file comments,
  replies, edits, resolutions, summaries) are stored with `deferred=true` and
  are not sent.

`publish.submit_pending({attempt_id, context|transport+locator, ...})` loads the
tracked attempt, rejects non-pending or already-submitted attempts, verifies
current head/base and every stored operation payload hash against a rebuilt plan
(`plan_stale` on drift), submits the tracked review event/body via
`POST /pulls/{n}/reviews/{id}/events`, marks the attempt submitted, then claims
and executes only its deferred operations through the normal journal/adapters.
Acknowledged pending-review comments become remote-visible only after successful
submission; partial deferred failure retains acknowledged review comments and
leaves failed/uncertain operations local and inspectable.

`publication.pending_reviews`/`publish --pending` previews pending mode, shows
existing owned pending reviews with explicit reuse/new guidance, and
`publish --submit <attempt-id>` resolves the current session when `--session` is
omitted. Repeated submission is a no-op error (`invalid_state`) and sends no
second event.

### 12.19 M5 publication and recovery gate

Established by EFW-033; `--phase M5` runs EFW-028–EFW-033 plus prerequisite
regressions.

The final command/API surface exposes `publish` preview, `publish --dry-run`,
`publish --pending [--new|--reuse <id>]`, `publish --submit <attempt-id>`,
`publish --recover`, and `publish --reconcile <attempt-id> --operation <id>
[--node-id <id>|--remote-id <id>] [--evidence <text>]`. Reconcile applies
acknowledged bindings to local visibility only after an unambiguous match;
`publish --recover` converts interrupted in-flight operations to uncertain.

`publish.submit`/`create_pending` refuse to start a new plan while any journal
operation is `in_flight` or `uncertain`, returning `reconciliation_required`;
this prevents a blind retry from duplicating a remotely accepted review. After
explicit reconciliation and visibility binding, a fresh preview excludes the
reconciled feedback and republishes only remaining local drafts.

The gate scenario exercises an immediate mixed plan (inline, file, summary,
reply, owned edit, resolution) plus a second review round, a lost-response
reconcile-before-retry flow, and pending creation/submission without
`--session`. Dirty unrelated files, unrelated unselected drafts, and the local
checkout remain untouched: no commit, push, checkout, PR retarget, or implicit
cleanup occurs. These are deterministic fake-provider tests; live-provider
smoke verification remains a separate release-ticket activity.

### 12.20 Portable bundles and validated restoration

Established by EFW-034 in `export/bundle.lua`.

`efiew.bundle/1` contains source identity, a portable session document,
referenced snapshot objects (`base64`), and a canonical `content_hash`.
Export strips absolute checkout roots/owned worktree paths, validates every
repository-relative path, collects snapshot IDs from revisions, anchors,
amendments, suggestions, applications, report hashes, and reviewed fingerprints,
and fails with `missing_object` rather than silently omitting referenced
evidence. `:Review export --bundle --out <path>` and
`review-notes export --bundle --out <path>` write it.

`restore` validates schema, session schema, IDs, safe paths, object hashes, all
referenced objects, and the content hash before any session state is written.
Objects are stored first; the session state is committed last through the normal
atomic store transaction. Failures leave no new session state and only harmless
unreferenced objects.

Default restoration targets a stable distinct session identity derived from the
bundle content hash. A local bundle requires the destination repository so its
old checkout ID can be explicitly mapped to the new checkout; no binding is
created implicitly and no provider write is possible. `merge=true` is permitted
only for the same source identity and non-conflicting overlapping
revision/thread/attempt/reviewed/undo IDs; conflicts return `conflict` without
touching the destination. Results include the source→target session/checkout
mapping and object count. `:Review restore <bundle> [--merge]` and
`review-notes restore <bundle>` expose the same validation.

### 12.21 Explicit clear and garbage collection

Established by EFW-035 in `maintenance.lua` and `store.delete_session`.

`:Review clear <tombstones|resolved|all|session> [--dry-run]` previews permanent
removal, never automatic expiry. Tombstone clear removes soft-deleted threads and
comments (and matching undo entries). Resolved clear removes remote-resolved
threads but protects threads with local drafts or uncertain/in-flight publication
operations. `session` clear explicitly deletes one session directory and any
bindings pointing to it; objects/resources are left for GC. Dry-run mutates
nothing. Actual clear recomputes candidates inside the store transaction so a
new comment/undo/report cannot be erased from a stale preview.

`:Review gc [--dry-run] [--older-than <days>]` never deletes sessions. It
collects snapshot IDs reachable from every retained revision, anchor/amendment,
suggestion, application, report hash, reviewed fingerprint, and publication
attempt. Unreachable objects, clean owned worktrees, missing owned worktree
records, and `refs/review/*` refs whose session is gone become candidates.
Referenced objects, live refs, dirty worktrees, modified buffers, and
younger-than-filter resources are protected with reasons. Execution re-reads
sessions, re-inspects worktrees, re-lists refs, and re-computes object
reachability immediately before each removal; a concurrent new reference wins
and is retained. Dry-run only reports candidates. The plan reports the schema,
filter, candidates, protected reasons, and session count for deterministic
maintenance review.

### 12.22 Migrations, health, limits, and cancellation

Established by EFW-036 in `schema.lua`, `store.lua`, `health.lua`, `config.lua`,
`snapshot.lua`, and `diff.lua`.

`schema.MIGRATIONS[from]` is an explicit migration registry; no historical
product schema is invented. `schema.migrate(document)` applies registered steps,
requires the version to advance, validates the final document, and returns
`unsupported_schema` (`missing_migration=true`) or `migration_failed` without
rewriting the input. `store.migrate_session({session_id, storage_root})` takes
the store lock, refuses newer schemas, writes a `state.json.bak.<old>.<time>`
copy of the previous document, then atomically writes the migrated state. Any
step/backup/write failure leaves the previous raw document usable; retry is
explicit. `:Review migrate --session <id>` and `review-notes migrate --session
<id>` expose it.

`schema.validate_session` marks newer schemas with `read_only=true`.
`store.read_session` rejects them for mutations/session selection, while
`store.inspect_session` returns the raw document plus `read_only=true` without
touching it. Store transactions also fail before mutation, so editor and CLI
cannot write newer content. `:Review health`/`review-notes health` perform no
provider calls: they report Neovim/Git/optional-gh availability/version, config
and limits, storage existence/writability/lock status, session counts, and
invalid/newer-schema session codes. No tokens or authorization material are
read or reported. Missing `gh` is a note, not a local-review blocker.

`config.limits` bounds thread scans (`threads`), diff file scans (`files`),
snapshot bytes (`snapshot_bytes`), diff bytes (`diff_bytes`), and rendered patch
lines (`render_lines`); values must be positive integers. `api.entries` returns
`limit_exceeded` with kind/limit/actual instead of truncating. Snapshot and diff
parsers accept explicit `max_bytes`/`max_lines`/`max_files` options with the same
error. Existing async operations remain cancellable; a cancelled store
transaction returns `cancelled` and never invokes its mutation. Pending timer/job
handles are stopped by the cancellation path.

### 12.23 Explicit PR creation from pushed branches

Established by EFW-037 in `pr_create.lua` and
`providers/github.resolve_repository`.

`:Review pr-create --base <ref> --head <branch> [--title <text>] [--body
<text>] [--draft-pr] [--remote <name>|--hostname/--owner/--repo]` resolves an
explicit/derived GitHub destination, reads the remote head branch, and compares
it with the local branch when present. A missing or diverged remote branch
returns `branch_not_pushed` with the explicit `git push -u <remote> <branch>`
step and sends no push/creation mutation. Missing base/head/title are rejected
before provider reads. Ambiguous remotes return `repository_ambiguous`.

`pr_create.prepare` produces a preview containing destination/base/head/title/
body/draft plus the exact creation payload; the title/body composer and preview
buffer (`s` create, `q` cancel) never use session notes as the PR body.
Cancelling either surface creates nothing and leaves local review untouched.
`--draft-pr` only sets the provider `draft` flag; it is unrelated to pending
review semantics.

`pr_create.create` records a `pr-creations/<request-id>.json` intent before the
POST. Acknowledged creations are idempotent; a lost/uncertain response returns
`reconciliation_required` and a later retry cannot POST again until explicit
reconciliation. `reconcile_creation` can accept a locator or read the provider's
PR list for an unambiguous head/base/title match; zero/multiple matches stay
unresolved. Successful creation returns the standard PR locator only and never
publishes review feedback, runs GraphQL review mutations, pushes, or changes the
local checkout.

### 12.24 Optional previews and presentation toggles

Established by EFW-038 in `render/preview.lua`, `render/extmarks.lua`, and
`:Review toggle`.

`preview.configure` supports `off`, `virtual_text`, and `virtual_lines` (default
`virtual_lines` when a review session is active);
`:Review toggle preview` cycles them and `--value` can set an explicit mode.
`preview.render(buffer, entries, {expanded_ids?, max_lines?})` consumes only
normalized API entries. It skips deleted, ambiguous/missing/unmapped,
unavailable, and (unless enabled) resolved entries. Virtual text/line cards show
type/path/line, resolution, anchor confidence, disposition, bounded comment
bodies, and report counts. Full multi-line bodies appear only for expanded
thread IDs; ASCII output is used throughout. `config.limits.render_lines` bounds
the total card lines and the result reports `truncated=true` instead of silently
claiming completeness.

`signs` is independent of preview mode: disabling it removes extmark sign_text
while retaining optional highlights. `resolved` toggles whether resolved cards
are rendered. Previews use a separate namespace and never change source bytes,
undo state, cursor position, window options, or a user's custom statuscolumn.
`lifecycle.disable()` clears both preview and sign namespaces. `virtual_text`
shows the first visible comment body inline; `virtual_lines` shows the full card.
Off remains a fully working explicit choice, and manual narrow/wrapped-window
visual checks remain a release-checklist activity.

### 12.25 Optional Snacks picker adapter

Established by EFW-039 in `pickers/init.lua` and `pickers/snacks.lua`.

`ui.picker` is `native` (default) or `snacks`. Setup never requires Snacks and
creates no picker resources. `pickers.select(items, opts, on_select)` lazily
loads the Snacks adapter only for a picker action that requests it; unavailable
or incompatible `snacks.picker.pick` falls back to `vim.ui.select` and returns
`fallback_reason={code="picker_unavailable", message="…"}` for explicit
explanation. Native selection remains fully functional with the dependency
absent.

`pickers.items(entries, filters)` filters the same normalized entry fields as
the builtin surfaces (`resolution`, `path`, `type`, `draft_only`) and exposes
identity/text/domain entry, enabled/disabled action sets, and a source-aware
`target={path,line}`. `pickers.actions`/`invoke` route only enabled action IDs
through caller-supplied domain handlers; disabled actions return `invalid_action`
with the domain disabled reason, so a picker never bypasses suggestion,
publication, or lifecycle guards. Picker callbacks only select/invoke; they do
not write store tables. `pickers.close_all`/`lifecycle.disable()` close owned
Snacks handles, while native `vim.ui.select` owns no efiew resources.

## 13. Headless harness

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
