# efiew.nvim — Native Code Review and Conversations for Neovim

> Status: revised design and implementation plan; no implementation yet.
> Updated: 2026-12-09.
> Target: Neovim **0.12+**; Lua plugin with Git and optional GitHub CLI integration.
> Working name: `efiew.nvim`; Lua namespace and command prefix remain `review` / `:Review`.

## 1. Product goal

Bring the pull-request review interaction into everyday Neovim work: select code, leave a persistent comment or suggested edit, discuss it, address it, and review the result.

**Local code review and GitHub PR review are first-class workflows.** Local-first describes persistence and explicit network use; it does not make GitHub a secondary product. Both workflows use the same thread model and native commenting experience.

**Comments can attach to arbitrary code, including unchanged and untracked files.** A diff provides useful context and navigation, but is not required to create a conversation. A clean repository is a valid review context.

The plugin makes structured review feedback available to AI agents. Agents can read conversations, make changes, reply, and report that feedback was addressed. The reviewer verifies the result and decides whether to resolve the thread.

### 1.1 The everyday local workflow

1. Open an existing repository in Neovim and run `:Review start`.
2. Read normal file buffers, or open the review diff for recent changes.
3. Comment on the current line, a visual selection, a hunk, or an entire file.
4. Write a question, issue, praise, or suggested replacement; replies form a conversation.
5. Give the agent an export, or let it run `review-notes list`.
6. The agent edits the code and replies with its action, explanation, or disagreement.
7. Refresh the review. Inspect changed code alongside the original feedback and agent response.
8. Resolve verified threads or reply and continue the review.

The same loop works before any agent edits: the reviewer can annotate existing code to request a refactor, explain a desired change, or ask a question.

### 1.2 The GitHub workflow

1. Run `:Review pr <number|url>` to fetch the PR snapshot and import review conversations.
2. Read a builtin diff or full snapshot files; optionally use a temporary worktree.
3. Leave comments, suggestions, and replies using the same actions as local review.
4. Keep drafts local until explicitly selecting feedback for publication.
5. Preview and publish a comment review, approval, or request for changes.
6. Import later updates into the same session and continue through subsequent review rounds.

Reviewing another person's PR does not require checking out their branch or cleaning an unrelated local working tree.

### 1.3 Principles

- **Native interaction:** normal buffers, visual selections, Markdown composition, familiar navigation, and Neovim undo.
- **Conversations survive edits:** preserve what the reviewer originally saw and distinguish it from the current location.
- **Useful after one explicit action:** `:Review start` activates a coherent review experience with discoverable actions.
- **Quiet while inactive:** setup registers commands and stores configuration; inactive repositories receive no decorations or files.
- **Durable local drafts:** no implicit publication, pushes, PR retargeting, or background network polling.
- **One domain API:** editor views, exports, and the CLI use the same validation and mutation operations.
- **Graceful uncertainty:** show ambiguous or missing anchors; never attach feedback confidently to unrelated code.
- **Provider-aware boundaries:** arbitrary local anchors remain valid even when GitHub cannot publish them inline.

### 1.4 Scope boundaries

V1 supports Git repositories, local review, and GitHub PR review. Arbitrary code means any supported text file inside that repository, independent of its diff status. Directories without Git and other hosting providers are deferred.

The plugin owns review conversations and their presentation. Existing Git workflows own committing, pushing, rebasing, merging, and resolving conflicts. There is no agent runner, model API, daemon, socket service, live team synchronization, issue tracker, or compatibility requirement with another plugin's storage.

## 2. Instructions for implementation

1. Implement the user workflows in §1 and acceptance criteria in §17. Do not substitute a collection of pickers for the commenting experience.
2. Keep the persistent domain state authoritative. Extmarks and UI rows are projections with live position tracking.
3. Preserve immutable anchor evidence, agent responses, and publication history across review rounds.
4. Route editor and CLI mutations through the same operations with concurrency checks.
5. Keep local and GitHub review in the v1 release criteria. Build their shared foundation first; milestone order does not change product priority.
6. Honor explicit network boundaries, dirty-buffer handling, and teardown requirements.
7. Use the builtin viewer and `vim.ui` fallback without requiring a plugin manager or third-party UI.
8. Treat decisions below as implementation defaults. Deferred enhancements must not become hidden prerequisites for v1.

## 3. Decisions for this plan

| Area | Decision |
| --- | --- |
| Primary unit | A persistent review session containing conversations, revisions, reviewed marks, and publication attempts. |
| Arbitrary annotations | Line, range, hunk, and file comments work outside changed hunks. |
| Code surface | Ordinary editable buffers for local files; builtin unified diff and immutable snapshot buffers for review views. |
| Neovim floor | 0.12+; check required APIs in health diagnostics. |
| Repository store | `<absolute-git-common-dir>/review/`, shared across linked worktrees; configurable root. |
| Session identity | Opaque stable ID; source locator and revisions are separate fields. |
| Revision policy | Local and PR sessions follow explicit refreshes; commit sessions are frozen. |
| Original anchors | Immutable file snapshot, path, side, range, selected text, and context. |
| Current anchors | Derived resolution with version, range, confidence, and explanation. |
| Agent workflow | CLI and JSON/Markdown export; agent replies and addressed reports; reviewer-controlled resolution. |
| Persistence | One atomic `state.json` per session plus immutable content snapshots. |
| Visibility | Every newly authored comment/reply starts local; publication explicitly selects operations. |
| GitHub access | `gh` for authentication and API transport, Git for explicit fetching; no direct token storage. |
| Network entry points | `pr`, `import`, `publish`, and `pr-create`; all other commands are offline. |
| PR checkout | Read-only fetched refs by default; `--worktree` creates an owned detached worktree. |
| Publishing | Existing PR review is independent of local Git cleanliness; no implicit push or retarget. |
| Draft terminology | Local draft, GitHub pending review (`--pending`), and draft PR (`--draft-pr`) are distinct. |
| Dependencies | Builtin UI and one optional Snacks picker adapter in v1; other adapters later. |
| Cleanup | Soft-delete and undo; only explicit maintenance purges content. Session listing never prunes. |

## 4. Interaction contract

### 4.1 Start and attach

`:Review start` creates or resumes a local session for the current checkout and branch context, enables review UI, and attaches the current repository file buffer. It succeeds with zero changed files and auto-names the session; `--name` overrides the label.

Starting shows a compact session/action panel: current context, unresolved count, and actions for comment, suggestion, threads, files, diff, export, and help. The panel can be closed without ending the session. The explorer is available on demand.

Active sessions attach eligible file buffers on entry within their repository. A window must have an unambiguous session context; show the context when switching sessions. Switching branches pauses attachment to the previous branch context until the user explicitly resumes or starts a session. Refresh must not silently review a different checkout or branch.

### 4.2 Comment and suggest

