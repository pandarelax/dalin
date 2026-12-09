# V1 requirement and command coverage

This is the delegation coverage map for [efiew.md](../efiew.md). Entries identify implementation ownership and acceptance gates; no row claims that implementation is complete. Read [the executor guide](README.md#executor-guide) before dispatch.

## Product behavior ownership

| Requirement / source | Primary tickets | Acceptance gate |
| --- | --- | --- |
| Arbitrary unchanged/untracked/ignored-explicit code annotations; clean repo start (§1, §4) | [002](tickets/EFW-002.md), [005](tickets/EFW-005.md), [007](tickets/EFW-007.md), [009](tickets/EFW-009.md) | [EFW-013](tickets/EFW-013.md) |
| Stable source/session identity, per-checkout bindings, branch/detached/relocation selection (§5) | [002](tickets/EFW-002.md), [005](tickets/EFW-005.md) | [EFW-006](tickets/EFW-006.md) |
| Worktree/index/commit sources, base lenses, pinned OIDs, unborn/special-file handling (§5–6) | [002](tickets/EFW-002.md), [005](tickets/EFW-005.md) | [EFW-006](tickets/EFW-006.md) |
| Schema, independent state dimensions, IDs, original evidence, newline fidelity (§7) | [003](tickets/EFW-003.md), [007](tickets/EFW-007.md) | [EFW-006](tickets/EFW-006.md), [EFW-013](tickets/EFW-013.md) |
| Atomic documents, concurrent writes, request deduplication, locks, crash recovery (§10) | [004](tickets/EFW-004.md) | [EFW-006](tickets/EFW-006.md), [EFW-023](tickets/EFW-023.md) |
| Conservative range mapping, ambiguity, old-side versions, reattachment (§8) | [006](tickets/EFW-006.md), [007](tickets/EFW-007.md), [011](tickets/EFW-011.md) | [EFW-013](tickets/EFW-013.md) |
| Comment/reply/edit/resolve/reopen/delete/undo native conversations (§4, §7) | [007](tickets/EFW-007.md), [009](tickets/EFW-009.md) | [EFW-013](tickets/EFW-013.md) |
| Builtin diff/row mapping/context expansion/full snapshots/deleted files (§6) | [010](tickets/EFW-010.md) | [EFW-013](tickets/EFW-013.md), [EFW-018](tickets/EFW-018.md) |
| Unsaved source evidence, save/discard/external changes, offline refresh (§5, §8) | [011](tickets/EFW-011.md) | [EFW-013](tickets/EFW-013.md), [EFW-023](tickets/EFW-023.md) |
| Quiet setup, scoped activation, teardown/cancellation, conditional option restore (§11) | [001](tickets/EFW-001.md), [008](tickets/EFW-008.md) | [EFW-013](tickets/EFW-013.md), [EFW-033](tickets/EFW-033.md), [EFW-040](tickets/EFW-040.md) |
| Action discovery, explorer, navigation, signs, vim.ui fallback (§4, §11, §13) | [012](tickets/EFW-012.md) | [EFW-013](tickets/EFW-013.md) |
| Normalized API, structured errors, events, capabilities, extension contracts (§13) | [001](tickets/EFW-001.md), [007](tickets/EFW-007.md), [008](tickets/EFW-008.md); each later owner extends its feature contract | All phase gates; final [EFW-040](tickets/EFW-040.md) |
| Explicit GitHub destination/host/fork resolution, injectable transport, offline boundaries (§15) | [014](tickets/EFW-014.md) | [EFW-018](tickets/EFW-018.md) |
| Read-only PR refs/snapshots, verified OIDs, retained source revisions (§15) | [015](tickets/EFW-015.md) | [EFW-018](tickets/EFW-018.md) |
| Complete nested pagination, IDs, authors, summaries/activity, unavailable history (§15) | [016](tickets/EFW-016.md) | [EFW-018](tickets/EFW-018.md) |
| Re-import, local drafts/edits/overrides/tombstones, remote conflicts, force-push (§15) | [017](tickets/EFW-017.md) | [EFW-018](tickets/EFW-018.md), [EFW-033](tickets/EFW-033.md) |
| Agent replies/reports, historical disposition, human final resolution (§4, §14) | [019](tickets/EFW-019.md), [022](tickets/EFW-022.md) | [EFW-023](tickets/EFW-023.md) |
| Reviewed marks for diff/unchanged code and explicit invalidation (§7) | [020](tickets/EFW-020.md) | [EFW-023](tickets/EFW-023.md) |
| Versioned JSON/Markdown feedback, off-diff context, generation/content evidence (§14) | [021](tickets/EFW-021.md) | [EFW-023](tickets/EFW-023.md) |
| Clean-headless launcher, cwd-independent runtime, stdout/stderr/hash checks (§14) | [022](tickets/EFW-022.md) | [EFW-023](tickets/EFW-023.md) |
| Suggestion payloads, reply suggestions, preview, conservative remote parsing (§7, §9, §15) | [024](tickets/EFW-024.md) | [EFW-027](tickets/EFW-027.md) |
| Guarded apply, exact-byte validation, unsaved edits, undo/redo, application recovery (§9) | [025](tickets/EFW-025.md) | [EFW-027](tickets/EFW-027.md) |
| Owned editable PR worktrees, dirty close, head updates, no hooks/install (§15) | [026](tickets/EFW-026.md) | [EFW-027](tickets/EFW-027.md) |
| Actual PR diff eligibility/context/file subjects, summary alternatives, head changes (§15) | [028](tickets/EFW-028.md) | [EFW-033](tickets/EFW-033.md) |
| Per-operation journal, partial success, uncertain outcome, no blind retries (§15) | [029](tickets/EFW-029.md), [030](tickets/EFW-030.md) | [EFW-033](tickets/EFW-033.md) |
| Reviews/replies/owned edits/resolutions and endpoint-specific ID binding (§15) | [030](tickets/EFW-030.md) | [EFW-033](tickets/EFW-033.md) |
| Explicit publication selection/privacy, preview, dry-run, independent operation timing (§15) | [031](tickets/EFW-031.md) | [EFW-033](tickets/EFW-033.md) |
| Pending review create/reuse/submit and deferred independent operations (§15) | [032](tickets/EFW-032.md) | [EFW-033](tickets/EFW-033.md) |
| Portable bundles, schema/hash validation, explicit restore/rebind/merge (§10, §14) | [034](tickets/EFW-034.md) | [EFW-040](tickets/EFW-040.md) |
| Clear/GC previews, reachability, dirty/foreign-resource protection, no expiry (§10) | [035](tickets/EFW-035.md) | [EFW-040](tickets/EFW-040.md) |
| Migrations, newer-schema read-only, offline health, limits/cancellation (§7, §19) | [036](tickets/EFW-036.md) | [EFW-040](tickets/EFW-040.md) |
| PR creation from pushed commits only, explicit body/draft-PR, no note leakage (§15) | [037](tickets/EFW-037.md) | [EFW-040](tickets/EFW-040.md) |
| Optional preview modes/toggles/resolved visibility and bounded rendering (§11) | [038](tickets/EFW-038.md) | [EFW-040](tickets/EFW-040.md) |
| Optional Snacks picker adapter with native fallback (§3, §13, §17) | [039](tickets/EFW-039.md) | [EFW-040](tickets/EFW-040.md) |
| User documentation, all-suite coverage, manual UI, actual owned-PR smoke (§18–20) | [040](tickets/EFW-040.md) | [EFW-040](tickets/EFW-040.md) |

## Every command family has an owner

The feature ticket delivers its handler; the listed gate integrates it into the shared dispatcher. Lifecycle/parser scaffolding belongs to EFW-008. A handler cannot report success before its feature is implemented.

| Command family from §12 | Feature owner | Integration gate |
| --- | --- | --- |
| start / start --commit / sessions / target | EFW-005, EFW-008 | EFW-013 |
| refresh | EFW-011 | EFW-013; cached PR checks EFW-018 |
| comment / thread / reply / resolve / reopen / reanchor | EFW-007, EFW-009 | EFW-013 |
| next / prev / threads / files / hunks / explorer / help | EFW-010, EFW-012 | EFW-013 |
| diff | EFW-010 | EFW-013 |
| reviewed | EFW-020 | EFW-023 |
| suggest | EFW-024 | EFW-027 |
| apply | EFW-025 | EFW-027 |
| delete / undo | EFW-007, EFW-009 | EFW-013 |
| export --json / --md / --out | EFW-021 | EFW-023 |
| export --bundle / restore | EFW-034 | EFW-040 |
| enable / disable / attach / detach / close | EFW-008; dirty-worktree extension EFW-026 | EFW-013, EFW-027 |
| toggle signs / resolved | EFW-012; final completeness EFW-038 | EFW-013, EFW-040 |
| toggle preview | EFW-038 | EFW-040 |
| pr / pr --cached / import | EFW-014–017 | EFW-018 |
| pr --worktree | EFW-026 | EFW-027 |
| publish / --dry-run / review event flags | EFW-028–031 | EFW-033 |
| publish --pending / --submit | EFW-032 | EFW-033 |
| pr-create / --draft-pr | EFW-037 | EFW-040 |
| clear / gc / --dry-run / --older-than | EFW-035 | EFW-040 |
| health | EFW-036 | EFW-040 |
| review-notes sessions/list/show/add/reply/report/export and shared flags | EFW-022; report/export contracts EFW-019/021 | EFW-023 |

## State and contract notes

- Suggestion data is modelled by EFW-003, authored/parsed by EFW-024, applied by EFW-025, and published only through EFW-028–033.
- Agent report data is modelled by EFW-003, operated on by EFW-019, exported by EFW-021, and exposed in CLI by EFW-022. Applying a suggestion uses the same report semantics.
- Per-comment remote bindings are modelled by EFW-003, populated by import EFW-016/017, and acknowledged through journal-controlled publication EFW-029/030.
- Every phase includes focused tests and a gate. EFW-040 verifies complete coverage; it does not postpone correctness or invent missing feature tests at release time.
- Real API smoke requires an assigned disposable owned destination; every other suite defaults to fake providers and isolated Git remotes.

## Deferred scope

No v1 ticket implements non-Git folders, other providers, general issue-style PR discussion, automatic agents, live team synchronization, automatic push/retarget, environment setup hooks, remote deletion, partial-column suggestions, or commit-by-commit review. Extra picker adapters beyond the planned Snacks integration, advanced statuscolumn lanes, and side-by-side/third-party viewers stay in M7. They do not block the v1 gates.
