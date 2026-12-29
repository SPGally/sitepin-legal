#!/usr/bin/env python3
"""agentboard: which agent is in which pipeline stage, per project and per machine.

Standard library only. Reading GitHub needs the GitHub CLI (`gh`), logged in. Run it with
`python3`, not `uv run`: the hooks remember the interpreter, and a worktree's venv goes away.

  agentboard.py snapshot board.html      one page from GitHub state, no hub needed
  agentboard.py serve [--host ADDR]      the live hub, on one machine that stays on
  agentboard.py setup --machine MacBook [--hub http://ADDR:8787]
                                         on every machine that runs agents, the hub included
  agentboard.py status                   is this machine set up, and is the hub answering
  agentboard.py token                    show the hub token (refuses inside an agent session)
  agentboard.py runner on FOLDER...      let the hosted board start /work here, in these projects
  agentboard.py runner add | remove      the same for one project: the one you are in, or FOLDER
  agentboard.py runner auto OWNER...     allow this GitHub account's projects as you open them
  agentboard.py runner manual            stop that, and keep the list as it is
  agentboard.py runner off | status      stop it everywhere, or see what is allowed
  agentboard.py costs [--hub]            cost and time per issue and PR, from subagent transcripts

Two sources feed the board:
  live    Claude Code hooks report agents starting, working and stopping. Only parsed facts leave
          the machine (agent name, role, issue or PR number, one-line result, the session's ID
          and its claude.ai ID, and a finished agent's token counts per model), never prompts.
  github  the labels scripts/agent and scripts/review write (claimed, reviewing:<M>, fixing:<M>,
          needs-owner, changes-requested), the `Agent:` and `Session:` lines, milestones and issue
          counts. Read-only.
"""

import argparse
import base64
import getpass
import hashlib
import hmac
import json
import math
import os
import re
import secrets
import shutil
import signal
import socket
import sqlite3
import subprocess
import sys
import tempfile
import threading
import time
import urllib.error
import urllib.request
from datetime import datetime
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

PAGE_FILE = Path(__file__).with_name("agentboard.html")
DEFAULT_HUB = "http://127.0.0.1:8787"
CONFIG = Path.home() / ".agentboard.json"
QUIET_AFTER = 15 * 60  # no sign of life for this long: shown as quiet
FORGET_AFTER = 12 * 3600  # drop agents never heard from again (crash, laptop closed)
KEEP_DONE = 30 * 60  # finished agents stay listed this long
STALE_CLAIM = 3 * 86400  # claimed, no PR, no comment: as CLAIM_STALE_DAYS in lib/claims.sh
WAITING = ("needs-owner", "needs-paul")  # the second is what older copies of the framework use
YOURS = ("owner-only", "paul-only")  # decided, and the rest is the owner's to do
HELD = {"blocked": "blocked", "owner-only": "kept for you", "paul-only": "kept for you"}
BEAT_EVERY = 60
MERGED_FOR = 86400  # merged PRs stay on the board this long
STAGES = [
    "investigating",
    "coding",
    "ready",
    "reviewing",
    "fixing",
    "owner",
    "yours",
    "merging",
    "stuck",
    "merged",
    "other",
]
ROLE_STAGE = {"coder": "coding", "reviewer": "reviewing", "investigator": "investigating"}
SESSION_EVENTS = ("SessionStart", "SessionEnd", "UserPromptSubmit", "Stop", "Notification")
SESSION_DIR = Path(os.environ.get("AGENTIC_SESSION_DIR") or Path.home() / ".agentic" / "sessions")
# The line scripts/lib/session.sh writes: "Session: [W-MacBook-1223-7f3a](https://claude.ai/...)"
SESSION_LINE = re.compile(
    r"^Session: *\[?(W-[\w-]{1,60})\]?(?:\(https://claude\.ai/code/(session_\w{1,80})\))?", re.M
)
# How /work and /review-prs end when their session can be archived.
FINISHED = "Finished. You can archive this session."
RESULT = re.compile(r"^\W*((?:PR|FIXED|OWNER|BLOCKED|VERDICT|CLAIMS): ?.*)$", re.M)


# ---------------------------------------------------------------- hook client
def parse_prompt(prompt, role):
    """Stage, target and agent name from the spawn prompts /work and /bug already use."""
    out = {"stage": ROLE_STAGE.get(role, "other"), "kind": None, "ref": None, "round": None}
    m = re.search(r'AGENT_NAME="([^"\n]{1,80})"', prompt)
    out["name"] = m[1] if m else None
    if m := re.search(r"fix PR #(\d+)(?:, round (\d+))?", prompt, re.I):
        out.update(stage="fixing", kind="pr", ref=int(m[1]), round=m[2] and int(m[2]))
    elif m := re.search(r"review of PR #(\d+)(?:, round (\d+))?", prompt, re.I):
        out.update(stage="reviewing", kind="pr", ref=int(m[1]), round=m[2] and int(m[2]))
    elif m := re.search(r"implement issue #(\d+)", prompt, re.I):
        out.update(stage="coding", kind="issue", ref=int(m[1]))
    elif m := re.search(r"\b(PR|issue) #(\d+)", prompt, re.I):
        out.update(kind=m[1].lower(), ref=int(m[2]))
    return out


def project_of(cwd):
    try:
        url = subprocess.run(
            ["git", "-C", cwd, "config", "--get", "remote.origin.url"],
            capture_output=True,
            text=True,
            timeout=3,
        ).stdout.strip()
        if m := re.search(r"([^/:]+/[^/]+?)(?:\.git)?/?$", url):
            return m[1]
    except (OSError, subprocess.SubprocessError):
        pass
    return Path(cwd).name or "unknown"


def uses_framework(cwd):
    """Is this folder in a project with the framework? Others are never reported."""
    p = Path(cwd or os.getcwd())
    if not p.is_dir():  # a worktree inside the project that is gone
        p = Path(re.sub(r"[/\\]\.claude[/\\]worktrees[/\\].*$", "", str(p)))
    try:
        main = Path(this_project(str(p)))
    except (Refused, OSError, subprocess.SubprocessError):
        return False
    old_copy = (main / "scripts/agent").is_file() and (main / ".claude/skills/work").is_dir()
    return old_copy or (main / ".agentic/install.json").is_file()


def build_event(d):
    """Reduce a hook payload to the few facts the board needs. None = nothing to send."""
    ev, sid = d.get("hook_event_name"), d.get("session_id")
    if not ev or not sid:
        return None
    e = {"ev": ev, "session": sid, "agent": d.get("agent_id")}
    tool = d.get("tool_name")
    if ev in ("PreToolUse", "PostToolUse") and tool in ("Agent", "Task"):
        ti = d.get("tool_input") or {}
        e["spawn"] = d.get("tool_use_id")
        e["role"] = ti.get("subagent_type") or "general-purpose"
        e.update(parse_prompt(ti.get("prompt") or "", e["role"]))
        r = d.get("tool_response")
        if ev == "PostToolUse" and isinstance(r, dict):
            e["agent"], e["launched"] = r.get("agentId"), r.get("status") == "async_launched"
        else:
            e["agent"] = None
    elif ev in ("PreToolUse", "PostToolUse"):
        # Heartbeat, at most one a minute per agent.
        key = re.sub(r"\W", "", f"{sid}{e['agent'] or ''}")[:120]
        stamp = Path(tempfile.gettempdir()) / f"agentboard-{key}"
        try:
            if time.time() - stamp.stat().st_mtime < BEAT_EVERY:
                return None
        except OSError:
            pass
        stamp.touch()
        e["ev"] = "beat"
    elif ev in ("SubagentStart", "SubagentStop"):
        e["role"] = d.get("agent_type") or "agent"
        if ev == "SubagentStop":
            m = RESULT.search(d.get("last_assistant_message") or "")
            e["result"] = m[1].strip()[:160] if m else None
    elif ev not in SESSION_EVENTS:
        return None
    elif ev == "Stop" and FINISHED in (d.get("last_assistant_message") or "")[-300:]:
        e["finished"] = True
    e["project"] = project_of(d.get("cwd") or os.getcwd())
    e["run"], e["remote"] = work_session(sid), remote_id()
    if ev == "SubagentStop" and e["agent"]:
        try:  # a transcript that cannot be read gives no cost, and the stop still goes out
            e["cost"] = cost_report(sid, e["agent"], d.get("agent_transcript_path"))
        except Exception:
            e["cost"] = None
        if e["cost"]:
            e["cost"].update(project=e["project"], run=e["run"])
    return e


def cost_report(sid, agent, given=None):
    """This subagent's tokens and times from its transcript, or None if it cannot be read."""
    path = transcript_of(sid, agent) or (Path(given) if isinstance(given, str) and given else None)
    t = read_transcript(path) if path else None
    if t:
        t.pop("cwd")
    return t


def work_session(sid):
    """The ID scripts/lib/session.sh gave this Claude session, if /work or a claim started one."""
    try:
        text = (SESSION_DIR / re.sub(r"[^\w-]", "", sid)).read_text(encoding="utf-8").strip()
    except OSError:
        return None
    return text if re.fullmatch(r"W-[\w-]{1,60}", text) else None


def remote_id():
    """This session's ID on claude.ai. Set only while Remote Control is on, or in the cloud."""
    got = os.environ.get("CLAUDE_CODE_BRIDGE_SESSION_ID") or os.environ.get(
        "CLAUDE_CODE_REMOTE_SESSION_ID", ""
    )
    got = re.sub(r"^cse_", "session_", got)
    return got if re.fullmatch(r"session_\w{1,80}", got) else None


def session_in(text):
    m = SESSION_LINE.search(text or "")
    return (m[1], m[2]) if m else (None, None)


