#!/usr/bin/env bash
# Shared REST (gh api) helpers for scripts/agent and scripts/review.
#
# Why: GraphQL-backed `gh` commands (`gh pr list`, `gh issue list`, `gh pr view --json
# comments/commits`, `gh pr comment`, `gh issue comment`, `gh pr create`, `gh pr/issue edit
# --add-label`) share a separate, smaller GraphQL point budget from the 5,000/hour REST
# budget and content-creation (comments/issues/PRs) is additionally capped at 500/hour per
# user. When the GraphQL budget is exhausted every one of those commands fails with
# "API rate limit already exceeded" while plain `gh api` REST calls keep working. These
# helpers do everything over REST instead, with a bounded retry on 403.
#
# Requires $REPO (owner/name) to be set before sourcing. Honours $DRY_RUN like scripts/agent
# and scripts/review's own `run`: mutating calls print `+ gh api ...` instead of executing.
set -uo pipefail

# gh_retry <gh api args...>  -- runs a *read* call, retrying a bounded number of times on a
# 403 rate-limit response. Never gated by DRY_RUN: reads are safe to run under DRY_RUN=1.
GH_RETRY_MAX_TRIES="${GH_RETRY_MAX_TRIES:-3}"
GH_RETRY_MAX_WAIT="${GH_RETRY_MAX_WAIT:-60}"
# gh_is_rate_limit_error <stderr text> -- true only for a rate-limit 403 (message says "rate
# limit"/"secondary rate limit"/"abuse", or carries retry-after / x-ratelimit-remaining: 0).
# A bare "HTTP 403" such as "Commenting is disabled on issues with more than 2500 comments"
# is permanent: retrying only wastes minutes, so callers fail at once with the API message.
gh_is_rate_limit_error() {
  printf '%s' "$1" | grep -iE 'rate limit|abuse detection|retry-after|x-ratelimit-remaining: *0' >/dev/null
}
gh_retry() {
  local tries=0 out err errfile rc wait
  while :; do
    errfile=$(mktemp)
    out=$(gh "$@" 2>"$errfile"); rc=$?
    err=$(cat "$errfile"); rm -f "$errfile"
    if [ $rc -eq 0 ]; then
      # Keep stdout clean for callers piping into jq; any stderr (release notices,
      # deprecation warnings) is logged separately rather than merged into $out.
      [ -n "$err" ] && printf '%s\n' "$err" >&2
      printf '%s' "$out"
      return 0
    fi
    tries=$((tries + 1))
    if [ "$tries" -ge "$GH_RETRY_MAX_TRIES" ] || ! gh_is_rate_limit_error "$err"; then
      printf '%s\n' "$err" >&2
      return "$rc"
    fi
    wait=$(printf '%s' "$err" | grep -oiE 'retry-after: *[0-9]+' | grep -oE '[0-9]+' | awk 'NR==1')
    if [ -z "$wait" ]; then
      local reset now
      reset=$(gh api rate_limit -q '.resources.core.reset' 2>/dev/null || echo "")
      now=$(date +%s)
      if [ -n "$reset" ]; then wait=$((reset - now)); else wait=5; fi
    fi
    [ "$wait" -gt 0 ] 2>/dev/null || wait=1
    [ "$wait" -gt "$GH_RETRY_MAX_WAIT" ] && wait="$GH_RETRY_MAX_WAIT"
    echo "rate-limited, retry $tries/$GH_RETRY_MAX_TRIES after ${wait}s" >&2
    sleep "$wait"
  done
}

# mutate <gh api args...> -- a content-creating/label call. Prints "+ gh ..." under
# DRY_RUN instead of running it; otherwise runs it through gh_retry and discards the
# response body (callers that need the body use gh_retry directly, e.g. rest_create_pr).
mutate() {
  if [ "${DRY_RUN:-}" = 1 ]; then echo "+ gh $*"; return 0; fi
  gh_retry "$@" >/dev/null
}

