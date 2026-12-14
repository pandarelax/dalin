# efiew.nvim

Lean native code review for Neovim. Leave line, range, and file comments on any
repository file, hand feedback to an agent through a headless CLI, and review
GitHub PRs with explicit read/import/publish actions. Local drafts and previews
never touch source files, and no action performs implicit network calls, pushes,
or branch checkouts.

## Requirements

- Neovim **0.12+** (uses builtin `vim.text.diff`)
- `git`
- Optional: `gh` for GitHub PR review (`:Review pr`, `import`, `publish`)
- Optional: `snacks.nvim` for the picker (`ui.picker = "snacks"`)

## Setup

```lua
require("review").setup({
  storage = { root = nil },        -- nil => <git-common-dir>/review
  ui = {
    signs = true,
    preview = "virtual_lines",     -- virtual_lines | virtual_text | off
    picker = "native",             -- native | snacks
  },
  actor = { name = "reviewer", kind = "human" },
  context_lines = 3,
  max_render_lines = 20000,
})
```

`setup()` validates configuration and registers `:Review`. It creates no files,
autocmds, namespaces, windows, jobs, or network calls until an action runs.

## Quick start

### Local review

```vim
:Review start
:Review comment                 " comment cursor line or visual range
:Review comment --file          " file-level comment
:Review suggest                 " suggest a code replacement
:Review apply --id <thread-id>  " guarded apply (native u undo)
:Review thread                  " open thread split at cursor
:Review find                    " picker over open threads
:Review next                    " / :Review prev
:Review diff                    " builtin unified diff viewer
:Review reviewed                " toggle reviewed mark for current file
:Review refresh                 " re-resolve anchors against current files
:Review export --json --out review.json
:Review stop
```

Thread splits support `r` reply, `e` edit, `x` resolve/reopen, `a` apply,
`d` delete, `g` jump, `q` close, `?` help. The composer uses `<C-s>` to save and
normal `q` / `<Esc>` to close (prompting when modified). The diff viewer supports
`]h`/`[h`, `c` comment, `s` suggest, `<CR>` jump, `q` close.

### Agent hand-off

`bin/review-notes` is a clean-headless CLI sharing the same store and domain
modules as the editor. It never opens UI, invokes `gh`, edits files, or resolves
threads.

```bash
bin/review-notes sessions --repo .
bin/review-notes list --repo . --all
bin/review-notes show --repo . --id <thread-id>
bin/review-notes add --repo . --path src/app.lua --start-line 5 --end-line 7 --body "Please refactor"
bin/review-notes reply --repo . --id <thread-id> --body-file - < note.md
bin/review-notes report --repo . --id <thread-id> --state addressed --body "Done"
bin/review-notes export --repo . --json --all
bin/review-notes export --repo . --md --all --out feedback.md
```

`report` records `addressed`, `needs_clarification`, or `declined` evidence and
never auto-resolves a thread. CLI output is JSON on stdout (or Markdown with
`export --md`); errors are `{"ok":false,"error":"..."}` on stderr with exit 1, or
exit 2 for usage/flag errors.

### GitHub PR review

```vim
:Review pr 42                   " number, #42, or full PR URL; --cached offline
:Review import                  " merge remote updates into the PR session
:Review diff                    " inspect fetched base/head snapshots
:Review publish --dry-run       " eligibility plan without mutations
:Review publish                 " selectable preview then explicit submit
:Review publish --approve --body "Looks good"
```

`:Review pr` fetches read-only refs into `refs/efiew/pr/<n>/{head,base}` and
never checks out or dirties the working tree. Publish can submit inline comment
batches, file comments, replies, edits, and resolve/unresolve operations; the
preview split uses `Space` to toggle, `a`/`n` select all/none, `<CR>`/`s`
submit, and `q` cancel.

## `:Review` actions (25 + aliases `disable` -> `stop`, `threads` -> `find`)

| Action | Flags | Purpose |
| --- | --- | --- |
| `start` | `--new --name <str> --base <ref> --source <str>` | Start or resume local session |
| `stop` | | Stop UI and clear overlays (`disable`) |
| `status` | | Concise active session summary |
| `sessions` | `<id>` | List or switch sessions |
| `comment` | `--file --type <str> --body <str>` | Add comment at cursor/range or file |
| `suggest` | `--body <str>` | Suggest replacement for selection |
| `apply` | `--id <str>` | Apply a suggestion to the buffer |
| `thread` | `--id <str>` | Open thread at cursor |
| `reply` | `--id <str> --body <str>` | Reply to thread |
| `resolve` | `--id <str>` | Resolve thread |
| `reopen` | `--id <str>` | Reopen thread |
| `delete` | `--id <str>` | Soft-delete thread |
| `undo` | | Undo last thread deletion |
| `find` | `--all --resolved --addressed` | Pick threads (`threads`) |
| `next` / `prev` | `--all` | Navigate threads in path/line/id order |
| `diff` | `--base <ref> --staged` | Open builtin unified diff viewer |
| `refresh` | | Re-resolve thread anchors |
| `reviewed` | | Toggle reviewed mark for current file |
| `toggle` | `<preview\|signs\|resolved>` | Toggle preview mode/signs/resolved visibility |
| `export` | `--json --md --out <path> --all --path <p>` | Export feedback |
| `help` | | Show command list |
| `pr` | `--cached --remote <name>` | Open a GitHub PR (`<number\|url>`) |
| `import` | | Import updates for active PR session |
| `publish` | `--approve --request-changes --comment --pending --dry-run --body <str>` | Preview/publish PR feedback |

## Development

```bash
nvim --clean --headless -l tests/run.lua
nvim --clean --headless -l tests/run.lua --filter store
nvim --clean --headless -u tests/manual/init.lua
```

See `doc/efiew.txt` (`:help efiew`) and `docs/design/efiew.md` for design details.