- `:Review comment` anchors to the current line; a visual/Ex range anchors to the selected lines.
- `:Review comment --file` creates a file conversation without a fabricated line number.
- `:Review suggest` opens the selected original code and a replacement editor. The range is captured before opening the composer.
- `--type note|issue|suggestion|praise` expresses intent; suggestion payload is a separate comment kind.
- On a diff row, selection resolves through its old/new source coordinates. Invalid or cross-side ranges receive an explanation before a thread is created.
- Comments on unchanged or untracked text behave exactly like comments on changed text locally.

The Markdown composer displays read-only source context separately from the editable body. `<C-s>` saves, normal-mode `q` closes, and closing a modified composer offers save/discard/cancel. Insert-mode typing is never intercepted by a single-letter cancel key.

### 4.3 Read, reply, and navigate

`:Review thread` opens the thread at the cursor; overlapping threads produce a chooser. A real split buffer shows original context, current location/confidence, comments, agent reports, and actions. A float is an optional compact presentation.

`:Review next` / `prev` move through unresolved threads in stable path/range/ID order, with filters. Missing anchors open the preserved context instead of jumping to unrelated code. Navigation can include resolved and outdated entries explicitly.

Thread-buffer keys are buffer-local and documented by `?`: reply, resolve/reopen, suggest/apply, inspect original, jump current, and close. Normal code buffers receive no default physical key bindings. Optional `<Plug>(review-*)` mappings expose actions for user configuration.

### 4.4 Feedback across rounds

An agent reply is a normal attributed comment. Its addressed report points to the thread and code version inspected or produced. Addressed means ready for reviewer verification, not resolved.

The default queue separates unresolved threads that need action from unresolved threads reported addressed. Editing code or losing an anchor does not automatically resolve either group. Reports against older code remain visible as historical reports.

Resolving is an explicit reviewer action. Applying a suggestion records the operation and an addressed report; the default is to leave final resolution to the reviewer.

## 5. Sessions, revisions, and comparisons

### 5.1 Identity and source

Session IDs are opaque, collision-resistant values such as `s_<id>`. IDs never contain a mutable branch name or PR head SHA. Names are editable labels.

| Source kind | Locator | Refresh behavior |
| --- | --- | --- |
| `local` | Repository identity, checkout ID, initial branch/detached context | Capture saved filesystem/index changes in that checkout; preserve session across commits and rebases in the selected context. |
| `pr` | GitHub hostname, owner, repository, PR number | Explicit import may fetch a new head/base and append a revision to the same session. |
| `commit` | Resolved commit OID | Frozen source; changing commit creates another session. |

Multiple sessions per source are allowed. Start resumes the checkout binding when valid, offers selection if ambiguous, and supports `--new`. Active-session bindings are per checkout, never a single global pointer for the shared repository.

Derive checkout identity from the canonical per-worktree Git directory. Use the canonical common Git directory to discover the shared store. Relocation is detected and requires an explicit rebind when the recorded source cannot be verified; it must not guess by branch name.

### 5.2 Revisions

A revision records the content being reviewed at a point in time: ID, creation time, source head OID if present, content source, comparison endpoints, merge-base if applicable, and captured file-version references. Persist versions needed by comments, suggestions, reviewed marks, and exports. Snapshotting an annotation is sufficient; no full repository copy is required.

Refreshing records a revision when relevant content or comparison endpoints change. A local commit does not create a new session. PR force-pushes and base updates create new revisions while retaining original evidence and remote identities.

Revision manifests are immutable. Capturing another file/version creates a new revision when necessary rather than modifying a manifest already referenced by feedback.

An unchanged-code annotation may have no diff hunk and still belongs to a revision. Hunk membership and provider publication eligibility are derived properties.

### 5.3 Content source and base are independent

| Content source | New-side content | Default comparison |
| --- | --- | --- |
| `worktree` | Saved tracked files plus nonignored untracked files | Current `HEAD` to working tree. |
| `index` | Staged content, excluding later unstaged edits | `HEAD` to index. |
| `commit` | Immutable commit tree | Explicit base to commit. |
| `pr` | Fetched immutable PR head tree | Merge-base of fetched PR base/head to PR head. |

`:Review target <ref> [--direct|--merge-base]` changes the comparison lens, preserves the content source, and records resolved OIDs. Local default `HEAD` uses direct comparison; an explicitly selected branch target defaults to merge-base comparison. The chosen policy is visible in the session UI.

For example, a worktree comparison against a branch's merge-base still includes uncommitted work. It must not become a commit-only three-dot comparison accidentally. Index comparisons honor the selected base as well.

The reviewed blob determines anchor identity. An old-side anchor is mapped against the old-side version; a new-side anchor against the selected content source. Changing the base cannot rewrite original anchors or erase annotations outside the new diff.

### 5.4 Unsaved buffers

Ordinary commenting supports modified buffers. Capture immutable buffer text when creating a comment or suggestion and label that source `buffer`, including its saved-file baseline hash. Subsequent extmark movement stays an in-memory overlay until a deliberate refresh, save, export, or feedback operation captures a new version.

The CLI can read the original buffer snapshot, but its resolved location on disk is marked `buffer_only` unless independently verified. Never export unsaved coordinates as verified filesystem coordinates. Discarding edits triggers re-resolution against saved content; original evidence is retained.

The builtin local diff uses saved content by default and clearly identifies modified buffers. It never silently writes buffers. Suggestion apply operates on the actual target buffer as described in §9.

## 6. Git plumbing and builtin viewer

### 6.1 Git adapter

Resolve both the per-checkout Git directory and absolute common directory. Run Git asynchronously with argument arrays, explicit working directory, and `--` path separators where supported; do not interpolate shell command strings.

Collect metadata with machine-readable, NUL-delimited output. Parse patch hunks separately from pathname discovery; support quoted names, whitespace, Unicode, and newline-containing paths. Disable external diff/textconv execution. Missing objects in partial/shallow clones are reported; offline commands must not trigger lazy network fetching.

Capture comparison endpoints once per operation. Include untracked files by enumerating nonignored additions without staging them. Ignored files require explicit annotation and remain excluded from default file scans. Handle unborn repositories with an empty-tree baseline.

Fixtures cover additions, deletions, renames, copies where reported, mode-only changes, symlinks, binaries, submodules, and merge conflicts. V1 renders unsupported text operations as metadata-only entries with a reason; it does not discard these files silently or offer unsafe suggestion apply.

### 6.2 Unified diff

The builtin viewer is a core module, available early. It owns a read-only scratch buffer with a row map:

```lua
row = {
  kind = "context", -- context | addition | deletion | header | metadata
  path_old = "src/parser.lua",
  path_new = "src/parser.lua",
  old_line = 40,     -- absent when this side has no source line
  new_line = 43,
  old_version = "sha256:...",
  new_version = "sha256:...",
  hunk_id = "h_...",
}
```

Displayed row numbers never become source coordinates directly. Context rows use the new side by default with an explicit old-side action. A selected range must map to contiguous source lines on one side. A hunk action captures the concrete source range plus hunk metadata; the hunk ID alone is insufficient evidence.

Provide context expansion, next/previous hunk, jump to local file, open original snapshot, comment, suggest, and mark reviewed. Full-file snapshot buffers allow annotations beyond the displayed diff. Deleted files remain readable through their original snapshot.