def hub_headers(cfg):
    """Cloudflare turns away urllib's own User-Agent, so a hosted board needs a name of ours."""
    return {
        "Content-Type": "application/json",
        "Authorization": "Bearer " + (cfg.get("token") or ""),
        "User-Agent": "agentboard",
    }


def cmd_hook(_):
    """Never blocks or fails a Claude session: every error is swallowed and it always exits 0."""
    try:
        cfg = json.loads(CONFIG.read_text())
        d = json.load(sys.stdin)
        try:
            allow_by_itself(cfg, d)
        except Exception:
            pass  # the event still goes out
        e = build_event(d)
        if e and uses_framework(d.get("cwd")):
            e["machine"] = cfg["machine"]
            req = urllib.request.Request(
                cfg["hub"].rstrip("/") + "/api/event",
                json.dumps(e).encode(),
                hub_headers(cfg),
            )
            urllib.request.urlopen(req, timeout=5).close()
    except Exception:
        pass


def hook_settings():
    """The hooks block for ~/.claude/settings.json. All async: they never hold a session up."""
    python, script = Path(sys.executable).as_posix(), Path(__file__).resolve().as_posix()
    run = {
        "type": "command",
        "command": f'"{python}" "{script}" hook',
        "async": True,
        "timeout": 10,
    }
    hooks = {ev: [{"hooks": [run]}] for ev in SESSION_EVENTS + ("SubagentStart", "SubagentStop")}
    hooks["PreToolUse"] = [{"matcher": "Agent|Task", "hooks": [run]}]
    hooks["PostToolUse"] = [{"matcher": "*", "hooks": [run]}]
    return hooks


def merge_hooks(settings, ours):
    """Add our hooks, dropping any we added before. Everyone else's stay as they are."""
    merged = dict(settings)
    hooks = {k: list(v) for k, v in (settings.get("hooks") or {}).items()}
    for ev, groups in hooks.items():
        kept = []
        for g in groups:
            rest = [h for h in g.get("hooks", []) if "agentboard.py" not in h.get("command", "")]
            if rest or not g.get("hooks"):
                kept.append({**g, "hooks": rest})
        hooks[ev] = kept
    for ev, groups in ours.items():
        hooks[ev] = hooks.get(ev, []) + groups
    merged["hooks"] = {k: v for k, v in hooks.items() if v}
    return merged


def is_hosted(hub):
    return str(hub).startswith("https://") and str(hub).rstrip("/").endswith("/hub")


def cmd_setup(a):
    if not re.fullmatch(r"[A-Za-z0-9_-]{1,40}", a.machine):
        sys.exit("A machine name is one word: letters, digits, - or _.")
    if (Path(__file__).resolve().parents[1] / ".git").is_file():
        sys.exit("Run setup from the primary checkout: hooks pointing into a worktree break later.")
    settings_file = Path.home() / ".claude" / "settings.json"
    try:
        settings = json.loads(settings_file.read_text(encoding="utf-8"))
    except FileNotFoundError:
        settings = {}
    except ValueError:
        sys.exit(f"{settings_file} is not valid JSON, so nothing was changed. Fix it, then rerun.")
    cfg = load_config()
    token, own = cfg.get("token"), None
    if is_hosted(a.hub):
        # A token of this machine's own. The board learns only its hash, from the link below.
        own = [a.hub.rstrip("/"), a.machine]
        if a.new_token or not token or cfg.get("own") != own:
            token = secrets.token_urlsafe(32)
    elif a.new_token or not token or cfg.get("own"):
        if not sys.stdin.isatty():
            sys.exit(
                "This needs the hub token. Run it yourself in a terminal, not through an agent."
            )
        token = getpass.getpass("Hub token (`agentboard.py token` on the hub shows it): ").strip()
    save_config({**cfg, "hub": a.hub, "machine": a.machine, "token": token, "own": own})
    remote = settings.get("remoteControlAtStartup")
    if remote is None and not a.no_remote_control:
        settings["remoteControlAtStartup"] = remote = True
    settings_file.parent.mkdir(exist_ok=True)
    if settings_file.exists():
        shutil.copy2(settings_file, settings_file.with_name("settings.json.before-agentboard"))
    text = json.dumps(merge_hooks(settings, hook_settings()), indent=2, ensure_ascii=False)
    settings_file.write_text(text + "\n", encoding="utf-8")
    print(f"{a.machine} reports to {a.hub}. Hooks added to {settings_file}.")
    if remote:
        print("Remote Control is on for every session here, so the board can open them.")
    else:
        print("Remote Control is not on for every session, so the board can open only some.")
    print("Restart any Claude Code session that is already open.")
    if own:
        mark = hashlib.sha256(token.encode()).hexdigest()
        print(
            f"\nLast step: open this link, check that it shows {mark[:8]}, and choose Connect.\n"
            f"  {own[0].removesuffix('/hub')}/#connect={a.machine}.{mark}\n"
            "The board does not listen to this machine until you do. The link is not a secret."
        )


def cmd_token(_):
    if os.environ.get("CLAUDECODE"):
        sys.exit("Not shown inside an agent session. Run this yourself in a terminal.")
    print(load_config().get("token") or "No token yet. Start the hub once with `serve`.")


def cmd_status(_):
    cfg = load_config()
    print(f"machine: {cfg.get('machine') or 'not set up'}")
    settings_file = Path.home() / ".claude" / "settings.json"
    installed = settings_file.exists() and "agentboard.py" in settings_file.read_text("utf-8")
    print(f"hooks:   {'installed' if installed else 'not installed'}")
    hub = cfg.get("hub") or DEFAULT_HUB
    try:
        req = urllib.request.Request(hub.rstrip("/") + "/api/state", headers=hub_headers(cfg))
        with urllib.request.urlopen(req, timeout=5) as r:
            got = json.load(r)
        running = got.get("running")  # the hosted board gives a machine only the count
        if running is None:
            running = len([x for x in got["agents"] if not x["ended"]])
        print(f"hub:     {hub} answering, {running} agents running")
    except urllib.error.HTTPError as x:
        print(
            f"hub:     {hub} does not know this machine. Run setup again and open its link"
            if x.code in (401, 403) and is_hosted(hub)
            else f"hub:     {hub} refused the token"
            if x.code == 401
            else f"hub:     {hub} error {x.code}"
        )
    except (OSError, ValueError):
        print(f"hub:     {hub} not answering")


def save_config(cfg):
    """In one step, so a hook that reads it at the same moment never sees half a file."""
    fd, new = tempfile.mkstemp(dir=CONFIG.parent, prefix=CONFIG.name)  # readable only by you
    with os.fdopen(fd, "w", encoding="utf-8") as f:
        json.dump(cfg, f, indent=1)
    os.replace(new, CONFIG)


def load_config():
    try:
        return json.loads(CONFIG.read_text())
    except (OSError, ValueError):
        return {}


# ---------------------------------------------------------------- cost of each issue and PR
# Claude Code keeps one transcript per subagent, at
# <root>/<project>/<session>/subagents/agent-<id>.jsonl. That layout is not a documented interface,
# so anything unexpected means "no figure", never a guess.
TRANSCRIPTS = Path(
    os.environ.get("AGENTBOARD_TRANSCRIPTS")
    or Path(os.environ.get("CLAUDE_CONFIG_DIR") or Path.home() / ".claude") / "projects"
)
PRICES_FILE = Path(os.environ.get("AGENTBOARD_PRICES") or Path.home() / ".agentboard-prices.json")
COST_DAYS = 30  # how far back the board and `costs` look
BUCKETS = ("input", "output", "cache_write", "cache_write_1h", "cache_read")
# API list prices, USD per million tokens, in the order of BUCKETS. A model missing here is counted
# in tokens and shown with no price. "<model> fast" is fast mode, "<model> long" a request over
# the model's LONG_PROMPT length, and a request kept in the US costs 1.1 times the model's price.
PRICES = {
    "claude-fable-5-2": (8, 40, 10, 16, 0.2),
    "claude-fable-5-2 fast": (16, 80, 20, 32, 0.4),
    "claude-fable-5-1": (10, 50, 12.5, 20, 0.25),
    "claude-fable-5": (10, 50, 12.5, 20, 1),
    "claude-opus-5-6": (4, 20, 5, 8, 0.2),
    "claude-opus-5-6 fast": (8, 40, 10, 16, 0.4),
    "claude-opus-5-5": (4, 20, 5, 8, 0.2),
    "claude-opus-5-5 fast": (8, 40, 10, 16, 0.4),
    "claude-opus-5": (5, 25, 6.25, 10, 0.5),
    "claude-opus-5 fast": (10, 50, 12.5, 20, 1),
    "claude-opus-4-8": (5, 25, 6.25, 10, 0.5),
    "claude-opus-4-7": (5, 25, 6.25, 10, 0.5),
    "claude-opus-4-6": (5, 25, 6.25, 10, 0.5),
    "claude-opus-4-5": (5, 25, 6.25, 10, 0.5),
    "claude-sonnet-5-6": (2, 10, 2.5, 4, 0.1),
    "claude-sonnet-5-5": (2, 10, 2.5, 4, 0.1),
    "claude-sonnet-5": (2, 10, 2.5, 4, 0.2),
    "claude-sonnet-4-6": (3, 15, 3.75, 6, 0.3),
    "claude-sonnet-4-5": (3, 15, 3.75, 6, 0.3),
    "claude-haiku-5-5": (0.1, 0.5, 0.125, 0.2, 0.01),
    "claude-haiku-5-5 long": (0.5, 2.5, 0.625, 1, 0.05),
    "claude-haiku-4-5": (1, 5, 1.25, 2, 0.1),
}
LONG_PROMPT = {"claude-haiku-5-5": 100_000}
NOTE = "API-equivalent price: what these tokens would cost on the API, not what a plan bills."


