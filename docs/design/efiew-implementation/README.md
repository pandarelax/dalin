# efiew.nvim implementation tickets

This pack turns [efiew.md](../efiew.md) into **7 ordered phases and 40 executor-ready v1 tickets**. Every ticket has scope, dependencies, concrete steps, downstream contracts, acceptance criteria, validation, exclusions, and hand-off requirements.

All specifications are ready. **Implementation has not started.** Only EFW-001 has no implementation dependencies; it needs the destination plugin checkout assigned. Later tickets become executable after their prerequisites are accepted. These are local ticket files, not issues created in an external tracker.

## Start here

1. Assign `<PLUGIN_ROOT>`, an isolated checkout for the future plugin, and a base branch. The current dotfiles repository holds planning artifacts only.
2. Delegate [EFW-001](tickets/EFW-001.md) with [the executor guide](#executor-guide) and the [product spec](../efiew.md).
3. Continue through the dependency table below. Accept each phase gate before starting the next phase.
4. Return ticket evidence after each task; do not automatically continue to another ticket.

The product spec remains authoritative. These tickets make implementation order and integration ownership concrete without changing the product scope. Optional M7 polish remains deferred; it is not a v1 release dependency.

## Phases

| Phase | Tickets | Required gate | Result |
| --- | --- | --- | --- |
| [M0 — Domain and durable evidence](phases/M0.md) | EFW-001–EFW-006 (6) | [EFW-006](tickets/EFW-006.md) | A reliable repository/session/snapshot/store/anchor foundation. |
| [M1 — Native local review](phases/M1.md) | EFW-007–EFW-013 (7) | [EFW-013](tickets/EFW-013.md) | A complete comment/reply/review loop in normal Neovim buffers and the builtin diff. |
| [M2 — Read-only GitHub review](phases/M2.md) | EFW-014–EFW-018 (5) | [EFW-018](tickets/EFW-018.md) | PR snapshots and imported conversations use the same native commenting experience. |
| [M3 — Human–agent review rounds](phases/M3.md) | EFW-019–EFW-023 (5) | [EFW-023](tickets/EFW-023.md) | An external agent can consume feedback, reply/report, and return work for reviewer verification. |
| [M4 — Suggestions and editable PR worktrees](phases/M4.md) | EFW-024–EFW-027 (4) | [EFW-027](tickets/EFW-027.md) | Local and PR suggestions share a guarded replacement/apply loop. |
| [M5 — Explicit GitHub publication](phases/M5.md) | EFW-028–EFW-033 (6) | [EFW-033](tickets/EFW-033.md) | Selected drafts publish through a validated, recoverable immediate/pending review plan. |
| [M6 — Release completeness](phases/M6.md) | EFW-034–EFW-040 (7) | [EFW-040](tickets/EFW-040.md) | Restorable/maintainable review state, documented workflows, and evidenced local/GitHub support. |

## Executor guide

### Inputs and destination

The delegator supplies the ticket ID, target plugin checkout, base branch/accepted prerequisite commits, and any explicitly required external test destination. An implementation executor reads this guide, its ticket, the linked source sections, and applicable instructions in the assigned checkout.

EFW-001 copies `efiew.md` and the complete `efiew-implementation/` directory side by side under `<PLUGIN_ROOT>/docs/design/` so relative links remain valid. Plugin code belongs under `<PLUGIN_ROOT>` as described in the product layout. Do not implement under dotfiles `files/nvim/`, edit Nix configuration, install the plugin, create remote issues/repos, push branches, or publish a release as a side effect of a ticket.

The plan uses `review` as Lua namespace, `:Review` as command, and `review-notes` as launcher. Routine implementation choices inside these contracts belong to the executor. Product changes or conflicting source requirements must be surfaced explicitly rather than silently reinterpreted.

### Shared interface conventions

EFW-001 writes these conventions into `docs/contracts.md` and subsequent tickets extend their owned contract sections before integration:

- Synchronous results use `{ ok = true, value = ... }` or `{ ok = false, error = { code, message, details } }`. Preserve stable error codes and actionable context; never use an empty success for unavailable functionality.
- Operations involving processes or bounded lock waits use an exactly-once completion callback and return a cancellation handle. Tests must await them with bounded timeouts; rendering code never blocks on a subprocess.
- Public request filters use `session = <id>` as in the product API. Mutation requests also carry actor attribution, request ID, and optional expected generation/file hash. Retry IDs and expected-version semantics are checked inside the shared transaction service.
- Repository/source/comparison descriptors carry checkout identity, content source, paths, pinned versions/OIDs, and comparison policy separately. Domain ranges are one-based inclusive; Neovim coordinates are converted only at editor boundaries.
- Normalized entries include stable identity, version-aware location, navigation fallback, state dimensions, and allowed/disabled actions. Labels and rows are never identifiers.
- Persisted original evidence and immutable revisions cannot be overwritten by a UI refresh. Feature modules use the store/domain operations rather than writing JSON directly.
- Network transport is injectable and disabled in ordinary tests. Only explicit PR/import/publish/PR-create workflows can opt into provider calls; offline/cached modes must prove they make none.
- Domain post-commit events carry session/entry IDs and generation. Editor events are scheduled through the lifecycle service; the headless CLI does not create UI just to mutate a thread.

### Test interface

The commands below are **planned interfaces implemented by EFW-001**, not currently available tools in this dotfiles checkout:

```bash
nvim --clean --headless -l tests/run.lua --ticket EFW-001
nvim --clean --headless -l tests/run.lua --phase M0
nvim --clean --headless -l tests/run.lua --all
nvim --clean --headless -l tests/run.lua --list
```

Every ticket adds meaningful tests tagged with its ticket/phase. Unknown or empty selectors, failed assertions, and async timeouts exit nonzero. The all-suite command lists coverage for every required ticket. Test fixtures use temporary repositories, explicit storage overrides, fake provider transport, and no user config/credentials/network. Use the clean manual fixture for the tickets that require visual checks; record observations separately from automated outcomes.

Use targeted tests during feature implementation and phase/prerequisite regressions at gates. There is no need to run unrelated Nix checks for plugin-only changes. The final release gate adds a live-provider smoke only on an explicitly assigned disposable owned GitHub destination. Missing destination/evidence blocks that release verdict, not the creation of these ticket specifications.

### Ownership and integration

A phase is the normal dispatch boundary. A ticket may start only once its direct dependencies and the previous phase gate are accepted. Each phase plan identifies candidate independent work; this is not blanket permission for overlapping edits.

For parallel implementation, use separate branches/worktrees and agree on contract signatures before coding. Feature owners own their modules/tests. Common facades (`api.lua`, `commands.lua`, `init.lua`, `providers/github.lua`, `publish.lua`, `store.lua`) require serialized edits or a named merge owner. Use internal helper modules when needed; do not make two incompatible implementations of the same contract.

| Shared integration surface | Owner |
| --- | --- |
| Initial plugin/test/contracts scaffolding | EFW-001 |
| Initial conversation/API registration | EFW-007 |
| Lifecycle and command-dispatch extension mechanism | EFW-008 |
| M1 final handlers and local integration | EFW-013 |
| M2 final PR/import/cached handlers and provider facade | EFW-018 |
| M3 agent/export/reviewed handlers | EFW-023 |
| M4 suggestion/apply/worktree handlers | EFW-027 |
| M5 publication orchestration integration | EFW-033, after feature owners EFW-028–032 |
| Maintenance then compatibility edits to shared store | EFW-035 followed by EFW-036 |
| M6 final command/reference/coverage audit | EFW-040 |

Earlier feature owners expose their actual operations for focused tests. The integration owner wires them into common dispatch; it does not mark a stub as a completed feature. Use feature capability/disabled states until an action is implemented. Never overwrite another executor's changes to resolve a contract disagreement.

### Acceptance and hand-off

For every ticket return:

1. Ticket ID, branch/commit, and changed files.
2. Delivered public/internal interfaces and compatibility choices.
3. Exact validation commands, actual case counts/results, and fixture/provider mode.
4. Manual observations and live-provider results separately, if required.
5. Remaining limitations, unresolved conflicts, and whether its acceptance criteria are met.

The delegator accepts the ticket and updates implementation status in the copied ticket/manifest. Gates record the prerequisite commits and the complete walkthrough result. Planned test commands, mocks, screenshots, or prose alone do not establish untested behavior. Do not publish, install, start another ticket, or execute external smoke writes automatically.

## Copyable delegation prompt

```text
Implement <TICKET_ID> from docs/design/efiew-implementation/tickets/<TICKET_ID>.md.
Target checkout: <PLUGIN_ROOT>
Base branch/accepted prerequisite commits: <BASE_AND_COMMITS>
Read docs/design/efiew-implementation/README.md and the linked product sections first.
Implement only this ticket and its meaningful validation; preserve source contracts
and other contributors' work. Do not implement inside dotfiles, publish/install,
or continue into another ticket. Return the executor hand-off evidence requested
by the ticket. If a required interface or external test input is absent, identify
it precisely rather than claiming the task passed.
```

## Ticket index

| Ticket | Phase | Deliverable | Dependencies |
| --- | --- | --- | --- |
| [EFW-001](tickets/EFW-001.md) | M0 | Bootstrap the plugin checkout, contracts, and headless harness | None |
| [EFW-002](tickets/EFW-002.md) | M0 | Implement repository discovery and offline Git comparisons | [EFW-001](tickets/EFW-001.md) |
| [EFW-003](tickets/EFW-003.md) | M0 | Implement schema validation, stable IDs, and immutable snapshots | [EFW-001](tickets/EFW-001.md) |
| [EFW-004](tickets/EFW-004.md) | M0 | Implement atomic session transactions and concurrent mutation | [EFW-001](tickets/EFW-001.md), [EFW-003](tickets/EFW-003.md) |
| [EFW-005](tickets/EFW-005.md) | M0 | Implement stable sessions, revisions, and checkout bindings | [EFW-002](tickets/EFW-002.md), [EFW-003](tickets/EFW-003.md), [EFW-004](tickets/EFW-004.md) |
| [EFW-006](tickets/EFW-006.md) | M0 | Implement conservative anchor resolution and pass the foundation gate | [EFW-003](tickets/EFW-003.md), [EFW-005](tickets/EFW-005.md) |
| [EFW-007](tickets/EFW-007.md) | M1 | Implement conversation operations and normalized review entries | [EFW-006](tickets/EFW-006.md) |
| [EFW-008](tickets/EFW-008.md) | M1 | Implement activation, command parsing, and owned editor resources | [EFW-006](tickets/EFW-006.md) |
| [EFW-009](tickets/EFW-009.md) | M1 | Build comment composition and the conversation split | [EFW-007](tickets/EFW-007.md), [EFW-008](tickets/EFW-008.md) |
| [EFW-010](tickets/EFW-010.md) | M1 | Build the builtin unified diff and full-file snapshot viewer | [EFW-006](tickets/EFW-006.md), [EFW-008](tickets/EFW-008.md) |
| [EFW-011](tickets/EFW-011.md) | M1 | Track buffer overlays and implement offline refresh | [EFW-007](tickets/EFW-007.md), [EFW-008](tickets/EFW-008.md) |
| [EFW-012](tickets/EFW-012.md) | M1 | Build the action panel, explorer, thread navigation, and signs | [EFW-007](tickets/EFW-007.md), [EFW-008](tickets/EFW-008.md), [EFW-010](tickets/EFW-010.md), [EFW-011](tickets/EFW-011.md) |
| [EFW-013](tickets/EFW-013.md) | M1 | Integrate and verify the complete native local review phase | [EFW-009](tickets/EFW-009.md), [EFW-010](tickets/EFW-010.md), [EFW-011](tickets/EFW-011.md), [EFW-012](tickets/EFW-012.md) |
| [EFW-014](tickets/EFW-014.md) | M2 | Implement explicit GitHub transport and repository resolution | [EFW-013](tickets/EFW-013.md) |
| [EFW-015](tickets/EFW-015.md) | M2 | Fetch verified PR revisions and expose immutable PR sources | [EFW-014](tickets/EFW-014.md) |
| [EFW-016](tickets/EFW-016.md) | M2 | Normalize paginated PR conversations and review activity | [EFW-014](tickets/EFW-014.md) |
| [EFW-017](tickets/EFW-017.md) | M2 | Merge remote observations without losing local review intent | [EFW-015](tickets/EFW-015.md), [EFW-016](tickets/EFW-016.md) |
| [EFW-018](tickets/EFW-018.md) | M2 | Integrate read-only GitHub review and pass the PR-reading gate | [EFW-015](tickets/EFW-015.md), [EFW-017](tickets/EFW-017.md) |
| [EFW-019](tickets/EFW-019.md) | M3 | Implement agent reports and the reviewer-verification queue | [EFW-018](tickets/EFW-018.md) |
| [EFW-020](tickets/EFW-020.md) | M3 | Implement reviewed fingerprints and invalidation presentation | [EFW-018](tickets/EFW-018.md) |
| [EFW-021](tickets/EFW-021.md) | M3 | Implement versioned JSON and Markdown feedback export | [EFW-019](tickets/EFW-019.md), [EFW-020](tickets/EFW-020.md) |
| [EFW-022](tickets/EFW-022.md) | M3 | Implement the clean-headless review-notes CLI | [EFW-019](tickets/EFW-019.md), [EFW-021](tickets/EFW-021.md) |
| [EFW-023](tickets/EFW-023.md) | M3 | Prove the complete human–agent review round | [EFW-019](tickets/EFW-019.md), [EFW-020](tickets/EFW-020.md), [EFW-021](tickets/EFW-021.md), [EFW-022](tickets/EFW-022.md) |
| [EFW-024](tickets/EFW-024.md) | M4 | Implement structured suggestions, replacement composition, and parsing | [EFW-023](tickets/EFW-023.md) |
| [EFW-025](tickets/EFW-025.md) | M4 | Implement guarded suggestion apply and recoverable receipts | [EFW-024](tickets/EFW-024.md) |
| [EFW-026](tickets/EFW-026.md) | M4 | Implement owned temporary PR worktrees and safe retention | [EFW-023](tickets/EFW-023.md) |
| [EFW-027](tickets/EFW-027.md) | M4 | Integrate suggestions and editable PR review | [EFW-025](tickets/EFW-025.md), [EFW-026](tickets/EFW-026.md) |
| [EFW-028](tickets/EFW-028.md) | M5 | Build GitHub eligibility checks and immutable publication plans | [EFW-027](tickets/EFW-027.md) |
| [EFW-029](tickets/EFW-029.md) | M5 | Implement publication journals and uncertain-outcome recovery | [EFW-027](tickets/EFW-027.md) |
| [EFW-030](tickets/EFW-030.md) | M5 | Implement provider write operations behind the publication journal | [EFW-028](tickets/EFW-028.md), [EFW-029](tickets/EFW-029.md) |
| [EFW-031](tickets/EFW-031.md) | M5 | Build publication selection, preview, and explicit submission | [EFW-028](tickets/EFW-028.md), [EFW-029](tickets/EFW-029.md), [EFW-030](tickets/EFW-030.md) |
| [EFW-032](tickets/EFW-032.md) | M5 | Implement tracked pending reviews and deferred operations | [EFW-031](tickets/EFW-031.md) |
| [EFW-033](tickets/EFW-033.md) | M5 | Pass the end-to-end publication and recovery gate | [EFW-028](tickets/EFW-028.md), [EFW-029](tickets/EFW-029.md), [EFW-030](tickets/EFW-030.md), [EFW-031](tickets/EFW-031.md), [EFW-032](tickets/EFW-032.md) |
| [EFW-034](tickets/EFW-034.md) | M6 | Implement portable session bundles and validated restoration | [EFW-033](tickets/EFW-033.md) |
| [EFW-035](tickets/EFW-035.md) | M6 | Implement explicit clear, GC, and owned-resource maintenance | [EFW-033](tickets/EFW-033.md), [EFW-034](tickets/EFW-034.md) |
| [EFW-036](tickets/EFW-036.md) | M6 | Harden migrations, offline health, limits, and cancellation | [EFW-035](tickets/EFW-035.md) |
| [EFW-037](tickets/EFW-037.md) | M6 | Implement explicit PR creation from an already pushed branch | [EFW-033](tickets/EFW-033.md) |
| [EFW-038](tickets/EFW-038.md) | M6 | Implement opt-in previews and complete presentation toggles | [EFW-033](tickets/EFW-033.md) |
| [EFW-039](tickets/EFW-039.md) | M6 | Implement the optional Snacks picker adapter with native fallback | [EFW-033](tickets/EFW-033.md) |
| [EFW-040](tickets/EFW-040.md) | M6 | Finish documentation and pass the v1 release gate | [EFW-034](tickets/EFW-034.md), [EFW-035](tickets/EFW-035.md), [EFW-036](tickets/EFW-036.md), [EFW-037](tickets/EFW-037.md), [EFW-038](tickets/EFW-038.md), [EFW-039](tickets/EFW-039.md) |

## Coverage and deferred work

[coverage.md](coverage.md) maps product behaviors and every command family to an owner and gate. [manifest.json](manifest.json) provides stable IDs, paths, dependencies, and initial statuses for a delegator or tracker importer. The manifest is planning metadata; it does not create remote issues or imply accepted implementation.

M7 extra picker adapters, advanced statuscolumn lanes, side-by-side/third-party viewers, and richer integrations remain a post-v1 backlog. They should receive separate tickets only when selected. V1 previews/toggles are covered by EFW-038; the builtin UI is sufficient for release.