rest_get() { # path [jq-args...]  -> REST GET, always executed (safe read)
  gh_retry api --method GET "repos/$REPO/$1" "${@:2}"
}

# read_body <text|@file|-> -> prints the body text. `@path` reads the file (gh's own `-F`
# does this but `-f` does not, which is how literal "@/private/tmp/..." comments got posted);
# `-` reads stdin. Fails on a missing file or an empty body rather than posting junk.
read_body() {
  local arg="$1" text
  case "$arg" in
    @*)  local f="${arg#@}"; [ -r "$f" ] || { echo "read_body: cannot read $f" >&2; return 1; }
         #: a body file under some *other* worktree's .agent-scratch belongs to another
         # agent; posting it would silently put their text on this PR/issue. Refuse. The owner
         # is whichever worktree git says contains the file; a scratch dir under no worktree
         # (a session scratchpad) or a cwd outside any repo has no owner to protect.
         local fdir owner top
         fdir=$(cd "$(dirname "$f")" && pwd -P) || return 1
         case "$fdir/" in
           */.agent-scratch/*)
             owner=$(git -C "$fdir" rev-parse --show-toplevel 2>/dev/null) || owner=""
             top=$(git rev-parse --show-toplevel 2>/dev/null) || top=""
             if [ -n "$owner" ] && [ -n "$top" ]; then
               owner=$(cd "$owner" && pwd -P); top=$(cd "$top" && pwd -P)
               [ "$owner" = "$top" ] || {
                 echo "read_body: $f is in another worktree's .agent-scratch; use \`scripts/agent scratch <name>\` for this worktree's own" >&2; return 1; }
             fi;;
         esac
         text=$(cat "$f");;
    -)   text=$(cat);;
    *)   text="$arg";;
  esac
  [ -n "${text//[[:space:]]/}" ] || { echo "read_body: empty body" >&2; return 1; }
  printf '%s' "$text"
}

# require_body_in_worktree <text|@file|-> -- for `scripts/agent pr` only. A PR body
# file must live inside the current worktree (use `scripts/agent scratch <name>`): a shared
# session scratchpad sits under no worktree, so any agent can overwrite it, and that is how
# one PR got another's body. Inline text and `-` are unaffected. Not applied to read_body,
# because `issue`/`comment` legitimately take a session-scratchpad path.
require_body_in_worktree() {
  local arg="$1" f fdir top
  case "$arg" in @*) ;; *) return 0;; esac
  f="${arg#@}"; [ -r "$f" ] || return 0   # read_body reports the unreadable file
  # Resolve the leaf too: a symlink inside .agent-scratch pointing at a shared file must not pass.
  local hops=0 link
  while [ -L "$f" ] && [ "$hops" -lt 40 ]; do
    link=$(readlink "$f"); case "$link" in /*) f="$link";; *) f="$(dirname "$f")/$link";; esac
    hops=$((hops+1))
  done
  fdir=$(cd "$(dirname "$f")" && pwd -P) || return 1
  top=$(git rev-parse --show-toplevel 2>/dev/null) || {
    echo "pr: not inside a git worktree; cannot verify the body file" >&2; return 1; }
  top=$(cd "$top" && pwd -P)
  case "$fdir/" in
    "$top"/*) return 0;;
  esac
  echo "pr: body file $f is outside this worktree ($top); write it with \`scripts/agent scratch <name>\` so no other agent can overwrite it (#1384)" >&2
  return 1
}

# warn_stale_tooling <root> -- best-effort: if this checkout's scripts/review, scripts/agent
# or scripts/lib/*.sh working-tree copies differ from origin/main's, warn to stderr.
# Why: a reviewer/coder normally runs these tooling scripts from a per-PR/per-fix worktree
# (`scripts/review checkout`, `scripts/agent resume`) checked out at that branch's own head,
# not at main. A tooling fix landing on main (e.g./#611's @file-expansion fix) is then
# silently absent from any branch that was created or last rebased before the fix merged,
# and the already-fixed bug replays for as long as that branch stays open. Local refs
# only, never a fetch: a repo with no `origin/main` (throwaway test repos, shallow clones) is
# silently skipped rather than warned about, and this never blocks or fails the command.
warn_stale_tooling() {
  local root="$1" f stale=()
  git -C "$root" rev-parse --verify -q origin/main >/dev/null 2>&1 || return 0
  for f in scripts/review scripts/agent scripts/lib/gh-rest.sh scripts/lib/lock.sh scripts/lib/config.sh scripts/lib/session.sh scripts/lib/claims.sh scripts/lib/trust.sh scripts/lib/worktree-sweep.sh; do
    [ -f "$root/$f" ] || continue
    git -C "$root" cat-file -e "origin/main:$f" 2>/dev/null || continue
    diff -q <(git -C "$root" show "origin/main:$f" 2>/dev/null) "$root/$f" >/dev/null 2>&1 || stale+=("$f")
  done
  if [ ${#stale[@]} -gt 0 ]; then
    echo "WARNING: this checkout's tooling script(s) differ from origin/main -- you may be running a stale fix:" >&2
    printf '  %s\n' "${stale[@]}" >&2
    echo "Run decide/comment/pr from the primary checkout, or fetch and rebase this branch onto origin/main first." >&2
  fi
}

rest_comment() { # number <literal body text> -- posts $2 byte-for-byte, no further
  # interpretation. Every caller (scripts/agent comment/handoff, scripts/review decide) has
  # already resolved its own @file/-/text argument via read_body once, at the CLI boundary,
  # and typically wraps the result in `sign` before calling here. rest_comment used to call
  # read_body a second time on that already-resolved text; for the common case (a fixed
  # prefix like "**Review: merge.**\n\n$msg", or `sign`'s own "...\n\n— $AGENT_NAME" suffix)
  # that second pass was a no-op, but a message that itself begins with "@" (e.g. "@someone ...")
  # or is exactly "-" -- both plausible, ordinary comment text -- was silently reinterpreted
  # as a file-read or stdin-read directive instead of being posted, corrupting or outright
  # failing an otherwise-valid comment. $2 is data, never a directive, by the time it
  # reaches here; only the one read_body call each CLI entry point makes is meant to see the
  # @file/-/text sigils at all.
  local text="$2"
  [ -n "${text//[[:space:]]/}" ] || { echo "rest_comment: empty body" >&2; return 1; }
  mutate api --method POST "repos/$REPO/issues/$1/comments" -f "body=$text"
}

# rest_comment_url <number> <literal body text> -> posts $2 byte-for-byte (same semantics as
# rest_comment) and prints the created comment's html_url on success, so a caller can report
# it (`scripts/review decide` used to post a comment and merge but print nothing that
# looked like completion, so an agent seeing no output re-ran it and posted a duplicate).
# Under DRY_RUN, prints the would-be mutation like `mutate` does; there is no real URL to
# report, so the dry-run line stands in for it.
rest_comment_url() {
  local text="$2"
  [ -n "${text//[[:space:]]/}" ] || { echo "rest_comment_url: empty body" >&2; return 1; }
  if [ "${DRY_RUN:-}" = 1 ]; then echo "+ gh api --method POST repos/$REPO/issues/$1/comments -f body=$text"; return 0; fi
  gh_retry api --method POST "repos/$REPO/issues/$1/comments" -f "body=$text" -q .html_url
}

# rest_comment_id <number> <literal body text> -> as rest_comment, but prints the new comment's
# numeric id, which `scripts/agent claim` needs to tell its own claim from a rival's.
rest_comment_id() {
  local text="$2"
  [ -n "${text//[[:space:]]/}" ] || { echo "rest_comment_id: empty body" >&2; return 1; }
  if [ "${DRY_RUN:-}" = 1 ]; then echo "+ gh api --method POST repos/$REPO/issues/$1/comments -f body=$text"; return 0; fi
  gh_retry api --method POST "repos/$REPO/issues/$1/comments" -f "body=$text" -q .id
}

rest_delete_comment() { # comment id
  mutate api --method DELETE "repos/$REPO/issues/comments/$1"
}

rest_add_label() { # number label
  mutate api --method POST "repos/$REPO/issues/$1/labels" -f "labels[]=$2"
}

rest_remove_label() { # number label -- tolerates the label already being absent
  mutate api --method DELETE "repos/$REPO/issues/$1/labels/$2" 2>/dev/null || true
}

# rest_create_pr <title> <head> <base> <body> -> prints "NUMBER<TAB>URL" on success
rest_create_pr() {
  if [ "${DRY_RUN:-}" = 1 ]; then
    echo "+ gh api --method POST repos/$REPO/pulls -f title=$1 -f head=$2 -f base=$3" >&2
    printf '0\t(dry-run)\n'
    return 0
  fi
  gh_retry api --method POST "repos/$REPO/pulls" -f "title=$1" -f "head=$2" -f "base=$3" -f "body=$4" \
    -q '"\(.number)\t\(.html_url)"'
}

# rest_find_open_pr <head-branch> -> "NUMBER<TAB>URL" for the open PR already on that
# branch, or nothing (empty output, rc 0) if there is none.
rest_find_open_pr() {
  rest_get "pulls?state=open&head=${REPO%%/*}:$1&per_page=1" -q '.[] | "\(.number)\t\(.html_url)"'
}

# rest_update_pr_body <number> <body> -> PATCHes an existing PR's body (replaces
# `gh pr edit`/a raw `gh api -f body=...` call -- same REST-not-GraphQL rationale as every
# other helper here). Used by `scripts/agent pr` to recover a PR that was already created
# with the template's unfilled placeholder body (e.g. a first `pr` call with no body
# argument), never to bypass `build_pr_body`'s own Handoff-line validation, which runs
# before this is ever reached.
rest_update_pr_body() {
  mutate api --method PATCH "repos/$REPO/pulls/$1" -f "body=$2"
}

# rest_pr_files <number> -> newline list of "status<TAB>filename" for changed files (replaces
# `gh pr diff --name-only`). status is GitHub's per-file status: added, modified, removed,
# renamed, copied, changed or unchanged.
rest_pr_files() {
  rest_get "pulls/$1/files?per_page=100" --paginate -q '.[]
    | "\(.status)\t\(.filename)", (select(.previous_filename) | "removed\t\(.previous_filename)")'
}

# rest_merge_pr <number> <head-branch> <sha> -> merges with a merge commit, only while <sha> is
# still the head (GitHub refuses if anything was pushed since), and deletes the head
# branch, both over REST (replaces `gh pr merge --merge --delete-branch`). Prints the merge
# call's stdout/stderr on failure so callers can report it; branch deletion is best-effort
# and only attempted after a successful merge.
rest_merge_pr() {
  local n="$1" branch="$2" sha="${3:?reviewed head commit}"
  if [ "${DRY_RUN:-}" = 1 ]; then
    echo "+ gh api --method PUT repos/$REPO/pulls/$n/merge -f merge_method=merge -f sha=$sha"
    echo "+ gh api --method DELETE repos/$REPO/git/refs/heads/$branch"
    return 0
  fi
  local out status=0
  out=$(gh_retry api --method PUT "repos/$REPO/pulls/$n/merge" -f merge_method=merge -f "sha=$sha" 2>&1) || status=$?
  if [ "$status" -eq 0 ]; then
    gh_retry api --method DELETE "repos/$REPO/git/refs/heads/$branch" >/dev/null 2>&1 || true
  else
    printf '%s' "$out" >&2
  fi
  return "$status"
}