MAX_TOKENS = 10**12  # more than any real agent: a bigger count is a broken figure


def _count(x):
    if isinstance(x, bool) or not isinstance(x, int) or not 0 <= x <= MAX_TOKENS:
        raise ValueError("not a token count")
    return x


def _finite(x):
    """A real, finite number (a time or a price), else ValueError."""
    if isinstance(x, bool):
        raise ValueError("not a number")
    try:
        f = float(x)
    except OverflowError:
        raise ValueError("not a number") from None
    if not math.isfinite(f):
        raise ValueError("not a number")
    return f


def model_key(model, usage, tokens):
    """The price-table name for one request: the model, then fast, long and us where they apply."""
    base = re.sub(r"-\d{8}$", "", model.split("[")[0].strip().lower())
    key = base + (" fast" if usage.get("speed") == "fast" else "")
    if base in LONG_PROMPT and tokens[0] + sum(tokens[2:]) > LONG_PROMPT[base]:
        key += " long"
    return key + (" us" if usage.get("inference_geo") == "us" else "")


def read_transcript(path):
    """One subagent's tokens per model, its target and when it ran. None if it cannot be read."""
    try:
        role = json.loads(path.with_suffix(".meta.json").read_text("utf-8")).get("agentType")
    except (OSError, ValueError, AttributeError):
        role = None
    role = role if isinstance(role, str) and role else None
    try:
        replies, prompt, times, cwd, agent = {}, None, [], None, None
        with open(path, encoding="utf-8") as f:
            for line in f:
                try:
                    d = json.loads(line)
                except ValueError:
                    continue
                if not isinstance(d, dict):
                    continue
                if isinstance(d.get("timestamp"), str) and d.get("type") in ("user", "assistant"):
                    when = ts(d["timestamp"])  # others can carry an older time
                    if isinstance(when, float) and math.isfinite(when):
                        times.append(when)
                cwd = cwd or (d.get("cwd") if isinstance(d.get("cwd"), str) else None)
                agent = agent or d.get("agentId")
                m = d.get("message")
                if not isinstance(m, dict):
                    continue
                if d.get("type") == "user" and prompt is None and not d.get("isMeta"):
                    c = m.get("content")
                    if isinstance(c, list):
                        c = " ".join(x.get("text", "") for x in c if isinstance(x, dict))
                    prompt = c if isinstance(c, str) else None
                elif d.get("type") == "assistant" and isinstance(m.get("usage"), dict):
                    model = m.get("model")
                    if isinstance(model, str) and not model.startswith("<"):
                        replies[m.get("id") or len(replies)] = (model, m["usage"])
        tokens = {}
        for model, u in replies.values():
            made = u.get("cache_creation_input_tokens") or 0
            split = u.get("cache_creation") if isinstance(u.get("cache_creation"), dict) else {}
            hour = split.get("ephemeral_1h_input_tokens") or 0
            t = [
                _count(u.get("input_tokens") or 0),
                _count(u.get("output_tokens") or 0),
                _count(made) - _count(hour),
                hour,
                _count(u.get("cache_read_input_tokens") or 0),
            ]
            _count(t[2])
            key = model_key(model, u, t)
            got = tokens.get(key, [0] * len(BUCKETS))
            tokens[key] = [a + b for a, b in zip(got, t)]
    except (OSError, ValueError, TypeError, AttributeError, UnicodeDecodeError):
        return None
    if not tokens or not times:
        return None
    target = parse_prompt(prompt or "", role or "agent")
    return {
        "agent": str(agent or path.stem.removeprefix("agent-"))[:80],
        "session": path.parent.parent.name[:80],
        "cwd": cwd,
        "role": (role or "agent")[:40],
        "kind": target["kind"],
        "ref": target["ref"],
        "started": min(times),
        "ended": max(times),
        "tokens": tokens,
    }


_projects = {}


def project_at(cwd):
    """owner/repo for a transcript's folder, also once its worktree inside the project is gone."""
    if not cwd:
        return "unknown"
    if cwd not in _projects:
        p = Path(cwd)
        if not p.is_dir():
            p = Path(re.sub(r"[/\\]\.claude[/\\]worktrees[/\\].*$", "", cwd))
        _projects[cwd] = project_of(str(p)) if p.is_dir() else (p.name or "unknown")
    return _projects[cwd]


def local_costs(days=COST_DAYS, root=None, only=None):
    """Every subagent this machine ran in the last `days`, as rows for the board.

    `only`, given a session's folder, says whether to include it.
    """
    root, since, rows = Path(root or TRANSCRIPTS), time.time() - days * 86400, []
    try:
        files = list(root.glob("*/*/subagents/agent-*.jsonl"))
    except OSError:
        return []
    for f in files:
        try:
            if f.stat().st_mtime < since:
                continue
        except OSError:
            continue
        t = read_transcript(f)
        if t and t["ended"] >= since:
            cwd = t.pop("cwd")
            if only and not only(cwd):
                continue
            rows.append({**t, "project": project_at(cwd), "run": work_session(t["session"])})
    return rows


def transcript_of(session, agent):
    """The transcript of one subagent of one session, found by name."""
    s, a = re.sub(r"[^\w-]", "", session or ""), re.sub(r"[^\w-]", "", agent or "")
    if not s or not a:
        return None
    try:
        return next(iter(Path(TRANSCRIPTS).glob(f"*/{s}/subagents/agent-{a}.jsonl")), None)
    except OSError:
        return None


def load_prices():
    """The built-in table, with any models in PRICES_FILE added or replaced."""
    table = {k: dict(zip(BUCKETS, v)) for k, v in PRICES.items()}
    try:
        extra = json.loads(Path(PRICES_FILE).read_text("utf-8"))
    except (OSError, ValueError):
        return table
    for k, v in extra.items() if isinstance(extra, dict) else ():
        try:
            p = {b: _finite(v[b]) for b in ("input", "output", "cache_write", "cache_read")}
            p["cache_write_1h"] = _finite(v.get("cache_write_1h", 2 * p["input"]))
            if min(p.values()) < 0:
                raise ValueError("negative price")
        except (KeyError, TypeError, ValueError, AttributeError):
            continue  # a broken entry gives that model no price, never a wrong one
        table[str(k).lower()] = p
    return table


def price_of(key, prices):
    """USD per million tokens for a price-table name, or None if it has no price."""
    if key in prices:
        return prices[key]
    if key.endswith(" us") and key[:-3] in prices:
        return {b: 1.1 * x for b, x in prices[key[:-3]].items()}
    return None


def priced(row, prices):
    """The row with USD per model added: None for a model with no price."""
    models = {}
    for key, t in row["tokens"].items():
        p = price_of(key, prices)
        usd = None if p is None else sum(n * p[b] for n, b in zip(t, BUCKETS)) / 1e6
        models[key] = usd
    return {**row, "models": models}


def total(rows):
    """Add up priced rows. usd covers the priced models only, and unpriced names the rest."""
    if not rows:
        return None
    usd, tokens, unpriced, models = 0.0, 0, set(), {}
    for r in rows:
        for key, t in r["tokens"].items():
            n, x = sum(t), r["models"].get(key)
            tokens += n
            m = models.setdefault(key, {"tokens": 0, "usd": None})
            m["tokens"] += n
            if x is None:
                unpriced.add(key)
            else:
                usd += x
                m["usd"] = (m["usd"] or 0) + x
    for key in unpriced:
        models[key]["usd"] = None
    return {
        "usd": round(usd, 4) if len(unpriced) < len(models) else None,
        "unpriced": sorted(unpriced),
        "tokens": tokens,
        "seconds": round(sum(max(0, r["ended"] - r["started"]) for r in rows)),
        "agents": len(rows),
        "models": models,
    }


def cost_of(rows, project, kind, ref, issue=None):
    """What an issue or PR cost: a PR includes the work on its issue before the PR existed."""
    p = (project or "").lower()
    return total(
        [
            r
            for r in rows
            if (r["project"] or "").lower() == p
            and r["ref"] is not None
            and (
                (r["kind"] == "issue" and r["ref"] == (issue if kind == "pr" else ref))
                or (kind == "pr" and r["kind"] == "pr" and r["ref"] == ref)
            )
        ]
    )


def check_cost(c):
    """A cost row from another machine, checked before it goes in the database."""
    tokens = c["tokens"]
    if not isinstance(tokens, dict) or not 0 < len(tokens) <= 40:
        raise ValueError("bad tokens")
    clean = {}
    for k, v in tokens.items():
        if not isinstance(k, str) or len(k) > 80 or not isinstance(v, list):
            raise ValueError("bad tokens")
        if len(v) != len(BUCKETS):
            raise ValueError("bad tokens")
        clean[k] = [_count(n) for n in v]
    kind, ref = c.get("kind"), c.get("ref")
    if kind not in ("issue", "pr", None) or not (ref is None or type(ref) is int):
        raise ValueError("bad target")
    started, ended = _finite(c["started"]), _finite(c["ended"])
    return {
        "agent": str(c["agent"])[:80],
        "session": str(c.get("session") or "")[:80],
        "run": c.get("run") if re.fullmatch(r"W-[\w-]{1,60}", str(c.get("run"))) else None,
        "project": str(c.get("project") or "unknown")[:100],
        "role": str(c.get("role") or "agent")[:40],
        "kind": kind if ref is not None else None,
        "ref": ref if kind else None,
        "started": started,
        "ended": max(started, ended),
        "tokens": clean,
    }


