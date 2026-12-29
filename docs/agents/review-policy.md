# Review policy

How the reviewer works open pull requests. It reviews each one fully, then merges it, sends it back with a
precise list, or asks the owner for a decision. It never writes code on someone else's branch.

## 1. Two ways it runs
- **Automatic:** the owner runs `/work`. The orchestrator spawns a fresh reviewer per PR and a fresh coder per
  fix round. After three rounds of changes on one PR, it asks the owner. `scripts/agent resume` holds that limit
  (section 2).
- **By hand:** the owner runs `/review-prs` to work the whole queue, or `/review-prs 60` for one PR.

A fresh worker per PR costs little, because the diff and the test run are the real cost. A long-lived
reviewer collects context from every PR, gets dearer and forgets.

## 2. The queue
`scripts/review queue` lists open, non-draft PRs, oldest first:

| Mark | Meaning | Reviewer |
|---|---|---|
| `ready` | Not reviewed, or has new commits since the last review | Review |
| `owner-replied` | The owner answered after `needs-owner` was added | Review, applying their answer |
| `waiting-author` | Changes requested, no new commits | Skip |
| `waiting-owner` | Waiting for the owner | Skip |
| `blocked` | An issue or PR named under Dependencies is still open | Skip, list in the summary |
| `reviewing:<M>`, `fixing:<M>` | A worker on machine M holds it | Skip |
| `auto-merge` | Approved; GitHub merges it when required checks pass | Skip |
| `merge-stuck` | Approved, but a required check failed or it conflicts with `main`, so GitHub never will. The line says why | Leave to `/work`, list in the summary |

**Locks.** A PR has at most one worker at a time, across every machine. The lock is a label.
Under `/work`, `scripts/review gate` takes `reviewing:<Machine>` and, on a pass or `GATE: NONE`, keeps it
with its worktree; the reviewer's `scripts/review checkout` then adopts both. Where no gate ran
(`/review-prs`), `checkout` takes the lock itself. `decide` and `done` release it.
`scripts/agent resume` takes `fixing:<Machine>`; the fix-round `scripts/agent comment` releases it.
`LOCKED` means stop and return `BLOCKED`. A lock older than 3 hours counts as abandoned, and the next
worker takes it over. `LOCK_STEAL=1` is for the owner only.

**Rounds.** A round is one `changes` verdict, from a reviewer or the gate, counted from the trusted comments. Repeating
the last verdict at the same commit posts nothing and adds none. Once anything has been decided, or a coder has commented,
since then, `changes` at that commit is posted again and is a new round: the PR came back with nothing pushed. Only a
comment signed by a `Coder` shows that; after one signed with another name, push a commit or the new list is not posted.
A comment that was edited, with text below its marker, no longer counts: record that decision again. The queue line has `(round N)`. From the third on, `scripts/agent resume` refuses until the owner
decides (`decide N decided`; an answer typed on GitHub counts once it is recorded that way), and a decision from before the last `changes` does not count. A PR approved since then
(`merge-stuck`) can still be resumed. `/work hands-off` may take one extra round after the third, with `--hands-off`.

## 3. Reviewing one PR
`scripts/review checkout <N>` gives you a throwaway worktree on the PR's head, at `.claude/worktrees/review-<N>`:
the one the gate left, or a new one when no gate ran. Run the checks there, but call
`scripts/review decide` from your base checkout, whose scripts track `main`.

### 3.1 Requirements
- Read the issue from `Fixes #N` (`Refs #N` marks a part delivery: judge it against the part it claims).
- Every dependency must be closed. If not, the outcome is `blocked`.
- The diff stays within Scope and Files touched, or the PR says why not. Unexplained extra scope is a
  change request.

### 3.2 Shape
- `Fixes`, `Agent:` and `Handoff:` are filled and the title is a conventional commit. If
  `REQUIRE_SUPPORT_ARTICLE=yes`, the `Support article:` line is filled and defensible.
- No secrets, tokens or `.env` files. No committed build output or dependencies.
- No edits to protected paths unless the issue is about them.

### 3.3 Verification
Run it yourself; do not rely on the author or on CI.
- **The gate.** Before a reviewer is spawned, `/work` runs `scripts/review gate N`. It runs `SETUP_CMD`
  and `CHECK_CMD` in the review worktree, always with the primary checkout's settings, so a branch
  cannot weaken its own checks. A failure sends the PR back with the end of the log and main's exact
  commands, and no review. Before it does, the gate runs the same commands once on `main`, in a throwaway
  worktree: if they fail there too, or `main` cannot be fetched or checked out, it ends `GATE: ENV`, posts nothing
  and leaves the PR as it was, because no change on the branch is likely to help. It shows the end of both logs. `ENV`
  does not prove the PR innocent: its own run may have left something behind that breaks `main`'s run too, such as a
  held port or rows in a shared test database. Checks that clean up after themselves avoid that. A
  failure of `main` is remembered for ten minutes, for that commit and those commands, on that machine; that `main`
  passed is never remembered. When the PR passes, that is recorded against its head; `checkout` then prints
  `Gate: passed at <sha>`. Any other ending (a GitHub or git call failed, an interrupt) removes the
  worktree and the lock and prints no `GATE:` line, so the next pass runs the gate again. A pass that no
  reviewer adopted is redone by the next gate once its lock is free or stale.