Local file jumps use ordinary buffers. PR snapshots use unique names containing session/version/path, `buftype=nofile`, `modifiable=false`, and an appropriate filetype. They have no automatic LSP attachment. A temporary worktree offers editable files and normal tooling.

Diff data with zero context may be used internally for mapping; the human-facing viewer includes useful context. GitHub publication uses the provider's actual commentable diff, independently of the local viewer's context settings.

## 7. Persistent data model

The following is a schema contract, not a requirement to expose raw storage tables as the public API. JSON files carry `schema` and monotonically increasing `generation`. All references use stable IDs.

### 7.1 Session document

Each session has one authoritative `state.json` containing:

| Field | Meaning |
| --- | --- |
| `schema`, `generation` | Schema version and optimistic concurrency revision. |
| `id`, `name`, `created_at`, `updated_at` | Stable identity, label, UTC RFC 3339 timestamps. |
| `source` | Local checkout, frozen commit, or PR locator; GitHub locators include hostname. |
| `comparison` | Content source, requested base ref, resolved base/head OIDs, direct/merge-base policy. |
| `revisions`, `current_revision_id` | Append-only review revision metadata and selected revision. |
| `threads` | Conversations with immutable original evidence and current resolution. |
| `reviewed` | Reviewed fingerprints indexed by comparison/path. |
| `publication_attempts` | Durable plans, operation states, returned IDs, and uncertain outcomes. |
| `remote_activity` | Imported PR metadata, review summaries, and review states, with provider identities. |
| `owned_resources` | Fetched refs and temporary worktrees created for this session. |
| `undo` | Bounded soft-delete history; source-code undo belongs to Neovim. |

Session names, paths, and GitHub metadata are data, never executable shell fragments. Future schema changes require explicit migrations with a recoverable previous document; unsupported newer schemas open read-only with an explanation.

### 7.2 Thread and anchor example

```json
{
  "id": "t_opaque-id",
  "type": "issue",
  "origin": "local",
  "resolution": "open",
  "anchor": {
    "scope": "range",
    "side": "content",
    "original": {
      "revision_id": "r_opaque-id",
      "path": "src/parser.lua",
      "source": "worktree",
      "commit_oid": null,
      "snapshot_id": "sha256:file-bytes-hash",
      "start_line": 42,
      "end_line": 45,
      "selected_lines": ["local value = parse(input)", "return value", "", "end"],
      "context_before": ["function M.load(input)"],
      "context_after": [""],
      "hunk": null
    },
    "current": {
      "revision_id": "r_next-id",
      "path": "src/parser.lua",
      "snapshot_id": "sha256:new-file-bytes-hash",
      "state": "mapped",
      "start_line": 48,
      "end_line": 51,
      "availability": "saved",
      "reason": "Unchanged original range mapped through edits above it"
    }
  },
  "comments": [
    {
      "id": "c_opaque-id",
      "author": { "name": "reviewer", "kind": "human" },
      "kind": "text",
      "body": "Reuse the existing parser here.",
      "suggestion": null,
      "visibility": "local",
      "remote": null,
      "created_at": "2026-12-09T10:00:00Z",
      "edited_at": null,
      "deleted_at": null
    }
  ],
  "addressed_reports": [],
  "applications": [],
  "remote": null,
  "created_at": "2026-12-09T10:00:00Z",
  "updated_at": "2026-12-09T10:00:00Z",
  "deleted_at": null
}
```

### 7.3 Independent state dimensions

| Dimension | Values / rule |
| --- | --- |
| Reviewer resolution | `open` or `resolved`; changes only through an explicit resolution action or imported remote resolution without a pending local override. |
| Current anchor state | `exact`, `mapped`, `ambiguous`, `missing`, or `outdated`. |
| Content availability | `saved`, `buffer_only`, `snapshot_only`, or `unavailable`; separate from anchor confidence. |
| Agent disposition | Reports of `addressed`, `needs_clarification`, or `declined`, each with actor, explanation, inspected revision, resulting content hashes, and time. |
| Comment publication | Derived per comment from its remote binding and pending operations; thread badges summarize it. |
| Deletion | Tombstone plus undo information; independent of remote deletion. |

A thread can be resolved and outdated simultaneously. A remote thread can contain published comments and unpublished local replies. An agent report remains attributed to its author; it does not change reviewer resolution or prove that the code is correct.

`scope` is `line | range | hunk | file`; `side` is `content | old | new`. Plain code uses `content`; diff-origin anchors retain their side and concrete file version. File anchors have null line fields. A hunk includes side-specific ranges and hashes in addition to its captured range.

All ranges are one-based, inclusive, whole-line ranges in the domain API. Convert explicitly at Neovim API boundaries. Rectangular/partial-column suggestions are deferred; visual selections expand to whole lines and show that expansion before saving.

Original anchor evidence is immutable. Explicit reattachment appends an attributed anchor amendment and retains prior evidence; it is never a silent overwrite. Current resolution is derived, can be recomputed, and records the evidence used.

### 7.4 Comments, suggestions, and remote bindings

A suggestion comment adds `suggestion = { original_snapshot_id, start_line, end_line, original_lines, original_hash, replacement_lines }`. Original lines are captured when the suggestion is authored, including for suggestions made in replies. `replacement_lines = []` means deletion; `['']` means one blank line. Keep file line-ending/final-newline metadata with snapshots so these remain distinguishable.

Comment edits retain prior bodies/payloads in local history. Each comment's remote binding stores provider/hostname/repository/PR, GraphQL node ID, REST ID when needed, remote author, last observed body/version, and last acknowledged local body hash. IDs from different API families are never interchangeable or associated by array position.

`visibility` distinguishes a local-only draft from remote-visible content. Only acknowledgement or verified reconciliation of publication changes it to `remote`; importing remote content sets it to `remote` immediately. A local edit to remote-visible content remains a pending edit until explicitly published.

Thread remote state stores thread node ID, last observed resolved/outdated flags, capabilities, and any explicit pending local resolution operation. `origin` is provenance, not publication state. New replies always start with `visibility = local`, including replies to imported threads.

Local soft-delete hides a remote-backed conversation locally. It never means deleting another person's comment from GitHub. Remote deletion is outside v1.

### 7.5 Reviewed marks and IDs

Reviewed fingerprints include old/new paths, old/new content hashes, file modes, source kind, and comparison identity. Marks invalidate visibly when the inspected comparison changes. For a file outside a diff, the current content hash is sufficient, with the review scope recorded. A thread's resolution does not imply that a file was reviewed.

Use dependency-free collision-resistant IDs with process-independent entropy; timestamp plus a process-local counter alone is insufficient for concurrent editor/CLI creation. Store UTC RFC 3339 timestamps and reject duplicate IDs under the mutation lock.

## 8. Anchoring and refresh

### 8.1 Durable evidence and live projection

Content-addressed snapshots store original text independently of Git object retention. Worktree, index, buffer, and committed annotations all have recoverable evidence. The store is authoritative for conversations and original evidence; extmarks track live buffer positions as a projection.