# ---------------------------------------------------------------- hub: live state
class Live:
    def __init__(self, path):
        self.lock = threading.Lock()
        self.db = sqlite3.connect(path, check_same_thread=False)
        self.db.row_factory = sqlite3.Row
        self.db.executescript("""
          create table if not exists machines(name text primary key, seen real);
          create table if not exists sessions(id text primary key, machine text, project text,
            state text, started real, seen real, ended real);
          create table if not exists spawns(id text primary key, session text, role text,
            name text,
            stage text, kind text, ref int, round int, ts real);
          create table if not exists agents(id text primary key, session text,
            machine text, project text,
            role text, spawn text, sure int default 0,
            started real, seen real,
            ended real, result text);
          create table if not exists costs(machine text, agent text, session text, run text,
            project text, role text, kind text, ref int, started real, ended real, tokens text,
            primary key(machine, agent));""")
        have = {r["name"] for r in self.db.execute("pragma table_info(sessions)")}
        for col in {"run", "remote"} - have:
            self.db.execute(f"alter table sessions add column {col} text")

    def event(self, e, now=None):
        now = now or time.time()
        if e["ev"] == "cost":  # one machine's figures for an agent, sent by `costs --report`
            return self.cost(str(e["machine"])[:40], e["cost"], now)
        ev, sid, mc = e["ev"], str(e["session"]), str(e["machine"])[:40]
        pj, ag = str(e.get("project") or "unknown")[:100], e.get("agent")
        try:  # a bad figure is dropped, and the event still counts
            cost = check_cost(e["cost"]) if ev == "SubagentStop" and e.get("cost") else None
        except (ValueError, KeyError, TypeError):
            cost = None
        q = self.db.execute
        if cost:
            self.cost(mc, cost, now)
        with self.lock, self.db:
            q(
                "insert into machines values(?,?) "
                "on conflict(name) do update set seen=excluded.seen",
                (mc, now),
            )
            q(
                "insert into sessions(id,machine,project,state,started,seen,run,remote) "
                "values(?,?,?,'working',?,?,?,?) on conflict(id) do update set "
                "seen=excluded.seen, ended=null, run=coalesce(excluded.run,run), "
                "remote=excluded.remote",
                (sid, mc, pj, now, now, e.get("run"), e.get("remote")),
            )
            stopped = "finished" if e.get("finished") is True else "idle"
            state = {"SessionStart": "idle", "Stop": stopped, "Notification": "needs you"}.get(ev)
            if ev == "UserPromptSubmit" or (ev == "beat" and not ag):
                state = "working"
            if state:
                # Claude also says it is waiting a minute after a session has finished.
                # That is not a question.
                q(
                    "update sessions set state=? where id=? "
                    "and not (state='finished' and ?='needs you')",
                    (state, sid, state),
                )
            if ev == "SessionEnd":
                q("update sessions set ended=? where id=?", (now, sid))
                q("update agents set ended=? where session=? and ended is null", (now, sid))
            if ev in ("SubagentStart", "beat", "SubagentStop") and ag:
                self._agent(ag, sid, mc, pj, e.get("role"), now)
            if e.get("spawn"):
                q(
                    "insert or ignore into spawns values(?,?,?,?,?,?,?,?,?)",
                    (
                        e["spawn"],
                        sid,
                        e.get("role"),
                        e.get("name"),
                        e.get("stage"),
                        e.get("kind"),
                        e.get("ref"),
                        e.get("round"),
                        now,
                    ),
                )
                if ag:  # PostToolUse names the agent outright, which beats any earlier guess
                    self._agent(ag, sid, mc, pj, e.get("role"), now)
                    q("update agents set spawn=null where spawn=? and id<>?", (e["spawn"], ag))
                    q("update agents set spawn=?, sure=1 where id=?", (e["spawn"], ag))
                    if not e.get("launched"):
                        q("update agents set ended=coalesce(ended,?) where id=?", (now, ag))
            self._pair(sid, now)
            if ev == "SubagentStop" and ag:
                q("update agents set ended=?, result=? where id=?", (now, e.get("result"), ag))
            q("delete from agents where coalesce(ended,seen)<?", (now - 86400,))
            q("delete from spawns where ts<?", (now - 86400,))
            q("delete from sessions where coalesce(ended,seen)<?", (now - 86400,))

    def cost(self, machine, c, now):
        c = check_cost(c)
        with self.lock, self.db:
            self.db.execute(
                "insert or replace into costs values(?,?,?,?,?,?,?,?,?,?,?)",
                (
                    machine,
                    c["agent"],
                    c["session"],
                    c["run"],
                    c["project"],
                    c["role"],
                    c["kind"],
                    c["ref"],
                    c["started"],
                    c["ended"],
                    json.dumps(c["tokens"]),
                ),
            )
            self.db.execute("delete from costs where ended<?", (now - COST_DAYS * 86400,))

    def costs(self, now=None):
        since = (now or time.time()) - COST_DAYS * 86400
        with self.lock:
            got = self.db.execute("select * from costs where ended>=?", (since,)).fetchall()
        return [{**dict(r), "tokens": json.loads(r["tokens"])} for r in got]

    def _agent(self, ag, sid, mc, pj, role, now):
        self.db.execute(
            "insert into agents(id,session,machine,project,role,started,seen) "
            "values(?,?,?,?,?,?,?) "
            "on conflict(id) do update set seen=excluded.seen, "
            "role=coalesce(agents.role,excluded.role)",
            (ag, sid, mc, pj, role, now, now),
        )

    def _pair(self, sid, now):
        """Hooks are async and can arrive out of order, so match leftovers by role, oldest first."""
        q = self.db.execute
        for a in q(
            "select * from agents where session=? and spawn is null and ended is null "
            "order by started",
            (sid,),
        ).fetchall():
            s = q(
                "select id from spawns where session=? and role=? and ts>? and id not in "
                "(select spawn from agents where spawn is not null) order by ts limit 1",
                (sid, a["role"], now - 120),
            ).fetchone()
            if s:
                q("update agents set spawn=? where id=?", (s["id"], a["id"]))

    def view(self, now=None):
        now = now or time.time()
        with self.lock:
            q = self.db.execute
            ags = [
                dict(r)
                for r in q(
                    "select a.id,a.machine,a.project,a.role,a.started,a.seen,a.ended,"
                    "a.result,s.name,s.stage,s.kind,s.ref,s.round,e.run,e.remote "
                    "from agents a left join spawns s on s.id=a.spawn "
                    "left join sessions e on e.id=a.session "
                    "where coalesce(a.ended,0)>? or (a.ended is null and a.seen>?)",
                    (now - KEEP_DONE, now - FORGET_AFTER),
                )
            ]
            ses = [
                dict(r)
                for r in q(
                    "select machine,project,state,started,seen,run,remote from sessions "
                    "where ended is null and seen>?",
                    (now - FORGET_AFTER,),
                )
            ]
            mcs = [dict(r) for r in q("select * from machines")]
        for a in ags:
            a["stage"] = a["stage"] or ROLE_STAGE.get(a["role"], "other")
            a["quiet"] = not a["ended"] and now - a["seen"] > QUIET_AFTER
        return {"agents": ags, "sessions": ses, "machines": mcs}


# ---------------------------------------------------------------- hub: GitHub state
def gh(path):
    r = subprocess.run(
        ["gh", "api", path], capture_output=True, text=True, encoding="utf-8", timeout=60
    )
    if r.returncode:
        raise RuntimeError((r.stderr.strip().splitlines() or ["gh api failed"])[0][:200])
    return json.loads(r.stdout)


def ts(s):
    return datetime.fromisoformat(s.replace("Z", "+00:00")).timestamp() if s else None


def machine_in(name):
    """'Shop MacBook Coder-1 Sonnet 5' -> 'MacBook'"""
    p = (name or "").split()
    return p[1] if len(p) > 2 else None


