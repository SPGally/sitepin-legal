#!/usr/bin/env bash
# Work-session IDs: which /work run picked something up, on which machine, and a link to open it.
#
# An ID looks like W-MacBook-1223-7f3a (machine, date, random). It is kept in one small file per
# Claude Code session, named after CLAUDE_CODE_SESSION_ID. Coders and reviewers run inside the
# orchestrator's Claude session, so they read the same file and nobody has to pass the ID along.
# scripts/agentboard.py reads the same file. A shell outside Claude Code has no session, so
# everything here stays silent there.
# Requires: machine_of (scripts/lib/lock.sh) and $AGENT_NAME.

work_session_file() {
  [ -n "${CLAUDE_CODE_SESSION_ID:-}" ] || return 0
  echo "${AGENTIC_SESSION_DIR:-$HOME/.agentic/sessions}/$(printf '%s' "$CLAUDE_CODE_SESSION_ID" | tr -cd 'A-Za-z0-9_-')"
}

# work_session_new -> start a new ID for this Claude session and print it
work_session_new() {
  local f me id; f=$(work_session_file); [ -n "$f" ] || return 0
  me=$(machine_of "${AGENT_NAME:-}")
  id="W-${me:-unknown}-$(date +%m%d)-$(od -An -N2 -tx1 /dev/urandom | tr -d ' \n')"
  mkdir -p "$(dirname "$f")" && printf '%s\n' "$id" > "$f" || return 0
  find "$(dirname "$f")" -type f -mtime +30 -delete 2>/dev/null || true
  echo "$id"
}

# work_session -> this Claude session's ID, starting one if /work did not
work_session() {
  local f; f=$(work_session_file); [ -n "$f" ] || return 0
  if [ -s "$f" ]; then cat "$f"; else work_session_new; fi
}

# work_session_url -> the claude.ai link, or nothing when the session cannot be opened remotely.
# Claude Code sets the first variable only while Remote Control is connected, and the second only
# in cloud sessions.
work_session_url() {
  local id="${CLAUDE_CODE_BRIDGE_SESSION_ID:-}"
  [ -n "$id" ] || id="${CLAUDE_CODE_REMOTE_SESSION_ID:-}"
  id="${id/#cse_/session_}"
  case "$id" in session_*) echo "https://claude.ai/code/$id";; esac
}

# work_session_line -> "Session: [ID](link)", "Session: ID" with no link, or nothing
work_session_line() {
  local id url; id=$(work_session); [ -n "$id" ] || return 0
  url=$(work_session_url)
  if [ -n "$url" ]; then echo "Session: [$id]($url)"; else echo "Session: $id"; fi
}
