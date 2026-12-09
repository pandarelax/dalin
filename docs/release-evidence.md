# efiew v1 release evidence

Status: **BLOCKED pending live-provider smoke and manual UI/lifecycle checklist.**

No disposable owned GitHub destination was assigned, so no live mutation was
attempted. Fake-provider tests and documentation are not represented as live
verification.

## Automated evidence

| Requirement | Evidence | Result |
| --- | --- | --- |
| Schema, IDs, snapshots, anchors | `EFW-001`–`EFW-006`, M0 | pass |
| Domain API, commands, composer, diff, overlays, navigation | `EFW-007`–`EFW-013`, M1 | pass |
| GitHub transport, PR snapshots, conversations, merges, read-only PR integration | `EFW-014`–`EFW-018`, M2 | pass |
| Agent reports, reviewed marks, export, CLI, human-agent round | `EFW-019`–`EFW-023`, M3 | pass |
| Suggestions, guarded apply, owned worktrees, editable PR integration | `EFW-024`–`EFW-027`, M4 | pass |
| Publication eligibility/plans, journal/recovery, writes, preview/selection, pending reviews, M5 gate | `EFW-028`–`EFW-033`, M5 | pass |
| Bundles/restore, clear/GC, migrations/health/limits/cancellation, PR creation, previews, Snacks fallback | `EFW-034`–`EFW-039`, M6 | pass |
| All-ticket regression suite | `--all` | 148 passed, 0 failed |
| M6 phase suite | `--phase M6` | 23 passed, 0 failed |

Commands run:

```bash
nvim --clean --headless -l tests/run.lua --ticket EFW-040
nvim --clean --headless -l tests/run.lua --phase M6
nvim --clean --headless -l tests/run.lua --all
```

## Manual evidence

| Walkthrough | Result |
| --- | --- |
| Local review: start/comment/thread/reply/reviewed/export/toggle/disable | not run in this session |
| Agent CLI round trip with real editor buffer and external process | not run in this session |
| PR read/import/cached/offline refresh | not run in this session |
| Narrow/wrapped virtual previews, long Markdown, ASCII, statuscolumn coexistence | not run in this session |
| Dirty/unsaved source and worktree lifecycle | not run in this session |
| Bundle restore into a second clone | not run manually in this session |
| Snacks absent path | automated only; no Snacks installed |
| Snacks present path | not run; adapter tested with a fake boundary only |

## Live-provider evidence

| Flow | Result |
| --- | --- |
| Existing disposable PR inline/context/file/suggestion/reply/edit/resolve | blocked: no assigned destination |
| Pending review create/reuse/submit | blocked: no assigned destination |
| Lost-response/reconciliation against real API | blocked: no assigned destination |
| PR creation from a pushed disposable branch | blocked: no assigned destination |
| Cleanup of only created test artifacts | blocked: no writes performed |

## Release verdict

**BLOCK** until:

1. An explicitly assigned disposable owned GitHub repository/PR/branch is
   available.
2. The opt-in live smoke is run with exact endpoint/API-version observations and
   cleanup restricted to created artifacts.
3. The manual local/agent/PR and visual checklist is completed with optional
   dependencies absent and, separately, Snacks present if available.

No release, tag, push, install, or dotfiles/Nix change is part of this evidence.
