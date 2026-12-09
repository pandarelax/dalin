# efiew.nvim

Native code review and conversations for Neovim. Drafts and conversations stay
local until you explicitly export or publish them; source bytes are never rewritten
by previews, and no review action pushes, checks out, retargets, or submits
feedback implicitly.

Implemented through EFW-039 (M0–M5 gates and the M6 feature set): local review,
agent hand-off CLI, GitHub read/import, suggestions and owned worktrees, explicit
publication with durable recovery, pending reviews, PR creation, bundles,
maintenance, migrations/health/limits, previews, and an optional Snacks picker.

- Product specification: [docs/design/efiew.md](docs/design/efiew.md)
- Implementation tickets: [docs/design/efiew-implementation/README.md](docs/design/efiew-implementation/README.md)
- Shared contracts: [docs/contracts.md](docs/contracts.md)
- Vim help: [doc/efiew.txt](doc/efiew.txt)
- Release evidence and current verdict: [docs/release-evidence.md](docs/release-evidence.md)

## Requirements

- Neovim 0.12+
- Git
- Lua only; no plugin manager or required third-party runtime dependency
- `gh` is optional and used only by explicit `pr`, `import`, `publish`, and
  `pr-create` workflows

## Setup

```lua
require("review").setup({
  storage = { root = nil }, -- nil: <git-common-dir>/review
  ui = {
    signs = true,
    preview = "virtual_lines",        -- off | virtual_text | virtual_lines
    picker = "native",      -- native | snacks
  },
  actor = { name = "reviewer", kind = "human" },
  limits = {
    threads = 10000,
    files = 10000,
    snapshot_bytes = 10 * 1024 * 1024,
    diff_bytes = 20 * 1024 * 1024,
    render_lines = 20000,
  },
})
```

`setup()` only validates configuration and registers commands. It creates no
windows, mappings, namespaces, files, jobs, network requests, or picker
resources. Snacks is loaded lazily only when selected.

## Quick start

```vim
:Review start
:Review comment
:Review thread
:Review suggest
:Review reviewed
:Review export --json --out review.json
:Review disable
```

GitHub read workflow:

```vim
:Review pr 42
:Review import
:Review diff
:Review publish --dry-run
:Review publish
```

Pending review and PR creation are separate explicit actions:

```vim
:Review publish --pending
:Review publish --submit <attempt-id>
:Review pr-create --base main --head feature --title "My change" --body "Details"
```

PR creation never pushes; if the head branch is not available remotely, efiew
reports the exact `git push -u` step.

## Command families

- Local: `start`, `sessions`, `enable`, `disable`, `target`, `refresh`, `comment`,
  `suggest`, `apply`, `thread`, `threads`, `find`, `reply`, `resolve`, `reopen`,
  `reanchor`, `next`, `prev`, `files`, `hunks`, `diff`, `explorer`, `reviewed`,
  `delete`, `undo`, `export`, `restore`, `toggle`, `clear`, `gc`, `health`,
  `migrate`, `help`, `status`, `close`.
- Network: `pr`, `import`, `publish`, `pr-create`.
- Agent CLI: `bin/review-notes {sessions,show,add,reply,report,export,health,migrate,restore}`.

See [doc/efiew.txt](doc/efiew.txt) for full flags and behavior.

## Publication and recovery

Publication shows a selectable preview and sends only explicitly selected
operations. Inline comments are one review batch; summaries, file comments,
replies, edits, and resolutions are explicitly independent. `--dry-run` performs
no mutation. Changed head/base or payload invalidates the plan.

The durable journal records planned/in-flight/acknowledged/uncertain/failed
operations. A lost response is `uncertain`; reconcile with a stable remote identity
before another plan is allowed. Pending reviews track their review ID and defer
independent operations until explicit submission.

## Agent hand-off

The headless CLI uses the same store/API and never opens UI, publishes, applies
code, starts agents, or deletes sessions. Agent reports are attributed evidence
and never resolve feedback automatically.

```bash
bin/review-notes show --session <id> --id <thread-id>
bin/review-notes add --session <id> --path src/a.lua --start-line 10 --body-file -
bin/review-notes reply --session <id> --id <thread-id> --body-file -
bin/review-notes report --session <id> --id <thread-id> --state addressed
```

## Maintenance and portability

- `export --bundle --out <path>` creates `efiew.bundle/1` including referenced
  snapshots and a content hash.
- `restore <bundle> [--merge]` validates everything before writing, maps local
  checkout identity explicitly, and refuses conflicting history.
- `clear` is explicit (`tombstones`, `resolved`, `all`, `session`); `gc` never
  deletes sessions and protects referenced objects, live refs, and dirty work.
- Newer schemas are inspectable read-only. Migrations take a backup and preserve
  the previous document on failure.
- Limits return `limit_exceeded`; cancellation returns `cancelled` without a
  partial mutation.

## Development

```bash
nvim --clean --headless -l tests/run.lua --ticket EFW-040
nvim --clean --headless -l tests/run.lua --phase M6
nvim --clean --headless -l tests/run.lua --all
nvim --clean --headless -l tests/run.lua --list
```

Manual bootstrap check:

```bash
nvim --clean -u tests/manual/init.lua
```

Automated tests use isolated temporary repositories/stores and fake provider
transports. They do not prove live GitHub behavior. The v1 release verdict is
currently blocked pending an assigned disposable owned GitHub destination and the
manual UI/lifecycle checklist; see [docs/release-evidence.md](docs/release-evidence.md).