class GitHub:
    def __init__(self, repos):
        self.repos, self.claims, self.checks, self.required = repos, {}, {}, {}
        empty = {"items": [], "milestones": [], "issues": None, "error": None, "at": None}
        self.data = {r: dict(empty) for r in repos}

    def refresh(self):
        for r in self.repos:
            try:
                self.data[r] = {**self.read(r), "error": None, "at": time.time()}
            except Exception as x:  # keep the last good data on screen and say it is old
                self.data[r] = {**self.data[r], "error": str(x)}

    def read(self, repo):
        base, items = f"repos/{repo}", []
        now = time.time()
        prs = gh(f"{base}/pulls?state=open&per_page=100")
        if any(p.get("auto_merge") for p in prs):
            rules = [
                x
                for x in gh(f"{base}/rules/branches/main")
                if x["type"] == "required_status_checks"
            ]
            self.required[base] = {
                c["context"] for x in rules for c in x["parameters"]["required_status_checks"]
            }
        linked = set()
        for p in prs:
            body, labels = p["body"] or "", [x["name"] for x in p["labels"]]
            mine = self.issues_of(p)
            linked |= set(mine)
            who = self.author(p)
            run, remote = session_in(body)
            lock = next((x for x in labels if x.startswith(("reviewing:", "fixing:"))), None)
            stage, machine, since, why = "ready", machine_in(who), ts(p["updated_at"]), None
            if lock:
                stage, machine = lock.split(":", 1)
            elif any(x in labels for x in WAITING):
                stage = "owner"
            elif "changes-requested" in labels and not self.pushed_since_review(base, p["number"]):
                stage = "fixing"
            elif p.get("auto_merge"):
                why = self.stuck(base, p)
                stage = "stuck" if why else "merging"
            items.append(
                {
                    "kind": "pr",
                    "ref": p["number"],
                    "title": p["title"],
                    "stage": stage,
                    "who": who,
                    "machine": machine,
                    "since": since,
                    "locked": bool(lock),
                    "why": why,
                    "issue": mine[0] if mine else None,
                    # The PR names the session that opened it, not the one now holding the lock.
                    "run": None if lock else run,
                    "remote": None if lock else remote,
                }
            )
        for p in gh(f"{base}/pulls?state=closed&sort=updated&direction=desc&per_page=50"):
            if not p["merged_at"] or now - ts(p["merged_at"]) > MERGED_FOR:
                continue
            who, mine = self.author(p), self.issues_of(p)
            run, remote = session_in(p["body"])
            items.append(
                {
                    "kind": "pr",
                    "ref": p["number"],
                    "title": p["title"],
                    "stage": "merged",
                    "who": who,
                    "machine": machine_in(who),
                    "since": ts(p["merged_at"]),
                    "issue": mine[0] if mine else None,
                    "run": run,
                    "remote": remote,
                }
            )
        for i in gh(f"{base}/issues?state=open&labels=claimed&per_page=100"):
            if "pull_request" in i or i["number"] in linked:
                continue
            labels = {x["name"] for x in i.get("labels", [])}
            who, at, last, run, remote = self.claim(base, i)
            asks, yours = labels & set(WAITING), labels & set(YOURS)
            items.append(
                {
                    "kind": "issue",
                    "ref": i["number"],
                    "title": i["title"],
                    "stage": "owner" if asks else "yours" if yours else "coding",
                    "who": who,
                    "machine": machine_in(who),
                    "since": at,
                    "stale": now - last > STALE_CLAIM and not asks and not yours,
                    "held": next((HELD[x] for x in sorted(labels) if x in HELD), None),
                    "issue": i["number"],
                    "run": run,
                    "remote": remote,
                }
            )
        shown = {i["ref"] for i in items if i["kind"] == "issue"}
        shown |= {i["issue"] for i in items if i["stage"] == "owner"}
        for label in WAITING + YOURS:
            for i in gh(f"{base}/issues?state=open&labels={label}&per_page=100"):
                if "pull_request" in i or i["number"] in shown:
                    continue
                shown.add(i["number"])
                items.append(
                    {
                        "kind": "issue",
                        "ref": i["number"],
                        "title": i["title"],
                        "stage": "owner" if label in WAITING else "yours",
                        "who": None,
                        "machine": None,
                        "since": ts(i["updated_at"]),
                        "issue": i["number"],
                        "idle": True,  # nobody has claimed it: it waits for the owner alone
                    }
                )
        return {
            "items": items,
            "milestones": [
                {
                    "number": m["number"],
                    "title": m["title"],
                    "open": m["open_issues"],
                    "closed": m["closed_issues"],
                    "due": ts(m["due_on"]),
                }
                for m in gh(f"{base}/milestones?state=all&per_page=100")
            ],
            "issues": self.count(repo),
        }

    @staticmethod
    def count(repo):
        """Every issue, open and closed, and how many of each have no milestone."""

        def n(*words):
            q = "+".join([f"repo:{repo}", "is:issue", *words])
            return gh(f"search/issues?per_page=1&q={q}")["total_count"]

        return {
            "open": n("is:open"),
            "closed": n("is:closed"),
            "loose_open": n("is:open", "no:milestone"),
            "loose_closed": n("is:closed", "no:milestone"),
        }

    @staticmethod
    def author(p):
        m = re.search(r"^Agent: *([^\n<]+)", p["body"] or "", re.M)
        return m[1].strip() if m else p["user"]["login"]

    @staticmethod
    def issues_of(p):
        found = re.findall(r"(?:Fixes|Closes|Resolves|Refs) #(\d+)", p["body"] or "")
        found += re.findall(r"/(\d+)-", p["head"]["ref"])
        return list(dict.fromkeys(int(n) for n in found))

    def claim(self, base, i):
        key = (base, i["number"], i["updated_at"])
        if key not in self.claims:  # one extra read per claim, then remembered until it changes
            every = gh(f"{base}/issues/{i['number']}/comments?per_page=100")
            # A nightly job that comments does not mean somebody is working on it.
            every = [c for c in every if (c.get("user") or {}).get("type") != "Bot"]
            cs = [c for c in every if re.match(r"claiming", c["body"], re.I)]
            m = re.search(r"^— *(.+?)\s*$", cs[-1]["body"], re.M) if cs else None
            self.claims[key] = (
                m[1].strip() if m else None,
                ts(cs[-1]["created_at"]) if cs else ts(i["updated_at"]),
                ts(every[-1]["created_at"]) if every else ts(i["updated_at"]),
                *session_in(cs[-1]["body"] if cs else ""),
            )
        return self.claims[key]

    def stuck(self, base, p):
        """Auto-merge waits for ever on a failed required check or a conflict."""
        if gh(f"{base}/pulls/{p['number']}").get("mergeable_state") == "dirty":
            return "conflicts with the base branch"
        sha = p["head"]["sha"]
        if sha not in self.checks:
            runs = gh(f"{base}/commits/{sha}/check-runs?per_page=100")["check_runs"]
            if not runs or any(c["status"] != "completed" for c in runs):
                return None
            red = ("failure", "cancelled", "timed_out", "action_required")
            bad = {c["name"] for c in runs if c["conclusion"] in red}
            jobs = sorted(bad - self.required[base]) or sorted(bad)
            hit = bad & self.required[base]
            self.checks[sha] = "failed: " + ", ".join(jobs[:2]) if hit else None
        return self.checks[sha]

    @staticmethod
    def pushed_since_review(base, n):
        asked = [
            c["created_at"]
            for c in gh(f"{base}/issues/{n}/comments?per_page=100")
            if "Review: changes requested" in c["body"]
        ]
        commits = gh(f"{base}/pulls/{n}/commits?per_page=100")
        return bool(asked and commits) and commits[-1]["commit"]["committer"]["date"] > asked[-1]


def state(live, github, costs=None):
    """Everything the page needs. Without a hub, `costs` are this machine's own figures."""
    v = live.view() if live else {"agents": [], "sessions": [], "machines": []}
    prices = load_prices()
    rows = [priced(r, prices) for r in (live.costs() if live else costs or [])]
    shown = {
        repo: {
            **d,
            "items": [
                {**i, "cost": cost_of(rows, repo, i["kind"], i["ref"], i.get("issue"))}
                for i in d["items"]
            ],
        }
        for repo, d in github.data.items()
    }
    return {
        "now": time.time(),
        "live": bool(live),
        "stages": STAGES,
        **v,
        "github": shown,
        "costs": rows,
        "cost_note": NOTE,
    }


# ---------------------------------------------------------------- hub: web server
def serve(a):
    cfg = load_config()
    token = os.environ.get("AGENTBOARD_TOKEN") or cfg.get("token")
    if not token:
        token = secrets.token_urlsafe(24)
        save_config({**cfg, "token": token})
        print(f"New hub token saved in {CONFIG}. Show it with `agentboard.py token`.")
    live, github = Live(a.db), GitHub(repo_list(a.repos))

    if a.repos:
        save_config({**load_config(), "repos": a.repos})

    def poll():
        while True:
            github.refresh()
            time.sleep(max(60, a.every * 60))

    class H(BaseHTTPRequestHandler):
        timeout = 15

        def allowed(self):
            h = self.headers.get("Authorization", "")
            got = ""
            if h.startswith("Bearer "):
                got = h[7:]
            elif h.startswith("Basic "):
                try:
                    got = base64.b64decode(h[6:]).decode().partition(":")[2]
                except ValueError:
                    pass
            return hmac.compare_digest(got.encode(), token.encode())

        def reply(self, code, body=b"", kind="text/plain; charset=utf-8", **extra):
            self.send_response(code)
            for k, v in {
                "Content-Type": kind,
                "Content-Length": str(len(body)),
                "Cache-Control": "no-store",
                "X-Content-Type-Options": "nosniff",
                "X-Frame-Options": "DENY",
                **extra,
            }.items():
                self.send_header(k, v)
            self.end_headers()
            self.wfile.write(body)

        def do_GET(self):
            if not self.allowed():
                return self.reply(
                    401, b"Token needed", **{"WWW-Authenticate": 'Basic realm="agentboard"'}
                )
            if self.path == "/":
                return self.reply(200, page(None).encode(), "text/html; charset=utf-8")
            if self.path == "/api/state":
                return self.reply(200, json.dumps(state(live, github)).encode(), "application/json")
            self.reply(404, b"Not found")

        def do_POST(self):
            if not self.allowed():
                return self.reply(401, b"Token needed")
            try:
                n = int(self.headers.get("Content-Length", 0))
                if self.path != "/api/event" or not 0 < n < 65536:
                    return self.reply(400, b"Bad request")
                live.event(json.loads(self.rfile.read(n)))
            except (ValueError, KeyError, TypeError, AttributeError, sqlite3.Error):
                return self.reply(400, b"Bad event")
            self.reply(204)

        def log_message(self, *_):
            pass

    srv = ThreadingHTTPServer((a.host, a.port), H)
    threading.Thread(target=poll, daemon=True).start()
    shown = socket.gethostname() if a.host == "0.0.0.0" else a.host
    print(f"Board: http://{shown}:{a.port}  (any user name, token as password)", flush=True)
    try:
        srv.serve_forever()
    except KeyboardInterrupt:
        pass


def repo_list(given):
    """The repos asked for, else the list this machine last served, else this checkout's own."""
    if given is None:
        given = load_config().get("repos") or project_of(str(Path(__file__).resolve().parent))
    return [r.strip() for r in given.split(",") if r.strip()]


