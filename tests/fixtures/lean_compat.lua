-- Deterministic schema-v1 compatibility fixtures for the lean-patch baseline.
-- These are public persisted documents, not snapshots of private Lua tables.

local schema = require("review.schema")

local M = {}

local function sha(bytes)
  return "sha256:" .. vim.fn.sha256(bytes)
end

local function id(prefix, label)
  return prefix .. "_" .. vim.fn.sha256("lean:" .. label):sub(1, 32)
end

local function lines_anchor(revision_id, snapshot_id, selected)
  return {
    scope = "line",
    side = "content",
    original = {
      revision_id = revision_id,
      path = "src/a.lua",
      source = "worktree",
      snapshot_id = snapshot_id,
      start_line = 2,
      end_line = 2,
      selected_lines = selected,
      context_before = { "local one = 1" },
      context_after = { "local three = 3" },
      availability = "saved",
    },
    current = {
      revision_id = revision_id,
      path = "src/a.lua",
      snapshot_id = snapshot_id,
      state = "exact",
      start_line = 2,
      end_line = 2,
      availability = "saved",
    },
  }
end

local function file_anchor(revision_id, snapshot_id)
  return {
    scope = "file",
    side = "content",
    original = {
      revision_id = revision_id,
      path = "src/a.lua",
      source = "worktree",
      snapshot_id = snapshot_id,
      availability = "saved",
    },
    current = {
      revision_id = revision_id,
      path = "src/a.lua",
      snapshot_id = snapshot_id,
      state = "exact",
      availability = "saved",
    },
  }
end

local function locked_thread(fields)
  local created = schema.new_thread(fields)
  assert(created.ok, vim.inspect(created.error))
  return created.value
end

local function locked_comment(fields)
  local created = schema.new_comment(fields)
  assert(created.ok, vim.inspect(created.error))
  return created.value
end

local function reviewed_mark(path, snapshot_id)
  return {
    path = path,
    comparison_id = "comparison",
    fingerprint = {
      scope = "file",
      path = path,
      version = snapshot_id,
      hash = "fingerprint-hash",
    },
    fingerprint_hash = "fingerprint-hash",
    scope = "file",
    reviewed_at = "2026-12-09T10:00:00Z",
    actor = { name = "reviewer", kind = "human" },
  }
end

