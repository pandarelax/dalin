#!/bin/sh
# Agent-simulating fixture: make an external saved edit, reply/report through
# the clean-headless CLI, and emit the current JSON export.
set -eu
CLI=$1
REPO=$2
SESSION=$3
THREAD=$4
REVISION=$5
BODY=$6
MARKER=${7:-agent changed}

printf 'one\n%s\nthree\nfour\n' "$MARKER" > "$REPO/a.txt"
"$CLI" reply --repo "$REPO" --session "$SESSION" --id "$THREAD" \
  --request-id "agent-reply-$THREAD" --body-file "$BODY" >/dev/null
"$CLI" report --repo "$REPO" --session "$SESSION" --id "$THREAD" \
  --state addressed --revision "$REVISION" \
  --request-id "agent-report-$THREAD" --body-file "$BODY" >/dev/null
"$CLI" export --repo "$REPO" --session "$SESSION" --json