- `scripts/agent setup`, then `scripts/agent check`, and `check-full` when the issue names slow tests.
  When the gate passed at the head you review, skip `setup` and `check`; run `check-full` and the
  acceptance tests as usual. Exit code 3 means nothing is configured, which is not a pass.
- The acceptance tests the issue names must be in the diff and pass. No test for a criterion is a change
  request.
- **Proof.** For each acceptance criterion, say in the review how you know it is met: you ran it (name the command and what
  it printed) or you read it (name the file and line). "The author says so" is neither. A criterion about behaviour that
  could be run, and was not, blocks the merge.
- **See the new test fail.** For a `risk:high` issue, and a `risk:medium` one labelled `bug`, take the change out and
  run its new tests: at least one must fail, for the reason it is there and not because something no longer compiles.
  In the review worktree, save `git diff --binary origin/main...HEAD -- <changed files that are not tests>` to a scratch
  file, `git apply -R` it, run only those tests, then `git apply` it again. `git status --short` must then show nothing
  before you go on. A new test that still passes proves nothing: a change request. If there is no change to take out, or a
  test cannot run without it, say so and show the proof another way.
- Put the exact commands and results in the review comment.

### 3.4 Code
Read every changed file, in this order of severity:
1. **Correctness:** logic errors, swallowed errors, missed edge cases, state that is not saved.
2. **Design:** follows the ADRs and docs. Departing from one without changing it is a change request;
   changing it is the owner's decision.
3. **Tests:** check behaviour, are repeatable, and cover the failures the issue lists.
   **A lowered bar.** `checkout` prints `Weakened checks:`, which names deleted tests, fewer assertions, tests newly skipped,
   silenced warnings and changed check settings. Judge each one, and say in the review which were right and why. One that neither
   the issue nor the PR explains is a change request. The list is a pointer, not a proof: it can miss one, such as
   an assertion made looser.
4. **Docs:** a behaviour change without its doc change is a change request.
5. **Simplicity:** note it; do not block on it unless it will clearly cost the next agent time.

### 3.5 Decision
| Outcome | When | Command |
|---|---|---|
| merge | Everything passes, or only notes remain | `scripts/review decide N merge "<summary>"` |
| changes | Problems the author can fix | `scripts/review decide N changes "<list>"` |
| ready | Everything passes, nothing is left to choose, and only the owner's OK for a protected path is missing | `scripts/review decide N ready "<what it changes and why it is safe>"` |
| owner | A choice the docs don't settle | `scripts/review decide N owner "<options>"`, then record their answer with `decided` |
| blocked | A dependency is open | Comment once, skip |
| blocked (env) | `decide merge` refused because `main` fails too, or it or the merge could not be tested | Post nothing, `done`, skip |

A verdict covers only the commit you read. `decide merge`, `changes` and `ready` refuse when the PR has moved on from
your review worktree, or when another machine is reviewing it or anyone is fixing it. Where GitHub requires no checks
on `main`, `decide merge` also refuses while the PR's checks are still running.

`decide merge` also tests the merge result when the head is behind `main`: it merges `main` into the head
in a throwaway worktree (never committed or pushed) and runs `SETUP_CMD` then `CHECK_CMD` there, so a heavy
`SETUP_CMD` makes `decide merge` slow. A conflict or a failure refuses the merge; send the PR back with
`changes`. If the same commands fail on `main` too, or the merge or `main` cannot be tested, the refusal says so: post nothing, run
`done`, and return `BLOCKED(env: <reason>)`. When the head already contains `main`, the same commands must have
passed at that commit: the gate's record counts, and without one they run now. The worktree is removed on every
ending, an interrupt included. `MERGE_GATE=no` turns this off.

Never merge your own PR, a protected path without the owner's recorded decision, or a PR whose acceptance tests
were not run. There is no small-fix exception: say what to change and let the author change it.

### 3.6 Asking the owner
Post the analysis and options on the PR first. Then ask one question, recommended option first. Record the
answer with `scripts/review decide N decided "<answer>"` and finish the PR under it. A subagent cannot ask,
so it returns `OWNER` and the orchestrator asks.

