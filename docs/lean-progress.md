# Lean-patch progress

## LP-00 — baseline and compatibility

- Commit: `ddde8d1`
- Production: unchanged 47 files / 20,380 physical / 19,088 nonblank.
- Tests: 51 → 56 files / 16,275 → 17,352 physical.
- Added schema-v1 local/PR fixtures, shared lean test helpers, LP-00 round-trip
  tests, and standalone red probes.
- Full suite after patch: 151 passed.

## LP-01 — one review context and behavior fixes

- Base: `ddde8d1`; production compatibility preserved.
- Added `lua/review/context.lua`: repository/store/session/actor/source
  resolution with explicit-session precedence and source capture before async
  work. Used by local and publication orchestration.
- Fixed suggestion composition to reuse the captured source buffer/path/range
  instead of the active composer buffer.
- Fixed CLI explicit-session discovery from the current repository.
- Fixed `import` repository discovery from cwd/session context.
- PR command now selects/activates the opened session and honors `--worktree`.
- Removed the global `overlay_path`; it is local to the review integration.
- Added LP-01 interaction tests:
  - suggestion composer -> persisted source-backed suggestion
  - CLI `show --session` from a repository
  - import reaches provider boundary through discovery
  - session selection rebinds lifecycle
- Full suite: 155 passed, 0 failed.
- Production metric change: 47 → 48 files; 20,380 → 20,515 physical;
  19,088 → 19,214 nonblank (context seam added; duplicated context bodies
  removed from local/publication). Temporary net growth is recorded, not
  claimed as a reduction.

### LP-01 remaining before the lean goal is complete

- The fully declarative action table and removal of the remaining command
  wrapper/flag-table duplication are not landed yet. Current command
  registrations still exist per module.
- PR-open activation is implemented in the command boundary; a fake-provider
  command test for it remains to be added with the provider-boundary patch.
- Advertised `api.files`/`api.hunks` still carry ticket-era placeholders; they
  should be replaced by working domain/view functions in the next read-model
  patch rather than kept as parallel paths.

## LP-02 — shared persistence and atomic evidence capture

- Added `lua/review/fs.lua` for checked byte reads, offset-correct short writes,
  and atomic temp/flush/rename writes. Reused by store, bindings, snapshots,
  bundle reads, CLI body files, exports, diff reads, and PR-creation records.
- `store.transaction` accepts object descriptors and writes immutable objects
  before state under the existing lock; failures leave the previous document.
- Feedback requests carry `snapshots` bytes/descriptors. Command-path comments,
  suggestions, and reattachment capture and store their referenced snapshots;
  suggestion application stores before/after application evidence.
- LP-02 tests: primitive short-write offsets, unchanged-file and unsaved-buffer
  evidence objects, bundle inclusion, and object-write failure/retry.
- Full suite: 158 passed, 0 failed.
- Production metric change: 48 → 49 files; 20,515 → 20,553 physical;
  19,214 → 19,243 nonblank. Small growth is the shared primitive seam plus
  explicit capture wiring; duplicate I/O bodies were deleted.

### LP-02 remaining

- Direct low-level `api.add_thread` callers must supply captured `snapshots`;
  command/UI paths now do. A future read-model pass can derive safe defaults
  where source bytes are unambiguously available.
- Reviewed marks and some maintenance/creation records still use their owner
  policy paths; they were not moved onto the transaction object path in this
  patch.

## LP-03 — one refresh/anchor/read-model path

- Replaced the hand-built quadratic LCS matrix with `vim.text.diff(...,
  {result_type="indices"})`; anchor policy (ambiguity, replacement/deletion,
  context, sides, renames) remains in the resolver.
- Added `lua/review/refresh.lua` and integrated it into revision refresh/target
  commits: all thread anchors are re-resolved against candidate snapshots,
  original evidence remains untouched, and report applicability is refreshed.
- LP-03 tests: insert-above mapping, original-coordinate retention, repeated
  text ambiguity, deletion uncertainty, 50k-line mapping, and read-model
  aliasing.
- Full suite: 162 passed, 0 failed.
- Production metric change: 49 → 50 files; 20,553 → 20,646 physical;
  19,243 → 19,334 nonblank. Net growth is the refresh coordinator; the LCS
  matrix and its operation table were removed.

### LP-03 remaining

- GitHub import still uses its provider-specific merge normalization rather
  than calling the local refresh coordinator; the remote path already carries
  provider-current/outdated state, but the two paths should be unified when the
  provider boundary is reduced.
- Extmark candidates are still read from saved content; unsaved overlay
  resolution remains separate by design.

## LP-04 — boundary validation and shared completion scope

- Added `lua/review/async.lua`; session multi-step operations now use one
  callback-once/cancellation scope. Leaf process handles remain explicit.
- Removed the bespoke session async-handle body.
- Tightened read-model boundary access:
  - `api.files` returns current revision files.
  - normalized entries include their source root.
  - `api.jump` uses current verified coordinates and refuses incomplete entries.
  - ticket-era `files`/`jump` placeholders are gone; `hunks` now points to the
    native diff command instead of claiming a future-ticket implementation.
- LP-04 tests: callback-once/cancel/late-inner cleanup, duplicate-ID rejection,
  newer-schema read-only + no write, configured actor/storage normalization,
  schema-v1 fixture validation, and files/jump read-model use.