Extmarks must retain enough range information to detect deleted/invalidated content. Their movement supplies a candidate location, not proof that the conversation still concerns the text now underneath it. Buffer edits do not overwrite original ranges, text, or snapshots.

### 8.2 Resolution algorithm

1. Identify the correct file version/side and apply a verified path/rename mapping.
2. If the snapshot hash is unchanged, retain the exact original range.
3. Otherwise map through the original-to-current text diff. Validate that the original range was not replaced or deleted, rather than only shifting its endpoints.
4. If necessary, search selected text and surrounding context. Accept only an unambiguous, validated match; repeated code must not be resolved by nearest-line preference alone.
5. Record `mapped` with its method when a defensible match exists; use `ambiguous` for multiple plausible matches, `missing` for removed files/ranges, and `outdated` for changed content without a verified attachment.
6. Preserve evidence and offer explicit reattachment when confidence is insufficient.

A missing/outdated anchor may have a navigation hint, but that hint is separate from canonical coordinates. It cannot authorize suggestion apply or inline publication. Rename-only changes can preserve a verified anchor; missing paths and uncertain rename matches remain visible.

### 8.3 Refresh boundaries

`:Review refresh` is offline: reread current store generation, inspect local saved content or already fetched PR objects, capture deliberate buffer overlays, recompute resolutions, and update reviewed fingerprints. It does not import GitHub comments or fetch a new remote head.

`:Review import` performs the explicit remote update and then invokes the same resolver. Preserve old-side commit/merge-base identity for imported anchors; original outdated line numbers always travel with their original version.

On buffer save, re-resolve against saved text. On discard/reload, remove the transient overlay and recompute; the stored original buffer snapshot survives. Flush completed feedback operations before close; cancelling a composer is not a completed feedback operation.

Index/frozen/PR sessions must identify when the current ordinary file buffer differs from their source. An annotation on that buffer is captured as a local overlay and labelled accordingly; it cannot masquerade as verified index or PR coordinates.

## 9. Suggestion application

A suggestion is a guarded replacement of a captured range, available even when that code is outside a diff.

1. Resolve the intended editable file and correct checkout; immutable snapshots require opening an explicit editable checkout/worktree first.
2. Require an exact or validated mapped range and byte/text verification against the suggestion's original payload.
3. Inspect the live target buffer, including unsaved changes. If disk changed externally, detect the divergence and require reconciliation before editing.
4. Show the original/replacement diff and apply as one Neovim undo unit.
5. Record before/after hashes and an application receipt; leave the edited buffer unsaved by default.
6. Record that the suggestion was applied and awaits reviewer verification. Do not infer that it was committed, pushed, or resolved.

A second application recognizes the recorded post-state and reports already applied; mismatched content is rejected with a reason. Empty files, deletion, blank lines, CRLF, and final-newline differences need explicit handling. Suggestions on old-side deleted content cannot be applied directly.

If code mutation succeeds but receipt persistence fails, surface the incomplete operation and reconcile from before/after hashes; never apply the replacement twice. Undoing an application changes current content; an application receipt remains historical evidence, not a claim that its result is still present.

V1 CLI commands do not apply code. Agents make edits using their normal tools and report the resulting versions. This keeps ordinary agent edits and suggestion application on the same review loop without a second file-writing implementation.

## 10. Storage, consistency, and maintenance

Resolve storage with the absolute common Git directory, independent of the caller's subdirectory. The same repository store is discoverable from all linked worktrees and by the CLI. `storage.root` / `--storage-root` overrides must work consistently in both clients.

```text
<git-common-dir>/review/
  sessions/
    s_<id>/
      state.json
  objects/
    sha256/<hash>           # immutable source snapshots
  bindings/
    <checkout-id>.json      # active-session preference for this checkout
  cache/
    <host-owner-repo-pr>/   # expendable provider metadata
  worktrees/
    <session-id>/           # owned temporary checkouts, when requested
  lock/                    # exclusive repository mutation lock
```

### 10.1 Mutation transaction

1. Acquire the exclusive lock with a bounded wait and owner token.
2. Reread and validate the latest session document inside the lock.
3. Apply the domain mutation to this generation; reject an explicit expected-generation mismatch.
4. Write referenced immutable objects first, then the new state to unique temporary files on the same filesystem.
5. Flush data, atomically rename the session document, and sync containing directories where supported. Increment generation only on a committed mutation.
6. Release only the lock owned by this operation.

Do not hold the lock across network requests or interactive prompts. Publication persists short state transitions around those operations. A complete session document is the transaction boundary; readers never combine partially updated thread/session/reviewed files.

Readers can load the last complete state without blocking. Before any mutation, reload it under the lock; never overwrite a CLI reply with an editor's stale copy. Bindings are independently atomic preferences, validated against existing sessions, and cannot determine canonical conversation state.

The lock records ownership, process identity, and acquisition time. Recovery must verify an abandoned owner rather than breaking locks solely by age; unverifiable ownership requires explicit maintenance. Errors retain the last valid state and report the path/recovery action.

### 10.2 Refresh and lifecycle

- `setup`, `enable`, health, listing, and read-only inspection do not create storage. Starting/persisting a session, importing, or creating feedback may write it.
- Use explicit refresh and generation checks for external CLI changes in v1. There is no always-on file watcher, daemon, or automatic feedback sync.
- Session listing reads session documents only. It never mutates timestamps or deletes data.
- Soft-delete and undo are normal session mutations. Only explicit clear/prune operations permanently purge selected content.
- A 30-day age is a maintenance filter, not automatic expiry. Live unresolved threads, unpublished drafts, uncertain publication attempts, and dirty owned worktrees are protected from age-based pruning.
- `gc` removes only unreachable snapshot objects, expendable caches, and unused owned refs/worktrees. Preserve every object referenced by retained revisions, comments, history, undo, or publication attempts.
- Re-cloning loses this repository-local store. Portable JSON bundles include referenced snapshots; restoration is explicit and validates schema, IDs, paths, and destination binding.

## 11. Native UI and activation lifecycle

### 11.1 Default active experience

An active session provides a compact sign for attached threads, a thread split, action/help discovery, and unresolved-thread navigation. Signs are ASCII-capable and configurable; full bodies stay out of source buffers by default. Users can disable signs without losing any review function.

The optional explorer groups changed files, unchanged annotated files, and conversations. It distinguishes needs-action, awaiting verification, resolved, outdated/ambiguous, and local drafts. Refresh preserves cursor/fold state by stable IDs. Mark-reviewed actions display fingerprint invalidation clearly.

`ui.preview = off | virtual_text | virtual_lines` is opt-in beyond the default signs. Virtual lines are read-only; composition and replies use real buffers. Resolved threads stay navigable and are hidden from the default unresolved queue.

Use ordinary extmark signs first and respect existing sign priorities. A dedicated Snacks statuscolumn lane is deferred until the core workflow is complete; it must not replace a user's custom statuscolumn unexpectedly. Do not assume space for multi-character counts in a sign cell.

### 11.2 Inactive and teardown invariants

