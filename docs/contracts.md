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

## 8. Persistence and network boundaries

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

## 9. Editor lifecycle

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

## 10. Headless harness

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
