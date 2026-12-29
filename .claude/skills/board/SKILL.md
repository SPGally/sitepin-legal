---
name: board
description: Show which agent is running in which part of the pipeline, on each machine and in each project. Use when the owner says "/board", "show the board", "what are the agents doing", "who is running where", or wants to start the live board, connect a machine to it, or let the board start work in this project. Args: none (show it), `start` (run the hub on this machine), `setup <Machine>` (connect this machine), `allow` / `disallow` (let the hosted board start `/work` in this project on this machine), `status`.
---

The tool is `scripts/agentboard.py`. Run it with `python3` from the primary checkout, never from a
worktree and never with `uv run`: the hooks remember both paths.

## `/board`: show it
1. `python3 scripts/agentboard.py status`.
2. If the hub answers, open its address (`open <url>` on macOS) and say in one or two lines how many
   agents are running.
3. If it does not, write a snapshot and open that:
   `python3 scripts/agentboard.py snapshot "$(scripts/agent scratch board.html)"`. Say plainly that a
   snapshot comes from GitHub labels and cannot show running agents.

The page has a lane per project, or per work session. Projects and machines switch on and off at the
top, a project's percentage opens its milestones, and "Open session" opens the session doing the work.

Each card shows its agents' cost and time, and each lane its total. For the same figures in the
terminal: `python3 scripts/agentboard.py costs` (this machine) or `costs --hub` (every machine). Say
that they are API-equivalent prices, not what the subscription bills.

Lead with anything in the "Stuck merge" or "Waiting for you" lanes. Do not fix, claim, release or
relabel anything from here; `/work` does that.

## `/board start`: run the hub here
One machine that stays on runs it; `gh` must be logged in there. If `status` says a hub is already
answering, stop and give its address. Otherwise:

`nohup python3 scripts/agentboard.py serve --host 0.0.0.0 > ~/.agentboard.log 2>&1 &`

Leave out `--host` if only this machine will use it. Then run `status`, connect this machine with
`setup`, and tell the owner:
- the address, `http://<this machine's LAN or Tailscale address>:8787`, with any user name and the
  hub token as the password
- to run `python3 scripts/agentboard.py token` in their own terminal to see the token
- that the connection is not encrypted, so it belongs on the home network or a VPN
- that the hub stops when the machine restarts

## `/board setup <Machine>`: connect this machine
`<Machine>` is the machine word in `AGENT_NAME` (`MacBook`, `MacMini`, `OfficePC`), or the board
shows one machine twice.
- On the hub: `python3 scripts/agentboard.py setup --machine <Machine>`.
- For a hosted board (`--hub https://.../hub`) it makes this machine's own token and prints a link. Give the owner the
  link and the code beside it. They open it, compare the code, and choose Connect. Never open it for them.
- For a hub on another machine it asks for the token, so the owner runs it in their own terminal. Give them the command:
  `python3 scripts/agentboard.py setup --machine <Machine> --hub http://<hub address>:8787`.

It adds its hooks to `~/.claude/settings.json`, keeps the ones already there, and saves the old file
beside it. It also turns on Remote Control for every Claude Code session on that machine, which is what
makes "Open session" work; add `--no-remote-control` to leave that alone, and a machine where it was already set to
off stays off. One setup covers every project on that machine that has the framework. Open Claude Code sessions need a restart.

## `/board allow` and `/board disallow`: starting work from the hosted board
`allow` lets the hosted board start `/work` in this project, on this machine, with nobody at the keyboard. Only the
owner may switch it on or off: the script refuses inside an agent session. Never work around that.

1. Run `python3 scripts/agentboard.py runner status`. It lists the projects allowed on this machine. If this one is
   already as asked, say so and stop.
2. Find the primary checkout: the folder above `git rev-parse --path-format=absolute --git-common-dir`.
3. Say in one line what will change: "The board will be able to start agents in <project> on this machine with nobody at
   the keyboard", or that it no longer can. Then give the owner this one command to run in their own terminal, with the
   real path in quotes, in a `bash` block (`remove` for `disallow`):
   `python3 "<checkout>/scripts/agentboard.py" runner add "<checkout>"`
4. When they say it has run, run `runner status` again and confirm. "Start work" shows under the project within a minute.

If `runner status` says "and in each project of ... you open", the owner ran `runner auto`: those accounts' projects are
allowed by themselves unless taken off. To have that here, they run `runner auto THEIR-ACCOUNT` in their own terminal.

Other allowed projects stay as they are. `runner off` stops it for every project on this machine.

To let the board's Merge button work on this machine, the owner runs `runner merge` in their own terminal, and
`runner no-merge` to end it. It covers every allowed project. Never run either for them.

## Limits
- "Open session" opens the `/work` session. Its coders and reviewers run inside it, not as sessions of
  their own. It works while that session is running with Remote Control on, and for cloud sessions.
- Cloud sessions cannot reach a hub on the home network, so they appear from GitHub only.
- The token is a secret. Never print, ask for or paste it in a session, and never read
  `~/.agentboard.json`.
- The hub reads GitHub every 5 minutes for all projects, on one machine. That is the only polling
  allowed; never add a second hub or shorten the interval, because the token's rate limit is shared.
- Projects on the board: `serve --repos owner/a,owner/b` sets the list and remembers it on that machine.
  With no list, it shows this repository only.