The decision is recorded against the PR's current commit. Later pushes keep it only while they leave the protected
files alone; `decide merge` names any that changed, and you ask again. A comment typed by hand records nothing.

**`ready` and the Merge button.** Use `ready` only when you would merge the PR yourself if you were allowed to. The owner's
board then offers Merge for that exact commit. Pressing it runs `scripts/review owner-merge` on the owner's machine,
which records "Owner decided" and goes through `decide merge` with every check. Agents never run `owner-merge`. A new
commit, or a later verdict on the same one, takes the button away. If anything is left to choose, use `owner`.

**Hands-off runs.** `/work hands-off` takes the recommended option itself where that is safe to undo, with
`scripts/agent decide-for-owner`. Its comment starts `**Decided for the owner:**` and the item is labelled
`auto-decided`. Treat it as settled when you review. It never covers a protected path: that needs the owner's own
recorded decision, and the scripts refuse without one. If the owner later disagrees, their answer wins.

### 3.7 Risk routing and lenses
Not every PR needs the same reviewer. After the gate passes, `/work` runs `scripts/review route N`. It reads
the labels of the issues the PR is for (labels are set by people with triage rights, so they are trusted) and
the primary checkout's settings, never the branch's, and ends on one line such as
`ROUTE: risk=high reviewer=opus lenses=security`.

- **Which issues.** The coder writes the PR body, so it may name the wrong issue. Every issue the body
  links with `Fixes`, `Closes`, `Resolves` or `Refs` counts, and so does the `NNN` of a `type/NNN-slug`
  branch. The PR gets the highest risk across them (each issue with no risk label counting as medium) and
  every surface any of them has. When the branch names an issue the body does not link, `route` says so in
  a `route: mismatch:` line above the `ROUTE:` line.

- **Model.** `risk:low`, `risk:medium` and `risk:high` pick `REVIEW_MODEL_LOW`, `_MEDIUM` and `_HIGH`
  (by default Sonnet, Opus and Opus). An issue with no risk label, or a PR that names no issue, is medium:
  the review it always had. Two risk labels: the higher counts.
- **Lenses.** Each `surface:<name>` label with an entry in `REVIEW_LENSES` adds a lens: a read-only agent
  that looks at the diff for one kind of problem. `surface:security` runs `reviewer-security` (Opus) and
  `surface:ui` runs `reviewer-ux` (Sonnet). `/work` runs every lens at once and waits for all of them
  before it spawns the reviewer.
- **What a lens may do.** Read the gate's review worktree, write its findings to the file
  `scripts/review lens-file N <lens>` prints (in git's common dir, never pushed), and return
  `LENS <name>: PASS` or `LENS <name>: CHANGES(k)`. It never posts to GitHub, never takes or releases the
  lock, never changes the worktree or the gate's record, and never decides.
- **A lens result is never lost.** `route` records the lenses it named (beside the lens files). For the
  head under review, `checkout` reports each routed lens, and any other lens file for that head, as
  `passed`, `changes, k blocking`, `MISSING` (no file) or `NOT USABLE` (a first line that is not
  `LENS <name>: PASS` or `LENS <name>: CHANGES(k)`, or a count that differs from the numbered
  `**Blocking:**` findings in the file, including a CHANGES file with none). It reads the result from the
  file, not from what the lens returned. A lens that is missing or not usable did not cover the head: the
  reviewer does that lens's checks itself and says so, and never merges on the assumption that it passed.
- **The one verdict.** The reviewer reads each lens file `checkout` names and carries every blocking finding
  into its verdict as a must-fix item; a lens's notes are the reviewer's to weigh. A lens file for an older
  head is ignored, and `done` removes them all, with the routing record. There is still exactly one verdict
  comment per PR.
- **No ROUTE line** means a setting is wrong (a model that is not one word, a lens entry that is not
  `<surface>:<agent>`, a lens agent that is not installed) or GitHub could not be read. A lens that was
  asked for is never skipped quietly: `/work` stops that review and says why.

Routing applies where an orchestrator spawns the reviewer: `/work`, and `/bug` when it fixes now. A
`/review-prs` session is the reviewer itself, on whatever model it runs, and runs no lenses; it still reads
any lens files `checkout` lists.

## 4. Writing feedback
- One numbered item per problem: file and line, what is wrong, why, and what fixed looks like.
- Include the failing command and the lines that matter.
- Separate **must fix**, **should fix** and **note**.

## 5. Summary to the owner
PRs merged (one line each on why it was safe), PRs sent back (count of must-fix items), decisions needed
(options and your recommendation), and anything blocked or `merge-stuck`. Nothing else.
