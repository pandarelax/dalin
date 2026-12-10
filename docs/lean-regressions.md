# Lean-patch regression matrix (LP-00)

Recorded at LP-00. This is a working ledger, not a claim that the fixes exist.
`tests/regressions/lean_probe.lua` reproduces the executable red rows. Rows not
yet executable are recorded from current code paths and must gain a real
command/composer/CLI/mapping probe with their owning patch. Do not convert these
into skips or expected-failure labels in the normal suite.

| # | Scenario | Expected | LP-00 observed / probe | Owner |
| ---: | --- | --- | --- | --- |
| 1 | Suggest, edit composer, save | Capture original buffer/range before composing; persist exactly one suggestion against the source. | **FIXED LP-01:** see `lean_001` suggestion test; the probe now prints `persisted`. | LP-01, LP-02 |
| 2 | Start panel `c`/`d`, diff `c`/visual comment, thread apply | Real handlers/actions operate on the intended source without caller-injected callbacks. | **Code-inspected:** `local.start` opens the panel with `handlers = {}`; several "not wired yet" paths remain. Probe lands with LP-07. | LP-01, LP-07 |
| 3 | Comment on unchanged/unsaved code, restart, change/delete file, bundle/restore | Referenced original bytes are stored and survive restart/file changes; bundle restores them. | **FIXED LP-02:** command/UI capture stores referenced objects; `lean_002` covers unchanged + unsaved + bundle. Low-level API callers must pass `snapshots`. | LP-02 |
| 4 | Insert above a comment, refresh/navigate; delete/repeat text | Mapped current line is updated; ambiguity becomes uncertain; original line stays historical. | **PARTIAL LP-03:** local refresh now re-resolves all anchors through the builtin-diff coordinator; provider import still uses its remote merge path. | LP-03 |
| 5 | Select another session/repository/PR while UI active | Store, binding, actor, source, and lifecycle all refer to the selected context. | **PARTIAL LP-01:** command session selection is tested; PR/open and full attached-UI switching remain for LP-05/LP-07. | LP-01, LP-07 |
| 6 | `review-notes show --session <id> --id <thread>` from repo | Discover the store from the repository when `--session` is supplied. | **FIXED LP-01:** see `lean_001` CLI test; the probe now prints `discovered`. | LP-01 |
| 7 | `Review pr`, `import`, `pr --cached`, `diff`, `pr --worktree` | Commands share context; `pr` selects/activates; import gets repository/session; cached/diff/worktree honor explicit source. | **PARTIAL LP-01:** import now discovers context (`not_found` at provider boundary for the fake session in the probe); PR activation/flag command probes remain for LP-05. | LP-01, LP-05 |
| 8 | Recorded `gh api graphql` argv/body | Required variables are typed variables or JSON stdin, never a string variable named `variables`. | **FIXED LP-05:** typed JSON stdin and GraphQL error handling are tested in `lean_005`. | LP-05 |
| 9 | Documented review-create response without `data.comments` | Bind via the documented review response + comment listing, not a fake-only `comments` field. | **FIXED LP-05:** documented review response + separate comment listing binds identities in `lean_005`. | LP-05 |
| 10 | Pending-comment append, submit/reuse, review with zero inline comments | Use supported pending-comment operations; send selected event/summary; preserve deferred independent actions. | **PARTIAL LP-05:** review-create binding is fixed; pending-comment endpoint verification and the unified immediate/pending executor remain for LP-06. | LP-05, LP-06 |
| 11 | Remote success with lost response or failed local ack; edit during request | Keep uncertainty/remote identity and sent-body evidence; never acknowledge newer text or blindly retry. | **Code-inspected/partially covered:** journal uncertainty exists, but acknowledgement uses current text at apply time and retry guards are incomplete. Probe lands with LP-06. | LP-06 |
| 12 | Custom actor/storage config, invalid/irrelevant flags, newer schema | Honor configured defaults, reject invalid inputs, keep newer schema read-only. | **PARTIAL LP-04:** config actor/storage normalization and newer/duplicate schema boundaries are tested; per-action ignored-flag enforcement still depends on the LP-01 action table. | LP-01, LP-04 |
| 13 | Concurrent editor/CLI writes; short write/flush/rename/lock failure | Complete atomic state; short writes consume the remaining suffix; one client cannot overwrite/release another's lock. | **PARTIAL LP-02:** byte I/O is centralized and short writes are tested; concurrent multi-client/lock fault probes remain for LP-04/LP-08. | LP-02, LP-04 |
| 14 | Fresh-process setup; dirty close/disable; branch/PR-head changes | No eager namespaces/windows/jobs; preserve dirty source/composer/worktree edits and ownership rules. | Existing EFW-001/EFW-026 tests cover the green baseline; fresh-process command probes remain for LP-07. | LP-07 |
| 15 | GC/clear/restore with live history, unknown/corrupt sessions, dirty worktrees | Preserve referenced evidence/resources; explain refusals; dry-run mutates nothing. | Existing EFW-034/EFW-035 tests pass; unknown/corrupt concurrent probes land with LP-02/LP-08. | LP-02, LP-08 |
| 16 | Native picker/Snacks formatter; comments-only virtual preview | Preserve current output and builtin fallback without optional dependencies. | **GREEN baseline:** EFW-038/EFW-039 pass (comments-only preview, Snacks highlight chunks, native fallback). Keep as regression requirement. | LP-07, LP-08 |

## Reproduce red rows

```bash
nvim --clean --headless -l tests/regressions/lean_probe.lua
```

Recorded LP-00 output:

```text
LP-05 GraphQL variables: expected typed variables or JSON stdin; observed variables=<encoded string>
LP-05 review-create binding: expected acknowledged/bound comment identity; observed missing_response_binding
LP-01 CLI explicit session discovery: expected discover store from repo; observed invalid_config
LP-01 suggestion composer: expected one persisted suggestion; observed not persisted
LP-01 import context discovery: expected discover repository/session; observed invalid_request
LP-02 unstored unchanged anchor: expected bundle contains referenced object; observed missing_object
```

## Fix-and-promote rule

Each row's owning patch must:

1. Add a real failing test at the same boundary as the observed failure.
2. Fix the production path and delete the superseded path in the same patch.
3. Move the scenario into the normal behavior suite with a stable tag; the
   standalone probe may remain as a fresh-process smoke, but it is not the
   completion evidence.
4. Never mark the row skipped, expected-failure, or "verified by docs/fake only"
   when the required boundary is a real command/composer/CLI/mapping.