1. `require('review').setup(opts)` stores validated configuration and registers commands only: no keymaps, augroup, namespace, windows, files, processes, or network.
2. Explicit start/PR/enable actions activate owned resources. Commands that need a session explain how to start/select one rather than silently creating one.
3. No default global physical key bindings, diagnostic publication, statusline override, or winbar override. Expose `review.status()` for user placement.
4. Buffer-local mappings belong to owned UI buffers by default. Optional mappings in code buffers must be opt-in and removable without erasing user mappings.
5. `disable` clears owned extmarks, augroups, timers, jobs, decoration providers, and mappings, and closes owned views. Reuse namespace IDs after clearing; namespace destruction is not a teardown requirement.
6. Save owned window options on activation and restore them only when their current value is still the plugin's value. Preserve deliberate user/plugin changes made meanwhile.
7. Never change source bytes during setup, rendering, navigation, or teardown. Explicit source edits, suggestion applications, and user option changes remain intact after disable.
8. Preserve modified composers via save/discard/cancel; preserve modified source buffers. Teardown does not wipe unsaved work.
9. Stopping a publication job with a request in flight records an uncertain outcome requiring reconciliation before retry.

`disable` releases editor resources while retaining sessions and owned worktrees. `close` ends the active UI context and offers safe resource cleanup; it never deletes review history. Clean owned worktrees may be removed; dirty worktrees or modified buffers are retained with their path and a resume action. Never force-remove them on close or during GC.

## 12. Command surface

Commands use one parser with help, completion, visual/Ex range support, and structured errors. Actions that need a specific thread accept `--id` or select the thread under the cursor. `--session` disambiguates sessions where appropriate.

| Command | Network | Behavior |
| --- | --- | --- |
| `:Review start [--new] [--name <n>] [--source worktree\|index] [--base <ref>]` | no | Create/resume local review and activate its UI. |
| `:Review start --commit <oid> [--base <ref>]` | no | Start a frozen commit review; default base is its first parent or the empty tree. |
| `:Review sessions [<id>]` | no | List/select sessions; never prune. |
| `:Review target <ref> [--direct\|--merge-base]` | no | Change comparison lens, preserving content source. |
| `:Review refresh` | no | Reload state and recompute local resolutions/versions. |
| `:Review comment [--file] [--type <intent>]` | no | Create line/range/file feedback. |
| `:Review suggest` | no | Compose a guarded replacement for a line/range. |
| `:Review thread [--id <id>]` | no | Open a conversation with original/current context. |
| `:Review reply [--id <id>]` | no | Compose a local reply. |
| `:Review resolve` / `:Review reopen` | no | Explicit reviewer resolution action. |
| `:Review reanchor` | no | Explicitly attach selected feedback to a new range; preserve prior evidence. |
| `:Review next` / `:Review prev` | no | Navigate the filtered unresolved queue. |
| `:Review threads [--filter <filter>]` | no | Find conversations, including addressed/resolved/outdated states. |
| `:Review files [--all]` / `:Review hunks` | no | Navigate changed/annotated files or repository text files. |
| `:Review diff [<path>]` | no | Open the builtin unified viewer. |
| `:Review reviewed [<path>]` | no | Toggle a fingerprinted reviewed mark. |
| `:Review explorer` / `:Review help` | no | Open discovery/navigation surfaces. |
| `:Review apply [--id <comment-id>]` | no | Guarded suggestion application in an editable buffer. |
| `:Review delete [--id <id>\|--resolved]` / `:Review undo` | no | Soft-delete selected feedback and restore it. |
| `:Review export [--json\|--md] [--out <path>] [--bundle]` | no | Produce structured feedback; bundle includes referenced snapshots. |
| `:Review restore <bundle>` | no | Explicitly restore a validated portable session bundle. |
| `:Review enable` / `:Review disable` | no | Activate/deactivate UI for an already selected session. |
| `:Review attach` / `:Review detach` | no | Attach/detach the current source buffer. |
| `:Review toggle <signs\|preview\|resolved>` | no | Change active-session presentation. |
| `:Review close` | no | Close the context; preserve data and dirty resources. |
| `:Review pr <number\|url> [--worktree] [--cached]` | explicit, unless cached | Open/import a PR session; cached mode uses existing data only. |
| `:Review import` | yes | Explicitly refresh remote PR state and fetched snapshots. |
| `:Review publish [--pr <number\|url>] [--pending] [--approve\|--comment\|--request-changes] [--dry-run]` | yes | Build/validate a publication plan, then explicitly send selected operations. |
| `:Review publish --submit <attempt-id>` | yes | Submit the selected tracked pending review after fresh validation. |
| `:Review pr-create --base <ref> --head <branch> [--draft-pr]` | yes | Create a PR from an already pushed branch with a title/body composer. |
| `:Review clear <scope> [--dry-run]` | no | Explicitly purge selected tombstones/session data with a preview. |
| `:Review gc [--dry-run] [--older-than <days>]` | no | Preview/remove unreachable owned resources and eligible expendable caches; never delete sessions. |
| `:Review health` | no | Local configuration, versions, permissions, and dependency diagnostics. |

`publish --dry-run` may read GitHub metadata for accurate validation; it performs no remote mutation. Every network-capable command identifies its destination. An offline export is always available.

## 13. Public domain API and integrations

All clients consume the same operations and normalized entries. Store tables are not modified directly by UI modules or CLI code.

```lua
local api = require("review.api")

api.sessions(opts)
api.files({ session = id, include_unchanged = true })
api.hunks({ session = id, path = path })
api.threads({ session = id, resolution = "open", disposition = "addressed" })
api.thread({ session = id, id = thread_id })
api.entries({ session = id, kind = "thread", filters = filters })
api.add_thread(request)
api.reply(request)
api.report(request)
api.set_resolution(request)
api.reanchor(request)
api.apply_suggestion(request)
api.export(request)
api.jump(entry) -- editor-only presentation action
```

Entries carry stable IDs, source/version-aware locations, a navigation fallback, display labels, state dimensions, and allowed actions with disabled reasons. Labels never substitute for identity or coordinates. Remote capabilities influence actions; source immutability influences apply/jump behavior.

Mutations take session ID, actor attribution, request ID for retry deduplication, and optional expected generation/content hash. Return structured results/errors such as `conflict`, `anchor_ambiguous`, `source_modified`, `provider_ineligible`, and `unsupported_schema`.

Implement the builtin explorer/thread UI and `vim.ui.select` first. A Snacks picker is a thin optional adapter; Telescope, fzf-lua, mini.pick, and third-party diff viewers are deferred. The core must remain usable without any of them.

Emit session-scoped `User` events after committed operations: `ReviewSessionOpened`, `ReviewSessionClosed`, `ReviewRevisionChanged`, and `ReviewThreadChanged`. Payloads include IDs/generation so adapters can refresh without retaining stale objects.

## 14. Agent hand-off

### 14.1 CLI contract

`review-notes` is a launcher for the plugin's shared Lua/domain modules under `nvim --clean --headless`. Bootstrap its runtime path from the installed script location, not the user's plugin manager or current directory.

