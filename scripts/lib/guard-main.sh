#!/usr/bin/env bash
# guard_main: find commits that reached origin/main without a merged pull request.
#
# For a repository where GitHub cannot refuse a direct push (a private one on a free plan). It runs
# when GUARD_MAIN=yes: quietly before `scripts/agent next` and `claim`, or by hand with
# `scripts/agent guard-main`. bootstrap.py says when a project needs it.
#
# Each such commit gets one revert pull request and one issue, both for the usual review: nothing is
# ever pushed to main. The revert is built in a throwaway worktree, so the caller's checkout and
# branch never change. A merge commit, or one that will not revert cleanly, gets the issue alone.
#
# State, per clone, in the shared git directory:
#   guard-main-last-sha     the last commit checked. The first run only records where main is.
#   guard-main-candidates   "<sha> <first seen, epoch>" for commits with no merged PR yet. GitHub can
#                           take a while to link a merge to its PR, so a commit is reported only when
#                           it still has none GUARD_MAIN_RECHECK_DELAY seconds (180) after it was
#                           first seen. Nothing here sleeps: a later run does the second look.
# An API error is never read as "no pull request": the run stops and changes nothing.
#
# Needs $ROOT, $REPO, $AGENT_NAME and scripts/lib/gh-rest.sh, as scripts/agent sets them.

gm_warn() { echo "guard-main: $*" >&2; }

gm_open_issue() { # title body -> the new issue's number
  gh_retry api --method POST "repos/$REPO/issues" -f "title=$1" -f "body=$2" -f "labels[]=direct-push" -q .number
}

# The issue, open or closed, whose body holds <marker>. Closed ones count: another machine may find
# the same commit days later, after the owner has dealt with it.
gm_existing_issue() {
  rest_get "issues?state=all&labels=direct-push&per_page=100" \
    -q "[.[] | select((.body // \"\") | contains(\"$1\")) | .number] | first // empty"
}

guard_main() ( # [--quiet]   a subshell: its settings, traps and exits stay in here
  set +e -uo pipefail
  quiet=0; [ "${1:-}" = --quiet ] && quiet=1
  log() { [ "$quiet" = 1 ] || echo "guard-main: $*"; }
  if [ "${DRY_RUN:-}" = 1 ]; then log "DRY_RUN: not checked"; exit 0; fi

  common=$(cd "$ROOT" && cd "$(git rev-parse --git-common-dir)" && pwd) || exit 1
  state="$common/guard-main-last-sha" cands="$common/guard-main-candidates" busy="$common/guard-main.lock"

  # One run at a time on this machine. A run that was killed leaves its lock: ten minutes is enough.
  [ -z "$(find "$busy" -maxdepth 0 -mmin +10 2>/dev/null)" ] || rmdir "$busy" 2>/dev/null
  mkdir "$busy" 2>/dev/null || { log "another run is checking now"; exit 0; }
  tmp=""
  trap '[ -z "$tmp" ] || git -C "$ROOT" worktree remove --force "$tmp" 2>/dev/null; rmdir "$busy" 2>/dev/null' EXIT

  save() { # file content   replaces the file in one step; an empty content removes it
    if [ -z "$2" ]; then rm -f "$1"; return; fi
    printf '%s\n' "$2" > "$1.new" && mv "$1.new" "$1" || { gm_warn "could not write $1"; exit 1; }
  }

  git -C "$ROOT" fetch -q origin main 2>/dev/null || { gm_warn "could not fetch origin/main; not checked"; exit 0; }
  head=$(git -C "$ROOT" rev-parse origin/main) || exit 1
  if [ ! -s "$state" ]; then
    save "$state" "$head"; log "first run here: main is at $head, older commits are not checked"; exit 0
  fi
  last=$(cat "$state")
  [ "$last" != "$head" ] || { log "nothing new on main"; exit 0; }

  # main no longer holds the last commit checked: someone force-pushed. What went is unknown.
  if ! git -C "$ROOT" merge-base --is-ancestor "$last" "$head" 2>/dev/null; then
    gm_warn "main was rewound or rewritten: $head does not follow $last"
    marker="does not follow the last commit checked ($last)"
    known=$(gm_existing_issue "$marker") || { gm_warn "could not read the issues; will retry"; exit 0; }
    if [ -z "$known" ]; then
      gm_open_issue "main was rewound or rewritten ($(date -u +%F))" "$(printf \
        'main is at %s, which %s. It was force-pushed or rewritten.\n\nThe commits between the two were not checked and nothing was reverted. Look at the branch history on GitHub, and restore main if this was not intended.\n\n— %s' \
        "$head" "$marker" "$AGENT_NAME")" >/dev/null || { gm_warn "could not open an issue; will retry"; exit 1; }
    fi
    rm -f "$cands"; save "$state" "$head"; exit 0
  fi

  bad=""
  for sha in $(git -C "$ROOT" rev-list "$last..$head"); do
    n=$(rest_get "commits/$sha/pulls" -q '[.[] | select(.merged_at != null)] | length' 2>/dev/null)
    [[ "$n" =~ ^[0-9]+$ ]] || { gm_warn "could not look up the pull request of $sha; will retry"; exit 0; }
    [ "$n" != 0 ] || bad="$bad $sha"
  done
  if [ -z "$bad" ]; then
    rm -f "$cands"; save "$state" "$head"; log "every new commit on main came through a pull request"; exit 0
  fi

  delay="${GUARD_MAIN_RECHECK_DELAY:-180}"; [[ "$delay" =~ ^[0-9]+$ ]] || delay=180
  now=$(date +%s) seen="" pending=""
  for sha in $bad; do
    first=$(awk -v s="$sha" '$1 == s { print $2; exit }' "$cands" 2>/dev/null)
    # Anything but a plain past time starts the wait again.
    { [[ "$first" =~ ^[1-9][0-9]{0,10}$ ]] && [ "$first" -le "$now" ]; } || first=$now
    seen="${seen:+$seen$'\n'}$sha $first"
    [ $((now - first)) -ge "$delay" ] || pending="$pending $sha"
  done
  save "$cands" "$seen"
  if [ -n "$pending" ]; then
    gm_warn "no merged pull request yet for$pending; a run after ${delay}s looks again"; exit 0
  fi

  gm_warn "pushed straight to main:$bad"
  # Oldest first. `done_to` moves past each commit that is clean or fully reported, and stops before
  # the first that could not be, so the next run retries it.
  done_to=$last stalled=0
  for sha in $(git -C "$ROOT" rev-list --reverse "$last..$head"); do
    case " $bad " in *" $sha "*) gm_report "$sha" || stalled=1;; esac
    [ "$stalled" = 1 ] || done_to=$sha
  done
  save "$state" "$done_to"
  left=$(git -C "$ROOT" rev-list "$done_to..$head")
  save "$cands" "$([ -z "$left" ] || grep -F "$left" "$cands")"
  [ "$stalled" = 0 ]
)