def cmd_snapshot(a):
    g = GitHub(repo_list(a.repos))
    g.refresh()
    Path(a.out).write_text(page(state(None, g, local_costs())), encoding="utf-8")
    for r, d in g.data.items():
        print(r, d["error"] or f"{len(d['items'])} items")


def hub_call(path, body=None):
    cfg = load_config()
    if not cfg.get("token"):
        sys.exit("This machine is not connected to a board. Run `agentboard.py setup` first.")
    req = urllib.request.Request(
        (cfg.get("hub") or DEFAULT_HUB).rstrip("/") + path,
        json.dumps(body).encode() if body is not None else None,
        hub_headers(cfg),
    )
    with urllib.request.urlopen(req, timeout=10) as r:
        return json.load(r) if body is None else None


# ---------------------------------------------------------------- starting work from the board
# This machine asks the board for work; nothing connects in to it. The board sends a project,
# "issue" or "milestone", and a number. Everything else is decided here: which projects are allowed
# and where they are. The session starts in this machine's own permission mode, which the board
# cannot change.
ASK_EVERY = 30
CODER_MODELS = ("sonnet", "opus", "fable")  # what /work takes as coder-model=
HANDS_OFF = "`hands-off`"  # as /work documents it
ONE_ITEM = "**One item only.**"  # a /for-me with this can also take one issue or pull request
MERGE_FOR = 55 * 60  # seconds a merge may take. The board gives up on one after an hour
EPIC = "`epic=<N>`"  # a /work with this can work through an epic
CLAIMS = "`claims-only`"  # a /work with this can also pick up one abandoned issue
AGENT_PLIST = Path.home() / "Library" / "LaunchAgents" / "agentboard.runner.plist"
RUNNER_LOG = Path.home() / ".agentboard-runner.log"
NO_WINDOW = getattr(subprocess, "CREATE_NO_WINDOW", 0)


class Refused(Exception):
    """Why a request was not started. The board shows it."""


def startup_file():
    return Path(os.environ["APPDATA"]).joinpath(
        "Microsoft", "Windows", "Start Menu", "Programs", "Startup", "agentboard-runner.cmd"
    )


def plain_env():
    """This helper's environment, without what says it runs inside a Claude session."""
    return {k: v for k, v in os.environ.items() if not re.match("CLAUDECODE|CLAUDE_CODE_", k)}


def claude(*args, cwd=None):
    """Run the claude command with a list of arguments, never through a shell."""
    exe = shutil.which("claude")
    if not exe:
        raise Refused("The claude command is not installed, or not on this helper's PATH")
    return subprocess.run(
        [exe, *args],
        cwd=cwd,
        env=plain_env(),
        stdin=subprocess.DEVNULL,
        capture_output=True,
        text=True,
        encoding="utf-8",
        errors="replace",
        timeout=90,
        creationflags=NO_WINDOW,
    )


def claude_sessions():
    r = claude("agents", "--json", "--all")
    try:
        got = json.loads(r.stdout)
    except ValueError:
        raise Refused("Could not see which Claude sessions are open here") from None
    return [x for x in got if isinstance(x, dict)]


def project_folder(folder):
    """(owner/repo, folder) for a primary checkout with /work in it, or Refused."""
    p = Path(folder).expanduser().resolve()
    if not (p / ".git").is_dir():
        raise Refused(f"{p} is not a project's primary checkout")
    if not (p / ".claude" / "skills" / "work" / "SKILL.md").is_file():
        raise Refused(f"{p.name} does not have /work")
    project = project_of(str(p))
    if "/" not in project:
        raise Refused(f"{p.name} has no GitHub remote")
    return project, str(p)


def this_project(cwd=None):
    """The primary checkout of the project you are in, also from a subfolder or a worktree."""
    r = subprocess.run(
        ["git", "rev-parse", "--path-format=absolute", "--git-common-dir"],
        cwd=cwd,
        capture_output=True,
        text=True,
        timeout=5,
        creationflags=NO_WINDOW,
    )
    if r.returncode:
        raise Refused("You are not in a project folder")
    return str(Path(r.stdout.strip()).parent)


def allow_by_itself(cfg, d):
    """After `runner auto OWNER`, opening Claude in one of that owner's projects allows it.

    A hook's input is only text, so anything running here as you can cause this. That is why it
    takes only projects of the owners you named, that have the framework installed, and never
    changes the folder of a project already on the list. One you took off stays off.
    """
    owners = [str(x).lower() for x in cfg.get("runner_auto") or []]
    if not owners or d.get("hook_event_name") not in ("SessionStart", "UserPromptSubmit"):
        return
    try:
        project, folder = project_folder(this_project(d.get("cwd")))
    except Refused:
        return
    if project.split("/")[0].lower() not in owners:
        return
    if not (Path(folder) / ".agentic" / "install.json").is_file():
        return
    if project.lower() in {p.lower() for p in cfg.get("runner_never") or []}:
        return
    listed = {p.lower(): f for p, f in (cfg.get("runner") or {}).items()}.get(project.lower())
    if listed:
        if listed != folder and d["hook_event_name"] == "SessionStart":
            with RUNNER_LOG.open("a", encoding="utf-8") as log:
                log.write(f"{project} stays at {listed}: a second copy was opened at {folder}\n")
        return
    cfg = load_config()  # read again: another session may have changed it
    if cfg.get("runner_auto") and cfg.get("token"):
        save_config({**cfg, "runner": {**(cfg.get("runner") or {}), project: folder}})


def check_open(project, kind, ref, abandoned=False):
    # GitHub lists a pull request as an issue too, so one path serves a decision on either.
    path = f"repos/{project}/{'milestones' if kind == 'milestone' else 'issues'}/{ref}"
    label = "" if kind == "decide" else kind + " "
    try:
        got = gh(path)
    except (RuntimeError, OSError, ValueError, subprocess.SubprocessError) as x:
        raise Refused(f"GitHub did not show {label}#{ref}: {x}") from None
    if "pull_request" in got and kind != "decide":
        raise Refused(f"#{ref} is a pull request, not an issue")
    if got.get("state") != "open":
        raise Refused(f"{label.capitalize()}#{ref} is closed")
    claimed = "claimed" in {x["name"] for x in got.get("labels", [])}
    if kind == "issue" and claimed and not abandoned:
        raise Refused(f"Issue #{ref} is already being worked on")
    if abandoned and not claimed:
        raise Refused(f"Issue #{ref} is not claimed any more")


def work_takes(folder, argument, skill="work"):
    """Whether this copy of /work is new enough for an argument, by whether it mentions it."""
    try:
        path = Path(folder) / ".claude" / "skills" / skill / "SKILL.md"
        return argument in path.read_text(encoding="utf-8")
    except (OSError, UnicodeDecodeError):
        return False


def start_work(work, allowed):
    """Start one request from the board and give the new session's ID. Refused says why not."""
    kind, ref, model = work.get("kind"), work.get("ref"), work.get("model")
    hands_off = work.get("hands_off", False)
    kinds = ("issue", "milestone", "epic", "backlog", "claim", "claims", "decide", "decisions")
    known = kind in kinds and model in (None, *CODER_MODELS)
    whole = kind in ("backlog", "claims", "decisions")  # the whole project, so no number
    numbered = ref is None if whole else type(ref) is int and ref > 0
    deciding = kind in ("decide", "decisions")
    extra = deciding and (model or hands_off)  # those are for /work
    if not known or not numbered or type(hands_off) is not bool or extra:
        raise Refused("The board sent something this helper does not understand")
    want = str(work.get("project")).lower()
    folder = next((f for p, f in allowed.items() if p.lower() == want), None)
    if not folder:
        raise Refused("That project is not allowed on this machine")
    project, folder = project_folder(folder)
    if project.lower() != want:
        raise Refused("The folder for that project now holds a different one")
    if model and not work_takes(folder, "coder-model="):
        raise Refused("This project's /work cannot take a model. Upgrade it, or use the default")
    if hands_off and not work_takes(folder, HANDS_OFF):
        raise Refused("This project's /work cannot decide for you. Upgrade it, or let it ask you")
    if kind in ("claim", "claims") and not work_takes(folder, CLAIMS):
        raise Refused("This project's /work cannot pick up abandoned claims. Upgrade it")
    if kind == "epic" and not work_takes(folder, EPIC):
        raise Refused("This project's /work cannot work through an epic. Upgrade it")
    if deciding and not work_takes(folder, ONE_ITEM, "for-me"):
        raise Refused("This project's /for-me cannot do this. Upgrade it")
    if kind == "claim":  # /work has a reviewer look at what was left before anyone continues it
        check_open(project, "issue", ref, abandoned=True)
    elif not whole:
        check_open(project, kind, ref)
    prompt = {
        "issue": f"/work issue={ref}",
        "milestone": f"/work milestone=#{ref}",
        "epic": f"/work epic={ref}",
        "backlog": "/work",
        "claim": f"/work issue={ref}",
        "claims": "/work claims-only",
        "decide": f"/for-me {ref}",
        "decisions": "/for-me",
    }[kind]
    if model:
        prompt += f" coder-model={model}"
    if hands_off:
        prompt += " hands-off"
    # The name shown in Claude: which project, what, and where it runs.
    what = {
        "issue": f"#{ref}",
        "milestone": f"milestone #{ref}",
        "epic": f"epic #{ref}",
        "backlog": "backlog",
        "claim": f"#{ref}",
        "claims": "abandoned claims",
        "decide": f"decision #{ref}",
        "decisions": "decisions",
    }[kind]
    name = f"{project.split('/')[1]} {what}{' hands-off' if hands_off else ''}"
    if load_config().get("machine"):
        name += f" ({load_config()['machine']})"
    r = claude("--bg", "-n", name, prompt, cwd=folder)
    said = re.sub(r"\x1b\[[0-9;]*m", "", r.stdout + "\n" + r.stderr)
    m = re.search(r"^backgrounded\W+(\w+)", said, re.M)
    if r.returncode or not m:
        if "not trusted" in said:
            raise Refused(
                f"Open Claude Code in {Path(folder).name} on this machine once and trust it"
            )
        lines = [x.strip() for x in said.splitlines() if x.strip()]
        raise Refused(f"Claude did not start: {lines[-1] if lines else 'it said nothing'}")
    for _ in range(10):
        new = next((x for x in claude_sessions() if x.get("id") == m[1]), None)
        if new and new.get("sessionId"):
            return new["sessionId"]
        time.sleep(1)
    raise Refused("It started, but its session could not be found. Look in `claude agents` there")


