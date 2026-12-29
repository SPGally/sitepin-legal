#!/usr/bin/env bash
# Where worktrees live, and their release + sweep. Sourced by scripts/agent and
# scripts/review; pure git, no network beyond an optional `git fetch`.
#
# WHERE: every worktree these scripts make is inside the project, under
# <primary checkout>/.claude/worktrees/, which is where Claude Code puts its own. Nothing is
# ever created beside the repository, so a folder of projects holds only projects.
#
# SAFETY CONTRACT: a worktree is removable only if ALL of these were positively established:
# the tree is clean (tracked and untracked), its commit is in origin/main (merged), it holds no
# ignored content outside the regenerable allowlist, and nobody is using it (wt_busy): no
# process works in it, no running Claude session has it locked, and git last moved it hours ago.
# A detached HEAD is judged by its commit, like a branch. If any check cannot be evaluated
# (git fails, path missing, no origin/main) the worktree is KEPT. Fail closed, never open.
# The `--agents` sweep and `worktree-finished` only ever touch worktrees that agents made
# (wt_agent_made), and there a commit on any branch of origin is enough: `resume` makes a new
# checkout of an open PR. tests/test_worktree_sweep.py proves every clause.
#
# IGNORED FILES: `git status --porcelain` and `git worktree remove` both ignore gitignored
# and .git/info/exclude'd paths, yet those can hold the only copy of something irreplaceable
# (video/manual-footage/ recordings, video/out/, .env* credentials, .claude/mailbox ...).
# So both predicates also list `--ignored=matching` and keep the worktree unless every
# ignored entry is on the regenerable allowlist in wt_ignored_blockers. Declining to
# reclaim disk is cheap; deleting a recording is not. Extend the allowlist only with
# things a build or test run recreates. A project adds its own in WORKTREE_DISPOSABLE
# (.agentic/config.sh). An ignored file that is the same as the primary checkout's is a copy.
#
# UPSTREAM: wt_removable deliberately does NOT require an upstream. Once HEAD is an
# ancestor of origin/main every commit is already merged, so nothing can be lost, and
# requiring `@{upstream}` would make the sweep reclaim nothing after `git fetch --prune`
# (merge deletes the remote branch). wt_pushed_clean (unmerged, PR open) does need it.

# primary_checkout_path [dir]: absolute path of the repository's primary checkout, found via
# `git worktree list --porcelain`, whose first "worktree" line is always the primary one
# whichever worktree this runs from. Uses sed, not awk's field-splitting, because the path
# is printed raw to end-of-line and a path containing a space would otherwise be cut short.
primary_checkout_path() {
  git -C "${1:-.}" worktree list --porcelain 2>/dev/null | sed -n 's/^worktree //p' | awk 'NR==1'   # never `head -1`: SIGPIPE under pipefail
}

# worktree_home [dir]: prints <primary checkout>/.claude/worktrees, creating it. Always the
# primary's, never nested inside the worktree this happens to run from. Also keeps the folder
# out of the owner's `git status` when the project's .gitignore does not already (a local
# exclude, shared by every worktree, never a tracked file).
worktree_home() {
  local primary home exclude
  primary=$(primary_checkout_path "${1:-.}")
  [ -n "$primary" ] || { echo "cannot locate the primary checkout" >&2; return 1; }
  home="$primary/.claude/worktrees"
  mkdir -p "$home" || return 1
  if ! git -C "$primary" check-ignore -q .claude/worktrees/x 2>/dev/null; then
    exclude="$(cd "$primary" && cd "$(git rev-parse --git-common-dir)" && pwd)/info/exclude"
    mkdir -p "$(dirname "$exclude")" && echo ".claude/worktrees/" >> "$exclude"
  fi
  echo "$home"
}