function M.local_session()
  local bytes = "local one = 1\nlocal two = 2\nlocal three = 3\n"
  local snapshot_id = sha(bytes)
  local revision_id = id("r", "local-revision")
  local suggestion_comment_id = id("c", "local-suggestion")
  local reply_comment_id = id("c", "local-reply")
  local root_comment_id = id("c", "local-root")
  local deleted_comment_id = id("c", "local-deleted-comment")
  local deleted_thread_id = id("t", "local-deleted-thread")
  local thread_id = id("t", "local-thread")
  local file_thread_id = id("t", "local-file-thread")
  local report_id = id("a", "local-report")
  local application_id = id("x", "local-application")
  local attempt_id = id("p", "local-attempt")

  local revision = schema.new_revision({
    id = revision_id,
    created_at = "2026-12-09T09:00:00Z",
    content_source = "worktree",
    source_head_oid = "head",
    base_ref = "main",
    base_oid = "base",
    head_oid = "head",
    policy = "direct",
    files = { { path = "src/a.lua", side = "content", snapshot_id = snapshot_id } },
  })
  assert(revision.ok, vim.inspect(revision.error))

  local thread = locked_thread({
    id = thread_id,
    type = "issue",
    origin = "local",
    resolution = "open",
    anchor = lines_anchor(revision_id, snapshot_id, { "local two = 2" }),
    created_at = "2026-12-09T09:10:00Z",
    updated_at = "2026-12-09T09:30:00Z",
    comments = {
      locked_comment({
        id = root_comment_id,
        author = { name = "reviewer", kind = "human" },
        kind = "text",
        body = "Please explain the middle line.",
        visibility = "local",
        created_at = "2026-12-09T09:10:00Z",
      }),
      locked_comment({
        id = reply_comment_id,
        author = { name = "agent", kind = "agent" },
        kind = "text",
        body = "It preserves the previous value.",
        visibility = "local",
        created_at = "2026-12-09T09:20:00Z",
      }),
      locked_comment({
        id = deleted_comment_id,
        author = { name = "reviewer", kind = "human" },
        kind = "text",
        body = "Temporary note.",
        visibility = "local",
        created_at = "2026-12-09T09:21:00Z",
        deleted_at = "2026-12-09T09:22:00Z",
      }),
      locked_comment({
        id = suggestion_comment_id,
        author = { name = "reviewer", kind = "human" },
        kind = "suggestion",
        body = "Suggested replacement.",
        visibility = "local",
        created_at = "2026-12-09T09:25:00Z",
        suggestion = {
          original_snapshot_id = snapshot_id,
          start_line = 2,
          end_line = 2,
          original_lines = { "local two = 2" },
          original_hash = sha("local two = 2\n"),
          replacement_lines = { "local two = 22" },
        },
      }),
    },
    addressed_reports = {
      {
        id = report_id,
        state = "addressed",
        actor = { name = "agent", kind = "agent" },
        body = "Applied locally and verified.",
        inspected_revision_id = revision_id,
        resulting_hashes = { ["src/a.lua"] = snapshot_id },
        created_at = "2026-12-09T09:40:00Z",
      },
    },
    applications = {
      {
        id = application_id,
        comment_id = suggestion_comment_id,
        before_hash = snapshot_id,
        after_hash = sha("local one = 1\nlocal two = 22\nlocal three = 3\n"),
        start_line = 2,
        end_line = 2,
        replacement_lines = { "local two = 22" },
        actor = { name = "reviewer", kind = "human" },
        revision_id = revision_id,
        applied_at = "2026-12-09T09:45:00Z",
        saved = true,
      },
    },
  })

  local file_thread = locked_thread({
    id = file_thread_id,
    type = "note",
    origin = "local",
    resolution = "resolved",
    anchor = file_anchor(revision_id, snapshot_id),
    created_at = "2026-12-09T09:50:00Z",
    updated_at = "2026-12-09T09:55:00Z",
    comments = {
      locked_comment({
        id = id("c", "local-file-comment"),
        author = { name = "reviewer", kind = "human" },
        kind = "text",
        body = "Whole-file note.",
        visibility = "local",
        created_at = "2026-12-09T09:50:00Z",
      }),
    },
  })

  local deleted_thread = locked_thread({
    id = deleted_thread_id,
    type = "issue",
    origin = "local",
    resolution = "open",
    anchor = lines_anchor(revision_id, snapshot_id, { "local three = 3" }),
    created_at = "2026-12-09T08:00:00Z",
    updated_at = "2026-12-09T08:10:00Z",
    deleted_at = "2026-12-09T08:10:00Z",
    comments = {
      locked_comment({
        id = id("c", "local-deleted-root"),
        author = { name = "reviewer", kind = "human" },
        kind = "text",
        body = "Deleted thread tombstone.",
        visibility = "local",
        created_at = "2026-12-09T08:00:00Z",
      }),
    },
  })

  local attempt = schema.new_publication_attempt({
    id = attempt_id,
    state = "acknowledged",
    target_revision_id = revision_id,
    created_at = "2026-12-09T10:10:00Z",
    updated_at = "2026-12-09T10:11:00Z",
    operations = {
      {
        id = id("o", "local-operation"),
        kind = "inline_comment",
        state = "acknowledged",
        payload_hash = "sha256:payload",
        visibility = "batch_review",
        payload = { path = "src/a.lua", line = 2, body = "Please explain the middle line." },
        thread_id = thread_id,
        comment_id = root_comment_id,
      },
    },
  })
  assert(attempt.ok, vim.inspect(attempt.error))
  attempt.value.mode = "immediate"
  attempt.value.submitted = true
  attempt.value.event = "COMMENT"

  local document = schema.new_session({
    id = id("s", "local-session"),
    generation = 7,
    name = "Lean compatibility local session",
    created_at = "2026-12-09T09:00:00Z",
    updated_at = "2026-12-09T10:11:00Z",
    source = {
      kind = "local",
      content_source = "worktree",
      checkout_id = "checkout-local",
      root = "/old/checkout",
    },
    comparison = {
      content_source = "worktree",
      base_ref = "main",
      base_oid = "base",
      head_oid = "head",
      policy = "direct",
    },
    revisions = { revision.value },
    current_revision_id = revision_id,
    threads = { thread, file_thread, deleted_thread },
    reviewed = { ["comparison\0src/a.lua"] = reviewed_mark("src/a.lua", snapshot_id) },
    publication_attempts = { attempt.value },
    undo = {
      {
        id = id("u", "local-undo"),
        kind = "comment_delete",
        target_id = deleted_comment_id,
        thread_id = thread_id,
        at = "2026-12-09T09:22:00Z",
        actor = { name = "reviewer", kind = "human" },
      },
    },
    remote_activity = {},
    owned_resources = {},
  })
  assert(document.ok, vim.inspect(document.error))
  local after_bytes = "local one = 1\nlocal two = 22\nlocal three = 3\n"
  return {
    name = "compat-local",
    document = document.value,
    objects = {
      [snapshot_id] = bytes,
      [sha(after_bytes)] = after_bytes,
    },
  }