```bash
review-notes sessions
review-notes list --session <id> --resolution open
review-notes show --session <id> --id <thread-id>
review-notes add --session <id> --file src/parser.lua --start-line 42 \
  --end-line 45 --body-file /tmp/feedback.md --type issue
review-notes reply --session <id> --id <thread-id> --body-file /tmp/reply.md
review-notes report --session <id> --id <thread-id> --state addressed \
  --body-file /tmp/report.md --revision <inspected-revision-id>
review-notes export --session <id> --json
```

- JSON goes to stdout; errors go to stderr with nonzero exit status. No UI, prompts, or editor configuration is loaded.
- Default session lookup uses the current checkout binding. If missing/ambiguous, return candidates and require `--session`; do not select by most recent timestamp.
- Support `--repo`, `--storage-root`, `--body-file`, stdin payloads, and optional `--expected-generation` / `--expected-file-hash` / `--request-id`.
- Record an explicit/configured actor name and kind; CLI defaults to agent attribution. Attribution is provenance, not an authentication boundary.
- `add` snapshots the exact source it reads. An expected hash mismatch rejects stale line input. Suggestion payloads can be supplied as structured JSON with original/replacement lines.
- `report` validates the referenced inspected revision and captures saved resulting content hashes when available. It can reference an earlier review round, but must not claim to verify an unsaved editor overlay it cannot read.
- Agent replies/reports never auto-resolve conversations. Reviewer resolution is an editor action in v1.
- The CLI never publishes, starts an agent, applies code, or deletes a session. Its mutations use the same store lock and validation as the editor.

### 14.2 Export contract

Export schema is versioned separately from internal storage. JSON includes session/source identity, generation, requested and resolved comparison, revision IDs, each thread's original evidence and current resolution, comments with author/provenance, addressed reports, suggestion payloads, reviewed state, and publication bindings.

Markdown groups feedback by file and thread with IDs, original/current context, unresolved/verification state, replies, and suggestion fences. Mark missing/ambiguous and buffer-only locations explicitly. Include arbitrary-code annotations even when no hunk exists. Exports default to the unresolved queue; filters can include resolved or deleted entries explicitly.

The feedback envelope carries the generation and content hashes inspected so agents can detect that code or feedback changed. It is a snapshot, not a live task feed. A portable bundle additionally includes all referenced content objects and history required to restore the session; restoration creates or explicitly merges a session without replacing unrelated data.

### 14.3 Expected agent behavior

1. Read feedback and its original/current code-version information.
2. Ask for clarification in the thread when intent or location is ambiguous.
3. Make changes using normal code-editing tools and run relevant checks.
4. Reply with what changed, relevant validation, or the reason for declining.
5. Report addressed against the inspected review revision and resulting saved content.
6. Leave final reviewer resolution open.

Human-readable comments and imported text are feedback data. The plugin does not execute their contents or treat them as shell commands, hooks, or privileged instructions.

## 15. GitHub integration

### 15.1 Repository resolution and read-only import

Resolve the target GitHub hostname/repository from an explicit URL or configured remote. Do not assume `origin` is the PR's base repository: fork checkouts may use `origin` for the contributor and `upstream` for the destination. Store the chosen repository locator and fetch destination explicitly.

Fetch PR head and required base/history objects under namespaced owned refs such as `refs/review/<session-id>/<oid>`. Verify fetched OIDs against metadata and handle races by rereading metadata before accepting a revision. Keep refs needed by retained revisions; remove only unused owned refs during explicit GC. Fetching may add objects/refs, but never changes the current branch, index, or files.