# worktree_name_ok <name>: one folder name, so a worktree can never be put anywhere else.
worktree_name_ok() {
  case "${1:-}" in
    ""|.|..|*/*|-*) echo "worktree name must be one folder name (letters, digits, . _ -), got '${1:-}'" >&2; return 1;;
    *[!A-Za-z0-9._-]*) echo "worktree name must be one folder name (letters, digits, . _ -), got '$1'" >&2; return 1;;
  esac
}

# ---- worktrees an older version made beside the repository ---------------------------------
# Versions before 0.5.0 made <parent>/<prefix>-<name> and <parent>/<prefix>-review-<N>, where
# <prefix> was WORKTREE_PREFIX, by default the project name in lower case. `worktree-migrate`
# moves them inside; until then `worktree-rm`, `review done` and `resume` still find them.

worktree_old_prefix() { echo "${WORKTREE_PREFIX:-$(printf '%s' "${PROJECT:-}" | tr '[:upper:]' '[:lower:]')}"; }

# worktree_path <name> [dir]: where the worktree <name> is. Normally <home>/<name>; the old
# place beside the repository only when a worktree is still there and none is inside.
worktree_path() {
  local home primary old
  home=$(worktree_home "${2:-.}") || return 1
  primary=$(primary_checkout_path "${2:-.}")
  old="$(dirname "$primary")/$(worktree_old_prefix)-$1"
  if [ ! -e "$home/$1" ] && [ -n "$(worktree_old_prefix)" ] && [ -e "$old/.git" ]; then echo "$old"; else echo "$home/$1"; fi
}

# worktree_in_use <path>: 0 when a running process has its working directory in it, or when
# that cannot be read. A worktree is never moved from under a session that is working in it.
worktree_in_use() {
  local wt cwds p
  wt=$(cd "$1" 2>/dev/null && pwd -P) || return 0
  if [ -n "${WT_CWDS:-}" ]; then
    cwds="$WT_CWDS"   # read once by a sweep, which would otherwise ask for every worktree
  elif command -v lsof >/dev/null 2>&1; then
    cwds=$(lsof -a -d cwd -Fn 2>/dev/null | sed -n 's/^n//p' || true)
  elif [ -d /proc/self ]; then
    cwds=$(for p in /proc/[0-9]*; do readlink "$p/cwd" 2>/dev/null || true; done)
  else
    return 0
  fi
  # Reads every line and prints the matches: no early exit, which would SIGPIPE under pipefail.
  [ -n "$(printf '%s\n' "$cwds" | awk -v w="$wt" '$0 == w || index($0, w "/") == 1')" ]
}

# wt_lock <path>: why git has this worktree locked, or nothing. Claude Code locks each
# agent's worktree with "claude agent <id> (pid <n> ...)" and a crash leaves the lock behind.
wt_lock() {
  local gd
  gd=$(git -C "$1" rev-parse --absolute-git-dir 2>/dev/null) || { echo "unreadable"; return 0; }
  [ -f "$gd/locked" ] || return 0
  awk 'NR==1' "$gd/locked"; [ -s "$gd/locked" ] || echo "no reason given"
}

# wt_lock_dead <reason>: 0 only when the lock names a process and that process has gone.
# Git Bash cannot see Windows processes, so there every lock counts as live.
wt_lock_dead() {
  local pid
  case "$(uname -s)" in MINGW*|MSYS*|CYGWIN*) return 1;; esac
  pid=$(printf '%s' "$1" | sed -n 's/.*(pid \([0-9][0-9]*\).*/\1/p')
  [ -n "$pid" ] && ! ps -p "$pid" >/dev/null 2>&1
}

# wt_busy <path>: prints why somebody may be using this worktree, or nothing. A coder that has
# only just started is clean and "merged", so WORKTREE_IDLE_HOURS (3) must pass since git
# last moved its HEAD.
wt_busy() {
  local wt="$1" lock gd hours="${WORKTREE_IDLE_HOURS:-3}"
  lock=$(wt_lock "$wt")
  if [ -n "$lock" ] && ! wt_lock_dead "$lock"; then echo "locked: $lock"; return 0; fi
  if worktree_in_use "$wt"; then echo "a running process is working in it"; return 0; fi
  [[ "$hours" =~ ^[0-9]+$ ]] || hours=3
  [ "$hours" -gt 0 ] || return 0
  gd=$(git -C "$wt" rev-parse --absolute-git-dir 2>/dev/null) || { echo "unreadable"; return 0; }
  [ -z "$(find "$gd/HEAD" "$gd/logs/HEAD" -mmin "-$((hours * 60))" 2>/dev/null)" ] || echo "used in the last $hours hours"
}

