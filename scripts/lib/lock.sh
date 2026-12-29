#!/usr/bin/env bash
set -uo pipefail
# Per-PR work lock shared by scripts/review and scripts/agent.
#
# Why: two machines running /work at once both reviewed and both fixed the same PRs, because
# nothing recorded "someone is already on this". The lock is a label on the PR:
#   reviewing:<Machine>   a reviewer holds the PR (taken by `scripts/review checkout|claim`)
#   fixing:<Machine>      a fix-round coder holds it (taken by `scripts/agent resume`)
# The machine word comes from AGENT_NAME ("<Project> <Machine> ..."), so every worker on one
# machine shares a lock and two machines never collide. Labels ride along on the PR list the
# queue already fetches, so showing a lock costs no extra REST call.
#
# Staleness: a crashed worker leaves its label behind. A lock older than LOCK_STALE_HOURS
# (default 3) may be taken over with a warning; LOCK_STEAL=1 takes over regardless. The queue
# shows a stale lock as the PR's underlying state plus a "(stale ...)" note, so the
# orchestrator spawns a worker as usual and that worker's lock_take does the takeover.
# Race: two takers can both see "free" and both add a label. After adding, the taker re-reads
# the PR's `labeled` events; if another machine's lock event is older, it loses, removes its
# own label and fails.
#
# Requires: $REPO, $AGENT_NAME, and scripts/lib/gh-rest.sh already sourced.
#
# Same-machine sessions: the label above only records the *machine*, so it cannot
# tell two different sessions/processes on that machine apart -- a second reviewer session
# running `scripts/review done <N>` (or `release`) while a first session's review of the
# same PR is still in progress silently tore down that session's worktree and lock. Each
# lock also gets a small local (never pushed) record of which *session* took it. `lock_take`
# (re-entrant path) and `lock_release` refuse -- naming the other session -- when the local
# record names a session other than the caller's own.
# Taking a lock is itself one at a time per PR on this machine (lock_turn_take): without that,
# two sessions could both read "free", both add the same label, and both believe they hold it.
LOCK_STALE_HOURS="${LOCK_STALE_HOURS:-3}"

# lock_session -> this caller's session identifier. LOCK_SESSION overrides it (tests, or a
# caller asserting its own identity). The default cannot simply be $PPID: every agent tool
# call (and every `$(...)` in this very file) forks a fresh, short-lived shell, so $PPID
# names a different throwaway process each time -- it would never match itself between two
# calls from what is genuinely the same session. What *is* stable across those calls is the
# nearest non-shell ancestor -- the long-lived process that spawned all of them (an agent
# host process across separate tool calls; a terminal/login shell's own parent for a human
# typing commands directly) -- so walk up the process tree past shells (sh/bash/zsh/dash/ksh,
# and the `env` a `#!/usr/bin/env bash` shebang inserts) until landing on one, and use its
# pid. Two independent sessions on one machine are two different such processes.
lock_session() {
  [ -n "${LOCK_SESSION:-}" ] && { echo "$LOCK_SESSION"; return; }
  local pid="$PPID" comm base hops=0
  while [ -n "$pid" ] && [ "$pid" != 0 ] && [ "$hops" -lt 10 ]; do
    comm=$(ps -o comm= -p "$pid" 2>/dev/null) || break
    base=$(basename "$comm" 2>/dev/null)
    case "$base" in
      sh|bash|zsh|dash|ksh|env) pid=$(ps -o ppid= -p "$pid" 2>/dev/null | tr -d ' '); hops=$((hops + 1));;
      *) echo "$pid"; return;;
    esac
  done
  echo "${PPID:-0}"
}

# lock_session_dir -> local directory recording which session holds each lock, shared by
# every worktree of one clone (git's common dir) so two sessions in different worktrees of
# the same machine are still compared, not just two sessions in the same directory.
# LOCK_SESSION_DIR overrides it (tests: keeps this out of the real repo's .git).
lock_session_dir() {
  if [ -n "${LOCK_SESSION_DIR:-}" ]; then echo "$LOCK_SESSION_DIR"; return; fi
  local common abs
  common=$(git -C "${ROOT:-.}" rev-parse --git-common-dir 2>/dev/null) || { echo ""; return; }
  # $common is relative to $ROOT (a primary checkout prints the bare ".git"), not to our own
  # cwd, so resolve it by cd-ing into $ROOT first, in the same subshell, before appending it.
  abs=$(cd "${ROOT:-.}" 2>/dev/null && cd "$common" 2>/dev/null && pwd) || { echo ""; return; }
  echo "$abs/agentic-lock-sessions"
}

