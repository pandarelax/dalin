# efiew.nvim

Native code review and conversations for Neovim. The plugin is under active
implementation; this checkout currently contains the EFW-001 bootstrap
(entry points, shared contracts, and the headless test harness), the EFW-002
offline Git repository/comparison layer, the EFW-003 schema/ID/snapshot
foundation, the EFW-004 atomic session store, the EFW-005 session/revision
and checkout-binding layer, the EFW-006 conservative anchor resolver
(the M0 foundation gate), the EFW-007 conversation/domain API, the
EFW-008 command parser/lifecycle, the EFW-009 composer/conversation split, the
EFW-010 builtin diff/snapshot viewer, EFW-011 buffer overlays/offline refresh,
EFW-012 panel/explorer/navigation, EFW-013 local command integration
(the M1 gate), EFW-014 GitHub transport/destination resolution, EFW-015
immutable PR snapshots, EFW-016 paginated conversation normalization,
EFW-017 transactional remote merges, EFW-018 read-only PR review
integration (the M2 gate), EFW-019 agent reports/verification queues,
EFW-020 reviewed fingerprints, EFW-021 feedback export, the EFW-022
clean-headless review-notes CLI, the EFW-023 human-agent round (M3 gate),
EFW-024 structured suggestions, EFW-025 guarded suggestion apply,
EFW-026 owned temporary PR worktrees, EFW-027 suggestion/editable-PR
integration (M4 gate), EFW-028 publication plans/eligibility, EFW-029
durable publication journal/uncertain recovery, EFW-030 journal-controlled
GitHub writes, EFW-031 explicit publication preview/selection/submission,
EFW-032 tracked pending reviews/deferred operations, EFW-033 end-to-end
publication/recovery gate (M5), and EFW-034 portable session bundles/validated
restoration, and EFW-035 explicit clear/GC maintenance, and EFW-036 migrations/offline
health/limits/cancellation hardening, and EFW-037 explicit PR creation from
pushed branches, and EFW-038 optional previews/presentation toggles, and EFW-039 optional Snacks
picker adapter with native fallback.

- Product specification: [docs/design/efiew.md](docs/design/efiew.md)
- Implementation tickets: [docs/design/efiew-implementation/README.md](docs/design/efiew-implementation/README.md)
- Shared contracts: [docs/contracts.md](docs/contracts.md)

## Requirements

- Neovim 0.12+
- Git (tests and later Git integration)
- Lua only; no plugin manager or third-party runtime dependency

## Development

```bash
nvim --clean --headless -l tests/run.lua --ticket EFW-001
nvim --clean --headless -l tests/run.lua --phase M0
nvim --clean --headless -l tests/run.lua --all
nvim --clean --headless -l tests/run.lua --list
```

Manual bootstrap check:

```bash
nvim --clean -u tests/manual/init.lua
```

Feature commands are registered but intentionally return `not_implemented`
until their owning tickets land.