# wt_agent_made <path>: 0 for a worktree that /work's agents or the review scripts made. Yours,
# and the ones the Claude app makes for a session, have other names.
wt_agent_made() {
  case "$1" in */.claude/worktrees/*) ;; *) return 1;; esac
  case "$(basename "$1")" in agent-*|review-[0-9]*|merge-gate-[0-9]*|gate-main-[0-9]*) return 0;; esac
  return 1
}

# wt_remove <primary> <path>: remove it, first dropping the lock of a process that has gone.
wt_remove() {
  [ -z "$(wt_lock "$2")" ] || git -C "$1" worktree unlock "$2" >/dev/null 2>&1 || true
  git -C "$1" worktree remove "$2" >/dev/null 2>&1
}

# worktree_migrate [--dry-run]: move every worktree an older version made beside the repository
# to <home>/<name>, with `git worktree move`, which keeps uncommitted work, the branch and the
# .env.agent. Safe to run again. Leaves alone, and says why: one a process is working in, one
# whose new name is taken, one git refuses to move, and any worktree it did not make.
worktree_migrate() {
  local dry=0 primary parent home prefix wt base name dest err moved=0 kept=0
  [ "${1:-}" = "--dry-run" ] && dry=1
  primary=$(primary_checkout_path); [ -n "$primary" ] || { echo "cannot locate primary checkout" >&2; return 1; }
  parent=$(dirname "$primary"); prefix=$(worktree_old_prefix)
  home=$(worktree_home) || return 1
  git -C "$primary" worktree prune 2>/dev/null || true
  while IFS= read -r wt; do
    [ -n "$wt" ] && [ "$wt" != "$primary" ] && [ -d "$wt" ] || continue
    case "$wt" in "$home"/*) continue;; esac
    base=$(basename "$wt"); name="${base#"$prefix"-}"
    if [ "$(dirname "$wt")" != "$parent" ] || [ -z "$prefix" ] || [ "$name" = "$base" ] || ! worktree_name_ok "$name" 2>/dev/null; then
      echo "keep  $wt (not one this framework made; move it yourself with: git worktree move)"; kept=$((kept+1)); continue
    fi
    dest="$home/$name"
    if [ -e "$dest" ]; then echo "keep  $wt ($dest already exists)"; kept=$((kept+1))
    elif worktree_in_use "$wt"; then echo "keep  $wt (a running process is working in it; run this again when it has finished)"; kept=$((kept+1))
    elif [ "$dry" = 1 ]; then echo "would move $wt to $dest"; moved=$((moved+1))
    elif err=$(git -C "$primary" worktree move "$wt" "$dest" 2>&1); then echo "moved $wt to $dest"; moved=$((moved+1))
    else echo "keep  $wt (git could not move it: $(printf '%s' "$err" | tr '\n' ' '))"; kept=$((kept+1)); fi
  done < <(git -C "$primary" worktree list --porcelain 2>/dev/null | sed -n 's/^worktree //p')
  echo "migrate: $moved moved, $kept left where they are"
  [ "$moved" = 0 ] || [ "$dry" = 1 ] || echo "A moved checkout's virtualenv keeps its old path: run scripts/agent setup in it before testing."
}

# wt_disposable <relative path>: 0 when WORKTREE_DISPOSABLE names it or a folder it is in. The
# project's own list of ignored files a build recreates, such as "spfx/lib spfx/lib-commonjs".
wt_disposable() {
  local pat list
  read -r -a list <<< "${WORKTREE_DISPOSABLE:-}"
  for pat in ${list[@]+"${list[@]}"}; do
    pat="${pat%/}"
    # shellcheck disable=SC2254  # a pattern on purpose
    case "$1" in $pat|$pat/*) return 0;; esac
  done
  return 1
}

# wt_ignored_blockers <path>: prints each ignored/excluded entry that is NOT known
# regenerable cache. Prints nothing when only cache is present. Returns 1 if status fails.
wt_ignored_blockers() {
  local wt="$1" out line p b cache segs primary
  primary=$(primary_checkout_path "$wt")
  out=$(GIT_OPTIONAL_LOCKS=0 git -C "$wt" status --porcelain --ignored=matching 2>/dev/null) || return 1
  while IFS= read -r line; do
    case "$line" in '!! '*) ;; *) continue;; esac
    p="${line#!! }"
    p="${p%/}"
    # Match ANY path segment, not just the basename: tools write ignored files inside a
    # cache dir (.hypothesis/.gitignore, .hypothesis/constants) and git reports those
    # individually, so a basename-only test blocked every worktree (round 2 of).
    # Consequence: everything inside dist/, build/, htmlcov/ ... is treated as regenerable
    # and is deleted with the worktree; keep irreplaceable files out of such directories.
    [ "$p" = ".env.agent" ] && continue
    if [ -f "$wt/$p" ] && [ ! -L "$wt/$p" ] && [ "$wt" != "$primary" ] && cmp -s "$wt/$p" "$primary/$p"; then continue; fi
    wt_disposable "$p" && continue
    cache=0
    IFS=/ read -r -a segs <<< "$p"
    for b in "${segs[@]}"; do
      case "$b" in
        .venv|venv|node_modules|__pycache__|*.pyc|.pytest_cache|.mypy_cache|.ruff_cache|.hypothesis|.DS_Store|.coverage|htmlcov|.turbo|.astro|test-results|dist|build|*.egg-info|.agent-scratch|*.tsbuildinfo|jest-output|coverage|.next|.expo|.wrangler) cache=1; break;;
      esac
    done
    [ "$cache" = 1 ] && continue
    echo "$p"
  done <<< "$out"
  return 0
}

# _wt_ignored_clean <path>: returns 0 if no non-allowlisted ignored content; else prints
# the reason (with the first offenders) on stdout and returns 1.
_wt_ignored_clean() {
  local blockers
  blockers=$(wt_ignored_blockers "$1") || { echo "ignored-file check failed"; return 1; }
  [ -z "$blockers" ] || { echo "ignored non-cache content: $(echo "$blockers" | awk 'NR<=3' | tr '\n' ' ')"; return 1; }
}

# wt_removable <path> [pushed]: returns 0 only when removing it can lose nothing; otherwise
# returns 1 and prints the reason on stdout. With `pushed`, a commit on any branch of origin
# counts as saved, not only one in main.
wt_removable() {
  local wt="$1" st head
  [ -d "$wt" ] || { echo "path missing"; return 1; }
  head=$(git -C "$wt" rev-parse -q --verify 'HEAD^{commit}' 2>/dev/null) || { echo "unreadable HEAD"; return 1; }
  st=$(GIT_OPTIONAL_LOCKS=0 git -C "$wt" status --porcelain 2>/dev/null) || { echo "status failed"; return 1; }
  [ -z "$st" ] || { echo "uncommitted changes"; return 1; }
  _wt_ignored_clean "$wt" || return 1
  git -C "$wt" rev-parse -q --verify refs/remotes/origin/main >/dev/null 2>&1 || { echo "no origin/main"; return 1; }
  git -C "$wt" merge-base --is-ancestor "$head" refs/remotes/origin/main >/dev/null 2>&1 && return 0
  [ "${2:-}" = pushed ] || { echo "not merged into origin/main"; return 1; }
  [ -n "$(git -C "$wt" for-each-ref --contains "$head" --count=1 refs/remotes/origin 2>/dev/null)" ] \
    || { echo "has commits that are not on GitHub"; return 1; }
}

# wt_pushed_clean <path>: clean, no non-cache ignored content, fully pushed (needs an
# upstream), no merged requirement; used for release-on-completion and `resume` (the PR is open, the branch is on the remote).
wt_pushed_clean() {
  local wt="$1" st
  [ -d "$wt" ] || return 1
  git -C "$wt" symbolic-ref -q HEAD >/dev/null 2>&1 || return 1
  st=$(git -C "$wt" status --porcelain 2>/dev/null) || return 1
  [ -z "$st" ] || return 1
  _wt_ignored_clean "$wt" >/dev/null || return 1
  git -C "$wt" rev-parse -q --verify '@{upstream}' >/dev/null 2>&1 || return 1
  [ "$(git -C "$wt" rev-list --count '@{upstream}..HEAD' 2>/dev/null || echo x)" = 0 ]
}

# worktree_sweep [--dry-run] [--agents] [primary-path]: examine every linked worktree except the
# primary checkout and the current one. With --agents, only those agents made, and a short
# report: how many were kept and why, naming only the ones that hold work.
worktree_sweep() {
  local dry=0 agents=0 primary here wt reason rule="" removed=0 kept=0 why="" ignored=""
  while :; do case "${1:-}" in --dry-run) dry=1; shift;; --agents) agents=1; rule=pushed; shift;; *) break;; esac; done
  primary="${1:-$(primary_checkout_path)}"
  [ -n "$primary" ] || { echo "cannot locate primary checkout" >&2; return 1; }
  here=$(git rev-parse --show-toplevel 2>/dev/null || echo "")
  git -C "$primary" fetch -q origin 2>/dev/null || echo "note: fetch failed; judging against the last known origin/main" >&2
  local WT_CWDS=""
  ! command -v lsof >/dev/null 2>&1 || WT_CWDS=$(lsof -a -d cwd -Fn 2>/dev/null | sed -n 's/^n//p' || true)
  while IFS= read -r wt; do
    [ -n "$wt" ] || continue
    [ "$wt" = "$primary" ] && continue
    if [ "$agents" = 1 ] && ! wt_agent_made "$wt"; then continue; fi
    reason=""
    if [ "$wt" = "$here" ]; then reason="current"
    elif ! reason=$(wt_removable "$wt" "$rule"); then :
    else reason=$(wt_busy "$wt"); fi
    if [ -z "$reason" ]; then
      if [ "$dry" = 1 ]; then removed=$((removed+1)); [ "$agents" = 1 ] || echo "would remove $wt"; continue
      elif wt_remove "$primary" "$wt"; then removed=$((removed+1)); [ "$agents" = 1 ] || echo "removed $wt"; continue
      else reason="remove failed"; fi
    fi
    kept=$((kept+1))
    if [ "$agents" = 0 ]; then echo "keep  $wt ($reason)"
    else
      case "$reason" in
        "ignored non-cache content: "*) ignored+="${reason#ignored non-cache content: }"$'\n';;
        "uncommitted changes"|"has commits"*|"ignored"*) echo "keep  $wt ($reason)";;
      esac
    fi
  done < <(git -C "$primary" worktree list --porcelain 2>/dev/null | sed -n 's/^worktree //p')
  if [ -n "$ignored" ]; then
    printf '%s' "$ignored" | sort | uniq -c | sed -E 's/^ *([0-9]+) (.*[^ ]) *$/keep  \1 because of ignored files: \2/'
    echo "      If a build recreates those, name them in WORKTREE_DISPOSABLE in .agentic/config.sh."
  fi
  if [ "$dry" = 1 ]; then why="would be "; fi
  echo "sweep: $removed ${why}removed, $kept ${why}kept"
}

# worktree_finished <path>: the worktree of a coder that has returned. The caller, the session
# that spawned it, says it is finished, so its own live lock and the idle time do not count.
# Everything that protects work does. Never fails the caller: a kept worktree is only a note.
worktree_finished() {
  local wt primary reason
  primary=$(primary_checkout_path)
  wt=$(cd "${1:?worktree path}" 2>/dev/null && pwd -P) || { echo "already gone: $1"; return 0; }
  wt_agent_made "$wt" || { echo "keep  $wt (not one an agent made)"; return 0; }
  [ "$wt" != "$(git rev-parse --show-toplevel 2>/dev/null)" ] || { echo "keep  $wt (current)"; return 0; }
  git -C "$primary" worktree list --porcelain 2>/dev/null | sed -n 's/^worktree //p' | grep -Fx -- "$wt" >/dev/null \
    || { echo "keep  $wt (not a worktree of this repository)"; return 0; }
  git -C "$primary" fetch -q origin 2>/dev/null || true
  if ! reason=$(wt_removable "$wt" pushed); then echo "keep  $wt ($reason)"
  elif worktree_in_use "$wt"; then echo "keep  $wt (a running process is working in it)"
  elif wt_remove "$primary" "$wt"; then echo "removed $wt"
  else echo "keep  $wt (remove failed)"; fi
}

# worktree_release_current: after a coder's final push, remove this worktree (only under
# .claude/worktrees/, only if clean and pushed). Skipped with AGENTIC_KEEP_WORKTREE=1.
worktree_release_current() {
  local here primary
  [ "${AGENTIC_KEEP_WORKTREE:-}" = 1 ] && return 0
  here=$(git rev-parse --show-toplevel 2>/dev/null) || return 0
  primary=$(git worktree list --porcelain 2>/dev/null | sed -n 's/^worktree //p' | awk 'NR==1')
  if [ -z "$primary" ] || [ "$here" = "$primary" ]; then return 0; fi
  case "$here" in */.claude/worktrees/*) ;; *) return 0;; esac
  if wt_pushed_clean "$here"; then
    if (cd "$primary" && git worktree remove "$here" >/dev/null 2>&1); then
      echo "released worktree $here (branch is pushed; the checkout is no longer needed)"
    else
      echo "note: could not release worktree $here" >&2
    fi
  else
    echo "note: keeping worktree $here (dirty, unpushed or no upstream)" >&2
  fi
}