# lock_session_file <N> <kind> -> path recording which session holds <kind> on PR N locally
lock_session_file() {
  local dir; dir=$(lock_session_dir); [ -n "$dir" ] || { echo ""; return; }
  echo "$dir/$2-$1"
}

# lock_session_holder <N> <kind> -> session id recorded locally for <kind> on PR N, or empty
# (also empty for a lock taken before this feature existed -- treated as "no conflict known",
# so it is adopted by whichever session next touches it rather than refused forever)
lock_session_holder() {
  local f; f=$(lock_session_file "$1" "$2")
  [ -n "$f" ] && [ -f "$f" ] && cat "$f" 2>/dev/null || echo ""
}

# lock_session_set <N> <kind> -> records this caller's session as the local holder
lock_session_set() {
  local f; f=$(lock_session_file "$1" "$2"); [ -n "$f" ] || return 0
  mkdir -p "$(dirname "$f")" || { echo "lock: could not create $(dirname "$f") to record the session holding $2 on PR #$1; the same-machine session guard (#631) will not protect this lock" >&2; return 0; }
  lock_session > "$f"
}

# lock_session_clear <N> <kind> -> drops the local session record
lock_session_clear() {
  local f; f=$(lock_session_file "$1" "$2")
  [ -n "$f" ] && rm -f "$f" 2>/dev/null
  return 0
}

# lock_session_conflict <N> <kind> -> rc 0 (with a message on stdout) when a *different*
# session on this machine already holds the local record for <kind> on PR N
lock_session_conflict() {
  local n="$1" kind="$2" other me
  other=$(lock_session_holder "$n" "$kind"); me=$(lock_session)
  if [ -n "$other" ] && [ "$other" != "$me" ]; then
    echo "PR #$n's $kind lock on this machine is held by a different session (session $other; you are session $me)"
    return 0
  fi
  return 1
}

# machine_of <agent-name> -> second word of "<Project> <Machine> ..."; empty if it cannot be determined
machine_of() { local n="${1:-}" m; m="${n#* }"; [ -n "$(project_in "$n")" ] && [ "$m" != "$n" ] && [ -n "$m" ] || { echo ""; return; }; m="${m%% *}"; echo "$m"; }
# project_in <AGENT_NAME> -> its first word if that is one of this project's names, else nothing
project_in() { local w="${1%% *}"; case " $PROJECT_NAMES " in *" $w "*) echo "$w";; *) echo "";; esac; }

# lock_kind_ok <kind> -> fails unless kind is reviewing|fixing
lock_kind_ok() { case "${1:-}" in reviewing|fixing) return 0;; *) echo "lock kind must be reviewing|fixing" >&2; return 1;; esac; }

# lock_holder_from_labels <kind> <comma-separated labels> -> machine holding <kind>, or empty
lock_holder_from_labels() {
  local kind="$1" labels="${2:-}"
  printf '%s\n' "$labels" | tr ',' '\n' | { grep -E "^$kind:" || true; } | awk 'NR==1' | sed "s/^$kind://"
}

# lock_holder <N> <kind> -> machine holding <kind> on PR N, or empty (one REST read)
lock_holder() {
  local n="$1" kind="$2" labels
  labels=$(rest_get "issues/$n" -q '[.labels[].name] | join(",")')
  lock_holder_from_labels "$kind" "$labels"
}

# lock_age_hours <N> <label> -> whole hours since <label> was last added to N. Prints nothing
# when the age cannot be established (events call failed, or no labeled event found): callers
# must treat "unknown" as "fresh", so an API hiccup never turns into stealing a live lock.
lock_age_hours() {
  local n="$1" label="$2" events at now since
  # gh's -q cannot take --arg, so pipe the (paginated, one array per page) response into jq
  events=$(rest_get "issues/$n/events?per_page=100" --paginate) || { echo ""; return; }
  at=$(printf '%s' "$events" | jq -r -s --arg l "$label" 'add // [] | [.[] | select(.event=="labeled" and .label.name==$l)] | last | .created_at // ""' 2>/dev/null)
  [ -n "$at" ] || { echo ""; return; }
  since=$(lock_epoch "$at"); now=$(date +%s)
  [ "$since" -gt 0 ] || { echo ""; return; }
  echo $(( (now - since) / 3600 ))
}

# lock_is_stale <age-hours-or-empty> -> rc 0 when a lock that old may be taken over
lock_is_stale() { [ -n "${1:-}" ] && [ "$1" -ge "$LOCK_STALE_HOURS" ]; }

