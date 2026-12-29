#!/usr/bin/env bash
# Stale claims: issues an agent claimed and never opened a PR for. `scripts/agent next` skips
# anything labelled `claimed`, so a crashed session's issue is lost until someone returns it.
# Used by `scripts/review claims` and `scripts/review unclaim`; /work has a reviewer run both.
# Requires: gh-rest.sh, lock.sh, session.sh, trust.sh, sign, read_body and $REPO.
CLAIM_STALE_DAYS="${CLAIM_STALE_DAYS:-3}"
# What copies from before 0.5.0 call needs-owner and owner-only. Read as the same, never written, so
# nothing waiting for the owner is lost before bootstrap.py renames them, or while one machine still
# runs the old scripts. Keep in step with RENAMED in bootstrap.py.
OLD_NEEDS_OWNER='needs-paul'
OLD_OWNER_ONLY='paul-only'
CLAIM_HOLD="needs-owner|owner-only|blocked|$OLD_NEEDS_OWNER|$OLD_OWNER_ONLY"   # waiting for a person or another issue, not abandoned

# waits_for_owner <comma-separated labels>
waits_for_owner() { case ",$1," in *,needs-owner,*|*",$OLD_NEEDS_OWNER,"*) return 0;; *) return 1;; esac; }

# owner_label_off <issue or PR> -> takes the waiting label off, under either name
owner_label_off() {
  local on; on=$(rest_get "issues/$1" -q '[.labels[]?.name] | join(",")' 2>/dev/null) || on=""
  rest_remove_label "$1" needs-owner
  case ",$on," in *",$OLD_NEEDS_OWNER,"*) rest_remove_label "$1" "$OLD_NEEDS_OWNER";; esac
}

# ---- what an issue must wait for: its Dependencies ------------------------------------------
# Written under a "## Dependencies" heading as "- title (#12)", or "none", in the issue body, in
# intake's **Spec** comment, or both. `scripts/agent next` and `scripts/review queue` read them here.

