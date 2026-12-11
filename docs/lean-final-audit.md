# Lean-patch final audit (LP-08)

Baseline: `5192315` (47 production Lua files, 20,380 physical / 19,088 nonblank).
Final lean-patch head: LP-08 commit.

## Measured result

| Measure | Baseline | Final | Delta |
| --- | ---: | ---: | ---: |
| Production files | 47 | 51 | +4 |
| Production physical | 20,380 | 20,892 | +512 |
| Production nonblank | 19,088 | 19,569 | +481 |
| Test files | 51 | 64 | +13 |
| Test physical | 16,275 | 18,275 | +2,000 |

The one-third production reduction target was **not achieved**. Production is
2.5% larger. The added shared context/refresh/async/fs seams and explicit
provider/UI wiring exceeded the deleted duplication. This is recorded honestly;
the remaining deletions below are still necessary before trying another size
pass.

## Deleted or collapsed responsibilities

- Custom quadratic anchor LCS matrix/operation table → builtin `vim.text.diff`
  indices with explicit policy.
- Four byte-read/write implementations → `review.fs`.
- Duplicated state/binding/object/creation/export atomic write bodies → shared
  primitives, with policy-specific locks/flushes retained.
- Duplicated local/publication repository/session discovery → `review.context`.
- Session-specific async completion/cancellation handle → `review.async`.
- Four duplicated publication claim/ack/fail/uncertain transaction bodies →
  `publish.transition`.
- 39 copied test `with_cleanup` helper definitions → one lean fixture helper.
- Ticket-era `api.files`/`api.jump` placeholders and unused API disabled
  constants removed; obsolete “not wired yet” UI messages replaced.
- Repeated review-create binding body → one operation-to-comment matcher that
  uses path/body plus coordinates when present.

## Behavior added/fixed during the lean pass

- Source capture before composer/discovery; suggestion save uses the original
  source.
- CLI explicit-session discovery from the repository.
- PR import context discovery and PR command activation/worktree forwarding.
- Unchanged and unsaved feedback evidence is stored with its object and survives
  bundle/restore.
- Insert/delete/duplicate refresh policy through builtin diff; large files avoid
  a Lua matrix.
- Correct GraphQL JSON stdin variables and GraphQL error handling.
- Review-create response without `data.comments` binds via comment listing.
- Review-only approval with no inline comments creates the review event.
- Concurrent edits during a send keep sent evidence and local pending text.
- Panel/diff/thread actions work through real buffers/mappings; apply targets the
  verified source.

## Verification

All LP tags plus the complete behavior suite are green. The standalone
`tests/regressions/lean_probe.lua` now reports the fixed observations for
LP-01/02/05 scenarios. Safety cases for cancellation, lost responses, partial
success, dirty resources, bundles/GC, newer schemas, and picker fallback remain
in the normal suite; none are skipped or expected-failure labeled.

## Remaining gaps and deferred work

- The LP-01 declarative action table did not land. Command flags/registrations
  still live in several modules; per-action ignored-flag rejection remains
  incomplete.
- The small `ui/buffer.lua` scratch-buffer helper did not land; explorer, diff,
  and thread retain local scaffolding variants.
- Provider pagination is split between REST slurp and conversation cursor loops.
- Provider import/merge still has a separate normalization path from local
  refresh.
- Local feedback attached to an existing PR without converting its local source
  is not implemented.
- `api.hunks` delegates to the native diff command rather than returning a pure
  hunk read model.
- Live GitHub smoke and the manual UI/lifecycle visual checklist remain blocked
  pending an explicitly assigned disposable destination. Fake-provider tests
  are not live evidence.