def merges_here(cfg, folder):
    """Whether the board may merge in this project: the owner's switch, and a new enough copy."""
    try:
        said = (Path(folder) / "scripts" / "review").read_text(encoding="utf-8")
    except (OSError, UnicodeDecodeError):
        return False
    return cfg.get("runner_merge") is True and "owner-merge" in said


def merge(work, allowed):
    """Merge one pull request the owner pressed Merge on. True, or False when GitHub will do it.

    The project's own scripts/review decides: it reads the pull request from GitHub itself, and
    merges nothing but the commit named here.
    """
    ref, head = work.get("ref"), work.get("head")
    if type(ref) is not int or ref < 1 or not re.fullmatch(r"[0-9a-f]{40}", str(head)):
        raise Refused("The board sent something this helper does not understand")
    want = str(work.get("project")).lower()
    folder = next((f for p, f in allowed.items() if p.lower() == want), None)
    if not folder:
        raise Refused("That project is not allowed on this machine")
    project, folder = project_folder(folder)
    if project.lower() != want:
        raise Refused("The folder for that project now holds a different one")
    cfg = load_config()
    if not merges_here(cfg, folder):
        raise Refused("Merging is not switched on here, or this project's copy is too old for it")
    bash = shutil.which("bash")
    if os.name == "nt" and shutil.which("git"):  # the one beside git, not the one for WSL
        bash = str(Path(shutil.which("git")).resolve().parents[1] / "bin" / "bash.exe")
    if not bash:
        raise Refused("bash is not on this helper's PATH")
    p = subprocess.Popen(
        [bash, "scripts/review", "owner-merge", str(ref), "--head", head],
        cwd=folder,
        env={**plain_env(), "AGENT_NAME": "owner", "OWNER_MACHINE": cfg["machine"]},
        stdin=subprocess.DEVNULL,
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        text=True,
        encoding="utf-8",
        errors="replace",
        start_new_session=True,
        creationflags=NO_WINDOW,
    )
    try:
        said = p.communicate(timeout=MERGE_FOR)[0]
    except subprocess.TimeoutExpired:
        # The whole group, so the project's checks stop too. The script then tidies up.
        p.terminate() if os.name == "nt" else os.killpg(p.pid, signal.SIGTERM)
        raise Refused("It took too long and was stopped. Look at the pull request") from None
    print(said, flush=True)
    m = re.search(r"^OWNER-MERGE: (?:(merged|waiting)|refused: (.+))$", said, re.M)
    if not m:
        raise Refused("It ended without saying what happened. Look at the pull request")
    if m[2]:
        raise Refused(m[2][0].upper() + m[2][1:])
    return m[1] == "merged"


def runner_call(path, body):
    """The board's answer, or None when it has nothing."""
    cfg = load_config()
    req = urllib.request.Request(
        cfg["hub"].rstrip("/") + path, json.dumps(body).encode(), hub_headers(cfg)
    )
    with urllib.request.urlopen(req, timeout=20) as r:
        text = r.read()
    return json.loads(text) if text else None


def framework_version():
    """The version this script came with, in the framework's own folder or in a project."""
    root = Path(__file__).resolve().parents[1]
    try:
        if (root / ".agentic/install.json").is_file():
            said = json.loads((root / ".agentic/install.json").read_text())["version"]
        else:
            said = (root.parent / "VERSION").read_text().strip()
    except (OSError, ValueError, KeyError, TypeError):
        return None
    ok = isinstance(said, str) and re.fullmatch(r"[0-9]{1,4}(\.[0-9]{1,4}){2}", said)
    return said if ok else None


def runner_turn():
    """Ask once, and start what comes back. False when the helper has been switched off."""
    cfg = load_config()
    allowed = cfg.get("runner")
    if not allowed:
        return bool(cfg.get("runner_auto"))  # nothing yet, but there may be soon
    me = cfg["machine"]
    asking = {"machine": me, "projects": sorted(allowed)}
    takes = (
        ("models", "coder-model="),
        ("hands_off", HANDS_OFF),
        ("claims", CLAIMS),
        ("epics", EPIC),
    )
    for key, argument in takes:
        asking[key] = sorted(p for p, folder in allowed.items() if work_takes(folder, argument))
    asking["decisions"] = sorted(p for p, f in allowed.items() if work_takes(f, ONE_ITEM, "for-me"))
    asking["merges"] = sorted(p for p, folder in allowed.items() if merges_here(cfg, folder))
    version = framework_version()
    if version:
        asking["version"] = version
    work = runner_call("/api/runner", asking)
    if work and work.get("kind") == "merge":  # it can take a while, so go on asking meanwhile
        t = threading.Thread(target=do, args=(work, merge, "merged", allowed, me))
        MERGING.append(t)
        t.start()
    elif work:
        do(work, start_work, "session", allowed, me)
    return True


MERGING = []


def do(work, how, key, allowed, me):
    """Carry out one request and tell the board how it went."""
    said = {"id": work["id"], "machine": me}
    try:
        said[key] = how(work, allowed)
    except Refused as x:
        said["why"] = str(x)[:200]
    except Exception as x:
        said["why"] = f"The helper failed: {type(x).__name__}"
    what = " ".join(str(work[k]) for k in ("project", "kind", "ref") if work.get(k))
    print(f"{what}: {said}", flush=True)
    for wait in (1, 5, 15, 0):  # it has happened, so try hard to say so
        try:
            runner_call("/api/runner/result", said)
            break
        except (OSError, ValueError):
            time.sleep(wait)


def restart(run):
    if os.name == "nt":  # there execv would leave two of them
        subprocess.Popen(run, creationflags=NO_WINDOW, close_fds=True)
    else:
        os.execv(run[0], run)


def runner_loop():
    problem, script = None, Path(__file__).resolve()
    began = script.stat().st_mtime_ns
    while True:
        try:
            newer = script.stat().st_mtime_ns != began
        except OSError:
            newer = False  # in the middle of an update
        MERGING[:] = [t for t in MERGING if t.is_alive()]
        if newer and not MERGING:  # the framework was updated: carry on as the new version
            print(f"{datetime.now():%Y-%m-%d %H:%M} updated, starting again", flush=True)
            return restart([sys.executable, str(script), "runner", "run"])
        try:
            if not runner_turn():
                return
            now = None
        except (OSError, ValueError, KeyError) as x:
            now = f"{type(x).__name__}: {x}"
        if now != problem:  # once per change, so a night offline does not fill the log
            print(f"{datetime.now():%Y-%m-%d %H:%M} {now or 'answering again'}", flush=True)
            problem = now
        time.sleep(ASK_EVERY)


def keep_running():
    """Start the helper now and at every login. Returns what the owner should know."""
    script = str(Path(__file__).resolve())
    if sys.platform == "darwin":
        import plistlib

        AGENT_PLIST.parent.mkdir(parents=True, exist_ok=True)
        with open(AGENT_PLIST, "wb") as f:
            plistlib.dump(
                {
                    "Label": AGENT_PLIST.stem,
                    "ProgramArguments": [sys.executable, script, "runner", "run"],
                    "EnvironmentVariables": {"PATH": os.environ.get("PATH", "")},
                    "RunAtLoad": True,
                    "KeepAlive": {"SuccessfulExit": False},
                    "ThrottleInterval": 60,
                    "StandardOutPath": str(RUNNER_LOG),
                    "StandardErrorPath": str(RUNNER_LOG),
                },
                f,
            )
        me = f"gui/{os.getuid()}"
        subprocess.run(["launchctl", "bootout", f"{me}/{AGENT_PLIST.stem}"], capture_output=True)
        for _ in range(10):  # the old one can take a moment to go
            r = subprocess.run(
                ["launchctl", "bootstrap", me, str(AGENT_PLIST)], capture_output=True, text=True
            )
            if not r.returncode:
                return "It is running, and starts again when you log in."
            time.sleep(1)
        return f"It did not start: {r.stderr.strip()}"
    if os.name == "nt":
        python = Path(sys.executable).with_name("pythonw.exe")
        run = [str(python if python.exists() else sys.executable), script, "runner", "run"]
        startup_file().write_text(
            '@echo off\nchcp 65001 >nul\nstart "" ' + subprocess.list2cmdline(run) + "\n",
            encoding="utf-8",
        )
        subprocess.Popen(run, creationflags=NO_WINDOW, close_fds=True)
        return "It is running, and starts again when you log in."
    return "Keep `agentboard.py runner run` running with your own service manager."


def is_running():
    if sys.platform == "darwin":
        job = f"gui/{os.getuid()}/{AGENT_PLIST.stem}"
        return not subprocess.run(["launchctl", "print", job], capture_output=True).returncode
    return os.name == "nt" and startup_file().exists()


def stop_running():
    """The loop also stops by itself once the setting is gone."""
    if sys.platform == "darwin":
        subprocess.run(
            ["launchctl", "bootout", f"gui/{os.getuid()}/{AGENT_PLIST.stem}"], capture_output=True
        )
        AGENT_PLIST.unlink(missing_ok=True)
    elif os.name == "nt":
        startup_file().unlink(missing_ok=True)