# deps_named <issue> -> reads Markdown on stdin and prints what its Dependencies sections name: the
# numbers, then `?` when there is something only a person can check, or `ok` when all of it was
# understood. Prints nothing when there is no such section. An issue held back by mistake is seen,
# because `next` says why, and one offered by mistake is not, so what is unclear holds the issue.
#   Section   a heading that starts with Dependencies, Depends on, Blocked by or Blocked on, whatever
#             number or emphasis is around it; a line that is only one of those in bold; or one line
#             such as "**Dependencies:** #12", which ends at the next empty line.
#   Numbers   every one counts, except in what follows "None." on its line or as plain text below it
#             ("None. Same filter as #45"), and in a sentence that starts as an aside ("Related:
#             #33"). Those count too when the sentence asks for something ("must", "first", "after").
#             One that waits for THIS issue never counts: "Blocks #12", "do this before #45",
#             "#45 depends on this". Counting it would hold two issues for each other for good.
#   None      "None", also with words that add no condition: "None known", "No blockers", "None
#             (standalone)". "None until ..." and "None, but ..." are not that.
#   `?`       a list item with no number, plain text when nothing in the section has a number, or a
#             number in another repository. Other plain text around a list is ignored, and so is an
#             item with no number under an item that has one.
deps_named() {
  jq -Rsr --argjson self "$1" --arg repo "$REPO" '
    def name: "(dependencies|depends on|blocked by|blocked on)(?![A-Za-z0-9])";
    def asking: "must|needs?|needed|requires?|depends?|blocked|waits?|first|after|until|once|before";
    # The first sentence says none, and what follows on it adds no condition and no number.
    def none: capture("^(none|nothing|n/?a|no response|no( (known|open|external|other))? (dependenc(y|ies)|blockers?|prerequisites?)|no(?=[.;!\\n]|$))(\\s+(known|required|needed|identified|at this time|at the moment|at present|for now|so far|currently))?(?<rest>[^.;!\\n]*)"; "i")
      // {rest: "x"} | .rest | test("^\\s*$") or (test("^\\s*[,(:\u2014\u2013]|^\\s+-\\s")
        and (test("#[0-9]|/(issues|pull)/|\\b(but|except|unless|besides|other than|apart|only|if|when|required|waiting|pending|assuming|provided|given|" + asking + ")\\b"; "i") | not));
    def aside: test("^(related|relates|same|similar|see also|blocks)\\b"; "i");
    # Takes out the numbers that wait for this issue, so that only what it waits for is left. The wording is
    # kept narrow, because a title such as "Fix the blocking bug (#5)" must still count. "Before" says it
    # only after a verb, and not in "do not start before #5".
    # A list stops at a number that something is said about: in "Blocks #12, #5 must go first", #5 counts.
    def forward: "\\(?#[0-9]+\\b\\)?" as $one
      | ($one + "(\\s*(,|and|or|&|, and)\\s*" + $one + "(?!\\)?\\s+(must|needs?|has|should|goes|comes|is|first)\\b))*") as $n
      | "(issues? |items? )?" as $w
      # "This" on its own is this issue. "This sprint" is not.
      | "this( issue| one| ticket)?(?=\\s*$|\\s*[.;,:!)\\n]|\\s+(first|to|being|is)\\b)" as $this
      | gsub("(^|\\b(this( issue| one)?|it|which|also)\\s+)(un)?blocks:?(?!\\s+(this|it|us)\\b)[^#;,:]*" + $n; ""; "i")
      | gsub("(^|\\bis )(un)?blocking " + $n; ""; "i")
      | gsub("\\b((needed|required) (by|for)|prerequisite (for|of|to)|ahead of) " + $w + $n; ""; "i")
      | gsub($one + "(\\s+(and|or|&)\\s+" + $one + ")+\\s+(both |all )?(depend on|need|require|wait (for|on)) " + $this; ""; "i")
      | gsub($one + "[^#.;,:]{0,20},?\\s*((which|that)\\s+)?[^#.;,:]{0,20}\\b(depends? on|needs?|requires?|waits? (for|on)|blocked (by|on)|(goes|comes|starts?|waits?|must|can|should)\\b[^#.;,:]{0,20}\\b(after|until)) " + $this; ""; "i")
      | if test("\\b(not|never|cannot|nothing|no)\\b|n.t\\b"; "i") then .
        else gsub("\\b(do|does|done|goes?|comes?|merged?|finish(ed)?|build|built|ship(ped)?|start(ed)?|needed|required)\\b[^#;,:]*\\bbefore " + $w + $n; ""; "i")
          | gsub("\\b(do|merge|finish|build|ship|start) (this|it)( first)? before [^#;,:]*" + $n; ""; "i") end;
    # Whether what is left asks for the number. What the other issue itself needs, and what this one was
    # "found after", ask for nothing.
    def asks: gsub("(?<n>#[0-9]+\\b),?\\s*(which|that)\\s+(needs?|requires?|depends on|waits for)\\b(?!\\s+(to|merging|this)\\b)[^.;,]*"; "\(.n)"; "i")
      | (if test("^(found|filed|reported|noticed|spotted|discovered|raised|split|came|follow-?up)\\b"; "i")
         then gsub("\\b(after|before)\\b"; ""; "i") else . end)
      | test("#[0-9]") and test("\\b(" + asking + ")\\b"; "i");
    def trim: gsub("^\\s+|\\s+$"; "");
    # What a heading says after its name: "none", or a number. "(must be merged first)" is only a remark.
    def rest: sub("^[^A-Za-z]*" + name; ""; "i") | gsub("[*_`#]+\\s*$"; "")
      | if test("^[*_\\s]*:") or test("#[0-9]") then sub("^[*_:\\s]+"; "") else "" end;
    ($repo | gsub("[.]"; "[.]")) as $r
    | gsub("\r"; "") | gsub("<!--[\\s\\S]*?-->"; "")
    # 1. The lines of the sections. .on is the level of the open one: 7 and 8 are the bold forms.
    | reduce split("\n")[] as $l ({on: 0, code: "", hid: false, mute: false, found: false, out: []};
        # A line such as ```npm test``` is not a fence: nothing after the opening one may hold a backtick.
        ([$l | capture("^\\s*(?<f>`{3,}(?=[^`]*$)|~{3,})(?<after>.*)$")] | first) as $fence
        | ($l | test("^\\s*#{1,6}\\s")) as $head
        | ($l | test("^\\s*#{1,6}\\s+[^A-Za-z]*" + name; "i")) as $ours
        | if .code != "" then
            .code as $code
            | if $fence != null and ($fence.f | startswith($code)) and ($fence.after | test("^\\s*$"))
              then .code = "" | .hid = false else .hid = (.hid or $ours) end
          elif $fence != null then .code = $fence.f
          elif $head then
            ($l | capture("^\\s*(?<h>#+)") | .h | length) as $h
            | if $ours then .on = (if .on > 0 and .on < $h then .on else $h end)
                | .found = true | .mute = false | .out += [($l | rest)]
              elif $h <= .on then .on = 0
              else .mute = ($l | sub("^[\\s#]+[^A-Za-z]*"; "") | aside) end
          elif (.on == 0 or .on >= 7) and ($l | test("^\\s*(\\*\\*|__)" + name + "[^*_]*(\\*\\*|__)\\s*:?\\s*$"; "i")) then
            .on = 7 | .found = true | .mute = false | .out += [($l | rest)]
          elif (.on == 0 or .on >= 7) and ($l | test("^\\s*(\\*\\*|__)" + name + "\\s*(:(\\*\\*|__)|(\\*\\*|__)\\s*:)"; "i")) then
            .on = 8 | .found = true | .mute = false | .out += [($l | rest)]
          elif .on == 7 and ($l | test("^\\s*(\\*\\*|__)[^*_]+(\\*\\*|__):?\\s*$")) then .on = 0
          elif .on == 8 and ($l | test("^\\s*$")) then .on = 0
          elif .on > 0 and (.mute | not) then .out += [$l] else . end)
    | (.found or .hid) as $found | .hid as $hid
    # 2. Its entries. A line straight after a list item belongs to that item.
    | reduce .out[] as $l ({all: [], open: false};
        ($l | test("^\\s*([-*+]|[0-9]+[.)])\\s")) as $item
        | ($l | sub("^\\s*([-*+]|[0-9]+[.)])\\s+"; "") | sub("^\\[[ xX]\\]\\s*"; "") | gsub("[*_`]"; "")
           | gsub("(?<p>^|[^\\w./-])(https://github[.]com/)?\($r)(#|/(issues|pull)/)(?<n>[0-9]+)"; "\(.p)#\(.n)"; "i")
           | trim) as $t
        | ($l | capture("^(?<i>\\s*)") | .i | gsub("\t"; "    ") | length) as $in
        # An item with no number under one that has a number only describes it.
        | (if $item and ($t | test("#[0-9]|/(issues|pull)/[0-9]") | not)
           then [.all[] | select(.item and .in < $in)] | last else null end) as $parent
        | if $t == "" then .open = $item
          elif $parent != null and ($parent.t | test("#[0-9]")) then .open = true
          elif $item then .all += [{item: true, $t, $in}] | .open = true
          elif .open and .all != [] then .all[-1].t += (if (.all[-1].t | none) then "\n" else " " end) + $t
          else .all += [{item: false, $t}] | .open = false end)
    # 3. What they name.
    | reduce .all[] as $e ({none: false, nums: [], text: false, unclear: false};
        ($e.t | none) as $no
        | if $no then .none = true else . end
        | ($no or (.none and ($e.item | not))) as $quiet
        | reduce ($e.t | gsub("(?<e>[.;!])\\s+"; "\(.e)\n") | split("\n")[] | select(. != "")) as $all (.seen = $quiet;
            ($all | forward) as $s | if $s != $all then .seen = true else . end |
            if ($quiet or ($s | aside)) and ($s | asks | not) then .seen = true
            else [$s | scan("(?<![\\w/&])#([0-9]+)\\b") | .[0] | tonumber] as $n
              | .nums += $n
              | if $n != [] then .seen = true else . end
              | if ($s | test("[\\w.-]/[\\w.-]+(#|/(issues|pull)/)[0-9]")) then .unclear = true else . end
            end)
        | if .seen then .
          elif $e.item and ($e.t | endswith(":") | not) then .unclear = true
          else .text = true end)
    | if $found | not then empty
      else (.nums | unique | map(select(. != $self))[]),
           (if $hid or .unclear or (.text and .nums == [] and (.none | not)) then "?" else "ok" end) end'
}