- Full suite: 166 passed, 0 failed.
- Production metric change: 50 → 51 files; 20,646 → 20,687 physical;
  19,334 → 19,371 nonblank. Session async-handle duplication removed; net
  production growth is small (+41 physical) despite the new scope.

### LP-04 remaining

- Schema/contracts still retain several primitive validators with parallel
  wording; fully unifying that vocabulary remains future cleanup rather than a
  behavior gap.
- `api.hunks` still delegates to the native diff view instead of returning a
  pure hunk read model.
- The declarative action table from LP-01 remains outstanding.

## LP-05 — correct provider request and review-create binding

- GraphQL transport now sends one documented JSON stdin body
  `{query, variables}` via `gh api graphql --input -`; variables are no longer
  wrapped in a string field named `variables`.
- HTTP-success GraphQL error payloads are surfaced as `provider_error`.
- Review creation now accepts the documented review-object response without
  `data.comments`: it lists the created review's comments through the official
  review-comments endpoint and binds by operation path/body plus coordinates
  when present.
- Missing review identity or comment-listing failure remains explicitly
  uncertain; it is never treated as a successful unbound acknowledgement.
- LP-05 tests use actual argv/stdin assertions and review-create/comment-list
  response fixtures.
- Full suite: 169 passed, 0 failed.
- Production metric change: 51 files; 20,687 → 20,747 physical;
  19,371 → 19,429 nonblank. Growth is the explicit review-comment binding path.

### LP-05 remaining

- Pagination traversal is still split between REST `--paginate --slurp` and the
  conversation-specific cursor loops; both are conservative but not one shared
  collection helper.
- Provider import/merge still has its own normalization path rather than sharing
  the local refresh coordinator.
- PR command activation/worktree behavior is implemented but still lacks a
  fake-provider command-level test.

## LP-06 — one publication transition/executor boundary

- Replaced the four duplicated claim/ack/fail/uncertain transaction bodies with
  one validated `publish.transition` operation; public journal functions are
  thin adapters.
- Immediate submission and pending submission still share the same executor
  loop, batching/dependency grouping, recovery/reconciliation, and sent payload
  hashes.
- Review-only approvals/events with zero inline comments now create the intended
  review event instead of silently sending nothing.
- Acknowledgements apply the **sent** operation payload body, not the current
  comment: concurrent local edits remain local with `pending_edit`, while the
  sent body remains historical remote evidence.
- LP-06 tests: edit-during-request, review-only approval with zero comments, and
  claim/ack/fail/retry/uncertain transition consistency.
- Full suite: 172 passed, 0 failed.
- Production metric change: 51 files; 20,747 → 20,734 physical;
  19,429 → 19,415 nonblank. The transition consolidation removes boilerplate.

### LP-06 remaining

- Pending creation still has a small dedicated pre-send path (creating/reusing
  the pending review) around the shared submission executor; immediate and
  pending submission share execution but not literally every outer function.
- Local-to-existing-PR attachment without converting the local source remains
  an integration gap for the final gate/targeted follow-up.
- Review comments are fetched as a single listing request; pagination traversal
  unification remains part of the provider-boundary follow-up.

## LP-07 — native panel/diff/thread action integration

- `:Review start` captures the source buffer/window before opening the panel and
  installs real panel `c`/`d`/`t` handlers; no injected handler is required.
- Diff `c`/visual `c` now create a comment from the selected diff coordinates
  using saved/PR-revision evidence, rather than the old "not wired yet" path.
- Thread conversation `a`/apply now opens the verified editable source file (or
  owned worktree root) before calling suggestion apply; it no longer passes the
  scratch conversation buffer as the target.
- Original/current context remains visible through the existing thread view.
- LP-07 tests: panel comment, diff comment, thread apply targeting source, and
  application receipt.
- Full suite: 174 passed, 0 failed.
- Production metric change: 51 files; 20,734 → 20,894 physical;
  19,415 → 19,571 nonblank. Growth is explicit native action wiring and diff
  anchor construction.

### LP-07 remaining

- The small shared `ui/buffer.lua` scratch-buffer helper was not extracted; the
  explorer/diff/thread modules still have three local scaffolding variants.
- Composer/refresh remain separate stateful surfaces by design.
- Panel `c` operates on the captured source window/cursor; richer source
  selection from the panel is not added.

## LP-08 — consolidated tests and final audit

- Replaced all 39 copied `with_cleanup` test helpers with the shared lean fixture
  helper.
- Removed unused API disabled constants and obsolete “not wired yet” UI strings.
- Added LP-08 audit tests: no copied cleanup helpers, no ticket-era placeholders,
  compatibility fixtures validate, and the fresh-process regression probe passes
  (all previously red LP-01/02/05 observations now report fixed).
- Full suite: 176 passed, 0 failed.
- Final production metrics: 51 files / 20,892 physical / 19,569 nonblank.
- Final test metrics: 64 files / 18,275 physical / 16,921 nonblank.
- Final audit: `docs/lean-final-audit.md`.

### Final verdict

The behavioral safety suite and regression probe are green, but the one-third
production reduction hypothesis was not met: production is 2.5% larger than the
baseline. The shared context/refresh/async/fs/provider seams and explicit UI/
evidence wiring outweighed the deleted duplication. Remaining structural work is
listed in the final audit (action table, ui/buffer helper, provider pagination/
import unification, local-to-PR attachment, manual/live evidence).
