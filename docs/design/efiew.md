# efiew.nvim — Lean Design

efiew.nvim provides native local code review in Neovim, an agent hand-off CLI,
and explicit GitHub PR review/publishing. It uses Neovim 0.12+ and `git`; `gh`
is required only for `pr`, `import`, and `publish`, and `snacks.nvim` is an
optional picker.

## Core workflows

1. **Local review**: comment on any file line/range/file, suggest replacements
   with guarded apply and native undo, reply/edit/resolve/reopen/delete/undo,
   navigate with `:Review find` / `next` / `prev`, inspect a builtin unified
   diff, toggle reviewed marks, and render signs + virtual lines/text across all
   repo buffers.
2. **Agent hand-off**: `bin/review-notes` (`sessions`, `list`, `show`, `add`,
   `reply`, `report`, `export`) shares the same store/thread/export modules.
   Agent reports record attributed evidence and never auto-resolve threads.
   JSON (`efiew.feedback/2`) and Markdown exports are supported.
3. **GitHub PR review**: `:Review pr` resolves a PR locator, fetches read-only
   refs into `refs/efiew/pr/<n>/{head,base}`, imports paginated GraphQL review
   conversations, and activates a PR session. `:Review import` merges updates
   idempotently while preserving local drafts/edits/overrides. `:Review publish`
   builds an eligibility plan against the live PR diff, shows a selectable
   preview, and submits only checked operations. No action pushes, checks out,
   or dirties the working tree.

Out of scope: PR creation, detached worktrees, bundles/restore, GC/maintenance
planners, schema migrations, action/explorer panels, publication journals with
manual reconciliation flags, and generic provider abstraction layers.

## Module layout (~21 Lua modules)

```text
plugin/review.lua              :Review bootstrap via setup()
bin/review-notes               headless CLI launcher
lua/review/
  init.lua                     setup, active state, BufEnter/BufWritePost, stop
  config.lua                   defaults + lightweight validation
  store.lua                    IDs, timestamps, atomic JSON sessions, sha256 objects, bindings
  git.lua                      repo discovery, worktree/index/commit diffs, PR ref fetch
  anchor.lua                   capture (with context), vim.text.diff resolution, refresh
  threads.lua                  pure thread/comment/suggestion/report/reviewed/undo ops
  commands.lua                 declarative 25-action parser, flags, completion, dispatch
  actions.lua                  interactive local + PR command implementations
  render.lua                   signs, extmarks, virtual_lines/virtual_text previews
  picker.lua                   Snacks adapter with vim.ui.select fallback
  export.lua                   efiew.feedback/2 JSON and Markdown export
  cli.lua                      bin/review-notes implementation
  health.lua                   :checkhealth review
  ui/buffer.lua                shared scratch split lifecycle
  ui/composer.lua              floating cursor-anchored Markdown composer
  ui/thread.lua                thread split + buffer-local actions
  ui/diff.lua                  unified diff viewer + snapshot viewer
  ui/publish.lua               selectable publication preview split
  github/transport.lua         injectable gh api transport
  github/pr.lua                PR locator, refs, GraphQL import/merge
  github/publish.lua           eligibility plan and operation execution
```

## Engineering conventions

- Internal APIs return idiomatic Lua `value, err` (`err` concise string or nil);
  async callbacks use `callback(value, err)`. `cli.lua` wraps process JSON output.
- `require("review").setup(opts)` validates config and registers `:Review` with
  zero startup side effects (no files, autocmds, namespaces, windows, jobs, or
  network).
- UX is quiet: notifications only on meaningful state transitions or errors.
- No external runtime dependencies beyond Neovim 0.12+ and `git`.
- Original anchors are immutable; snapshot bytes live under
  `<store>/objects/<sha256>` so `vim.text.diff` always has ground truth.
- Modules stay focused; no redundant facade or normalization layers.

## Storage (schema = 2)

Store lives under `<git-common-dir>/review/` or `config.storage.root`:

- `bindings/<checkout-id>.json` — `{ session_id, branch, detached, root, updated_at }`
- `objects/<sha256>` — raw file/buffer bytes by content hash
- `sessions/<id>.json` — compact session document:

```json
{
  "schema": 2,
  "id": "s_...",
  "name": "review main",
  "created_at": "2026-12-14T18:00:00Z",
  "updated_at": "2026-12-14T18:05:00Z",
  "source": {
    "kind": "local",
    "root": "/abs/repo",
    "checkout_id": "...",
    "branch": "main",
    "detached": false,
    "content_source": "worktree",
    "base_ref": "HEAD",
    "policy": "direct",
    "pr": null
  },
  "revision": 1,
  "threads": [],
  "reviewed": {},
  "undo": []
}
```

PR sessions set `source.kind = "pr"`, `source.content_source = "pr"`, and
`source.pr = { hostname, owner, repo, number, title, state, head_oid, base_oid,
head_ref, base_ref, fetched_head_ref, fetched_base_ref }`.

Threads store an anchor with immutable `original` evidence (path, snapshot id,
line range, selected lines, context before/after) and a separately resolved
`current` location (`exact`, `mapped`, `ambiguous`, `missing`, `outdated`).
Suggestions hold original/replacement lines and an original-content hash so apply
is rejected when live lines changed.

## Command and UI surface

25 `:Review` actions: `start`, `stop`, `status`, `sessions`, `comment`, `suggest`,
`apply`, `thread`, `reply`, `resolve`, `reopen`, `delete`, `undo`, `find`, `next`,
`prev`, `diff`, `refresh`, `reviewed`, `toggle`, `export`, `help`, `pr`, `import`,
`publish`, plus aliases `disable -> stop`, `threads -> find`.

- Composer: `<C-s>` save, normal `q`/`<Esc>` close (prompt when modified).
- Thread split: `r` reply, `e` edit, `x` resolve/reopen, `a` apply, `d` delete,
  `g` jump, `q` close, `?` help.
- Diff viewer: `]h`/`[h`, `c` comment, `s` suggest, `<CR>` jump, `q` close.
- Publish preview: `Space` toggle, `a`/`n` select all/none, `<CR>`/`s` submit,
  `q` cancel.

Network boundaries: only `pr` (without `--cached`), `import`, and `publish`
invoke `gh`/network. Everything else is offline. Publishing validates anchor
ranges against live PR patch hunks, blocks off-diff/old-side suggestion items,
batches inline comments into one review request, falls back to fetching review
comments when needed, and persists returned remote IDs immediately after each
acknowledgement so retries do not double-post.