# lock_epoch <iso8601 UTC> -> epoch seconds (macOS and GNU date)
lock_epoch() {
  local iso="${1%Z}"
  date -u -j -f '%Y-%m-%dT%H:%M:%S' "$iso" +%s 2>/dev/null || date -u -d "${1}" +%s 2>/dev/null || echo 0
}

# lock_ensure_label <label> -> creates the repo label if missing (one read; a create only once per machine)
lock_ensure_label() {
  local label="$1" color
  case "$label" in reviewing:*) color=1d76db;; *) color=fbca04;; esac
  if ! gh api --method GET "repos/$REPO/labels/$label" >/dev/null 2>&1; then
    mutate api --method POST "repos/$REPO/labels" -f "name=$label" -f "color=$color" \
      -f "description=work lock (#366): a worker on this machine holds the PR" 2>/dev/null || true
  fi
}

# lock_other_kind <kind> -> the opposite kind (reviewing<->fixing)
lock_other_kind() { [ "$1" = reviewing ] && echo fixing || echo reviewing; }

# lock_turn_take <N> -> waits for this machine's turn to take a lock on PR N. The turn is a file
# created only if absent, holding the taker's pid; one left by a process that died is removed.
# Exit 1 = still another process's turn after LOCK_WAIT_SECS (default 60).
lock_turn_take() {
  local dir f pid aside tries=0
  dir=$(lock_session_dir); [ -n "$dir" ] && mkdir -p "$dir" 2>/dev/null && [ -w "$dir" ] || return 0
  f="$dir/taking-$1"
  until (set -C; echo "$$" > "$f") 2>/dev/null; do
    pid=$(cat "$f" 2>/dev/null) || pid=""
    if [ -n "$pid" ] && ! kill -0 "$pid" 2>/dev/null; then
      # Move it aside first, so that of two waiters only one removes it, and put it back if a
      # live process took the turn in between.
      aside="$f.$$"
      if mv "$f" "$aside" 2>/dev/null; then
        [ "$(cat "$aside" 2>/dev/null)" = "$pid" ] || ln "$aside" "$f" 2>/dev/null || true
        rm -f "$aside"
      fi
      continue
    fi
    tries=$((tries + 1))
    if [ "$tries" -gt $((${LOCK_WAIT_SECS:-60} * 5)) ]; then
      echo "LOCKED: another process on this machine (${pid:-unknown}) has been taking a lock on PR #$1 for over ${LOCK_WAIT_SECS:-60}s. If it is not running, remove $f and retry." >&2
      return 1
    fi
    sleep 0.2
  done
}

# lock_turn_done <N> -> ends this process's turn
lock_turn_done() {
  local dir f; dir=$(lock_session_dir); f="$dir/taking-$1"
  [ -n "$dir" ] && [ "$(cat "$f" 2>/dev/null)" = "$$" ] && rm -f "$f"
  return 0
}

# lock_take <N> <kind> -> takes <kind>:<Machine> on PR N. Exit 0 = held by you (new or already).
# Exit 1 = another machine holds a fresh lock (message names the holder), or you lost the race.
# reviewing and fixing mutually exclude each other on the same PR -- even on the same machine,
# a coder's fix round and a reviewer's checkout must never overlap, since the fix round can
# delete the reviewer's worktree mid-run. So taking either kind also checks the other kind's
# holder, with the same staleness/steal rules as the same-kind check.
lock_take() {
  local rc=0
  lock_turn_take "$1" || return 1
  lock_take_in_turn "$@" || rc=$?
  lock_turn_done "$1"
  return "$rc"
}