end

function M.pr()
  local bytes = "local one = 1\nlocal two = 2\nlocal three = 3\n"
  local snapshot_id = sha(bytes)
  local revision_id = id("r", "pr-revision")
  local remote_thread_id = id("t", "pr-remote-thread")
  local remote_comment_id = id("c", "pr-remote-comment")
  local local_reply_id = id("c", "pr-local-reply")
  local pending_thread_id = id("t", "pr-pending-thread")
  local pending_comment_id = id("c", "pr-pending-comment")

  local revision = schema.new_revision({
    id = revision_id,
    created_at = "2026-12-09T11:00:00Z",
    content_source = "pr",
    source_head_oid = "pr-head",
    base_ref = "main",
    base_oid = "pr-base",
    head_oid = "pr-head",
    merge_base_oid = "pr-base",
    policy = "merge-base",
    files = { { path = "src/a.lua", side = "content", snapshot_id = snapshot_id } },
  })
  assert(revision.ok, vim.inspect(revision.error))

  local remote_thread = locked_thread({
    id = remote_thread_id,
    type = "issue",
    origin = "imported",
    resolution = "open",
    anchor = lines_anchor(revision_id, snapshot_id, { "local two = 2" }),
    created_at = "2026-12-09T11:10:00Z",
    updated_at = "2026-12-09T11:20:00Z",
    remote = {
      provider = "github",
      hostname = "github.com",
      owner = "base",
      repo = "repo",
      number = 1,
      thread_node_id = "PRRT_remote_thread",
      last_observed_resolution = false,
      resolved = false,
      capabilities = { can_reply = true, can_resolve = true, can_edit = true },
    },
    comments = {
      locked_comment({
        id = remote_comment_id,
        author = { name = "remote-reviewer", kind = "human" },
        kind = "text",
        body = "Remote feedback.",
        visibility = "remote",
        created_at = "2026-12-09T11:10:00Z",
        remote = {
          provider = "github",
          hostname = "github.com",
          owner = "base",
          repo = "repo",
          number = 1,
          node_id = "PRRC_remote_comment",
          rest_id = "12345678901234567890",
          thread_node_id = "PRRT_remote_thread",
          author = "remote-reviewer",
          body = "Remote feedback.",
          last_observed_body = "Remote feedback.",
        },
      }),
      locked_comment({
        id = local_reply_id,
        author = { name = "reviewer", kind = "human" },
        kind = "text",
        body = "Local reply not yet published.",
        visibility = "local",
        created_at = "2026-12-09T11:20:00Z",
      }),
    },
    addressed_reports = {
      {
        id = id("a", "pr-report"),
        state = "addressed",
        actor = { name = "agent", kind = "agent" },
        body = "Verified against the PR head.",
        inspected_revision_id = revision_id,
        resulting_hashes = { ["src/a.lua"] = snapshot_id },
        created_at = "2026-12-09T11:25:00Z",
      },
    },
  })

  local pending_thread = locked_thread({
    id = pending_thread_id,
    type = "suggestion",
    origin = "local",
    resolution = "open",
    anchor = lines_anchor(revision_id, snapshot_id, { "local three = 3" }),
    created_at = "2026-12-09T11:30:00Z",
    updated_at = "2026-12-09T11:30:00Z",
    comments = {
      locked_comment({
        id = pending_comment_id,
        author = { name = "reviewer", kind = "human" },
        kind = "suggestion",
        body = "Pending review suggestion.",
        visibility = "local",
        created_at = "2026-12-09T11:30:00Z",
        suggestion = {
          original_snapshot_id = snapshot_id,
          start_line = 3,
          end_line = 3,
          original_lines = { "local three = 3" },
          original_hash = sha("local three = 3\n"),
          replacement_lines = { "local three = 33" },
        },
      }),
      locked_comment({
        id = id("c", "pr-deleted-comment"),
        author = { name = "reviewer", kind = "human" },
        kind = "text",
        body = "Deleted PR note tombstone.",
        visibility = "local",
        created_at = "2026-12-09T11:31:00Z",
        deleted_at = "2026-12-09T11:32:00Z",
      }),
    },
  })

  local attempt = schema.new_publication_attempt({
    id = id("p", "pr-pending-attempt"),
    state = "pending",
    target_revision_id = revision_id,
    created_at = "2026-12-09T11:40:00Z",
    updated_at = "2026-12-09T11:41:00Z",
    operations = {
      {
        id = id("o", "pr-pending-operation"),
        kind = "inline_comment",
        state = "acknowledged",
        payload_hash = "sha256:pending-payload",
        visibility = "batch_review",
        payload = { path = "src/a.lua", line = 3, body = "Pending review suggestion." },
        thread_id = pending_thread_id,
        comment_id = pending_comment_id,
        remote = { node_id = "PRRC_pending", rest_id = "999", pending_review_id = "777" },
      },
      {
        id = id("o", "pr-deferred-reply"),
        kind = "reply",
        state = "planned",
        payload_hash = "sha256:reply-payload",
        visibility = "independent",
        payload = {
          thread_node_id = "PRRT_remote_thread",
          comment_rest_id = "12345678901234567890",
          body = "Local reply not yet published.",
        },
        thread_id = remote_thread_id,
        comment_id = local_reply_id,
        deferred = true,
      },
    },
  })
  assert(attempt.ok, vim.inspect(attempt.error))
  attempt.value.mode = "pending"
  attempt.value.submitted = false
  attempt.value.intended_event = "COMMENT"
  attempt.value.pending_review = { rest_id = "777", node_id = "PRR_pending" }

  local document = schema.new_session({
    id = id("s", "pr-session"),
    generation = 4,
    name = "Lean compatibility PR session",
    created_at = "2026-12-09T11:00:00Z",
    updated_at = "2026-12-09T11:41:00Z",
    source = {
      kind = "pr",
      content_source = "pr",
      provider = { hostname = "github.com", owner = "base", repo = "repo", number = 1 },
      root = "/old/pr-checkout",
    },
    comparison = {
      content_source = "pr",
      base_ref = "main",
      base_oid = "pr-base",
      head_oid = "pr-head",
      policy = "merge-base",
    },
    revisions = { revision.value },
    current_revision_id = revision_id,
    threads = { remote_thread, pending_thread },
    reviewed = { ["comparison\0src/a.lua"] = reviewed_mark("src/a.lua", snapshot_id) },
    publication_attempts = { attempt.value },
    owned_resources = {
      { kind = "git_ref", ref = "refs/review/" .. id("s", "pr-session") .. "/head/pr-head" },
    },
  })
  assert(document.ok, vim.inspect(document.error))
  return {
    name = "compat-pr",
    document = document.value,
    objects = { [snapshot_id] = bytes },
  }
end

return M