# deps_open <issue> <its JSON> <open issue and PR numbers> [PR] -> sets deps_said to the open ones it
# waits for, as "#5 #9", or to nothing when it is free. [PR] is the pull request that builds it, which
# never holds it. Exit 1 when that cannot be told, with why in deps_said; the caller must not treat the
# issue as free then. The comments are read (one GitHub call, counted in deps_reads) only when the body
# alone does not settle it. Call it directly, not in $(...), which would lose both.
deps_said="" deps_reads=0
deps_open() {
  local n="$1" issue="$2" open=" $3 " own="${4:-}" body spec="" comments named d
  deps_said=""
  body=$(jq -r '.body // ""' <<< "$issue" | deps_named "$n") || { deps_said="its Dependencies could not be read"; return 1; }
  named="$body"
  while :; do
    for d in $named; do
      case "$d" in "?"|ok|"$own") continue;; esac
      case "$open" in *" $d "*) deps_said="${deps_said:+$deps_said }#$d";; esac
    done
    [ -z "$deps_said" ] || return 0
    [ -z "$spec" ] && [ "$(jq -r '.comments == 0' <<< "$issue")" != true ] || break
    deps_reads=$((deps_reads+1))
    comments=$(trusted_comments "$n" 2>/dev/null) || { deps_said="its comments could not be read"; return 1; }
    spec=$(jq -r '[.[] | .body // "" | select(startswith("**Spec**"))] | last // ""' <<< "$comments" | deps_named "$n") \
      || { deps_said="the Dependencies in its spec could not be read"; return 1; }
    [ -n "$spec" ] || break
    named="$spec"
  done
  # Intake read the body before it wrote the spec, so a spec that says it clearly settles unclear text there.
  case "${spec:-$body}" in *"?"*)
    deps_said="its Dependencies name something that is not a number here; write \"- title (#12)\" or \"none\""; return 1;; esac
}

# ---- two machines claiming one issue at the same moment ------------------------------------
# The `claimed` label cannot settle it: adding a label that is already there succeeds, so both
# machines would see their own claim go through. The claim comment can, because GitHub gives
# every comment an id and ids only go up. So `scripts/agent claim` does this:
#   1. claim_seen: note the newest comment id, BEFORE reading the labels
#   2. refuse if the issue is labelled `claimed`
#   3. add the label, post "Claiming this", keep that comment's id
#   4. claim_winner: among claim comments newer than step 1, the lowest id holds the issue
# Whoever is not the winner deletes their comment and backs off, leaving the label for the winner.
# Only comments from trusted authors (scripts/lib/trust.sh) count as claims: a stranger's
# "Claiming this" can never hold an issue or make a coder back off. Step 1 counts every comment,
# because it only marks where the race starts.
# Step 1 comes before step 2 so that an old claim comment (from a claim since released) is never
# mistaken for a rival: a rival labels before it comments, so a rival comment that was already
# there at step 1 means the label was there at step 2, and step 2 refused.

# claim_seen <issue> -> the id of the issue's newest comment, 0 if it has none
claim_seen() {
  rest_get "issues/$1/comments?per_page=100" --paginate | jq -r -s 'add // [] | map(.id // 0) | max // 0'
}