# gm_report <sha>: the revert pull request and the issue for one commit. Runs inside guard_main and
# uses its $tmp, which its trap removes. Fails when a later run must try again.
gm_report() {
  local sha="$1" branch="revert/direct-push-$1" author why="" pr issue wt="" line body

  pr=$(rest_get "pulls?state=all&head=${REPO%%/*}:$branch&per_page=1" -q '.[0].number // empty') || return 1
  [ -z "$pr" ] || { log "$sha already has pull request #$pr"; return 0; }
  issue=$(gm_existing_issue "$sha") || return 1
  author=$(rest_get "commits/$sha" -q '.author.login // .commit.author.name // "unknown"' 2>/dev/null) || author=unknown

  # What an interrupted run left: its worktree holds the branch, so it goes first. Only guard-main's own.
  while IFS= read -r line; do
    case "$line" in
      "worktree "*) wt="${line#worktree }";;
      "branch refs/heads/$branch") case "${wt##*/}" in guard-main-*) git -C "$ROOT" worktree remove --force "$wt" 2>/dev/null;; esac;;
    esac
  done < <(git -C "$ROOT" worktree list --porcelain)
  git -C "$ROOT" worktree prune
  git -C "$ROOT" branch -q -D "$branch" 2>/dev/null

  if [ "$(git -C "$ROOT" rev-list --parents -n 1 "$sha" | wc -w)" -gt 2 ]; then
    # Which side is main is a judgement: the wrong one would undo work that was reviewed.
    why="it is a merge commit, and which side to keep is for a person to choose"
  else
    tmp=$(mktemp -u "${TMPDIR:-/tmp}/guard-main-XXXXXX")
    git -C "$ROOT" worktree add -q --no-track -b "$branch" "$tmp" origin/main 2>/dev/null \
      || { gm_warn "could not make a worktree for $sha; will retry"; tmp=""; return 1; }
    # The project's own commit checks need its dependencies, which this worktree does not have. The
    # pull request goes through the checks and the review instead.
    if ! git -C "$tmp" -c core.hooksPath=/dev/null revert --no-edit "$sha" >/dev/null 2>&1; then
      why="the revert conflicts with later work"
    elif ! git -C "$tmp" push -q --force origin "$branch" 2>/dev/null; then
      why="the revert could not be pushed"
    fi
    git -C "$ROOT" worktree remove --force "$tmp" 2>/dev/null
    tmp=""
    git -C "$ROOT" branch -q -D "$branch" 2>/dev/null
  fi

  if [ -z "$issue" ]; then
    if [ -z "$why" ]; then line="A pull request that reverts it is open: \`$branch\`. Merge it, then bring the change back through its own pull request."
    else line="**There is no revert pull request:** $why. Revert it by hand, then bring the change back through its own pull request."; fi
    issue=$(gm_open_issue "Direct push to main ($(date -u +%F))" "$(printf \
      'Commit %s reached main without a merged pull request (author: %s).\n\n%s\n\nIf it was meant to be there, close both and say so here: it is not reported again.\n\n— %s' \
      "$sha" "$author" "$line" "$AGENT_NAME")") || { gm_warn "could not open an issue for $sha; will retry"; return 1; }
  fi
  [ -z "$why" ] || { gm_warn "$sha is in issue #$issue, with no revert: $why"; return 0; }

  body=$(printf 'Fixes #%s\n\nAgent: %s\n\n## What changed\nReverts commit %s, which reached main without a pull request.\n\n## How verified\nNot tested: made automatically by `scripts/agent guard-main`.\n\nHandoff: %s pushed %s straight to main. Merge this, then bring the change back through its own pull request.' \
    "$issue" "$AGENT_NAME" "$sha" "$author" "$sha")
  [ "${REQUIRE_SUPPORT_ARTICLE:-no}" != yes ] || body="$body"$'\n\nSupport article: none: this only undoes a commit nobody reviewed'
  rest_create_pr "fix(main): revert a direct push (${sha:0:12})" "$branch" main "$body" >/dev/null \
    || { gm_warn "could not open the revert pull request for $sha; will retry"; return 1; }
  gm_warn "$sha: revert pull request opened, issue #$issue"
}
