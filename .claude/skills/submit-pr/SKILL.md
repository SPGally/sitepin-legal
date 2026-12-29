---
name: submit-pr
description: Pre-flight and open the PR for the current branch (a coder's last step, or a human working by hand). Does not review; the /work orchestrator spawns the reviewer. Use when an issue is finished and the branch is ready.
---

1. Pre-flight: `scripts/agent check`, `scripts/agent check-full` if the issue names slow tests, and the
   issue's acceptance tests. Do not submit red. Exit code 3 means nothing is configured in
   `.agentic/config.sh`: say so in the PR, do not call it a pass.
2. Write the body to `"$(scripts/agent scratch body.md)"` (What changed, How verified, Out of scope, a
   filled `Handoff:` line), then `scripts/agent pr @"$(scripts/agent scratch body.md)"`. It fills in the
   `Agent:` and `Fixes` lines, checks the body, pushes and opens the PR. Never use `gh pr edit`.
   If `scripts/agent check-body` asks for a `Support article:` line, name the help page this PR adds or updates, or
   write `Support article: none: <reason>`. `CLAUDE.md` says which changes need a page.
3. `scripts/agent handoff "<one line>"`.
4. If you are a coder subagent, return `PR: #N`. If a human is driving, the orchestrator (`/work`) or
   the owner (`/review-prs`) reviews it. Do not merge your own PR.