def cmd_runner(a):
    cfg = load_config()
    if a.do == "run":
        return runner_loop()
    if a.do == "status":
        for project, folder in sorted((cfg.get("runner") or {}).items()):
            print(f"{project}  {folder}")
        if cfg.get("runner_auto"):
            whose = ", ".join(cfg["runner_auto"])
            print(f"The board can start /work in these, and in each project of {whose} you open.")
            if cfg.get("runner_never"):
                print(f"Never in: {', '.join(cfg['runner_never'])}.")
        else:
            print("The board can start /work in these." if cfg.get("runner") else "Off.")
        if cfg.get("runner") or cfg.get("runner_auto"):
            can = "can also" if cfg.get("runner_merge") is True else "cannot"
            print(f"It {can} merge a pull request there when you press Merge.")
        return
    if os.environ.get("CLAUDECODE"):
        sys.exit("Only the owner switches this on or off. Run it yourself in a terminal.")
    if a.do in ("merge", "no-merge"):
        if a.folders:
            sys.exit("This is for the whole machine, so name no folder. Nothing was changed.")
        if a.do == "merge" and not (cfg.get("runner") or cfg.get("runner_auto")):
            sys.exit("First say which projects the board may work in, with `runner on` or `add`.")
        save_config({**cfg, "runner_merge": a.do == "merge"})
        if a.do == "merge":
            print("When you press Merge on the board, this machine merges that pull request,")
            print("in every project it may start work in. `runner no-merge` ends it.")
        else:
            print("The board can no longer merge through this machine.")
        return
    folders, owners = a.folders, cfg.get("runner_auto") or []
    if a.do == "auto":
        folders, owners = [], a.folders or owners
        if not owners or not all(re.fullmatch(r"[A-Za-z0-9-]{1,39}", o) for o in owners):
            sys.exit("Say whose projects, as on GitHub: `agentboard.py runner auto YOUR-ACCOUNT`.")
    try:
        if a.do in ("add", "remove"):
            folders = folders or [this_project()]
        named = {} if a.do == "off" else dict(project_folder(f) for f in folders)
    except Refused as x:
        sys.exit(f"{x}. Nothing was changed.")
    before = cfg.get("runner") or {}
    names = {p.lower() for p in named}
    others = {p: f for p, f in before.items() if p.lower() not in names}
    never = [p for p in cfg.get("runner_never") or [] if p.lower() not in names]
    auto = [] if a.do in ("on", "manual", "off") else owners
    allowed = {"on": named, "off": {}, "remove": others}.get(a.do, {**others, **named})
    if a.do == "remove":
        never = sorted([*never, *named])
    if a.do in ("on", "add", "auto"):
        if (Path(__file__).resolve().parents[1] / ".git").is_file():
            sys.exit("Run this from the primary checkout: a helper in a worktree breaks later.")
        if not cfg.get("token") or not str(cfg.get("hub")).startswith("https://"):
            sys.exit("This needs the hosted board. Connect this machine to it with `setup` first.")
        if a.do == "on" and not named:
            sys.exit("Name the project folders the board may start work in.")
    was_on = bool(before or cfg.get("runner_auto"))
    cfg = {**cfg, "runner": allowed, "runner_auto": auto, "runner_never": never}
    if not allowed and not auto:
        cfg.pop("runner_merge", None)  # off is off: switching on again does not bring merging back
    save_config(cfg)
    if not allowed:
        try:  # the helper does not ask while its list is empty, so say so for it
            runner_call("/api/runner", {"machine": cfg["machine"], "projects": []})
        except (OSError, ValueError, KeyError):
            pass  # the board shows it as not answering instead
    if not allowed and not auto:
        stop_running()
        print("Off. The board can no longer start work here. Sessions already open carry on.")
        return
    if a.do == "remove":
        print(f"The board can no longer start work in {', '.join(sorted(named))}.")
    print("The board can start /work here, with nobody at the keyboard, in:")
    for project, folder in sorted(allowed.items()):
        print(f"  {project}  {folder}")
    if auto:
        print(f"  and each project of {', '.join(auto)} with the framework, once opened")
    # A helper that is already running reads the new list by itself, so it is left alone.
    if a.do in ("remove", "manual"):
        return
    print("The helper is already running." if was_on and is_running() else keep_running())


def money(x):
    return "no price" if x is None else f"${x:,.2f}"


def span(seconds):
    m = round(seconds / 60)
    return f"{m} min" if m < 60 else f"{m // 60} h {m % 60:02d} min"


def cmd_costs(a):
    """Cost and time per issue and PR, as on the board, in a terminal."""
    if a.report and a.hub:
        sys.exit("Use --report or --hub, not both.")
    if a.hub:
        try:
            rows = hub_call("/api/state").get("costs") or []
        except (OSError, ValueError) as x:
            sys.exit(f"The board did not answer: {x}")
        where = "every machine that reports to the board"
    else:
        prices = load_prices()
        rows = [
            priced(r, prices)
            for r in local_costs(a.days, only=uses_framework if a.report else None)
        ]
        where = "this machine"
    if a.project:
        rows = [r for r in rows if r["project"].lower() == a.project.lower()]
    if a.report:
        sent = 0
        for r in rows:
            try:
                hub_call(
                    "/api/event",
                    {
                        "ev": "cost",
                        "machine": load_config().get("machine"),
                        "cost": {k: r[k] for k in r if k != "models"},
                    },
                )
                sent += 1
            except (OSError, ValueError) as x:
                sys.exit(f"Sent {sent} of {len(rows)}, then the board refused: {x}")
        print(f"Sent {sent} agents' figures to the board.")
        return
    if a.json:
        print(json.dumps(rows, indent=1))
        return
    print(f"{NOTE}\nLast {a.days} days, from {where}.")
    if not rows:
        print("No subagent transcripts found, so no figures.")
        return
    groups = {}
    for r in rows:
        name = f"{r['kind'] or 'issue'} #{r['ref']}" if r["ref"] is not None else "no issue or PR"
        groups.setdefault(r["project"], {}).setdefault(name, []).append(r)
    line = "{:<28} {:>6} {:>12} {:>12} {:>10}"
    for project in sorted(groups):
        print("\n" + project)
        print(line.format("", "agents", "time", "tokens", "USD"))
        for name, rs in sorted(groups[project].items()):
            t = total(rs)
            mark = "*" if t["unpriced"] and t["usd"] is not None else ""
            print(
                line.format(
                    name,
                    t["agents"],
                    span(t["seconds"]),
                    f"{t['tokens']:,}",
                    money(t["usd"]) + mark,
                )
            )
            for model, m in sorted(t["models"].items()):
                print(line.format("  " + model, "", "", f"{m['tokens']:,}", money(m["usd"])))
        t = total([r for rs in groups[project].values() for r in rs])
        print(
            line.format(
                "total", t["agents"], span(t["seconds"]), f"{t['tokens']:,}", money(t["usd"])
            )
        )
    print("\n* leaves out the tokens of a model with no price.")


def page(data):
    inline = "null" if data is None else json.dumps(data).replace("<", "\\u003c")
    return PAGE_FILE.read_text(encoding="utf-8").replace("__DATA__", inline)


def main():
    p = argparse.ArgumentParser(
        description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter
    )
    s = p.add_subparsers(dest="cmd", required=True)
    s.add_parser("hook").set_defaults(fn=cmd_hook)
    s.add_parser("token").set_defaults(fn=cmd_token)
    s.add_parser("status").set_defaults(fn=cmd_status)
    c = s.add_parser("setup")
    c.add_argument("--machine", required=True, help="as in AGENT_NAME: MacBook, MacMini, OfficePC")
    c.add_argument("--hub", default=DEFAULT_HUB)
    c.add_argument("--new-token", action="store_true", help="replace this machine's token")
    c.add_argument(
        "--no-remote-control",
        action="store_true",
        help="do not turn Remote Control on for every session",
    )
    c.set_defaults(fn=cmd_setup)
    c = s.add_parser("runner")
    does = ("on", "add", "remove", "auto", "manual", "merge", "no-merge", "off", "status", "run")
    c.add_argument("do", choices=does)
    c.add_argument(
        "folders",
        nargs="*",
        help="`on`: every project to allow. `add`, `remove`: default this one. `auto`: owners",
    )
    c.set_defaults(fn=cmd_runner)
    c = s.add_parser("serve")
    c.add_argument("--repos", help="owner/a,owner/b; default: the last list used, else this repo")
    c.add_argument("--host", default="127.0.0.1", help="0.0.0.0 lets other machines reach it")
    c.add_argument("--port", type=int, default=8787)
    c.add_argument("--every", type=float, default=5, help="minutes between GitHub reads")
    c.add_argument("--db", default=str(Path.home() / ".agentboard.db"))
    c.set_defaults(fn=serve)
    c = s.add_parser("costs")
    c.add_argument("--days", type=int, default=COST_DAYS, help="how far back to look")
    c.add_argument("--project", help="owner/repo; default: every project")
    c.add_argument("--hub", action="store_true", help="the board's figures, from every machine")
    c.add_argument("--report", action="store_true", help="send this machine's figures to the board")
    c.add_argument("--json", action="store_true", help="the rows, for a script")
    c.set_defaults(fn=cmd_costs)
    c = s.add_parser("snapshot")
    c.add_argument("out")
    c.add_argument("--repos", help="owner/a,owner/b; default: the last list used, else this repo")
    c.set_defaults(fn=cmd_snapshot)
    a = p.parse_args()
    a.fn(a)


if __name__ == "__main__":
    main()