# claim_winner <issue> <seen> -> "<comment id>\t<who>" of the claim that holds the issue
claim_winner() {
  trusted_comments "$1" | jq -r --argjson seen "$2" '
    [.[] | select((.id // 0) > $seen) | select((.body // "") | test("^Claiming this"))] | sort_by(.id) | .[0]
    | if . == null then "" else [(.id | tostring), ((.body | capture("(^|\n)— *(?<a>[^\n]+)") | .a) // "another agent")] | @tsv end'
}

# claim_is_ours <issue> -> 0 when this work session holds the claim and no PR is open for it, so it may be
# claimed again after its coder failed. Otherwise prints why not. Never starts a session ID.
claim_is_ours() {
  local f id="" holder with_pr
  f=$(work_session_file); [ -n "$f" ] && [ -s "$f" ] && id=$(cat "$f")
  [ -n "$id" ] || { echo "there is no work session here to have claimed it"; return 1; }
  holder=$(trusted_comments "$1" | jq -r '[.[] | .body // "" | select(test("^Claiming this"))] | last // ""
    | (capture("(^|\n)Session: \\[?(?<s>W-[A-Za-z0-9_-]+)") | .s) // ""') || { echo "its comments could not be read"; return 1; }
  [ "$holder" = "$id" ] || { echo "the claim belongs to ${holder:-an unknown session}, not this one ($id)"; return 1; }
  with_pr=$(claims_with_pr) || { echo "the open pull requests could not be read"; return 1; }
  if printf '%s\n' "$with_pr" | grep -x "$1" >/dev/null; then echo "it has an open PR; use scripts/agent resume"; return 1; fi
}

# issues with an open PR: "Fixes|Refs #N" in the body, or N in the branch name
claims_with_pr() {
  rest_get "pulls?state=open&per_page=100" --paginate | jq -r '.[]
    | ((.body // "") | scan("(?:Fixes|Closes|Resolves|Refs) #([0-9]+)") | .[0]),
      (.head.ref | scan("/([0-9]+)-") | .[0])' | sort -u
}

# claim_facts <issue> -> "<days since the last comment>\t<who claimed it>", days empty if unknown
# Trusted comments only: a stranger can neither keep an abandoned claim looking active nor name the claimer.
claim_facts() {
  trusted_comments "$1" | jq -r '
    (last.created_at // "") as $t
    | [ (if $t == "" then "" else ((now - ($t | fromdateiso8601)) / 86400 | floor | tostring) end),
        ([.[] | select(.body | test("^claiming"; "i"))] | last | .body // ""
          | (capture("(^|\n)— *(?<a>[^\n]+)") | .a) // "unknown agent") ] | @tsv'
}

# claim_branches <issue> -> remote branches for it that hold commits main does not, one per line
claim_branches() {
  local b ahead
  git -C "$ROOT" for-each-ref --format='%(refname:short)' "refs/remotes/origin/*/$1-*" | while read -r b; do
    ahead=$(git -C "$ROOT" rev-list --count "origin/main..$b" 2>/dev/null) || ahead="?"
    # A shallow clone counts the whole history, so say nothing rather than a wrong number.
    [ "$(git -C "$ROOT" rev-parse --is-shallow-repository)" = true ] && ahead="unknown number of"
    [ "$ahead" = 0 ] || echo "$b ($ahead commits, last $(git -C "$ROOT" log -1 --format=%cs "$b"))"
  done
}

# claims_list -> one block per stale claim, oldest first. Read-only.
claims_list() {
  local with_pr rows n title facts days who br wt found=0
  git -C "$ROOT" fetch -q origin || { echo "could not fetch origin, so branches cannot be checked" >&2; return 1; }
  with_pr=$(claims_with_pr) || return 1
  rows=$(rest_get "issues?state=open&labels=claimed&sort=created&direction=asc&per_page=100" --paginate \
    | jq -r --arg hold "^($CLAIM_HOLD)\$" '.[] | select(.pull_request == null)
        | select(any(.labels[]; .name | test($hold)) | not) | [(.number|tostring), .title] | @tsv') || return 1
  while IFS=$'\t' read -r n title; do
    [ -n "$n" ] || continue
    printf '%s\n' "$with_pr" | grep -x "$n" >/dev/null && continue
    facts=$(claim_facts "$n") || return 1
    IFS=$'\t' read -r days who <<< "$(printf '%s' "$facts" | sed 's/^	/?	/')"
    [ "$days" = "?" ] || [ "$days" -ge "$CLAIM_STALE_DAYS" ] || continue
    found=1
    printf '#%s  %s\n    claimed by %s; last comment %s days ago\n' "$n" "$title" "$who" "$days"
    br=$(claim_branches "$n"); [ -z "$br" ] || printf '%s\n' "$br" | sed 's/^/    branch: /'
    wt=$(git -C "$ROOT" worktree list | grep -E "\[[^]]*/$n-" || true)
    [ -z "$wt" ] || printf '%s\n' "$wt" | sed 's/^/    worktree here: /'
  done <<< "$rows"
  [ "$found" = 1 ] || echo "no stale claims"
}

# unclaim <issue> [--done|--keep] <message|@file|->
unclaim() {
  local n="${1:?issue number}" mode=release msg issue labels branches; shift
  case "${1:-}" in --done) mode="done"; shift;; --keep) mode=keep; shift;; --*) echo "unknown option $1 (--done or --keep)" >&2; return 1;; esac
  msg=$(read_body "${1:?reason, @file or -}") || return 1
  # Read again: another machine's reviewer may have dealt with it since the list was printed.
  issue=$(rest_get "issues/$n") || return 1
  labels=$(jq -r '.labels[].name' <<< "$issue")
  printf '%s\n' "$labels" | grep -x claimed >/dev/null || { echo "Issue #$n is not claimed any more; nothing to do."; return 0; }
  if [ "$mode" != keep ]; then
    printf '%s\n' "$labels" | grep -Ex "$CLAIM_HOLD" >/dev/null && { echo "REFUSED: #$n is waiting for a person or another issue, not abandoned." >&2; return 1; }
    local with_pr; with_pr=$(claims_with_pr) || return 1
    printf '%s\n' "$with_pr" | grep -x "$n" >/dev/null && { echo "REFUSED: #$n has an open PR." >&2; return 1; }
  fi
  case "$mode" in
    keep) rest_comment "$n" "$(sign "**Claim checked: still active.** $msg")"; echo "OK: #$n stays claimed.";;
    done) rest_comment "$n" "$(sign "**Claim checked: already done.** $msg")"
          rest_remove_label "$n" claimed
          mutate api --method PATCH "repos/$REPO/issues/$n" -f state=closed -f state_reason=completed
          echo "OK: #$n closed.";;
    release)
          branches=$(claim_branches "$n")
          [ -z "$branches" ] || msg="$msg

Earlier attempt, left in place:
$(printf '%s\n' "$branches" | sed 's/^/- /')"
          rest_comment "$n" "$(sign "**Claim released.** $msg")"
          rest_add_label "$n" agent-ready
          rest_remove_label "$n" claimed
          echo "OK: #$n is available again.";;
  esac
}

# owner_answered <issue> [--yours|--back] <message|@file|-> -> record the owner's decision and put the issue back in
# the queue. --yours: it is decided, and what is left is the owner's to do, so owner-only replaces needs-owner.
# --back: the owner has done their part, so owner-only comes off too and agents may take it.
owner_answered() {
  local n="${1:?issue number}" mode=""; shift
  case "${1:-}" in --yours|--back) mode="${1#--}"; shift;; --*) echo "unknown option $1 (--yours or --back)" >&2; return 1;; esac
  record_answer '**Owner decided:**' "$n" "${1:?the answer, @file or -}" "$mode"
}

# decide_for_owner <issue or PR> <message|@file|-> -> `/work hands-off` took the recommended option. It is
# recorded in other words than the owner's own decision and labelled `auto-decided`, so the owner can find it.
# Nothing that asks for "**Owner decided:**" (protected files, an outsider's issue) accepts it.
decide_for_owner() {
  local n="${1:?issue or PR number}" msg item labels files iss s
  msg=$(read_body "${2:?what was decided and why, @file or -}") || return 1
  item=$(rest_get "issues/$n") || return 1
  labels=$(jq -r '.labels[].name' <<< "$item")
  if grep -xE "owner-only|blocked|$OLD_OWNER_ONLY" <<< "$labels" >/dev/null; then
    echo "REFUSED: #$n is kept for the owner or blocked. Leave it." >&2; return 1
  fi
  if ! jq -e --arg trusted "$TRUSTED_ASSOCIATIONS" "$(trust_jq_def) trusted" <<< "$item" >/dev/null; then
    echo "REFUSED: #$n was opened by someone who is not a trusted author, so only the owner can decide it." >&2; return 1
  fi
  if [ "$(jq -r '.pull_request != null' <<< "$item")" = true ]; then
    # Past the limit of fix rounds nothing decided here could be carried out: `resume` waits for the owner.
    # Refuse before the label comes off, or the PR would be nobody's.
    s=$(trusted_comments "$n" | pr_rounds "$n") || { echo "REFUSED: could not read the comments on PR #$n." >&2; return 1; }
    if ! round_free "$s" && [ "$s" != "$FIX_ROUND_LIMIT nothing" ]; then
      echo "REFUSED: PR #$n was sent back ${s%% *} times and a hands-off run has no fix round left for it. Leave it to the owner." >&2; return 1
    fi
    files=$(rest_pr_files "$n") || { echo "REFUSED: could not read which files PR #$n changes." >&2; return 1; }
    if [ -n "$PROTECTED_RE" ] && files=$(cut -f2 <<< "$files" | grep -E "$PROTECTED_RE"); then
      echo "REFUSED: PR #$n changes protected files, so only the owner can decide it:" >&2
      printf '%s\n' "$files" | sed 's/^/  /' >&2; return 1
    fi
    rest_comment "$n" "$(sign "**Decided for the owner:** $msg")"
    rest_add_label "$n" auto-decided
    owner_label_off "$n"
    iss=$(jq -r '((.body // "") | capture("(Fixes|Closes|Resolves|Refs) #(?<i>[0-9]+)") | .i) // ""' <<< "$item")
    [ -z "$iss" ] || owner_label_off "$iss"
    echo "OK: recorded on PR #$n. A reviewer can carry on."
    return 0
  fi
  record_answer '**Decided for the owner:**' "$n" "$msg" || return 1
  rest_add_label "$n" auto-decided
}

record_answer() {
  local said="$1" n="${2:?issue number}" mode="${4:-}" msg issue labels hold with_pr l
  msg=$(read_body "${3:?the answer, @file or -}") || return 1
  issue=$(rest_get "issues/$n") || return 1
  [ "$(jq -r '.pull_request != null' <<< "$issue")" = false ] || { echo "#$n is a PR: use scripts/review decide $n decided \"...\"" >&2; return 1; }
  labels=$(jq -r '.labels[].name' <<< "$issue")
  with_pr=$(claims_with_pr) || return 1
  rest_comment "$n" "$(sign "$said $msg")"
  # On before the other comes off, so no agent can take it in between.
  [ "$mode" != yours ] || rest_add_label "$n" owner-only
  owner_label_off "$n"
  if [ "$mode" = yours ]; then
    if printf '%s\n' "$labels" | grep -x claimed >/dev/null && ! printf '%s\n' "$with_pr" | grep -x "$n" >/dev/null; then
      rest_remove_label "$n" claimed
    fi
    echo "OK: recorded. #$n is the owner's to do, so agents will not take it."; return 0
  fi
  if [ "$mode" = back ]; then
    for l in owner-only "$OLD_OWNER_ONLY"; do
      if printf '%s\n' "$labels" | grep -x "$l" >/dev/null; then rest_remove_label "$n" "$l"; fi
    done
    labels=$(printf '%s\n' "$labels" | grep -vxE "owner-only|$OLD_OWNER_ONLY" || true)
  fi
  hold=$(printf '%s\n' "$labels" | grep -Ex "$CLAIM_HOLD" | grep -vxE "needs-owner|$OLD_NEEDS_OWNER" || true)
  if [ -n "$hold" ]; then echo "OK: recorded. #$n is still labelled $hold, so agents will not take it."; return 0; fi
  # An issue without a spec goes back to intake with the answer, never straight to a coder.
  # One already agent-ready belongs to the coders even if needs-spec is still on it (see intake).
  if printf '%s\n' "$labels" | grep -x needs-spec >/dev/null \
     && ! printf '%s\n' "$labels" | grep -x agent-ready >/dev/null; then
    echo "OK: recorded. #$n still needs a spec, so it goes back to intake, not to the coders."; return 0
  fi
  if printf '%s\n' "$with_pr" | grep -x "$n" >/dev/null; then echo "OK: recorded. #$n already has an open PR."; return 0; fi
  rest_add_label "$n" agent-ready
  if printf '%s\n' "$labels" | grep -x claimed >/dev/null; then rest_remove_label "$n" claimed; fi
  echo "OK: recorded. #$n is available to agents."
}

# ---- intake: from a rough issue to one a coder can build -----------------------------------
# An issue filed from the template starts as `needs-spec`. The intake agent reads it and the code,
# then records one of three outcomes with `scripts/agent intake`:
#   accept      posts a `**Spec**` comment and makes the issue agent-ready (the body stays as written)
#   needs-info  posts questions only the owner can answer and adds needs-owner
#   reject      posts why it should be closed and adds needs-owner; only the owner closes issues
# The owner's `scripts/agent answer` drops needs-owner and leaves needs-spec, so the issue comes
# back to intake with the answer. Intake never takes an issue that is claimed or held for someone.
#
# One rule keeps an issue from being both intake's and the coders' at once: `agent-ready` wins.
# An issue labelled agent-ready belongs to the coders (`next` lists it) even if needs-spec is still
# on it, so intake neither lists it nor acts on it. That covers issues an owner specced and made
# agent-ready before intake existed without removing needs-spec, and an accept whose needs-spec
# removal failed after agent-ready was added. An accept that fails earlier (the comment posted but
# the labels not added) leaves the issue needs-spec without agent-ready: intake's again, and its
# next accept posts a newer **Spec**, which is the one coders read.
INTAKE_SECTIONS=("Scope" "Out of scope" "Acceptance tests" "Files touched" "Dependencies" "Assumptions")
INTAKE_USAGE='usage: scripts/agent intake list
       scripts/agent intake <N> split <text|@file|->
       scripts/agent intake <N> accept|needs-info|reject <text|@file|-> [--risk low|medium|high] [--surface ui|security]... [--size S|M|L] [--area X]'

# intake_list -> open needs-spec issues that intake may take, oldest first. Read-only.
intake_list() {
  local rows
  rows=$(rest_get "issues?state=open&labels=needs-spec&sort=created&direction=asc&per_page=100" --paginate \
    | jq -r -s --arg trusted "$TRUSTED_ASSOCIATIONS" --arg hold "^($CLAIM_HOLD|claimed|agent-ready)\$" "$(trust_jq_def)"'
        add // [] | .[] | select(.pull_request == null)
        | select(any(.labels[]?; .name | test($hold)) | not)
        | "#\(.number)  \(.title)" + (if trusted then "" else
            "  (opened by \(.user.login // "unknown"), not a trusted author: accept needs the owner'"'"'s answer first)" end)') || return 1
  if [ -n "$rows" ]; then printf '%s\n' "$rows"; else echo "no issues waiting for intake"; fi
}

# ---- epics. An epic is an issue with GitHub sub-issues, its parts. A part can have parts of its own, and can be
# in another repository of the same owner. GitHub's normal issue list says how many parts an issue has and which
# issue it is a part of, so following an epic costs nothing more, except for a parent that is not in that list.

# In a jq filter: one listed issue -> its number, the key of the one it is a part of, and its parts.
EPIC_FIELDS='{number,
  up: ((.parent_issue_url // "" | capture("repos/(?<r>[^/]+/[^/]+)/issues/(?<n>[0-9]+)$") | (.r | ascii_downcase) + "#" + .n) // null),
  total: (.sub_issues_summary.total // 0), left: ((.sub_issues_summary.total // 0) - (.sub_issues_summary.completed // 0))}'

# epic_key <N | #N | owner/repo#N> -> owner/repo#N in lower case
epic_key() {
  local r="$REPO" k="$1"
  case "$k" in */*"#"*) r="${k%%#*}"; k="${k#*#}";; "#"*) k="${k#?}";; esac
  [[ "$k" =~ ^[1-9][0-9]*$ && "$r" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] \
    || { echo "--epic needs an issue number, or owner/repo#number for one in another repository" >&2; return 1; }
  printf '%s#%s\n' "$r" "$k" | tr '[:upper:]' '[:lower:]'
}

# In a jq program, with $m a map from an issue's key to the key above it: every key above $k, nearest first.
# GitHub allows 8 levels.
EPIC_ABOVE='def above($m; $k): [limit(9; $k | recurse($m[.] // empty))][1:];'

# epic_above <N> <items> -> the numbers of the issues in this repository that N is a part of
epic_above() {
  jq -rs --arg r "$(printf '%s' "$REPO" | tr '[:upper:]' '[:lower:]')" --arg n "$1" "$EPIC_ABOVE"'
    (map({key: "\($r)#\(.number)", value: .up}) | from_entries) as $m
    | above($m; "\($r)#\($n)")[] | select(startswith($r + "#")) | split("#")[1]' <<< "$2"
}

# epic_parts <key> <items> -> the same items, where only a part of that epic is still a candidate (.wave).
# Says on stderr how far the epic is.
epic_parts() {
  local key="$1" items="$2" said r map missing k got i=0
  said=$(gh_retry api --method GET "repos/${key%#*}/issues/${key#*#}" -q 'if .pull_request then "pr" else
      [.state, (.sub_issues_summary.total // 0), (.sub_issues_summary.completed // 0)] | join(" ") end') \
    || { echo "could not read the epic $key" >&2; return 1; }
  case "$said" in
    pr) echo "next --epic: $key is a pull request, not an issue" >&2; return 1;;
    *" 0 "*) echo "next --epic: $key has no parts. Add one with: scripts/agent part ${key#*#} <N>" >&2; return 1;;
  esac
  # shellcheck disable=SC2086
  set -- $said
  echo "Epic $key: $3 of $2 direct parts are closed" >&2
  r=$(printf '%s' "$REPO" | tr '[:upper:]' '[:lower:]')
  map=$(jq -cs --arg r "$r" 'map({key: "\($r)#\(.number)", value: .up}) | from_entries' <<< "$items") || return 1
  # A parent between a part and the epic can be closed, or in another repository, so not in the list.
  while [ "$i" -lt 40 ]; do
    missing=$(jq -r --arg e "$key" '. as $m | [.[] | select(. != null and . != $e) | select(. as $k | $m | has($k) | not)] | first // ""' <<< "$map") || return 1
    [ -n "$missing" ] || break
    got=$(gh_retry api --method GET "repos/${missing%#*}/issues/${missing#*#}" -q "$EPIC_FIELDS | .up // \"\"") \
      || { echo "could not read $missing, which holds parts of an epic" >&2; return 1; }
    map=$(jq -c --arg k "$missing" --arg v "$got" '.[$k] = (if $v == "" then null else $v end)' <<< "$map") || return 1
    i=$((i+1))
  done
  [ "$i" -lt 40 ] || echo "Too many parents outside this repository's open issues, so some parts of $key may not be listed" >&2
  jq -c --argjson m "$map" --arg e "$key" --arg r "$r" "$EPIC_ABOVE"'
    if .wave and (above($m; "\($r)#\(.number)") | index($e) | not) then del(.wave) else . end' <<< "$items"
}

# part_of <epic> <N> -> make issue N a part of the epic, both in this repository
part_of() {
  local id
  [[ "${1:-}" =~ ^[1-9][0-9]*$ && "${2:-}" =~ ^[1-9][0-9]*$ && "$1" != "$2" ]] \
    || { echo "usage: scripts/agent part <epic number> <issue number>" >&2; return 2; }
  id=$(rest_get "issues/$2" -q 'if .pull_request then "pr" else .id end') || return 1
  [[ "$id" =~ ^[0-9]+$ ]] || { echo "REFUSED: #$2 is a pull request, not an issue" >&2; return 1; }
  mutate api --method POST "repos/$REPO/issues/$1/sub_issues" -F "sub_issue_id=$id" || return 1
  echo "OK: #$2 is a part of #$1"
}

# split_parts <text> -> one JSON object per "## Part: <title>" section, in order
split_parts() {
  local parts
  parts=$(printf '%s\n' "$1" | jq -Rsc '
    def trim: gsub("^\\s+|\\s+$"; "");
    ("\n" + gsub("\r"; "")) | split("\n## Part:")[1:][] | {title: (split("\n")[0] | trim), body: (split("\n")[1:] | join("\n") | trim)}') || return 1
  if [ -z "$parts" ] || [ "$(jq -s 'length >= 2 and length <= 10 and all(.[]; .title != "" and .body != "" and (.title | length) <= 200) and (map(.title) | unique | length) == length' <<< "$parts")" != true ]; then
    echo 'REFUSED: split needs 2 to 10 sections, each "## Part: <title>" with text under it, and no title twice; nothing posted' >&2; return 1
  fi
  printf '%s\n' "$parts"
}

# intake_split <N> <text> <milestone number or empty>
intake_split() {
  local n="$1" parts have part title body said i k=0 num made=() list="" stone=()
  parts=$(split_parts "$2") || return 1
  [ -z "$3" ] || stone=(-F "milestone=$3")
  # An earlier try may have stopped part way.
  have=$(rest_get "issues/$n/sub_issues?per_page=100") || return 1
  while IFS= read -r part; do
    k=$((k+1)); title=$(jq -r .title <<< "$part"); body=$(jq -r .body <<< "$part")
    num=$(jq -r --arg t "$title" '[.[] | select(.title == $t) | .number] | first // ""' <<< "$have") || return 1
    if [ -z "$num" ]; then
      i=0
      while [ "$i" -lt "${#made[@]}" ]; do
        said="{part $((i+1))}" num="#${made[$i]}"; body="${body//"$said"/$num}"; i=$((i+1))
      done
      if [ "${DRY_RUN:-}" = 1 ]; then echo "+ gh api POST repos/$REPO/issues title=$title, a part of #$n"; num=0
      else
        num=$(gh_retry api --method POST "repos/$REPO/issues" -f "title=$title" -f "body=$(sign "$body

Part of #$n.")" -f "labels[]=needs-spec" ${stone[@]+"${stone[@]}"} -q .number) || { echo "FAILED at \"$title\". Run the same split again: it carries on from there." >&2; return 1; }
        part_of "$n" "$num" >/dev/null || {
          echo "FAILED: #$num was filed but is not a part of #$n yet. Run: scripts/agent part $n $num   and then the same split again." >&2; return 1; }
      fi
    fi
    made+=("$num"); list="$list- $title (#$num)"$'\n'
  done <<< "$parts"
  rest_comment "$n" "$(sign "**Split into parts.** This was too big for one pull request, so its parts are the work now:

$list
Close this one when they are all done.")" || return 1
  mutate api --method DELETE "repos/$REPO/issues/$n/labels/needs-spec" || return 1
  echo "OK: #$n split into $k parts. Each waits for its own spec."
}

# intake_decide <N> accept|needs-info|reject <text|@file|-> [options] -> records intake's outcome.
# Everything that can be refused is checked before anything is posted.
intake_decide() {
  local n="${1:-}" verdict="${2:-}" arg="${3:-}" risk="" size="" area="" text issue labels s
  local surfaces=() missing=() add=()
  [[ "$n" =~ ^[0-9]+$ ]] || { echo "$INTAKE_USAGE" >&2; return 2; }
  case "$verdict" in accept|needs-info|reject|split) ;; *) echo "$INTAKE_USAGE" >&2; return 2;; esac
  [ -n "$arg" ] || { echo "$INTAKE_USAGE" >&2; return 2; }
  shift 3
  while [ $# -gt 0 ]; do
    case "$1" in
      --risk|--surface|--size|--area) [ $# -ge 2 ] && [ -n "$2" ] || { echo "$1 needs a value" >&2; return 2; };;
      *) echo "unknown option $1" >&2; echo "$INTAKE_USAGE" >&2; return 2;;
    esac
    case "$1" in
      --risk) case "$2" in low|medium|high) risk="$2";; *) echo "--risk must be low, medium or high" >&2; return 2;; esac;;
      --surface) case "$2" in ui|security) surfaces+=("$2");; *) echo "--surface must be ui or security" >&2; return 2;; esac;;
      --size) case "$2" in S|M|L) size="$2";; *) echo "--size must be one of: S M L" >&2; return 2;; esac;;
      --area)
        case "$2" in *[!a-z0-9-]*) echo "--area must be one word: lower-case letters, digits and -" >&2; return 2;; esac
        if [ -n "$AREAS" ]; then
          case " $AREAS " in *" $2 "*) ;; *) echo "--area must be one of: $AREAS" >&2; return 2;; esac
        fi
        area="$2";;
    esac
    shift 2
  done
  if [ "$verdict" != accept ] && { [ -n "$risk$size$area" ] || [ ${#surfaces[@]} -gt 0 ]; }; then
    echo "REFUSED: only accept takes --risk, --surface, --size or --area" >&2; return 2
  fi
  if [ "$verdict" = accept ] && [ -z "$risk" ]; then
    echo "REFUSED: intake $n accept needs --risk low|medium|high; nothing posted" >&2; return 2
  fi
  text=$(read_body "$arg") || return 1
  if [ "$verdict" = accept ]; then
    # The marker is added here; drop it if the agent wrote it too, so it never appears twice.
    text=$(printf '%s\n' "$text" | sed '/./,$!d' | sed '1{/^\*\*Spec\*\*[[:space:]]*$/d;}' | sed '/./,$!d')
    for s in "${INTAKE_SECTIONS[@]}"; do
      printf '%s\n' "$text" | grep -iEx "#{2,3} +$s *:?" >/dev/null || missing+=("## $s")
    done
    if [ ${#missing[@]} -gt 0 ]; then
      echo "REFUSED: the spec has no section:$(printf ' "%s"' "${missing[@]}"); nothing posted" >&2; return 1
    fi
  fi
  if [ "$verdict" = split ]; then split_parts "$text" >/dev/null || return 1; fi
  # Read the issue now, not earlier: another machine's intake may have dealt with it since.
  issue=$(rest_get "issues/$n") || return 1
  [ "$(jq -r '.pull_request != null' <<< "$issue")" = false ] || { echo "REFUSED: #$n is a pull request, not an issue" >&2; return 1; }
  labels=$(jq -r '.labels[].name' <<< "$issue")
  printf '%s\n' "$labels" | grep -x needs-spec >/dev/null \
    || { echo "REFUSED: #$n is not labelled needs-spec; intake takes only issues waiting for a spec. Nothing posted." >&2; return 1; }
  printf '%s\n' "$labels" | grep -x claimed >/dev/null \
    && { echo "REFUSED: #$n is claimed; intake leaves claimed issues alone. Nothing posted." >&2; return 1; }
  printf '%s\n' "$labels" | grep -x agent-ready >/dev/null \
    && { echo "REFUSED: #$n is already agent-ready, so it belongs to the coders; intake leaves it alone. Nothing posted." >&2; return 1; }
  s=$(printf '%s\n' "$labels" | grep -Ex "$CLAIM_HOLD" | tr '\n' ' ' || true)
  [ -z "$s" ] || { echo "REFUSED: #$n is labelled ${s% }, so it is waiting for a person or another issue. Nothing posted." >&2; return 1; }
  # A stranger's request becomes work only once the owner has said yes on the issue.
  if { [ "$verdict" = accept ] || [ "$verdict" = split ]; } \
     && [ "$(jq -r --arg trusted "$TRUSTED_ASSOCIATIONS" "$(trust_jq_def)"' trusted' <<< "$issue")" != true ]; then
    s=$(trusted_comments "$n" | jq -r '[.[] | select((.body // "") | startswith("**Owner decided:**"))] | length') || return 1
    [ "$s" -gt 0 ] || {
      echo "REFUSED: #$n was opened by $(jq -r '.user.login // "someone"' <<< "$issue"), not a trusted author. Ask the owner whether to take it on (intake $n needs-info ...); accept after they answer. Nothing posted." >&2
      return 1; }
  fi
  case "$verdict" in
    split) intake_split "$n" "$text" "$(jq -r '.milestone.number // ""' <<< "$issue")";;
    accept)
      rest_comment "$n" "$(sign "**Spec**

$text")" || return 1
      add=(agent-ready)
      printf '%s\n' "$labels" | grep '^wave:' >/dev/null || add+=(wave:1)
      add+=("risk:$risk")
      [ ${#surfaces[@]} -eq 0 ] || for s in "${surfaces[@]}"; do add+=("surface:$s"); done
      [ -z "$size" ] || add+=("size:$size")
      [ -z "$area" ] || add+=("area:$area")
      intake_add_labels "$n" "${add[@]}" || {
        echo "FAILED: the spec is posted on #$n but its labels were not added; it stays needs-spec, so intake takes it again." >&2
        return 1; }
      # agent-ready is on now, so the issue is the coders' even if this removal fails.
      mutate api --method DELETE "repos/$REPO/issues/$n/labels/needs-spec" \
        || echo "NOTE: could not remove needs-spec from #$n. It is agent-ready, which wins, so only the coders will take it." >&2
      echo "OK: #$n accepted and labelled ${add[*]}. It is ready for a coder.";;
    needs-info)
      rest_comment "$n" "$(sign "**Intake: questions for the owner.**

$text

Answer with \`scripts/agent answer $n \"...\"\` or \`/for-me\`. The issue then comes back to intake with your answer.")" || return 1
      rest_add_label "$n" needs-owner
      echo "OK: #$n asks the owner; it stays needs-spec and comes back to intake once answered.";;
    reject)
      rest_comment "$n" "$(sign "**Intake: recommend closing.**

$text

Agents never close issues. Close it yourself if you agree, or answer with \`scripts/agent answer $n \"...\"\` to send it back to intake.")" || return 1
      rest_add_label "$n" needs-owner
      echo "OK: #$n recommended for closing; the owner decides.";;
  esac
}

# intake_add_labels <N> <label>... -> adds every label in one call. A label the repository does
# not have yet is created by GitHub.
intake_add_labels() {
  local n="$1" l args=(); shift
  for l in "$@"; do args+=(-f "labels[]=$l"); done
  mutate api --method POST "repos/$REPO/issues/$n/labels" "${args[@]}"
}