lock_take_in_turn() {
  local n="$1" kind="$2" me holder label age other other_kind other_holder other_age
  lock_kind_ok "$kind" || return 1
  other_kind=$(lock_other_kind "$kind")
  me=$(machine_of "$AGENT_NAME")
  [ -n "$me" ] || { echo "lock: cannot determine machine from AGENT_NAME='$AGENT_NAME' (format '$PROJECT <Machine> ...')" >&2; return 1; }
  label="$kind:$me"
  holder=$(lock_holder "$n" "$kind")
  if [ "$holder" = "$me" ]; then
    local conflict has_conflict=0
    conflict=$(lock_session_conflict "$n" "$kind") && has_conflict=1
    if [ "$has_conflict" = 1 ]; then
      # A different session on this machine's local record holds it. Same staleness/LOCK_STEAL
      # rule as the cross-machine case below: a genuinely crashed session's lock can still be
      # recovered, rather than deadlocking the stale-lock spawn loop forever.
      age=$(lock_age_hours "$n" "$kind:$holder")
      if [ "${LOCK_STEAL:-0}" != 1 ] && ! lock_is_stale "$age"; then
        echo "LOCKED: $conflict; refusing to share the lock. If that session crashed, remove $(lock_session_file "$n" "$kind") and retry." >&2
        return 1
      fi
      echo "lock: taking over stale $kind lock on PR #$n from this machine's own crashed session (${age:-age unknown}h old)" >&2
    fi
    lock_session_set "$n" "$kind"
    echo "lock: PR #$n already $kind by $me (this machine)"
    return 0
  fi
  if [ -n "$holder" ]; then
    age=$(lock_age_hours "$n" "$kind:$holder")
    if [ "${LOCK_STEAL:-0}" != 1 ] && ! lock_is_stale "$age"; then
      echo "LOCKED: PR #$n is being ${kind/ing/ed} by $holder (${age:+${age}h ago, < ${LOCK_STALE_HOURS}h}${age:-age unknown; treated as fresh}). Skip it; another machine has it." >&2
      return 1
    fi
    echo "lock: taking over stale $kind lock on PR #$n from $holder (${age}h old)" >&2
    rest_remove_label "$n" "$kind:$holder"
  fi
  other_holder=$(lock_holder "$n" "$other_kind")
  if [ -n "$other_holder" ]; then
    other_age=$(lock_age_hours "$n" "$other_kind:$other_holder")
    if [ "${LOCK_STEAL:-0}" != 1 ] && ! lock_is_stale "$other_age"; then
      echo "LOCKED: PR #$n is being ${other_kind/ing/ed} by $other_holder (${other_age:+${other_age}h ago, < ${LOCK_STALE_HOURS}h}${other_age:-age unknown; treated as fresh}). Skip it; it is being ${other_kind/ing/ed}." >&2
      return 1
    fi
    echo "lock: taking over stale $other_kind lock on PR #$n from $other_holder (${other_age}h old)" >&2
    rest_remove_label "$n" "$other_kind:$other_holder"
  fi
  lock_ensure_label "$label"
  rest_add_label "$n" "$label"
  [ "${DRY_RUN:-}" = 1 ] && { lock_session_set "$n" "$kind"; echo "lock: PR #$n $kind by $me"; return 0; }
  # Race check: if another machine's <kind> label, or anyone's <other_kind> label, was added
  # before ours, back off. Covers both a same-kind race (two machines taking the same kind)
  # and a cross-kind race (a reviewer and a coder taking opposite locks on the same PR at
  # nearly the same moment).
  other=$(rest_get "issues/$n/events?per_page=100" --paginate \
    | jq -r -s --arg k "$kind:" --arg ok "$other_kind:" \
      'add // [] | [.[] | select(.event=="labeled" and ((.label.name | startswith($k)) or (.label.name | startswith($ok))))] | sort_by(.created_at) | .[0].label.name // ""')
  if [ -n "$other" ] && [ "$other" != "$label" ] \
     && rest_get "issues/$n" -q '[.labels[].name] | join(",")' | tr ',' '\n' | grep -x "$other" >/dev/null; then
    rest_remove_label "$n" "$label"
    lock_session_clear "$n" "$kind"
    case "$other" in
      "$kind:"*) echo "LOCKED: PR #$n was taken by ${other#$kind:} a moment before you; backing off." >&2;;
      *) echo "LOCKED: PR #$n was taken (${other_kind}) by ${other#$other_kind:} a moment before you; backing off." >&2;;
    esac
    return 1
  fi
  lock_session_set "$n" "$kind"
  echo "lock: PR #$n $kind by $me"
}

# lock_release <N> <kind> -> removes this machine's <kind> label (no-op if absent or held
# elsewhere). Refuses -- naming the other session -- when a different session on this
# machine's local record holds it: callers that only ever want to release their own
# hold (scripts/review done/release, scripts/agent release, the fix-round comment) get this
# for free. lock_release itself does not consult staleness/LOCK_STEAL -- a genuine takeover
# of a crashed session's lock goes through lock_take's same-machine staleness/LOCK_STEAL path
# instead, which overwrites the local record itself (it does not need to release it first).
lock_release() {
  local n="$1" kind="$2" me conflict
  lock_kind_ok "$kind" || return 1
  me=$(machine_of "$AGENT_NAME"); [ -n "$me" ] || return 0
  conflict=$(lock_session_conflict "$n" "$kind") && { echo "LOCKED: $conflict; refusing to release someone else's lock. If that session crashed, remove $(lock_session_file "$n" "$kind") and retry." >&2; return 1; }
  rest_remove_label "$n" "$kind:$me"
  lock_session_clear "$n" "$kind"
}