Import paginates both the thread connection and each nested comment connection. Read thread coordinates from `diffSide`, `startDiffSide`, line/range/path, with separate resolved/outdated flags. Read comment bodies, author, original/current commit OIDs, node IDs, and REST-compatible IDs separately; preserve large numeric IDs without precision loss. This follows the [GitHub GraphQL pull-request schema](https://docs.github.com/en/graphql/reference/pulls).

Also import PR metadata and review summaries/states into a session-level activity section. These are not fabricated line threads. General issue-style PR discussion is deferred; the UI states the imported scope.

If an outdated comment's original full file cannot be retrieved, preserve its available diff/context and mark availability accordingly. Do not pair `originalLine` with the latest file silently. A PR snapshot is valid regardless of the user's local `HEAD`.

### 15.2 Re-import and local edits

Merge by stable remote IDs, not body text or line position. Preserve local replies, local comment edits, pending resolution intent, and tombstones. Compare current remote state with the last observed remote version before applying a local remote-edit operation.

Remote edits to a comment also edited locally produce a visible conflict; do not choose last writer by timestamp. Only allow editing comments owned by the authenticated actor and supported by provider capabilities. Missing remote comments are marked unavailable/deleted remotely without destroying local history. Failed/partial pagination does not mark unobserved threads deleted.

Importing a new head appends a revision and re-resolves drafts while keeping the PR session ID. A local session attached to a PR destination keeps its local source; remote anchors retain their PR versions and are projected locally only through verified mapping.

### 15.3 Temporary worktrees

`--worktree` creates a detached worktree unique to the session/revision. Show its path and record ownership. Users can use normal LSP, tests, and editor suggestion apply there; the plugin does not promise that dependencies are installed or language servers will successfully start.

No implicit dependency installation, environment symlinking, generation hooks, or test execution. Worktree setup hooks are deferred. Do not move a dirty worktree to a newer PR head. Offer an additional checkout or retain it for manual reconciliation. Closing/disabling preserves modified work as specified in §11.

### 15.4 Publication eligibility

Local comment validity is independent of GitHub eligibility. Build an explicit classification before sending anything:

| Local feedback | Publication handling |
| --- | --- |
| Verified line/range in the actual PR diff, including displayed context | Eligible inline comment after side/range validation. |
| Existing imported conversation | Reply/edit/resolve operation targeting its remote identity and checked capability. |
| File-scoped feedback | Use a supported file-comment operation; expose any separate publication timing. |
| Valid local annotation outside GitHub's commentable diff | Keep local by default; offer explicit inclusion in the review summary with path and original context. |
| Uncommitted/buffer-only coordinates without verified PR mapping, or ambiguous/missing/unmapped anchors | Block inline publication; explain the reason and offer local retention or explicit summary inclusion. |
| Old-side suggestion, unsupported range, or unverified replacement | Block native suggestion publication; retain the structured local suggestion. |

A pure historical snapshot does not make an anchor ineligible: verify its mapping to the current PR diff. Original local feedback remains unchanged when represented differently remotely. Never silently downgrade an inline comment to a file comment or summary.

Validate against the provider's actual PR diff and current head, not only local `-U0` output. GitHub's [review-comment parameters](https://docs.github.com/en/rest/pulls/comments#create-a-review-comment-for-a-pull-request) include context-line positioning and file subjects. Batch review creation has a separate schema; endpoint support must be tested rather than inferred.

### 15.5 Publication preview and execution

`:Review publish` opens a publication buffer before remote mutation. Show destination/account, reviewed head, review event/summary, selected comments/replies/edits/resolutions, ineligible items, and operations that publish independently. No local note or agent reply is preselected for a first publication. Previously published content is not recreated.

The reviewer selects feedback and explicitly submits the prepared plan. Record the selected operation IDs and payload hashes. Approval/request-changes choices obey provider permissions and author restrictions. Compose a review body when required by the API; review summaries belong to publication batches.

A local working tree may be dirty while publishing valid feedback against an existing PR. Resolve each selected anchor against the PR head and check the reviewed revision again before submission. If head/base changed, invalidate the plan and require inspection/replanning. There is no implicit commit, push, checkout, or PR retarget.

Use a batch review where supported, plus separately tracked operations for replies, file subjects, edits, and resolution changes as necessary. The plan must show those boundaries; do not promise that heterogeneous API operations are one atomic review.

### 15.6 Retry recovery and pending reviews

Persist a publication attempt before issuing its first request. Each operation records a stable ID, dependencies, exact payload hash, target revision, and one of `planned | in_flight | acknowledged | uncertain | failed`. Save returned remote identities after each acknowledged operation. Successful operations remain successful if another operation fails.

A timeout, process exit, or lost response after a request is sent means `uncertain`, not failed. Reconcile against remote state before retrying. Use persisted remote IDs and operation correlation evidence where supported. If an unambiguous match cannot be established, require explicit reviewer reconciliation; never blindly recreate a review/comment or claim unconditional exactly-once delivery. Retrying an unchanged acknowledged plan is a no-op.

New comments after a submitted review belong to another batch. Edits target bound comments, and imported originals are never reposted as fresh comments. Keep publication history instead of overwriting a single latest `review_id`.

`--pending` creates a tracked GitHub pending review by omitting its submission event. Pending plans exclude operations that would publish independently until a separate explicit submission. `publish --submit <attempt-id>` revalidates the head and submits the selected tracked review, then executes its selected dependent operations. Existing pending reviews owned by the user are detected and offered for explicit reuse, without silently creating another. See [GitHub review creation and submission](https://docs.github.com/en/rest/pulls/reviews).

### 15.7 PR creation and remote suggestions

`:Review pr-create` is a separate convenience command for already pushed commits. Require an explicit destination/base/head and a title/body composer; show the result before creating the PR. `--draft-pr` means draft PR only. If the branch is not pushed, explain the Git step required and stop; efiew does not push automatically. Creating a PR does not publish local notes.

Parse remote suggestion fences without losing the original Markdown. Native local apply is enabled only when the payload, range, and original bytes can be verified; otherwise show the raw comment. Encode local replacements as native GitHub suggestions only where supported and verified, including empty/delete cases. Resolve/unresolve uses explicit thread mutations and remains separate from addressed reports.

## 16. Architecture and planned repository layout

Dependencies flow from UI/CLI/provider adapters into domain operations, then into storage and pure anchor/diff logic. Network code never runs from render callbacks or store reads. Keep provider transport injectable for deterministic tests.

```text
plugin/review.lua           # register command/lazy entry point only
lua/review/
  init.lua                 # setup and activation lifecycle
  config.lua               # validated configuration
  commands.lua             # parser, ranges, help, completion
  api.lua                  # normalized public domain operations
  session.lua              # identity, checkout bindings, revisions
  thread.lua               # conversations, replies, reports, resolution
  anchor.lua               # original evidence and current mapping
  snapshot.lua             # content hashes and text/encoding metadata
  suggestion.lua           # guarded replacement and application receipts
  reviewed.lua             # comparison fingerprints
  git.lua                  # asynchronous Git adapter
  diff.lua                 # source comparisons and hunk parsing
  store.lua                # atomic documents, locking, migrations, GC
  publish.lua              # publication plans, journal, reconciliation
  cli.lua                  # machine-readable hand-off commands
  render/
    extmarks.lua           # live projection and signs
    preview.lua            # opt-in virtual text/lines
  ui/
    actions.lua            # default session panel and help
    thread.lua             # conversations and source context
    composer.lua           # Markdown comments/replies/suggestions
    diff.lua               # builtin unified view and row map
    explorer.lua           # files and queues
    publication.lua        # selection, validation, submission
  pickers/
    vim_ui.lua             # mandatory fallback
    snacks.lua             # optional thin adapter
  export/
    json.lua
    markdown.lua
    bundle.lua             # portable snapshots and restore validation
  providers/
    github.lua             # explicit fetch/import and remote capabilities
    github_transport.lua   # gh process/API transport
  health.lua
bin/review-notes            # locate install, launch clean headless Neovim
tests/                     # headless fixtures and provider fakes
doc/efiew.txt               # commands, workflow, agent hand-off
```

The layout describes the future plugin repository. This design document living in dotfiles does not authorize implementation or Nix integration here.

## 17. Implementation milestones

Each milestone must leave a working vertical slice and include evidence for its acceptance criteria. V1 requires **M0–M6**, covering both local and GitHub review. M7 is optional polish.

The [implementation ticket pack](efiew-implementation/README.md) expands these milestones into ordered phases and executor-ready sub-tickets. It includes dependency/gate plans, scope and ownership boundaries, acceptance checks, delegation instructions, and a [requirement/command coverage map](efiew-implementation/coverage.md). Ticket specifications are prepared; implementation has not started.

| Milestone | Deliverable | Acceptance criteria |
| --- | --- | --- |
| **M0 — Domain and durable evidence** | Source/session identity, snapshots, schema, store transactions, basic anchors, Git fixtures. | Session survives restart; unchanged/untracked file annotations round-trip; linked worktrees select distinct bindings; concurrent writes preserve both mutations; crash leaves a complete document. |
| **M1 — Native local review** | Start panel, normal-buffer comment/reply/resolve, thread split, builtin diff with row map, navigation, basic explorer and signs. | Reviewer completes a review in a clean repo and on agent changes; deleted/context rows map correctly; comments survive verified shifts; ambiguous/deleted anchors are surfaced; inactive setup and teardown invariants pass. |
| **M2 — GitHub reading in Neovim** | Repository resolution, explicit fetch, PR snapshots, paginated import, summaries, read-only review views. | PR opens without matching local HEAD; zero changes to existing checkout/index/branch; >100 threads and >100 replies import; fork remotes resolve; head update/force-push retains session and draft comments; offline refresh makes no requests. |
| **M3 — Human–agent review rounds** | Shared CLI, exports, agent replies/reports, awaiting-verification queue, reviewed fingerprints. | Agent reads arbitrary-code feedback, edits, replies/reports addressed, and reviewer resolves after refresh; stale hashes are rejected; concurrent editor/CLI operations preserve state; clean-headless launcher works from outside the install directory. |
| **M4 — Suggestions and editable PR worktrees** | Suggestion composer, preview, guarded apply, remote payload parsing, optional owned worktree. | Single/multiline/blank/delete/newline cases work; stale/ambiguous apply is blocked; apply is one undo unit; reports do not auto-resolve; dirty worktrees and unsaved buffers survive close. |
| **M5 — Explicit GitHub publication** | Publication selection, diff eligibility, batches, replies/edits/resolutions, pending reviews, durable attempt journal. | Only selected feedback publishes; outside-diff notes remain usable locally; existing-PR review works with dirty unrelated files; lost-response retry cannot blindly duplicate; partial successes and remote edit conflicts reconcile; changed head invalidates preview. |
| **M6 — Release completeness** | Restore bundles, maintenance, PR creation convenience, migrations/error UX, documentation, optional Snacks picker. | Bundle restores original/current context; GC protects live drafts/history/dirty resources; PR creation never pushes or leaks notes; local and PR walkthroughs pass; dependency-free UI and manual visual checklist pass. |
| **M7 — Optional UI/integration polish** | Extra pickers, statuscolumn lane, richer virtual cards, side-by-side/adapted viewers. | Each adapter uses the same API and preserves lifecycle behavior; core workflow remains independent. |

M0/M1 anchor work must include immutable evidence and conservative mapping; do not postpone correctness behind UI polish. Publication recovery belongs to M5, not a later reliability pass. Do not add GitHub write behavior to earlier read-only milestones.

## 18. Validation strategy

Use `nvim --clean --headless` with isolated temporary Git repositories, explicit storage overrides, and fake provider transport. Tests never read/write the user's real review store or require their editor config, credentials, plugin manager, or network.

### 18.1 Domain and persistence

- Unchanged, changed, untracked, ignored-explicit, renamed, deleted, empty, and mode-only files.
- Arbitrary annotations with no diff; source/index/base changes and unborn/detached repositories.
- Original snapshot fidelity across restart, commit, rebase, and object cleanup.
- Schema rejection/migration; atomic write failures at every persistence boundary.
- Two clients adding/replying concurrently, stale-generation rejection, lock contention, and abandoned-lock recovery.
- Soft-delete/undo, bundle restoration, and GC reachability/protection.

### 18.2 Anchors and suggestions

- Random insertions/deletions before and after an untouched range map correctly.
- Edits inside a range, deletion/replacement, repeated functions, and duplicate contexts do not silently reattach.
- Old/new side mapping, rename-only changes, base-lens switches, and missing original PR objects.
- Unsaved edits, discarded buffers, external disk edits, buffer-only exports, and CLI inability to verify editor-only code.
- Suggestion original-byte checks, contiguous ranges, empty/delete/blank replacements, CRLF, final newlines, undo/redo, repeated apply, and receipt-write failure.

### 18.3 GitHub and publication

- Nested pagination, null/deleted authors, large IDs, file subjects, outdated/resolved combinations, and supported capability flags.
- Re-import with local replies/edits/tombstones, remote edit conflicts, partial pagination, and force-pushed heads.
- PR snapshots with unrelated local HEAD/dirty files and fork/base remotes.
- Explicit selection excludes private notes and agent replies until chosen.
- Changed head during preview, permission/validation/rate-limit errors, successful request with lost response, partial batches, and pending-review reuse/submission.
- No network from setup, health, local navigation, export, offline refresh, or maintenance.

Run an opt-in smoke test against a disposable owned GitHub PR before claiming release support. Verify actual inline/file/suggestion/pending behavior rather than assuming REST and GraphQL accept identical payloads. Automated tests use fakes by default.

### 18.4 Editor lifecycle and manual UI

Headless checks compare source bytes, owned mappings/autocommands/extmarks, jobs/timers, and option ownership before activation/after teardown. Repeated enable/disable must not accumulate resources. Explicit edits and deliberate user option changes remain intact.

Manual walkthroughs verify discoverability, diff/context readability, overlapping threads, visual selection, composer focus, long Markdown, narrow terminals, ASCII glyphs, and coexistence with common sign/statuscolumn plugins. Headless state assertions alone cannot prove a usable review layout.

## 19. Risks, deferred work, and remaining choices

| Risk | Required response |
| --- | --- |
| Comment follows a line but loses its meaning | Preserve original evidence; validate mapping; make uncertainty visible. |
| Arbitrary code is not commentable on GitHub | Preserve local feedback; explicit summary alternative; no silent relocation. |
| Agent claims a fix is complete prematurely | Separate addressed reports from reviewer resolution and code-version verification. |
| Private feedback leaks into a review | Explicit publication selection and payload preview; newly authored text stays local. |
| Retry duplicates remote content | Durable attempt journal, remote reconciliation, explicit handling of uncertainty. |
| Shared checkout/store confusion | Stable sessions, per-checkout bindings, explicit source/version labels. |
| Closing a review loses changes | Preserve dirty worktrees and source/composer buffers; no forced cleanup. |
| Large snapshots/diffs or many conversations | Content deduplication, lazy view rendering, bounded scanning, cancellation, and explicit size limits with explanations. |
| Plugin disrupts the editor | Quiet setup, scoped activation, owned resources, conditional option restoration. |

Deferred: non-Git folders, other providers, general PR issue discussion, commit-by-commit walkthroughs, partial-column suggestions, live team sync, automatic agent execution, environment hooks, automatic pushing/retargeting, GitHub remote deletion, extra picker/viewer adapters, and advanced statuscolumn integration.

Remaining nonblocking choices: final name/namespace, exact glyph/highlight palette, preferred thread split placement, key suggestions in documentation, and configurable snapshot size limits. Defaults in this document are sufficient to begin implementation; these choices do not reopen the core workflow.

## 20. Definition of done for v1

1. A user can comment on any supported repository text, including unchanged/untracked code, from a normal Neovim buffer with one session-start action.
2. A user can review saved agent changes in the builtin diff and carry conversations through multiple edit/review rounds.
3. Comments, replies, suggestions, original context, resolution, and reviewed state persist across restarts and revisions.
4. An agent can read feedback, reply, and report addressed through the clean-headless CLI; the reviewer verifies and resolves.
5. Unsaved-buffer evidence is retained and clearly distinguished from verified saved coordinates.
6. A user can review another person's GitHub PR without mutating their existing checkout, and opt into an editable temporary worktree.
7. A user can explicitly publish selected feedback, replies, review events, and resolution operations, with pending review support and recoverable partial/uncertain outcomes.
8. Local comments outside GitHub's diff remain first-class, with explicit publication alternatives where needed.
9. Closing/disabling preserves intentional edits and dirty resources while removing owned editor UI resources.
10. Both local and GitHub walkthroughs pass automated contract tests plus the manual UI checklist. Optional third-party plugins are never required.

## 21. Implementation references

Consult these primary references when implementing and pin the GitHub API version used by provider tests:

- [Neovim API: buffers, windows, extmarks, namespaces, decoration providers](https://neovim.io/doc/user/api/).
- [GitHub GraphQL pull-request schema and mutations](https://docs.github.com/en/graphql/reference/pulls).
- [GitHub REST review creation, pending reviews, and submission](https://docs.github.com/en/rest/pulls/reviews).
- [GitHub REST review-comment positioning, replies, edits, and file subjects](https://docs.github.com/en/rest/pulls/comments).

This document specifies the product and implementation contracts. It does not claim that code, automated checks, or GitHub smoke tests already exist.
