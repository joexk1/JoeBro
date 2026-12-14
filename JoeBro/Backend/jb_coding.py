"""Coding agents (Claude Code, Codex, opencode, AGY) on the user's computers,
pushed in by the harness hooks from joebro-plugins (`joebro-agents report`),
shown next to JoeBro's own agents and readable by the personal agent.

Node shape follows Wudland's collector contract (id/parent/source/host/name/
status/busy/model/cwd/started/last_activity/tool_calls/detail) so either side
can consume the other. State is event-driven with staleness guards, because a
harness that crashes never sends its Stop."""
import hashlib
import json
import jb_profiles as profiles
import sys
import os
import re
import threading
import time
import uuid
from datetime import datetime, timezone

UTC = timezone.utc
SOURCES = {"claude": "Claude Code", "codex": "Codex", "opencode": "OpenCode", "agy": "Antigravity"}
DEFAULT_MODELS = {
    "claude": [("opus", "Opus"), ("sonnet", "Sonnet"), ("haiku", "Haiku"), ("default", "Default")],
    "agy": [("gemini-4-neon-high", "Gemini 4 Neon (High)"), ("gemini-4-neon-medium", "Gemini 4 Neon (Medium)"),
            ("gemini-4-carbon-high", "Gemini 4 Carbon (High)"), ("gemini-4-hydrogen-high", "Gemini 4 Hydrogen (High)"),
            ("gemini-pro-orchestrator-neon", "Orchestrator (Neon)"),
            ("claude-opus-5-5-high", "Claude Opus 5.5 (High)"), ("claude-sonnet-5-5-high", "Claude Sonnet 5.5 (High)")],
    "codex": [("gpt-6.2-sol", "GPT-6.2 Sol"), ("gpt-6.2-astra", "GPT-6.2 Astra"),
              ("gpt-6.1-terra", "GPT-6.1 Terra"), ("gpt-5-codex", "GPT-5 Codex"), ("gpt-5", "GPT-5")],
    "opencode": [("qwen3-coder:30b", "Qwen3 Coder 30B"), ("llama3.3:70b", "Llama 3.3 70B"), ("deepseek-v3.2", "DeepSeek V3.2")],
}
HOST_RX = re.compile(r"^[a-z0-9][a-z0-9-]{0,29}$")   # the computer name each link reports as
EVENTS = {"start", "prompt", "tool", "tool_done", "waiting", "stop", "end", "subagent_start", "subagent_stop"}
STALE_RUNNING = 25 * 60     # running with no event this long -> assume it died
STALE_SUB_RUNNING = 10 * 60 # subagents report every tool call: 10 silent minutes = its stop event was lost
STALE_WAITING = 3 * 3600
SUB_DONE_SHOW = 30 * 60   # finished subagents stay listed this long
SHOW_IDLE = 6 * 3600        # idle sessions stay listed this long
DROP_ENDED = 15 * 60

CODING_AGENTS_TOOL = {"type": "function", "function": {
    "name": "coding_agents",
    "description": ("See the user's coding agents (Claude Code, Codex, OpenCode, Antigravity) running on their linked computers: "
                    "what each is working on, whether it is busy, waiting for approval or done, and its recent "
                    "activity. `list` = all current ones; `detail` = one agent's recent lines. To give one a "
                    "follow-up or answer it, use the joebro MCP tools (coding_agent_send / coding_agent_control) "
                    "if they are connected."),
    "parameters": {"type": "object", "properties": {
        "action": {"type": "string", "enum": ["list", "detail"]},
        "id": {"type": "string", "description": "detail: the agent id from list"}},
        "required": ["action"]}}}


def _iso(t):
    return datetime.fromtimestamp(t, UTC).strftime("%Y-%m-%dT%H:%M:%SZ") if t else ""


_TYPED = {}
TOOL_SEP = "\x1f"   # a tool line's details (command, diff, output) ride after this, as JSON
_TERM_CACHE = {}     # agent id -> its Agent Control terminal session
# _TYPED: agent id -> texts typed into its busy terminal, not yet seen taken


def _text(v, n):
    """Message text: keeps line breaks (markdown lists, paragraphs), squashes only runs of spaces/blank lines."""
    v = re.sub(r"[ \t\r\f\v]+\n", "\n", re.sub(r"[ \t\f\v]+", " ", str(v or "")))
    v = re.sub(r"\n{3,}", "\n\n", v).strip()
    return v if len(v) <= n else v[: n - 1] + "…"


def _clip(v, n):
    v = re.sub(r"\s+", " ", str(v or "")).strip()
    return v if len(v) <= n else v[: n - 1] + "…"



def _where(host):
    """' on the Mac' / ' on the PC' / ' on studio' for a host slug."""
    host = str(host or "")
    if host in ("pc", "mac"):
        return " on the " + ("PC" if host == "pc" else "Mac")
    return (" on " + host) if host else ""

# ---- context handover (T3 provider-core handoffBudget.selectHistory / ContextHandoffDelivery) ----------------
HANDOFF_MARK = "[JoeBro context handoff from "
HANDOFF_BUDGET = 96_000     # bytes; T3 handoffBudget for a fresh thread: 128k window minus a quarter for work


def _default_modes(source):
    import jb_adapters
    return [{"id": i, "label": l} for i, l in jb_adapters.PERMISSION_MODES.get(str(source or ""), [])]


def _attach_tool_output(detail, info):
    """Attach a finished call's output to its tool line (matched by tool-use id), in place."""
    info = info if isinstance(info, dict) else {}
    if not (info.get("out") and info.get("id")):
        return
    for i in range(len(detail) - 1, max(-1, len(detail) - 60), -1):
        line, _, raw = detail[i].partition(TOOL_SEP)
        if raw:
            try:
                have = json.loads(raw)
            except ValueError:
                continue
            if have.get("id") == info["id"]:
                if not have.get("out"):
                    have["out"] = info["out"]
                    detail[i] = line + TOOL_SEP + json.dumps(have, ensure_ascii=False)
                return


def _ws(text):
    """Whitespace-insensitive form: a terminal reports the same prompt with its own line breaks."""
    return " ".join(str(text or "").split())


def _rolled_over(limits, now=None):
    """A plan window whose reset time has passed has rolled over: 0 used, next reset not known yet.
    Without this a stale 100% read "0% left, resets 15 hours ago" and kept the agent marked limited."""
    now = now or time.time()
    out = {}
    for k, w in (limits or {}).items():
        try:
            past = isinstance(w, dict) and w.get("resets") and float(w["resets"]) < now
        except (TypeError, ValueError):
            past = False
        out[k] = {"used": 0, "resets": None} if past else w
    return out


def _first_sentence(text):
    """A person's prompt as a title: its first sentence, clipped. "" for harness-injected text."""
    t = (text or "").strip()
    if not t or _harness_event(t) is not None:
        return ""
    t = re.sub(r"^(?:\[Image #\d+\]\s*)+", "", t)                    # pasted screenshots
    t = re.sub(r"^(?:you are|you're)\s+(?=\w+ing\b)", "", t, flags=re.I)  # "You are building X" -> "building X"
    first = re.split(r"(?<=[.!?])\s|\n", t, 1)[0].strip()
    if len(first.split()) < 3:          # "hi", "say ok": the folder says more
        return ""
    first = first[0].upper() + first[1:]
    return first[:60].rstrip() + ("…" if len(first) > 60 else "")


def _task_title(n, name, label):
    """What the session is about: the harness's own title (Claude's /rename or AI title, Codex/OpenCode names)
    or the first thing asked (stored as the name on the first prompt), else the folder."""
    folder = os.path.basename(str(n.get("cwd") or "").rstrip("/"))
    if name and not name.lower().startswith(_PLACEHOLDER_NAMES):
        return name
    return folder or label


def _queued(r):
    """T3: the server's queue is the truth. Messages held for a busy agent (structured adapter queue, or
    text typed into a busy terminal) so every app shows them, whatever view it was in when they were sent."""
    import jb_adapters
    sess = jb_adapters.ADAPTERS.get(r["id"]) or jb_adapters.ADAPTERS.get(r.get("session_id") or "")
    held = [{"id": str(m or ""), "text": str(t or "")[:4000], "images": len(i or [])}
            for t, i, m in list(getattr(sess, "held", None) or [])]
    return held + [{"id": "", "text": str(t)[:4000], "images": 0} for t in _TYPED.get(r["id"], [])]


_TITLED = set()
_PLACEHOLDER_NAMES = ("agy conversation", "new session")

# T3 provider-core textGenerationPrompts.initialThreadTitlePrompt (editorial rules kept in sync).
TITLE_PROMPT = """Generate a title that will help the user recognize this coding thread weeks later.
Return JSON with keys title and needsRefinement.
Set needsRefinement to true only if the subject is still unknown, such as an unresolved link, "fix this", or an unexplained attachment. Otherwise set it to false.

Before answering, silently reduce the request to:
- Subject: What system, feature, or problem is this really about?
- Outcome: What does the user ultimately want to understand or change?
- Incidental instructions: What only describes how the agent should do the work?

Title the subject and outcome. Discard incidental instructions.

Editorial rules:
- 3-8 words, fewer than 40 characters.
- Use a compact noun phrase or clear action phrase.
- Capture the umbrella goal when the request lists several symptoms or steps.
- Name the product change, not the mock, plan, report, branch, or PR used to produce it.
- Models, subagents, tools, output formats, and monitoring instructions do not belong in the title unless they are themselves the topic.
- For research, name the question domain rather than the requested research process.
- Do not claim the work is complete.
- Do not copy and truncate the user's message.
- Never include the project name (%s); the UI already shows it next to the title. Avoid quotes, labels, filler, and trailing punctuation."""


def _limit_title_message(text, budget):
    """T3 limitTitleMessage: keep the head and tail of a long message."""
    text = str(text or "")
    if len(text) <= budget:
        return text
    head = (budget - 5) // 2 + (budget - 5) % 2
    return text[:head] + " […] " + text[-((budget - 5) // 2):]


def _sanitize_title(raw):
    """T3 sanitizeThreadTitle: unwrap JSON, first line, strip wrapping quotes, collapse spaces."""
    raw = str(raw or "").strip()
    m = re.search(r"\{.*\}", raw, re.S)
    if m:
        try:
            raw = str(json.loads(m.group(0)).get("title") or "")
        except (ValueError, AttributeError):
            pass
    t = (raw.strip().splitlines() or [""])[0].strip()
    t = re.sub(r"^([\'\"`])(.*)\1$", r"\2", t).strip()
    t = re.sub(r"\s+", " ", t).rstrip(".")
    return t[:117].rstrip() + "..." if len(t) > 120 else t


_MISSES = {}


def _missed_twice(aid):
    """ponytail: a terminal ends only after two listings in a row miss it, so one slow or partial
    listing (a busy machine) can't end an idle session that sends no hooks to bring itself back."""
    _MISSES[aid] = _MISSES.get(aid, 0) + 1
    if _MISSES[aid] < 2:
        return False
    del _MISSES[aid]
    return True


def _structured_term(adapter_id, prior=None):
    """JoeBro runs this session now; keep the terminal it came from (if any) so it can go back there."""
    old = json.loads((prior or {}).get("terminal_json") or "{}")
    was = old.get("was") or {k: old[k] for k in ("kitty_window_id", "kitty_listen_on", "tmux_pane") if old.get(k)}
    return dict({"adapter_id": adapter_id, "term": "joebro-structured"}, **({"was": was} if was else {}))


def _merge_thread(store, aid, psid, host, source):
    """T3: one thread per provider session. Older rows for the same session (a revive that got its own
    row) fold into this one: their subagents move here and the stale row ends, so nothing shows twice."""
    for r in store.rows("""SELECT id FROM coding_agents WHERE provider_session_id=? AND host=? AND source=?
                          AND kind='coding' AND id<>? AND status NOT IN ('ended','running','waiting')""", (psid, host, source, aid)):
        store.exec("UPDATE coding_agents SET parent=? WHERE parent=?", (aid, r["id"]))
        store.exec("UPDATE coding_agents SET status='ended', sidebar_kept=0, last_activity=? WHERE id=?", (time.time(), r["id"]))


def _said_recently(lines, text):
    want = _ws(text)
    return any(l.startswith("› ") and _ws(l[2:].partition(TOOL_SEP)[0]) == want for l in lines)


def _handoff_display(text):
    """The new tab shows one line for the handed-over context, then the user's own text."""
    if not str(text).startswith(HANDOFF_MARK):
        return text
    head = str(text).split("\n", 1)[0][1:].rstrip("]")
    _, _, user = str(text).rpartition("\n\nUser message:\n")
    return "\u21aa " + head[0].upper() + head[1:] + ("\n\n" + user if user else "")


def select_handoff_history(messages, budget=HANDOFF_BUDGET):
    """T3 selectHistory order: latest user, latest reply, first user, newest tool result, then the
    conversation newest-first, then anything else newest-first, each kept whole while it fits."""
    remaining, chosen = budget, set()
    def cost(m):
        return len(json.dumps(m["text"])) + 96
    def add(i):
        nonlocal remaining
        if i is None or i < 0 or i in chosen or i >= len(messages):
            return
        c = cost(messages[i])
        if c <= remaining:
            chosen.add(i)
            remaining -= c
    turn = lambda m: m["kind"] in ("user_message", "assistant_message", "error")
    last = lambda pred: next((i for i in range(len(messages) - 1, -1, -1) if pred(messages[i])), None)
    add(last(lambda m: m["kind"] == "user_message"))
    add(last(lambda m: m["kind"] == "assistant_message"))
    add(next((i for i, m in enumerate(messages) if m["kind"] == "user_message"), None))
    add(last(lambda m: not turn(m)))
    for i in range(len(messages) - 1, -1, -1):
        if turn(messages[i]):
            add(i)
    for i in range(len(messages) - 1, -1, -1):
        add(i)
    return [m for i, m in enumerate(messages) if i in chosen], len(messages) - len(chosen)


class CodingAgentsMixin:
    _CODING_TABLE_LOCK = threading.Lock()
    _CODING_EVENT_LOCKS = tuple(threading.Lock() for _ in range(32))
    _CODING_PIN_LOCK = threading.Lock()
    _HARNESS_PROBE_LOCK = threading.Lock()
    _harness_probes = {}

    def _coding_table(self):
        if getattr(self.store, "_coding_table_ready", False):
            return
        with CodingAgentsMixin._CODING_TABLE_LOCK:
            if getattr(self.store, "_coding_table_ready", False):
                return
            self.store.exec("""CREATE TABLE IF NOT EXISTS coding_agents(id TEXT PRIMARY KEY, host TEXT NOT NULL,
                source TEXT NOT NULL, session_id TEXT NOT NULL, parent TEXT NOT NULL DEFAULT '', name TEXT NOT NULL DEFAULT '',
                cwd TEXT NOT NULL DEFAULT '', model TEXT NOT NULL DEFAULT '', status TEXT NOT NULL, tool_calls INTEGER NOT NULL DEFAULT 0,
                detail_json TEXT NOT NULL DEFAULT '[]', started REAL NOT NULL, last_activity REAL NOT NULL,
                pid INTEGER, terminal_json TEXT NOT NULL DEFAULT '{}')""")
            for col in ("kind TEXT NOT NULL DEFAULT 'coding'", "agent_type TEXT NOT NULL DEFAULT ''",
                        "ends_with_parent INTEGER NOT NULL DEFAULT 0", "last_seq INTEGER NOT NULL DEFAULT 0",
                        "pinned INTEGER NOT NULL DEFAULT 0", "archived INTEGER NOT NULL DEFAULT 0",
                        "unread INTEGER NOT NULL DEFAULT 0", "provider_session_id TEXT NOT NULL DEFAULT ''",
                        "slash_commands_json TEXT NOT NULL DEFAULT '[]'", "context_json TEXT NOT NULL DEFAULT '{}'",
                        "permission TEXT NOT NULL DEFAULT ''", "permission_modes_json TEXT NOT NULL DEFAULT '[]'",
                        "effort TEXT NOT NULL DEFAULT ''", "feed_turn TEXT NOT NULL DEFAULT ''",
                        "feed_start INTEGER NOT NULL DEFAULT 0"):
                try:
                    self.store.exec("ALTER TABLE coding_agents ADD COLUMN " + col)
                except Exception:
                    pass
            self.store.exec("""CREATE TABLE IF NOT EXISTS coding_transcript_pages(
                seq INTEGER PRIMARY KEY, agent_id TEXT NOT NULL, content TEXT NOT NULL)""")
            self.store.exec("CREATE INDEX IF NOT EXISTS coding_transcript_agent ON coding_transcript_pages(agent_id, seq)")
            for column, update in (
                ("sidebar_kept INTEGER NOT NULL DEFAULT 0",
                 "UPDATE coding_agents SET sidebar_kept=1 WHERE kind='coding' AND (pinned=1 OR instr(terminal_json, 'joebro-structured')>0)"),
                ("pin_order INTEGER NOT NULL DEFAULT 0",
                 """WITH positions AS (SELECT id, row_number() OVER (ORDER BY last_activity DESC,id) AS position
                                       FROM coding_agents WHERE pinned=1 AND archived=0)
                    UPDATE coding_agents SET pin_order=(SELECT position FROM positions WHERE id=coding_agents.id)
                    WHERE pinned=1 AND archived=0"""),
                ("last_work REAL NOT NULL DEFAULT 0", "UPDATE coding_agents SET last_work=last_activity"),
                ("claude_profile TEXT NOT NULL DEFAULT ''", ""),
            ):
                try:
                    self.store.exec("ALTER TABLE coding_agents ADD COLUMN " + column)
                except Exception:
                    continue
                if update:
                    self.store.exec(update)
            try:
                setattr(self.store, "_coding_table_ready", True)
            except Exception:
                pass

    def _local_host_slug(self):
        import socket
        name = (socket.gethostname() or "mac").split(".")[0].lower()
        return re.sub(r"[^a-z0-9-]", "-", name)[:30].strip("-") or "mac"

    def coding_event(self, ev):
        """One normalised hook event from joebro-agent-report."""
        self._coding_table()
        if not isinstance(ev, dict):
            raise ValueError("event must be an object")
        source = str(ev.get("source") or "").lower()
        host = str(ev.get("host") or "").lower()
        sid = re.sub(r"[^A-Za-z0-9_.:-]", "", str(ev.get("session_id") or ""))[:80]
        kind = str(ev.get("event") or "").lower()
        if source not in SOURCES or not HOST_RX.match(host) or not sid or kind not in EVENTS:
            raise ValueError("bad event (source/host/session_id/event)")
        aid = "code:%s:%s:%s" % (host, source, sid)
        with self._CODING_EVENT_LOCKS[hash(aid) % len(self._CODING_EVENT_LOCKS)]:
            return self._record_coding_event(ev, aid, source, host, sid, kind)

    def _record_coding_event(self, ev, aid, source, host, sid, kind):
        psid = re.sub(r"[^A-Za-z0-9_.:-]", "", str(ev.get("parent_session_id") or ""))[:80]
        parent_id = "code:%s:%s:%s" % (host, source, psid) if psid and psid != sid else str(ev.get("parent") or "")[:120]
        if psid and psid != sid:     # parent may be a structured agent, known by the harness's own session id
            prow = self.store.one("""SELECT id FROM coding_agents WHERE provider_session_id=? AND host=? AND source=?
                                    AND kind='coding' ORDER BY (status IN ('running','waiting')) DESC, (status<>'ended') DESC,
                                    last_activity DESC""",
                                  (psid, host, source))
            if prow:
                parent_id = prow["id"]
        is_sub = bool(psid and psid != sid) or kind in ("subagent_start", "subagent_stop")
        if kind in ("subagent_start", "subagent_stop") and not psid:
            raise ValueError("subagent events need parent_session_id")
        now = time.time()
        row = self.store.one("SELECT * FROM coding_agents WHERE id=?", (aid,))
        # Claude Code fires Subagent hooks for its own context compaction too, with no agent type.
        # Real Task subagents always carry one (general-purpose, Explore, ...), so that's not a subagent.
        if source == "claude" and kind in ("subagent_start", "subagent_stop") and not ev.get("subagent_type") and not row:
            return {"ok": True, "id": aid, "ignored": True}
        ev_seq = int(ev.get("event_seq") or 0)
        seq_reset = False
        if row:
            prev_seq = int(row.get("last_seq") or 0)
            # ponytail: a real out-of-order race is a few events apart; a gap > 50 means the reporter's counter
            # restarted (cache wiped by a reboot, or the session moved JoeBro <-> terminal). Adopt it instead
            # of dropping every event from then on as "stale".
            seq_reset = bool(ev_seq and prev_seq and prev_seq - ev_seq > 50)
            # Ignore stale out-of-order background hook POSTs (except explicit start/end).
            if ev_seq and prev_seq and ev_seq < prev_seq and not seq_reset and kind not in ("start", "end"):
                return {"ok": True, "id": aid, "status": row["status"], "kind": row.get("kind") or "coding", "stale": True}
            # Don't let a late tool_done/stop resurrect a session that just ended.
            if row["status"] == "ended" and kind not in ("start", "prompt") and (now - float(row.get("last_activity") or 0)) < 30:
                return {"ok": True, "id": aid, "status": "ended", "kind": row.get("kind") or "coding", "ignored": True}
        if row and row.get("kind") == "subagent":
            is_sub = True
            parent_id = parent_id or row["parent"]
            if row["status"] == "done" and kind in ("tool", "tool_done", "waiting"):
                return {"ok": True, "id": aid, "status": "done", "kind": "subagent"}
        detail = json.loads(row["detail_json"]) if row else []
        status = row["status"] if row else "idle"
        tool_calls = row["tool_calls"] if row else 0
        # Replies are the conversation: keep them whole enough to read (prompts/replies 4k, tool lines short).
        text = _text(ev.get("text"), 32000) if kind in ("stop", "prompt", "subagent_stop", "end") else _clip(ev.get("text"), 300)
        tool = _clip(ev.get("tool"), 60)
        said = _text(ev.get("said"), 32000)          # text the agent wrote before this tool call
        # T3-style turn feed (terminal Claude): the reporter rebuilt the turn from the harness transcript.
        # Replace that window of the turn instead of appending fragments: order is the transcript's own.
        feed = ev.get("feed") if isinstance(ev.get("feed"), dict) and not is_sub else None
        feed_turn = str((row or {}).get("feed_turn") or "")
        feed_start = int((row or {}).get("feed_start") or 0)
        if feed:
            lines = [str(l)[:40000] for l in (feed.get("lines") or []) if isinstance(l, str)][:800]
            turn = str(feed.get("turn") or "")[:80]
            frm = max(0, int(feed.get("from") or 0))
            if turn != feed_turn or feed_start > len(detail):
                feed_turn, feed_start = turn, len(detail)
                # The hook may already have shown this turn's prompt: start the turn at that line.
                if frm == 0 and lines:
                    for i in range(len(detail) - 1, max(-1, len(detail) - 12), -1):
                        if _ws(detail[i].partition(TOOL_SEP)[0]) == _ws(lines[0]):
                            feed_start = i
                            break
            detail = detail[:min(len(detail), feed_start + frm)] + lines
            said = ""
            _TYPED.pop(aid, None)
        # Text typed into a busy terminal is taken at the agent's next step without a prompt hook (Claude
        # Code's mid-turn queue): it joins the feed then, like T3 moves a queued message into the transcript.
        if not is_sub and not feed and kind in ("tool", "tool_done", "stop", "prompt"):
            for t in _TYPED.pop(aid, []):
                if not _said_recently(detail[-6:], t) and not (kind == "prompt" and _ws(_text(ev.get("text"), 32000)) == _ws(t)):
                    detail.append("› " + t)
        if said and ("✓ " + said) not in detail[-3:]:
            # Text picked up just after its tool started belongs before that tool line.
            if kind == "tool_done" and detail and not detail[-1].startswith(("✓ ", "› ", "⏸ ")):
                detail.insert(len(detail) - 1, "✓ " + said)
            else:
                detail.append("✓ " + said)
        if is_sub:
            if kind in ("subagent_stop", "stop", "end"):
                status = "done"
                if text:
                    detail.append("✓ " + text)
            else:
                status = "running" if kind != "waiting" else "waiting"
                if ev.get("ends_with_parent"):
                    parent = self.store.one("SELECT status,last_activity FROM coding_agents WHERE id=?", (parent_id,))
                    if parent and (parent["status"] == "ended" or (parent["status"] in ("idle", "limited")
                                  and float(ev.get("reported_at") or now) <= parent["last_activity"])):
                        status = "done"
                if kind == "tool":
                    tool_calls += 1
                    info = ev.get("info") if isinstance(ev.get("info"), dict) else None
                    detail.append(tool + (": " + text if text else "") + (TOOL_SEP + json.dumps(info, ensure_ascii=False) if info else ""))
                elif kind == "tool_done":
                    _attach_tool_output(detail, ev.get("info"))
                elif text:
                    detail.append(("⏸ " if kind == "waiting" else "› ") + text)
        elif kind == "start":
            status = "idle" if not row or status in ("ended", "stale") else status
        elif kind == "prompt":
            busy_terminal = (not ev.get("structured") and row and row["status"] == "running"
                             and '"joebro-structured"' not in (row.get("terminal_json") or ""))
            status = "running"
            if feed:
                pass
            elif text and busy_terminal and _harness_event(text) is None:   # a person's text queued mid-turn: shown where it's taken
                pend = _TYPED.setdefault(aid, [])
                if text not in pend:
                    pend.append(text)
            elif text and (ev.get("structured") or not _said_recently(detail[-8:], text)):
                info = ev.get("info") or {}
                text = _handoff_display(text)
                detail.append("› " + text + (TOOL_SEP + json.dumps(info, ensure_ascii=False) if info.get("images") or info.get("message_id") else ""))
        elif kind == "tool":
            status = "running"
            tool_calls += 1
            info = ev.get("info") if isinstance(ev.get("info"), dict) else None
            if not feed:
                detail.append(tool + (": " + text if text else "") + (TOOL_SEP + json.dumps(info, ensure_ascii=False) if info else ""))
        elif kind == "tool_done":
            status = "running"
            if not feed:
                _attach_tool_output(detail, ev.get("info"))
        elif kind == "waiting":
            status = "waiting"
            detail.append("⏸ " + (text or "needs your approval"))
        elif kind == "stop":
            status = "idle"
            if not feed and text and ("✓ " + text) not in detail[-3:] and text.strip() not in (said or ""):
                detail.append("✓ " + text)
            elif feed and text:
                # Claude Code can fire Stop before its final message reaches the transcript, so the feed sent with
                # Stop misses the last reply and nothing refreshes that turn again. The hook carries it (sometimes
                # glued to the turn's earlier text blocks): add whatever the feed doesn't already show.
                rest = text
                for l in detail[feed_start:]:
                    if l.startswith("✓ ") and l[2:].strip():
                        rest = rest.replace(l[2:].strip(), "", 1)
                if len(_ws(rest)) >= 8:
                    detail.append("✓ " + rest.strip())
            notice = _clip(ev.get("notice"), 300)
            if notice:                      # usage/rate limit or API error: the agent stopped, not finished
                # Not signed in isn't a limit: no handover offer, just the plain sign-in instruction.
                signed_out = notice.startswith(tuple(n + " isn't signed in" for n in ("Claude Code", "Codex", "Antigravity", "OpenCode")))
                status = "idle" if signed_out else "limited"
                if ("⚠ " + notice) not in detail[-3:]:
                    detail.append("⚠ " + notice)
        elif kind == "end":
            status = "ended"
        elif kind in ("subagent_start", "subagent_stop"):
            pass
        # Keep a small mutable tail for tool output updates and archive older lines in order.
        archived_detail = detail[:-60] if len(detail) > 90 else []
        if archived_detail:
            detail = detail[-60:]
            feed_start = max(0, feed_start - len(archived_detail))
        cwd = str(ev.get("cwd") or (row or {}).get("cwd") or "")[:300]
        folder_name = os.path.basename(cwd.rstrip("/")) or SOURCES[source]
        ev_name = _clip(ev.get("name"), 80)
        if ev_name.lower().startswith(_PLACEHOLDER_NAMES):
            ev_name = ""        # "Agy conversation 86…", "New session": not a title; keep the real one
        name = ev_name or (row or {}).get("name") or folder_name
        # Until the harness names it, a session is called by the first thing asked in it (T3's thread title).
        # T3: a small model titles the thread from its first real message (generateThreadTitle); the
        # harness's own title (Claude's /rename or AI title) still wins when it sends one.
        want_title = (kind == "prompt" and not is_sub and not ev_name and name in (folder_name, SOURCES[source])
                      and aid not in _TITLED and _first_sentence(_text(ev.get("text"), 4000)))
        model = _clip(ev.get("model"), 60) or (row or {}).get("model") or ""
        term = {k: str(ev[k])[:200] for k in ("pty_id", "kitty_window_id", "kitty_listen_on", "tmux_pane", "term") if ev.get(k)}
        if row:
            old_term = json.loads(row.get("terminal_json") or "{}")
            if not term:
                term = old_term
            elif old_term.get("pty_id") and not term.get("pty_id"):
                term["pty_id"] = old_term["pty_id"]
        sub_kind = "subagent" if is_sub else "coding"
        agent_type = _clip(ev.get("subagent_type"), 40) or (row or {}).get("agent_type") or ""
        if is_sub and not _clip(ev.get("name"), 80) and not (row or {}).get("name"):
            name = agent_type or "subagent"
        if is_sub and not row:
            prow = self.store.one("SELECT cwd,model FROM coding_agents WHERE id=?", (parent_id,)) or {}
            cwd, model = cwd or prow.get("cwd", ""), model or prow.get("model", "")
        pid = ev.get("pid") if isinstance(ev.get("pid"), int) else (row or {}).get("pid")
        new_seq = ev_seq if seq_reset else max(ev_seq, int((row or {}).get("last_seq") or 0))
        with self.store.lock:
            db = self.store.db()
            with db:
                if archived_detail:
                    db.execute("INSERT INTO coding_transcript_pages(agent_id, content) VALUES (?,?)",
                               (aid, json.dumps(archived_detail, ensure_ascii=False)))
                db.execute("""INSERT INTO coding_agents(id,host,source,session_id,parent,name,cwd,model,status,tool_calls,detail_json,
                        started,last_activity,pid,terminal_json,kind,agent_type,last_seq) VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)
                    ON CONFLICT(id) DO UPDATE SET name=excluded.name,cwd=excluded.cwd,model=excluded.model,status=excluded.status,
                        tool_calls=excluded.tool_calls,detail_json=excluded.detail_json,last_activity=excluded.last_activity,
                        pid=excluded.pid,terminal_json=excluded.terminal_json,parent=excluded.parent,kind=excluded.kind,
                        agent_type=excluded.agent_type,last_seq=excluded.last_seq""",
                                (aid, host, source, sid, parent_id if is_sub else (str(ev.get("parent") or "")[:120] or (row or {}).get("parent") or ""), name, cwd, model, status, tool_calls,
                                 json.dumps(detail, ensure_ascii=False), now, now, pid, json.dumps(term), sub_kind, agent_type, new_seq))
                if not is_sub and kind in ("start", "prompt", "tool", "tool_done", "waiting", "stop"):
                    db.execute("UPDATE coding_agents SET last_work=? WHERE id=?", (now, aid))
                if feed or archived_detail:
                    db.execute("UPDATE coding_agents SET feed_turn=?, feed_start=? WHERE id=?", (feed_turn, feed_start, aid))
        if term.get("pty_id") and not is_sub:
            try:
                import jb_pty
                jb_pty.PTY.link_agent_id(term["pty_id"], aid)
            except Exception:
                pass
            # Retire the initial PTY placeholder row (code:<host>:<source>:<pty_id>) once the real hook session takes over.
            ph_id = "code:%s:%s:%s" % (host, source, term["pty_id"])
            if ph_id != aid:
                self.store.exec("UPDATE coding_agents SET status='ended' WHERE id=? AND status<>'ended'", (ph_id,))
        if is_sub and ev.get("ends_with_parent"):
            self.store.exec("UPDATE coding_agents SET ends_with_parent=1 WHERE id=?", (aid,))
        # Subagents from harnesses that send no stop signal (flagged ends_with_parent) close with the parent's
        # turn. Others (Claude Code sends SubagentStop) keep running after the parent's turn ends: background
        # subagents outlive it. A session that ends closes all of them.
        if not is_sub and kind == "stop":
            self.store.exec("UPDATE coding_agents SET status='done',last_activity=? WHERE parent=? AND kind='subagent' "
                            "AND ends_with_parent=1 AND status IN ('running','waiting')", (now, aid))
        elif not is_sub and kind == "end":
            self.store.exec("UPDATE coding_agents SET status='done',last_activity=? WHERE parent=? AND kind='subagent' "
                            "AND status IN ('running','waiting')", (now, aid))
        try:
            from jb_push import WAKE
            WAKE.set()
        except Exception:
            pass
        if not is_sub:
            if kind == "stop":
                self.store.exec("UPDATE coding_agents SET unread=1 WHERE id=?", (aid,))
            elif kind == "prompt":
                # A session that starts new work is shown again, even after an X: working sessions always list.
                self.store.exec("UPDATE coding_agents SET unread=0, archived=0 WHERE id=?", (aid,))
            psid_real = str(ev.get("provider_session_id") or "").strip()[:120]
            if psid_real:
                self.store.exec("UPDATE coding_agents SET provider_session_id=? WHERE id=?", (psid_real, aid))
            perm = _clip(ev.get("permission"), 40)
            if perm and not ev.get("structured"):     # terminal session: the harness reports its own live mode
                import jb_adapters
                modes = [{"id": i, "label": l} for i, l in jb_adapters.PERMISSION_MODES.get(source, [])]
                self.store.exec("UPDATE coding_agents SET permission=?, permission_modes_json=? WHERE id=?",
                                (perm, json.dumps(modes), aid))
            profile = str(ev.get("claude_profile") or "").lower()
            if source == "claude" and profile in (profiles.PRIMARY, profiles.SECONDARY) and host in self._claude_profile_hosts():
                self.store.exec("UPDATE coding_agents SET claude_profile=? WHERE id=? AND claude_profile=''", (profile, aid))
            if isinstance(ev.get("slash_commands"), list) and ev["slash_commands"]:
                self.store.exec("UPDATE coding_agents SET slash_commands_json=? WHERE id=?",
                                (json.dumps(ev["slash_commands"][:40], ensure_ascii=False), aid))
            try:
                import jb_stream
                jb_stream.BUS.publish("agents.changed", {"id": aid, "event": kind, "status": status}, agent_id=aid)
            except Exception:
                pass
        elif is_sub:
            import jb_stream
            jb_stream.BUS.publish("agents.changed", {"id": aid, "event": kind, "status": status}, agent_id=aid)
        if pid and not is_sub and not ev.get("structured"):
            # Retire the adopted pid placeholder of this session: same pid, or (Codex runs two app-server children,
            # so the pids can differ) the same Kitty window.
            win, sock = str(ev.get("kitty_window_id") or ""), str(ev.get("kitty_listen_on") or "")
            twins = ["code:%s:%s:pid%s" % (host, source, pid)]
            if win and sock:
                twins += [r["id"] for r in self.store.rows(
                    """SELECT id,terminal_json FROM coding_agents WHERE host=? AND source=? AND status<>'ended'
                       AND substr(session_id,1,3)='pid' AND id<>?""", (host, source, aid))
                    if (lambda t: str(t.get("kitty_window_id") or "") == win and str(t.get("kitty_listen_on") or "") == sock)(
                        json.loads(r["terminal_json"] or "{}"))]
            for placeholder in dict.fromkeys(twins):
                if aid == placeholder:
                    continue
                previous = self.store.one("SELECT sidebar_kept,pinned,pin_order,archived FROM coding_agents WHERE id=? AND status<>'ended'", (placeholder,))
                if previous:
                    self.store.exec("""UPDATE coding_agents SET sidebar_kept=max(sidebar_kept,?), pinned=max(pinned,?),
                                       pin_order=max(pin_order,?), archived=max(archived,?) WHERE id=?""",
                                    (previous["sidebar_kept"], previous["pinned"], previous["pin_order"], previous["archived"], aid))
                    self.store.exec("UPDATE coding_agents SET status='ended',archived=1,pinned=0 WHERE id=?", (placeholder,))
        if kind in ("stop", "end") and not is_sub:       # one compact session record in Shared Memory (no model call)
            try:
                import jb_sharedmem
                last = text if kind == "stop" else ""
                last = last or next((d[2:] for d in reversed(detail) if d.startswith("✓ ")), "") or \
                    next((d[2:] for d in reversed(detail) if d.startswith("› ")), "")
                jb_sharedmem.record_session(self.store, {"id": aid, "cwd": cwd, "source": source, "model": model, "host": host,
                                                         "session_id": sid, "provider_session_id": psid_real or (row or {}).get("provider_session_id") or ""}, last, str(ev.get("branch") or ""))
            except Exception:
                pass
        if want_title:
            _TITLED.add(aid)
            threading.Thread(target=self.coding_generate_title,
                             args=(aid, _text(ev.get("text"), 4000), folder_name), daemon=True).start()
        return {"ok": True, "id": aid, "status": status, "kind": sub_kind, "parent": parent_id if is_sub else ""}

    def coding_nodes(self, include_idle=True, tree=False, agent_id=None):
        """Coding agents plus their subagents. Subagent rows follow their parent; `tree` nests them
        under it as `child_nodes`. Finished subagents stay listed for SUB_DONE_SHOW."""
        self._coding_table()
        now = time.time()
        flat, hidden = [], set()
        if agent_id:
            rows = self.store.rows("SELECT * FROM coding_agents WHERE id=? OR parent=? ORDER BY last_activity DESC",
                                   (agent_id, agent_id))
        else:
            rows = self.store.rows("""SELECT * FROM coding_agents WHERE archived=0 AND
                    (sidebar_kept=1 OR pinned=1 OR last_activity>? OR id IN (
                        SELECT parent FROM coding_agents WHERE kind='subagent' AND
                        ((status='running' AND last_activity>?) OR (status='waiting' AND last_activity>?))))
                    ORDER BY last_activity DESC""",
                                   (now - max(STALE_WAITING, SHOW_IDLE), now - STALE_RUNNING, now - STALE_WAITING))
        # A parent with a subagent still working stays listed, however long the parent itself has been idle.
        working_parents = {r["parent"] for r in rows if r.get("kind") == "subagent" and r["parent"] and (
            (r["status"] == "running" and now - r["last_activity"] <= STALE_RUNNING) or
            (r["status"] == "waiting" and now - r["last_activity"] <= STALE_WAITING))}
        parents = {r["id"]: r for r in rows if r.get("kind") == "coding"}
        usage = {}
        identities = {}
        for r in rows:
            if r.get("archived") or (r["status"] == "ended" and not r["sidebar_kept"]) or r.get("kind") == "subagent":
                continue
            provider_id = r.get("provider_session_id") or r["session_id"]
            if provider_id.startswith(("thr_", "pid")):
                continue
            key = (r["host"], r["source"], provider_id)
            active = int(r["status"] in ("running", "waiting"))
            managed = int("joebro-structured" in (r.get("terminal_json") or ""))
            # A native resume can have the same provider ID as yesterday's managed
            # thread. Actions must follow the actual, current transport.
            term = json.loads(r.get("terminal_json") or "{}")
            fresh = active and now - r["last_activity"] <= (STALE_WAITING if r["status"] == "waiting" else STALE_RUNNING)
            terminal = not managed and r["status"] != "ended" and bool(term.get("kitty_window_id") or term.get("tmux_pane"))
            rank = (fresh, r["last_activity"] if fresh or terminal else 0,
                    r["sidebar_kept"], r["pinned"], managed, r["last_activity"])
            if key not in identities or rank > identities[key][0]:
                identities[key] = (rank, r["id"])
        for r in rows:
            # X hides a session, but one that is working always shows. A cleared subagent stays cleared: its
            # status can lag (a stop that never arrived), and the app only offers Clear on finished ones.
            if int(r.get("archived") or 0) == 1 and (r["status"] not in ("running", "waiting") or r.get("kind") == "subagent"):
                hidden.add(r["id"])
                continue
            age = now - r["last_activity"]
            status = r["status"]
            is_sub = r.get("kind") == "subagent"
            provider_id = r.get("provider_session_id") or r["session_id"]
            canonical = identities.get((r["host"], r["source"], provider_id))
            if not is_sub and canonical and canonical[1] != r["id"]:
                hidden.add(r["id"])
                continue
            pinned = bool(int(r.get("pinned") or 0))
            kept = bool(r["sidebar_kept"])
            # An adopted pid placeholder that never produced a line is not a conversation yet (T3 lists threads,
            # not processes): keep it out of the sidebar until its hooks give it content or the user opens it.
            if not is_sub and not pinned and not kept and r["id"] != agent_id and str(provider_id).startswith("pid") \
                    and status not in ("running", "waiting") and (r["detail_json"] or "[]") == "[]":
                hidden.add(r["id"])
                continue
            parent = parents.get(r["parent"]) if is_sub else None
            if parent and (parent["status"] == "ended" or
                           (r["ends_with_parent"] and parent["status"] in ("idle", "limited") and parent["last_activity"] >= r["last_activity"])):
                if status in ("running", "waiting"):
                    status = "done"
            if status == "running" and age > (STALE_SUB_RUNNING if is_sub else STALE_RUNNING):
                status = "stale"
            if status == "waiting" and age > STALE_WAITING:
                status = "idle"
            if (status == "ended" and r["id"] != agent_id and not pinned and not kept and r["id"] not in working_parents) or (is_sub and status == "done" and age > SUB_DONE_SHOW) or \
                    (is_sub and status in ("stale", "idle", "limited") and age > SUB_DONE_SHOW):
                hidden.add(r["id"])
                continue
            if r["id"] != agent_id and not is_sub and not pinned and not kept and status in ("idle", "stale", "limited") and r["id"] not in working_parents and (age > SHOW_IDLE or not include_idle):
                hidden.add(r["id"])
                continue
            detail = json.loads(r["detail_json"] or "[]")
            try:
                slash_cmds = json.loads(r.get("slash_commands_json") or "[]")
            except Exception:
                slash_cmds = []
            usage_key = (r["source"], r["host"], r["cwd"] if r["source"] == "opencode" else "", r["model"], r["claude_profile"])
            if usage_key not in usage:
                usage[usage_key] = self._agent_harness_state(r)
            flat.append({"id": r["id"], "kind": "subagent" if is_sub else "coding", "parent": r["parent"] or None,
                         "children": [], "agent_type": r.get("agent_type") or "", "subagents": {"total": 0, "live": 0},
                         "source": r["source"], "host": r["host"],
                         "claude_profile": r["claude_profile"] if r["host"] in self._claude_profile_hosts() else "",
                         "name": r["name"], "status": status, "busy": status in ("running", "waiting"),
                         "waiting": status == "waiting", "failed": False, "model": r["model"], "cwd": r["cwd"],
                         "started": _iso(r["started"]), "last_activity": _iso(r["last_activity"]),
                         "tool_calls": r["tool_calls"], "detail": [d.partition(TOOL_SEP)[0] for d in detail],
                         "detail_raw": detail,
                         "pid": int(r.get("pid") or 0),
                         "pinned": pinned, "sidebar_kept": kept,
                         "pin_order": r["pin_order"], "last_work": r["last_work"] or r["started"],
                         "unread": bool(int(r.get("unread") or 0)),
                         "provider_session_id": str(r.get("provider_session_id") or r.get("session_id") or ""),
                         "slash_commands": slash_cmds if isinstance(slash_cmds, list) else [],
                         "context": json.loads(r.get("context_json") or "{}"),
                         # Codex hooks use Claude's bypass spelling; the Codex picker uses full-access.
                         "permission": "full-access" if r["source"] == "codex" and r.get("permission") == "bypassPermissions"
                                       else r.get("permission") or "",
                         "effort": r.get("effort") or "",
                         **usage[usage_key],
                         "structured": '"joebro-structured"' in (r.get("terminal_json") or ""),
                         "queued": _queued(r),
                         # Sessions from before modes were recorded get their harness's standard list.
                         "permission_modes": json.loads(r.get("permission_modes_json") or "[]") or _default_modes(r.get("source")),
                         "terminal": json.loads(r.get("terminal_json") or "{}")})
        by_id = {n["id"]: n for n in flat}
        subs = [n for n in flat if n["kind"] == "subagent"]
        for n in subs:
            par = by_id.get(n["parent"])
            if par is not None and par["kind"] == "coding":
                par["children"].append(n["id"])
                par["subagents"]["total"] += 1
                par["subagents"]["live"] += 1 if n["busy"] else 0
        tops = [n for n in flat if n["kind"] == "coding" or n["parent"] not in by_id and n["parent"] not in hidden]
        tops.sort(key=lambda n: (not n["pinned"], n["pin_order"] if n["pinned"] else 0, -n["last_work"], n["id"]))
        if tree:
            for n in tops:
                n["child_nodes"] = [by_id[c] for c in n["children"]]
            return tops
        out = []
        for n in tops:
            out.append(n)
            out.extend(by_id[c] for c in n["children"])
        return out

    @staticmethod
    def _harness_state_key(source, host, cwd):
        suffix = "_" + hashlib.sha1(cwd.encode()).hexdigest()[:12] if source == "opencode" else ""
        return "harness_state_" + source + "_" + host + suffix

    def _agent_harness_state(self, row):
        if not hasattr(self, "pref"):
            return {"limits": {}, "effort_options": []}
        source, host, cwd = row["source"], row["host"], row["cwd"]
        model = (row["model"] or "").lower()
        state = self.pref(self._harness_state_key(source, host, cwd)) or {}
        options = {
            "claude": ["low", "medium", "high", "xhigh", "max"],
            "codex": ["low", "medium", "high", "xhigh"],      # until the model's own list (model/list) is known
        }.get(source, [])
        if source == "codex":
            options = self.pref("effort_options_codex_" + model) or options
        profile = (row.get("claude_profile") or "") if host in self._claude_profile_hosts() else ""
        scoped = "_" + profile if profile else ""
        limits = self.pref("usage_limits_" + source + "_" + host + scoped) or state.get("limits") or {}
        if source == "claude" and profile != profiles.SECONDARY and not limits:
            limits = self.pref("usage_limits_claude_" + host) or self.pref("usage_limits_claude") or {}
        if source == "agy":
            default_catalog = [model_id for model_id, _ in DEFAULT_MODELS["agy"]]
            models = state.get("models") or default_catalog
            family = model.rsplit("-", 1)[0]
            options = [level for level in ("none", "low", "medium", "high", "xhigh", "max")
                       if family + "-" + level in models]
            group = "claude" if model.startswith(("claude", "gpt")) else "gemini"
            limits = (state.get("limit_groups") or {}).get(group, {})
        if source == "opencode":
            variants = (state.get("variants") or {}).get(model.partition("#")[0]) or []
            options = ["default"] + [v for v in variants if v != "default"] if variants else []
            if model and not model.startswith("opencode-go/"):
                limits = {}
        return {"limits": _rolled_over(limits), "effort_options": options}

    def _schedule_harness_probes(self, nodes):
        if not hasattr(self, "set_pref"):
            return
        groups = {}
        for node in nodes:
            if node["kind"] != "coding" or node["source"] not in ("codex", "agy", "opencode") or not node["cwd"]:
                continue
            key = self._harness_state_key(node["source"], node["host"], node["cwd"])
            if key not in groups or node["last_work"] > groups[key]["last_work"]:
                groups[key] = node
        for key, node in groups.items():
            moment = time.monotonic()
            with self._HARNESS_PROBE_LOCK:
                interval = 8 if node["source"] == "codex" and node["busy"] else 30
                if moment - self._harness_probes.get(key, -1000) < interval:
                    continue
                self._harness_probes[key] = moment
            threading.Thread(target=self._probe_harness, args=(key, node), daemon=True).start()

    def _settle_codex_turn(self, row, completion):
        """Recover missed terminal stops without overwriting a hook received during the probe."""
        import jb_stream
        import jb_push
        at = completion.get("at", 0)
        notice = _clip(completion.get("notice"), 300)
        if at < row["last_work"] or at > time.time() + 5 or (row["status"] == "idle" and not notice):
            return
        status = "limited" if notice else "idle"
        aid = row["id"]
        with self._CODING_EVENT_LOCKS[hash(aid) % len(self._CODING_EVENT_LOCKS)], self.store.lock:
            db = self.store.db()
            with db:
                current = db.execute("SELECT detail_json FROM coding_agents WHERE id=? AND status=? AND last_activity=? AND last_work=?",
                                     (aid, row["status"], row["last_activity"], row["last_work"])).fetchone()
                if not current:
                    return
                lines = json.loads(current[0])
                if notice and lines[-1:] != ["⚠ " + notice]:
                    lines.append("⚠ " + notice)
                db.execute("UPDATE coding_agents SET status=?,detail_json=?,last_activity=?,last_work=?,unread=1 WHERE id=?",
                           (status, json.dumps(lines, ensure_ascii=False), at, at, aid))
                db.execute("UPDATE coding_agents SET status='done',last_activity=? WHERE parent=? AND kind='subagent' "
                           "AND ends_with_parent=1 AND status IN ('running','waiting') AND last_activity<=?", (at, aid, at))
        jb_stream.BUS.publish("agents.changed", {"id": aid, "event": "stop", "status": status}, agent_id=aid)
        jb_push.WAKE.set()

    def _probe_harness(self, key, node):
        import subprocess
        import jb_adapters
        import jb_stream
        import jb_harness_state
        source, host, cwd = node["source"], node["host"], node["cwd"]
        children = {}
        parents = {}
        if source == "codex":
            # Never settle managed adapters from another writer's rollout.
            parents = {r["session_id"]: r for r in self.store.rows(
                "SELECT id,session_id,status,last_activity,last_work FROM coding_agents WHERE kind='coding' "
                "AND source=? AND host=? AND length(session_id)=36 AND terminal_json NOT LIKE '%joebro-structured%' "
                "AND (status IN ('running','waiting') OR (status='idle' AND last_work>?))",
                (source, host, time.time() - 900))}
            children = {r["session_id"]: r["id"] for r in self.store.rows(
                "SELECT id,session_id FROM coding_agents WHERE kind='subagent' AND source=? AND host=? AND status IN ('running','waiting')",
                (source, host))}
        probe = jb_adapters.StructuredSession("probe", source, cwd, host=host)
        if not probe.ssh and not os.path.isdir(probe.cwd):
            probe.cwd = os.path.expanduser("~")
        request = {"harness": source, "cwd": cwd, "parent_ids": list(parents), "child_ids": list(children), "session_id": node["provider_session_id"]}
        proc = None
        try:
            with open(jb_harness_state.__file__, encoding="utf-8") as file:
                script = file.read()
            proc = probe._popen([probe._bin("python3") or "python3", "-c", script, json.dumps(request)], os.environ.copy(),
                                stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True)
            out, _ = proc.communicate(timeout=18)
            result = json.loads(out)
        except (OSError, ValueError, subprocess.SubprocessError):
            if proc and proc.poll() is None:
                proc.kill()
                proc.wait()
            return
        for sid, completion in result.pop("finished_parents", {}).items():
            if sid in parents:
                self._settle_codex_turn(parents[sid], completion)
        finished = result.pop("finished_children", [])
        for sid in finished:
            if sid in children:
                self.store.exec("UPDATE coding_agents SET status='done',last_activity=? WHERE id=? AND status IN ('running','waiting')",
                                (time.time(), children[sid]))
                jb_stream.BUS.publish("agents.changed", {"id": children[sid], "event": "subagent_stop"}, agent_id=children[sid])
        previous = self.pref(key) or {}
        incoming = {k: v for k, v in result.items() if v}
        if source == "codex" and incoming.get("limits_time", 0) < previous.get("limits_time", 0):
            return
        updated = dict(previous, **incoming)
        if updated != previous:
            self.set_pref(key, updated)
            jb_stream.BUS.publish("agents.changed", {"id": node["id"], "event": "harness_state"}, agent_id=node["id"])

    def coding_agent_records(self):
        """Nodes in the iOS/Mac agent-registry wire shape (kind=coding)."""
        nodes = self.coding_nodes()
        now = time.time()
        self._schedule_harness_probes([n for n in nodes if n["busy"] or now - n["last_work"] < 15 * 60])
        return self._records_from_nodes(nodes)

    def _resolve_coding_id(self, aid):
        """Follow a retired pid-placeholder id (code:host:source:pidN) to the real hook-fed
        session that replaced it, so an app tapping a stale card doesn't hit 'no such agent'."""
        self._coding_table()
        parts = str(aid or "").split(":", 3)
        if len(parts) == 4 and parts[0] == "code":
            _, host, source, sid = parts
            if sid.startswith("pid") and sid[3:].isdigit():
                pid = int(sid[3:])
                hit = self.store.one(
                    """SELECT id FROM coding_agents
                       WHERE host=? AND source=? AND pid=? AND kind='coding' AND status<>'ended'
                         AND instr(terminal_json, 'joebro-structured')=0
                       ORDER BY last_activity DESC LIMIT 1""", (host, source, pid))
                if hit:
                    return hit["id"]
        return aid

    def coding_models_for(self, source, current=""):
        """Model choices for one coding-agent harness: presets + any models recently seen for it."""
        seen, out = set(), []
        def add(mid, label=""):
            mid = str(mid or "").strip()
            if not mid or mid.lower() in seen:
                return
            seen.add(mid.lower())
            out.append({"id": mid, "label": label or mid.split("/")[-1]})
        if current:
            preset_label = dict(DEFAULT_MODELS.get(source, ())).get(current, "")
            add(current, preset_label)
        for mid, label in DEFAULT_MODELS.get(source, ()):
            add(mid, label)
        try:
            self._coding_table()
            for r in self.store.rows(
                    "SELECT DISTINCT model FROM coding_agents WHERE source=? AND model<>'' ORDER BY last_activity DESC LIMIT 12", (source,)):
                add(r["model"])
        except Exception:
            pass
        return out

    def coding_agent_detail(self, aid, tail=0):
        aid = self._resolve_coding_id(aid)
        nodes = self.coding_nodes(agent_id=aid)
        node = next((n for n in nodes if n["id"] == aid), None)
        if not node:
            return None
        recs = self._records_from_nodes(nodes)
        rec = next((r for r in recs if r["id"] == aid), None)
        if not rec:
            return None
        pages = self.store.rows("""SELECT content,seq FROM coding_transcript_pages WHERE agent_id=?
                                  UNION ALL SELECT detail_json AS content, NULL AS seq FROM coding_agents WHERE id=?
                                  ORDER BY seq""", (aid, aid))
        # SQLite sorts the tail's NULL sequence first.
        if pages and pages[0]["seq"] is None:
            pages.append(pages.pop(0))
        transcript = [line for page in pages for line in json.loads(page["content"])]
        self._schedule_harness_probes([node])
        rec["result"] = "\n".join(node["detail"])
        rec["child_agents"] = [r for r in recs if r["parent_id"] == aid]
        rec["messages"] = self._tidy_approvals([m for m in (self._detail_message(line, node["last_activity"]) for line in transcript) if m],
                                               bool(node["waiting"]))
        # T3 pages a thread: the apps poll the recent tail (a long thread was ~750 KB per tool event) and
        # fetch older history only when asked. messages_total says how much there is.
        rec["messages_total"] = len(rec["messages"])
        if tail and len(rec["messages"]) > tail:
            rec["messages"] = rec["messages"][-tail:]
        rec["waiting"] = bool(node["waiting"])
        rec["can_send"] = node["status"] != "ended"
        rec["can_end"] = node["status"] != "ended"
        rec["available_models"] = self.coding_models_for(node["source"], node.get("model") or "")
        pending = next((d[2:] for d in reversed(node["detail"]) if d.startswith("⏸")), "") if node["waiting"] else ""
        rec["pending_approval"] = pending or ("needs your approval" if node["waiting"] else "")
        term = node.get("terminal") or {}
        pty_sess = self._coding_pty(row={"id": aid, "terminal_json": term, "pid": None})
        rec["is_pty"] = bool(pty_sess or term.get("pty_id"))
        rec["pty_running"] = bool(pty_sess and pty_sess.running)
        if pty_sess:
            rec["branch"] = pty_sess.branch
            rec["worktree"] = pty_sess.worktree
        # A question or menu on its screen: the apps show it as buttons (only looked for while it waits on you).
        rec["prompt"] = self.coding_prompt(aid) if node["status"] in ("waiting", "running") and node["waiting"] else None
        return rec

    def _records_from_nodes(self, nodes):
        # Use the same heartbeat as the host picker. A successful terminal probe
        # also establishes reachability for computers without a polling node.
        hosts = {h["id"]: h["up"] for h in self.night_hosts()} if hasattr(self, "night_hosts") else {}
        # Heartbeats live in memory. On a broker restart a recent sequenced terminal
        # hook is evidence of contact until the first reachability check finishes.
        if not hasattr(self.store, "_terminal_hosts") and hosts and not all(hosts.values()):
            for row in self.store.rows("SELECT DISTINCT host FROM coding_agents WHERE last_seq>0 AND last_work>? "
                                       "AND status IN ('running','waiting') AND terminal_json NOT LIKE '%joebro-structured%'",
                                       (time.time() - 45,)):
                hosts[row["host"]] = True
        probe_at, known, down = getattr(self.store, "_terminal_hosts", (0, set(), set()))
        if time.monotonic() - probe_at < 90:
            hosts.update({host: host not in down for host in known | down})
        recs = []
        for n in nodes:
            host_up = hosts.get(n["host"])
            live = n["busy"] and host_up is not False
            sub = n["kind"] == "subagent"
            label = SOURCES.get(n["source"], n["source"])
            name = n["name"]
            if re.match(r"^New session - \d{4}-", name or "") or not name:   # OpenCode's placeholder title
                name = os.path.basename(str(n["cwd"] or "").rstrip("/")) or label
            term = n.get("terminal") or {}
            recs.append({
                "id": n["id"], "kind": n["kind"],
                "task_title": name if sub else _task_title(n, name, label),
                "folder": os.path.basename(str(n["cwd"] or "").rstrip("/")),
                "title": (" · ".join(filter(None, (label, n.get("claude_profile", "").capitalize(), name)))) if not sub else name,
                "open": not sub and n["status"] in ("idle", "running", "waiting", "limited"),
                "agent_type": n["agent_type"], "children": n["children"],
                "subagent_count": n["subagents"]["total"], "subagent_live": n["subagents"]["live"],
                "status": n["status"] if n["status"] != "idle" else "done", "limited": n["status"] == "limited", "live": live,
                "progress": ("Needs you — " if n["waiting"] else "") + (n["detail"][-1] if n["detail"] else _where(n["host"]).strip()),
                "session_id": "", "model": n["model"], "ref_id": "", "parent_id": n["parent"] or "",
                "created_at": n["started"], "started_at": n["started"],
                "finished_at": "" if live else n["last_activity"], "error": "",
                "cancel_requested": False, "host": n["host"], "host_up": host_up, "source": n["source"], "cwd": n["cwd"],
                "pid": int(n.get("pid") or 0),
                "pinned": bool(n.get("pinned")), "sidebar_kept": n["sidebar_kept"],
                "pin_order": n["pin_order"], "last_work": n["last_work"],
                "unread": bool(n.get("unread")),
                "provider_session_id": n.get("provider_session_id") or "",
                "slash_commands": n.get("slash_commands") or [],
                "context": n.get("context") or {}, "limits": n.get("limits") or {},
                "permission": n.get("permission") or "", "permission_modes": n.get("permission_modes") or [],
                "effort": n.get("effort") or "", "effort_options": n.get("effort_options") or [],
                "structured": bool(n.get("structured")),
                "queued": n.get("queued") or [],
                "claude_profile": n.get("claude_profile") or "",
                # Lets the Mac jump straight to the terminal window a session lives in.
                "terminal": {k: str(term[k]) for k in ("kitty_window_id", "kitty_listen_on", "tmux_pane", "term") if term.get(k)},
                "is_pty": bool(term.get("pty_id")),
                "result": "\n".join(n["detail"][-6:]), "tool_calls": n["tool_calls"]})
        return recs

    @staticmethod
    def _tidy_approvals(msgs, waiting):
        """One approval card per request, live only while it's pending; answered ones
        become a quiet event ("Approved: Write"), and the answer isn't shown as a typed message."""
        out = []
        for i, m in enumerate(msgs):
            if m["role"] == "user" and m["content"] in ("approved from phone", "denied from phone"):
                verdict = "Approved" if m["content"].startswith("approved") else "Denied"
                prev = next((o for o in reversed(out) if o["role"] in ("approval", "event")), None)
                if prev and prev["role"] == "approval":
                    what = re.sub(r"^(approve|needs your approval:?)\s*", "", prev["content"], flags=re.I)
                    prev.update(role="event", content="%s%s" % (verdict, (": " + what) if what and "permission" not in what else ""))
                else:
                    out.append(dict(m, role="event", content=verdict))
                continue
            if m["role"] == "approval" and out and out[-1]["role"] == "approval":
                if "permission" in m["content"].lower():   # generic follow-up to a specific request
                    continue
                out[-1] = m
                continue
            out.append(m)
        if not waiting:   # nothing pending: any leftover request was answered in the terminal
            # T3: an answered tool approval is just the tool row that follows it; only a question stays.
            out = [m for m in out if m["role"] != "approval" or m["content"].lower().startswith("question:")]
            for m in out:
                if m["role"] == "approval":
                    m.update(role="event", content="Asked: " + re.sub(r"^question:\s*", "", m["content"], flags=re.I))
        return out

    @staticmethod
    def _detail_message(line, when):
        """One hook-reported line as a chat message: user prompt, assistant reply, approval request or tool call."""
        mark = line[:1]
        role = {"›": "user", "✓": "assistant", "⏸": "approval", "⚠": "notice"}.get(mark, "tool")
        line, _, raw = line.partition(TOOL_SEP)
        content = line[2:] if role != "tool" else line
        if role == "tool" and raw:
            try:
                return {"role": "tool", "content": content, "created_at": when, "tool": json.loads(raw)}
            except ValueError:
                pass
        if role == "user":
            if raw:
                try:
                    meta = json.loads(raw)
                    return {"role": role, "content": content, "created_at": when,
                            "images": meta.get("images") or [], "message_id": meta.get("message_id") or ""}
                except (ValueError, AttributeError):
                    pass
            event = _harness_event(content)
            if event is not None:
                return {"role": "event", "content": event, "created_at": when} if event else None
            content = _clean_prompt(content)
            if not content:
                return None
        return {"role": role, "content": content, "created_at": when}

    def coding_agents_tool(self, body):
        args = self.parse_tool_args(body) if isinstance(body, str) else (body or {})
        if (args.get("action") or "list") == "detail":
            n = next((x for x in self.coding_nodes() if x["id"] == args.get("id")), None)
            return json.dumps(n, ensure_ascii=False) if n else "No coding agent with that id."
        nodes = self.coding_nodes()
        if not nodes:
            return "No linked coding agents active in the last few hours."
        lines = []
        for n in nodes:
            term = n["terminal"]
            where = ("kitty window %s" % term["kitty_window_id"]) if term.get("kitty_window_id") else (term.get("tmux_pane") or "terminal unknown")
            lines.append("- [%s] %s on %s · %s · %s · %d tools · last: %s · id=%s" % (
                n["status"], SOURCES.get(n["source"], n["source"]), n["host"], n["name"], where,
                n["tool_calls"], (n["detail"][-1] if n["detail"] else "-")[:140], n["id"]))
        return "Coding agents:\n" + "\n".join(lines)

    def _coding_pty(self, row):
        try:
            import jb_pty
            return jb_pty.PTY.find_for_row(row)
        except Exception:
            return None

    @staticmethod
    def _claude_profile_hosts():
        return {host.strip().lower() for host in os.environ.get("JOEBRO_CLAUDE_PROFILE_HOSTS", "").split(",")
                if HOST_RX.fullmatch(host.strip().lower())}

    def _claude_resume_profile(self, host, cwd, resume_id, requested):
        import subprocess
        import jb_adapters
        if not re.fullmatch(r"[a-zA-Z0-9-]{1,120}", resume_id):
            raise ValueError("Invalid Claude conversation ID")
        # Inspect only file existence on the host. Both profiles keep their credentials on that host.
        folders = [(profiles.PRIMARY, ".claude"), (profiles.SECONDARY, profiles.SECONDARY_DIR)]
        program = f"""import json, pathlib, sys
home = pathlib.Path.home()
print(json.dumps([name for name, folder in {folders!r}
                  if any((home / folder / 'projects').glob('*/' + sys.argv[1] + '.jsonl'))]))
"""
        probe = jb_adapters.StructuredSession("profile-probe", "claude", cwd, host=host)
        proc = None
        try:
            proc = probe._popen([probe._bin("python3") or "python3", "-c", program, resume_id], os.environ.copy(),
                                stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True)
            out, _ = proc.communicate(timeout=6)
            owners = json.loads(out)
        except (OSError, ValueError, subprocess.SubprocessError) as exc:
            if proc and proc.poll() is None:
                proc.kill()
                proc.wait()
            raise ValueError("Could not verify the Claude account on this Mac") from exc
        if not owners:
            raise ValueError("This conversation was not found in either Claude account on this Mac")
        if requested and requested not in owners:
            raise ValueError("This conversation belongs to the " + owners[0].capitalize() + " Claude account")
        return requested or owners[0]

    def coding_capabilities(self):
        """Fast single-call payload for the New Coding Agent UI: installed harnesses, models per harness,
        recent folders, and linked hosts."""
        import jb_pty
        harnesses = jb_pty.PTY.probe_harnesses()
        models = {h["id"]: self.coding_models_for(h["id"]) for h in harnesses}
        hosts = []
        try:
            hosts = self.night_hosts()
        except Exception:
            pass
        if not hosts:
            hosts = [{"id": self._local_host_slug(), "label": "This Mac", "up": True}]
        if sys.platform == "darwin":       # a backend on the user's Mac (prod): its own machine reads "This Mac"
            for h in hosts:
                if h.get("local"):
                    h["label"] = "This Mac"
        folders = []
        seen = set()
        try:
            import jb_sharedmem
            for s in jb_sharedmem.recent_sessions(self.store, None, 40):
                p = str(s.get("repo") or "").strip()
                if p and p not in seen and not p.startswith("/tmp/") and "/scratchpad" not in p:
                    seen.add(p)
                    folders.append({"path": p, "host": s.get("host") or "", "agent": s.get("agent") or "",
                                    "branch": s.get("branch") or "", "at": s.get("at") or ""})
        except Exception:
            pass
        self._coding_table()
        for r in self.store.rows("SELECT DISTINCT cwd, host, source FROM coding_agents WHERE cwd<>'' ORDER BY last_activity DESC LIMIT 30"):
            p = str(r.get("cwd") or "").strip()
            if p and p not in seen and not p.startswith("/tmp/") and "/scratchpad" not in p:
                seen.add(p)
                folders.append({"path": p, "host": r.get("host") or "", "agent": r.get("source") or "", "branch": "", "at": ""})
        return {
            "ok": True,
            "local_host": self._local_host_slug(),
            "harnesses": harnesses,
            "models": models,
            "hosts": hosts,
            "folders": folders[:20],
            "permission_modes": self.permission_modes(),
            **({"claude_profile_hosts": sorted(self._claude_profile_hosts())} if self._claude_profile_hosts() else {}),
            "active_ptys": len(jb_pty.PTY.list_sessions()),
        }

    def coding_start_pty(self, body):
        """Directly spawn a coding agent in a backend-owned PTY (T3 Code architecture) so macOS & iOS
        start agents instantaneously without shooting blindly at Kitty/tmux."""
        import jb_pty
        self._coding_table()
        args = body if isinstance(body, dict) else {}
        harness = str(args.get("agent") or args.get("harness") or "claude").strip().lower()
        if harness == "any":
            probed = jb_pty.PTY.probe_harnesses()
            harness = next((h["id"] for h in probed if h["installed"]), "claude")
        if harness not in SOURCES:
            raise ValueError("unknown harness: %s" % harness)
        repo = str(args.get("repo") or args.get("cwd") or "").strip()
        resume_id = ""
        resume_row = None
        raw_resume = args.get("resume")
        if isinstance(raw_resume, str) and raw_resume.strip() not in ("", "true", "false"):
            rid = raw_resume.strip()
            row = self.store.one("SELECT * FROM coding_agents WHERE id=?", (rid,)) if rid.startswith("code:") else None
            if not row:
                row = self.store.one("""SELECT * FROM coding_agents WHERE session_id=? AND source=? AND host=?
                                      ORDER BY last_activity DESC LIMIT 1""",
                                     (rid, harness, str(args.get("host") or self._local_host_slug()).lower()))
            if not row and not rid.startswith("code:"):
                requested_host = str(args.get("host") or self._local_host_slug()).lower()
                row = self.store.one("""SELECT * FROM coding_agents WHERE source=? AND host=? AND kind='coding'
                                      AND provider_session_id=? ORDER BY started LIMIT 1""", (harness, requested_host, rid))
            if row:
                resume_row = row
                repo = row["cwd"] or repo
                harness = row["source"] or harness
                # The harness's own session id (structured rows keep JoeBro's thr_ id in session_id).
                resume_id = row.get("provider_session_id") or row["session_id"]
                host = row.get("host") or str(args.get("host") or "").strip().lower()
                args = dict(args, host=host)
            else:
                try:
                    import jb_sharedmem
                    hit = next((x for x in jb_sharedmem.recent_sessions(self.store, None, 50) if x["id"] == rid or x["resume_id"] == rid), None)
                    if hit:
                        repo = repo or hit["repo"]
                        harness = hit["agent"] or harness
                        resume_id = hit["resume_id"]
                except Exception:
                    pass
                resume_id = resume_id or rid
        if not repo:
            raise ValueError("folder path is required")
        prompt = str(args.get("prompt") or "").strip()
        model = str(args.get("model") or (resume_row or {}).get("model") or "").strip()
        permission = str(args.get("permission") or (resume_row or {}).get("permission") or "edits").strip()
        worktree = bool(args.get("worktree"))
        cols = int(args.get("cols") or jb_pty.DEFAULT_COLS)
        rows = int(args.get("rows") or jb_pty.DEFAULT_ROWS)
        host = str(args.get("host") or "").strip().lower()
        local_host = self._local_host_slug()
        if not host or not HOST_RX.match(host) or host in ("local", "this-mac"):
            host = local_host

        requested_profile = str(args.get("claude_profile") or "").lower()
        profile = (resume_row or {}).get("claude_profile") or ""
        profiles_enabled = harness == "claude" and host in self._claude_profile_hosts()
        if not profiles_enabled:
            profile = ""
        if requested_profile and (not profiles_enabled or requested_profile not in (profiles.PRIMARY, profiles.SECONDARY)):
            raise ValueError("Claude account selection is unavailable on this host")
        if requested_profile and profile and requested_profile != profile:
            raise ValueError("This conversation belongs to the " + profile.capitalize() + " Claude account")
        if profiles_enabled and not profile:
            profile = self._claude_resume_profile(host, repo, resume_id, requested_profile) if resume_id else requested_profile or profiles.PRIMARY
        if profile and str(args.get("transport") or "structured").lower() == "pty":
            raise ValueError("Claude account selection uses managed sessions")

        store = self.store
        use_structured = str(args.get("transport") or "structured").lower() != "pty"

        if use_structured:
            import jb_adapters, jb_stream
            if resume_row and resume_row["status"] == "ended" and self._back_to_terminal(resume_row):
                resume_row = self._coding_row(resume_row["id"])     # still open there: no takeover
            if resume_row and resume_row["status"] != "ended":
                aid = resume_row["id"]
                running = jb_adapters.ADAPTERS.get(aid)
                if running and running.running and profile and (running.account_profile or profiles.PRIMARY) != profile:
                    raise ValueError("This conversation is already open under the " +
                                     (running.account_profile or profiles.PRIMARY).capitalize() + " Claude account")
                if profile and not resume_row.get("claude_profile"):
                    self.store.exec("UPDATE coding_agents SET claude_profile=? WHERE id=?", (profile, aid))
                    resume_row["claude_profile"] = profile
                if '"joebro-structured"' in (resume_row.get("terminal_json") or "") and not self._back_to_terminal(resume_row):
                    sess = self._revive_structured(resume_row)
                else:
                    sess = None
                self.store.exec("UPDATE coding_agents SET archived=0,sidebar_kept=1 WHERE id=?", (aid,))
                if prompt:
                    self.coding_send(aid, prompt)
                jb_stream.BUS.publish("agents.changed", {"id": aid, "event": "start"}, agent_id=aid)
                return {"ok": True, "started": True, "agent_id": aid, "harness": harness,
                        "cwd": repo, "provider_session_id": resume_id}
            if resume_id.startswith("thr_"):
                raise ValueError("This agent never received a provider session ID")
            tid = resume_row["session_id"] if resume_row else "thr_" + uuid.uuid4().hex[:10]
            aid = "code:%s:%s:%s" % (host, harness, tid)
            _on_adapter_event, _on_adapter_exit = self._adapter_callbacks(harness, host, {"aid": aid})

            def register(sess):
                now = time.time()
                name = os.path.basename(sess.cwd.rstrip("/")) or SOURCES[harness]
                term = _structured_term(sess.id, resume_row)
                store.exec("""INSERT INTO coding_agents(id,host,source,session_id,name,cwd,model,status,started,last_activity,
                              terminal_json,provider_session_id,slash_commands_json,effort,sidebar_kept,last_work,claude_profile,
                              permission,permission_modes_json)
                              VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?,1,?,?,?,?)
                              ON CONFLICT(id) DO UPDATE SET status=excluded.status, archived=0, sidebar_kept=1, last_work=excluded.last_work, pid=0, cwd=excluded.cwd,
                                model=excluded.model, last_activity=excluded.last_activity, terminal_json=excluded.terminal_json,
                                provider_session_id=excluded.provider_session_id, slash_commands_json=excluded.slash_commands_json,
                                claude_profile=excluded.claude_profile, permission=excluded.permission,
                                permission_modes_json=excluded.permission_modes_json""",
                           (aid, host, harness, sess.id, name, sess.cwd, model, "running" if prompt else "idle",
                            now, now, json.dumps(term), resume_id, json.dumps(sess.slash_commands), sess.effort, now, profile,
                            sess.permission, json.dumps(sess.permission_modes)))

            sess = jb_adapters.ADAPTERS.spawn(
                harness=harness, cwd=repo, prompt=prompt, model=model, effort=(resume_row or {}).get("effort") or "",
                permission=permission, resume_id=resume_id, host=host, tid=tid, agent_id=aid, on_registered=register,
                account_profile=profile,
                on_event=_on_adapter_event, on_exit=_on_adapter_exit,
            )
            try:
                from jb_push import WAKE
                WAKE.set()
            except Exception:
                pass
            self.store.exec("UPDATE coding_agents SET sidebar_kept=1,archived=0,last_work=? WHERE id=?", (time.time(), aid))
            jb_stream.BUS.publish("agents.changed", {"id": aid, "event": "start", "status": "running" if prompt else "idle"}, agent_id=aid)
            return {
                "ok": True,
                "started": True,
                "agent_id": aid,
                "thread_id": sess.id,
                "provider_session_id": sess.provider_session_id,
                "pid": sess.pid,
                "harness": harness,
                "cwd": sess.cwd,
                "branch": sess.branch,
                "slash_commands": sess.slash_commands,
                "detail": "%s %s in %s" % ("Resumed" if resume_id else "Started", SOURCES[harness], sess.cwd),
            }

        def _on_pty_exit(sess):
            now = time.time()
            aid_to_end = sess.agent_id or ("code:%s:%s:%s" % (host, harness, sess.pty_id))
            try:
                store.exec("UPDATE coding_agents SET status='ended', last_activity=? WHERE id=? AND status<>'ended'", (now, aid_to_end))
                store.exec("UPDATE coding_agents SET status='done', last_activity=? WHERE parent=? AND kind='subagent' AND status IN ('running','waiting')", (now, aid_to_end))
                from jb_push import WAKE
                WAKE.set()
            except Exception:
                pass

        sess = jb_pty.PTY.spawn(
            harness=harness,
            cwd=repo,
            prompt=prompt,
            model=model,
            permission=permission,
            resume_id=worktree and "" or resume_id,
            worktree=worktree,
            cols=cols,
            rows=rows,
            on_exit=_on_pty_exit,
        )
        aid = "code:%s:%s:%s" % (host, harness, sess.pty_id)
        jb_pty.PTY.link_agent_id(sess.pty_id, aid)
        now = time.time()
        name = os.path.basename(sess.cwd.rstrip("/")) or SOURCES[harness]
        detail = ["› " + _text(prompt, 32000)] if prompt else []
        term = {"pty_id": sess.pty_id, "term": "joebro-pty"}
        self.store.exec("""INSERT OR REPLACE INTO coding_agents(id,host,source,session_id,parent,name,cwd,model,status,tool_calls,detail_json,
                started,last_activity,pid,terminal_json,kind,agent_type,last_seq,archived) VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,0)""",
                        (aid, host, harness, sess.pty_id, "", name, sess.cwd, model, "running" if prompt else "idle", 0,
                         json.dumps(detail, ensure_ascii=False), now, now, sess.pid, json.dumps(term), "coding", "", 0))
        try:
            from jb_push import WAKE
            WAKE.set()
        except Exception:
            pass
        try:
            import jb_stream
            jb_stream.BUS.publish("agents.changed", {"id": aid, "event": "start", "status": "running" if prompt else "idle"}, agent_id=aid)
        except Exception:
            pass
        return {
            "ok": True,
            "started": True,
            "agent_id": aid,
            "pty_id": sess.pty_id,
            "pid": sess.pid,
            "harness": harness,
            "cwd": sess.cwd,
            "branch": sess.branch,
            "worktree": sess.worktree,
            "detail": "%s %s in %s" % ("Resumed" if resume_id else "Started", SOURCES[harness], sess.cwd),
        }

    def coding_steer(self, aid):
        import jb_adapters
        aid = self._resolve_coding_id(aid)
        sess = jb_adapters.ADAPTERS.get(aid)
        if not sess or not sess.running:
            return self._steer_terminal(aid)
        try:
            return {"ok": True, "steered": sess.steer()}
        except (RuntimeError, OSError) as exc:
            return {"ok": False, "detail": str(exc)[:300]}

    def _steer_terminal(self, aid):
        """Send queued text now in a terminal Claude: its own "ctrl+enter to send now" (interrupts the turn and
        sends what's queued). tmux can't send ctrl+enter; Escape does the same there (Claude sends the queue)."""
        try:
            row = self._coding_row(aid)
        except ValueError as exc:
            return {"ok": False, "detail": str(exc)}
        if row["source"] != "claude":
            return {"ok": False, "detail": "send-now works for Claude terminals and agents JoeBro runs"}
        term = self._coding_terminal(row)
        if not term:
            return {"ok": False, "detail": "this agent isn't in a terminal JoeBro can drive"}
        key = "escape" if str(term.get("kind") or "") == "tmux" else "ctrl+enter"
        r = self._agent_control("agent_send_keys", {"session_id": term["session_id"], "host": row["host"], "keys": key})
        if r.get("error"):
            return {"ok": False, "detail": str(r["error"])[:300]}
        return {"ok": True, "steered": max(1, len(_TYPED.get(row["id"], [])))}

    def coding_cancel(self, aid):
        """App 'Stop' on a coding agent: interrupt the current turn (Escape in PTY or Kitty/tmux)."""
        aid = self._resolve_coding_id(aid)
        self._coding_table()
        row = self.store.one("SELECT * FROM coding_agents WHERE id=?", (aid,))
        if not row:
            return {"ok": False, "detail": "no such coding agent"}, 404
        try:
            import jb_adapters
            asess = jb_adapters.ADAPTERS.get(aid) or jb_adapters.ADAPTERS.get(row["session_id"])
            if asess and asess.running:
                asess.interrupt()
                return {"ok": True, "detail": "Interrupted"}, 200
        except Exception:
            pass
        pty_sess = self._coding_pty(row)
        if pty_sess and pty_sess.running:
            try:
                pty_sess.interrupt()
            except ValueError as exc:
                return {"ok": False, "detail": str(exc)}, 409
            self.coding_event({"source": row["source"], "host": row["host"], "session_id": row["session_id"],
                               "event": "stop", "text": "interrupted from JoeBro"})
            return {"ok": True, "detail": "Interrupted"}, 200
        try:
            term = self._coding_terminal(row)
        except ValueError as exc:
            return {"ok": False, "detail": str(exc)}, 409
        if not term:
            return {"ok": False, "detail": "Couldn't match that agent to a controllable terminal."}, 409
        sent = self._agent_control("agent_send_keys", {"session_id": term["session_id"], "host": row["host"], "keys": "escape"})
        if sent.get("error"):
            return {"ok": False, "detail": str(sent["error"])[:300]}, 502
        self.coding_event({"source": row["source"], "host": row["host"], "session_id": row["session_id"],
                           "event": "stop", "text": "interrupted from JoeBro"})
        return {"ok": True, "detail": "Interrupted"}, 200

    def coding_end(self, aid):
        """Cleanly terminate and close a coding agent session (PTY SIGTERM->SIGKILL, or external terminal/PID),
        and mark it ended in SQLite immediately."""
        aid = self._resolve_coding_id(aid)
        self._coding_table()
        row = self.store.one("SELECT * FROM coding_agents WHERE id=?", (aid,))
        if not row:
            return {"ok": False, "detail": "no such coding agent"}, 404
        ended_how = "marked ended"
        try:
            import jb_adapters
            asess = jb_adapters.ADAPTERS.get(aid) or jb_adapters.ADAPTERS.get(row["session_id"])
            if asess:
                asess.ending = True         # explicit End: not dormant
                asess.close(grace_s=1.5)
                ended_how = "closed session"
        except Exception:
            pass
        pty_sess = self._coding_pty(row)
        if pty_sess:
            pty_sess.close(grace_s=1.5)
            ended_how = "closed PTY"
        elif ended_how == "marked ended":
            # External terminal: try sending Ctrl+C / Ctrl+D via Agent Control, or SIGTERM local PID if owned.
            try:
                term = self._coding_terminal(row)
            except Exception:
                term = None
            if term:
                try:
                    self._agent_control("agent_send_keys", {"session_id": term["session_id"], "host": row["host"], "keys": "ctrl+c"})
                    ended_how = "signalled terminal"
                except Exception:
                    pass
            elif row.get("pid") and row.get("host") == self._local_host_slug():
                try:
                    import signal as _sig
                    os.kill(int(row["pid"]), _sig.SIGTERM)
                    ended_how = "signalled process"
                except OSError:
                    pass
        now = time.time()
        self.store.exec("UPDATE coding_agents SET status='ended', last_activity=? WHERE id=?", (now, aid))
        self.store.exec("UPDATE coding_agents SET status='done', last_activity=? WHERE parent=? AND kind='subagent' AND status IN ('running','waiting')", (now, aid))
        try:
            from jb_push import WAKE
            WAKE.set()
        except Exception:
            pass
        try:
            import jb_stream
            jb_stream.BUS.publish("agents.changed", {"id": aid, "event": "end", "status": "ended"}, agent_id=aid)
        except Exception:
            pass
        return {"ok": True, "id": aid, "status": "ended", "detail": "Session ended (%s)" % ended_how}, 200

    def coding_pin(self, aid, pinned=True):
        """Pin or unpin a coding agent thread in the sidebar."""
        aid = self._resolve_coding_id(aid)
        self._coding_table()
        with self._CODING_PIN_LOCK:
            row = self.store.one("SELECT pinned FROM coding_agents WHERE id=? AND kind='coding'", (aid,))
            if not row:
                raise ValueError("no such coding agent")
            if pinned and not row["pinned"]:
                pins = self.store.one("SELECT count(*) AS n,coalesce(max(pin_order),0) AS position FROM coding_agents WHERE pinned=1 AND archived=0")
                if pins["n"] >= 10:
                    raise ValueError("You can pin up to 10 agent sessions")
                self.store.exec("UPDATE coding_agents SET pinned=1,pin_order=?,sidebar_kept=1,archived=0 WHERE id=?",
                                (pins["position"] + 1, aid))
            elif not pinned:
                self.store.exec("UPDATE coding_agents SET pinned=0,pin_order=0 WHERE id=?", (aid,))
        import jb_stream
        jb_stream.BUS.publish("agents.changed", {"id": aid, "event": "pin", "pinned": bool(pinned)}, agent_id=aid)
        return {"ok": True, "id": aid, "pinned": bool(pinned)}

    def coding_reorder_pins(self, ids):
        self._coding_table()
        if not isinstance(ids, list) or not all(isinstance(aid, str) for aid in ids) or len(ids) != len(set(ids)):
            raise ValueError("Expected the pinned session IDs in order")
        with self._CODING_PIN_LOCK, self.store.lock:
            db = self.store.db()
            with db:
                current = {row["id"] for row in db.execute("SELECT id FROM coding_agents WHERE pinned=1 AND archived=0")}
                if set(ids) != current:
                    raise ValueError("Pinned sessions changed. Try reordering again.")
                db.executemany("UPDATE coding_agents SET pin_order=? WHERE id=?",
                               [(position, aid) for position, aid in enumerate(ids, 1)])
        import jb_stream
        jb_stream.BUS.publish("agents.changed", {"event": "pin_order"})
        return {"ok": True}

    def coding_delete(self, aid, end=False):
        """Hide a coding agent from the sidebar. Never deletes the session (it stays resumable) and only
        stops a live agent when end=True; explicitly resuming it reopens the row."""
        aid = self._resolve_coding_id(aid)
        self._coding_table()
        row = self.store.one("SELECT * FROM coding_agents WHERE id=?", (aid,))
        if not row:
            return {"ok": True, "id": aid, "deleted": True}
        if end and row["status"] != "ended":
            try:
                self.coding_end(aid)
            except Exception:
                pass
        provider = row["provider_session_id"] or row["session_id"]
        with self._CODING_PIN_LOCK:
            if row["kind"] == "coding" and not provider.startswith(("pid", "thr_")):
                self.store.exec("""UPDATE coding_agents SET archived=1,pinned=0,pin_order=0,unread=0
                                   WHERE host=? AND source=? AND kind='coding'
                                   AND coalesce(nullif(provider_session_id,''),session_id)=?""",
                                (row["host"], row["source"], provider))
            else:
                self.store.exec("UPDATE coding_agents SET archived=1,pinned=0,pin_order=0,unread=0 WHERE id=?", (aid,))
        try:
            import jb_stream
            jb_stream.BUS.publish("agents.changed", {"id": aid, "event": "delete"}, agent_id=aid)
        except Exception:
            pass
        return {"ok": True, "id": aid, "deleted": True}

    def coding_mark_read(self, aid):
        """Clear the unread completion indicator once the user views the thread."""
        aid = self._resolve_coding_id(aid)
        self._coding_table()
        self.store.exec("UPDATE coding_agents SET unread=0,sidebar_kept=1 WHERE id=? AND archived=0", (aid,))
        return {"ok": True, "id": aid, "unread": False}

    def substrate_status(self):
        """Clean overview of connected backend features + substrate items for Lean Settings."""
        self._coding_table()
        def _has_pref(*keys):
            return any(bool(str(self.pref(k) or "").strip()) for k in keys)

        email_on = _has_pref("email_address", "imap_host", "smtp_host")
        email_detail = str(self.pref("email_address") or "")
        if not email_on:
            try:
                erows = self.store.rows("SELECT * FROM email_sources")
                if erows:
                    email_on = True
                    email_detail = str(erows[0].get("address") or erows[0].get("label") or ("%d account(s)" % len(erows)))
            except Exception:
                pass

        cal_on = _has_pref("calendar_connection", "caldav_url", "calendar_url", "google_calendar_id")
        proactive_mode = str(self.pref("proactive_mode") or "off")
        push_devices = 0
        for tbl in ("push_devices", "push_start_tokens", "push_tokens"):
            try:
                r = self.store.one("SELECT COUNT(*) AS c FROM " + tbl)
                push_devices = max(push_devices, int((r or {}).get("c") or 0))
            except Exception:
                pass
        reminders_on = _has_pref("apple_reminders_connection", "reminders_last_sync")
        if not reminders_on:
            try:
                r = self.store.one("SELECT COUNT(*) AS c FROM apple_reminders")
                reminders_on = int((r or {}).get("c") or 0) > 0
            except Exception:
                pass
        health_on = _has_pref("health_last_sync")
        if not health_on:
            try:
                r = self.store.one("SELECT COUNT(*) AS c FROM health_daily")
                health_on = int((r or {}).get("c") or 0) > 0
            except Exception:
                pass
        mcps = []
        try:
            mcps = self.store.rows("SELECT id, name, enabled FROM mcp_servers ORDER BY name")
        except Exception:
            pass
        plugins = []
        try:
            plugins = self.plugin_list()
        except Exception:
            pass
        skills = []
        try:
            skills = self.store.rows("SELECT * FROM skills")
        except Exception:
            pass
        memory_count = 0
        for tbl in ("shared_facts", "shared_memory"):
            try:
                r = self.store.one("SELECT COUNT(*) AS c FROM %s WHERE status='active'" % tbl)
                memory_count = max(memory_count, int((r or {}).get("c") or 0))
            except Exception:
                pass
        machines = 1
        try:
            r = self.store.one("SELECT COUNT(*) AS c FROM devices")
            machines = max(1, int((r or {}).get("c") or 0))
        except Exception:
            pass

        connectors = [
            {"id": "email", "name": "Email", "connected": email_on, "detail": email_detail if email_on else "Not connected"},
            {"id": "calendar", "name": "Calendar (CalDAV)", "connected": cal_on, "detail": "Connected" if cal_on else "Not connected"},
            {"id": "reminders", "name": "Apple Reminders", "connected": reminders_on, "detail": "Synced from iPhone" if reminders_on else "Sync via iPhone app"},
            {"id": "health", "name": "Apple Health", "connected": health_on, "detail": "Synced from iPhone" if health_on else "Sync via iPhone app"},
            {"id": "push", "name": "Push & Dynamic Island", "connected": push_devices > 0, "detail": "%d device(s)" % push_devices if push_devices else "Pair iPhone to enable"},
        ]
        return {
            "ok": True,
            "connectors": connectors,
            "counts": {
                "mcps": len(mcps),
                "mcps_enabled": sum(1 for m in mcps if int(m.get("enabled") or 0)),
                "plugins": len(plugins),
                "plugins_enabled": sum(1 for p in plugins if p.get("enabled")),
                "skills": len(skills),
                "memories": memory_count,
                "machines": machines,
            },
            "personal_agent": {
                "model": str(self.pref("default_model") or self.pref("model") or ""),
                "provider": str(self.pref("default_endpoint_id") or self.pref("provider") or ""),
                "proactive_mode": proactive_mode,
                "briefing": bool(self.pref("briefing_enabled")),
            },
        }

    def coding_resize(self, aid, cols, rows):
        row = self._coding_row(aid)
        pty_sess = self._coding_pty(row)
        if not pty_sess or not pty_sess.running:
            raise ValueError("this agent is not running in a JoeBro PTY")
        pty_sess.resize(cols, rows)
        return {"ok": True, "cols": pty_sess.cols, "rows": pty_sess.rows}

    # ------------------------------------------------------------------ open-in-terminal reconcile
    def _agent_control(self, tool, args, timeout_ok=True):
        mcp = next((r for r in self.store.rows("SELECT * FROM mcp_servers WHERE enabled=1")
                    if "agent_control" in str(r.get("args") or "") or str(r.get("name") or "").lower() == "agent control"), None)
        if not mcp:
            raise ValueError("Agent Control is not enabled")
        ev = self.run_mcp_tool(mcp, tool, args)
        try:
            data = json.loads(ev.get("output") or "{}")
        except ValueError:
            data = {"error": str(ev.get("output"))[:300]}
        if ev.get("exit_code") and not data.get("error"):
            data["error"] = str(ev.get("output"))[:300]
        return data

    @staticmethod
    def _exact_match(row, s):
        if row["source"] == "claude" and s.get("claude_session_id") == row["session_id"]:
            return True
        if row.get("pid") and s.get("agent_type") == row["source"] and str(s.get("pid")) == str(row["pid"]):
            return True
        return False

    @staticmethod
    def _session_matches(row, s):
        if CodingAgentsMixin._exact_match(row, s):
            return True
        term = json.loads(row.get("terminal_json") or "{}")
        if term.get("tmux_pane") and s.get("kind") == "tmux" and s.get("session_id") == "tmux:" + str(term["tmux_pane"]) \
                and s.get("agent_type") == row["source"]:
            return True
        sock = str(term.get("kitty_listen_on") or "").replace("unix:", "")
        return bool(sock and str(s.get("socket")) == sock and str(s.get("window_id")) == str(term.get("kitty_window_id"))
                    and s.get("agent_type") == row["source"])

    def coding_reconcile_open(self):
        """A coding agent is listed only while it is open in a terminal: rows whose
        process/terminal is gone are ended; open agents that never sent a hook
        (started before the hooks existed) are adopted. Hosts that can't be
        reached are left alone rather than guessed about."""
        self._coding_table()
        data = self._agent_control("agent_list_sessions", {"host": "all", "filter_type": "all"})
        if data.get("error"):
            return {"ok": False, "error": data["error"]}
        sessions = [s for s in data.get("sessions") or [] if s.get("agent_type") in SOURCES]
        errs = data.get("host_errors") or []
        down = {str(e.get("host") if isinstance(e, dict) else e).split(":")[0].lower() for e in errs} \
            if isinstance(errs, list) else {str(k).lower() for k in errs}
        rows = self.store.rows("SELECT * FROM coding_agents WHERE status<>'ended' AND kind='coding' ORDER BY last_activity DESC")
        known = {s["host"] for s in data.get("sessions") or [] if s.get("host")}
        self.store._terminal_hosts = (time.monotonic(), known, down)
        # Real hook-fed rows claim their terminal before pid-placeholder rows and exited nested runs.
        rows.sort(key=lambda r: (str(r.get("session_id") or "").startswith("pid"), -(r.get("last_activity") or 0)))
        ended = adopted = 0
        claimed, matched_rows = set(), set()
        # Pass 0: JoeBro-owned PTY sessions on THIS host are reconciled directly against jb_pty.PTY (never need Kitty/tmux).
        # Remote-host PTYs (e.g. macOS LocalPtyManager talking to a Pi backend) fall through to Pass 1 (PID match).
        local_host = self._local_host_slug()
        import jb_adapters
        for row in rows:
            term = json.loads(row.get("terminal_json") or "{}")
            if term.get("term") == "joebro-structured":   # alive exactly while its adapter process runs
                was = dict(row, terminal_json=json.dumps(term.get("was") or {}))
                hit = term.get("was") and next((x for x in sessions if id(x) not in claimed and x.get("host") == row["host"]
                                                and self._session_matches(was, x)), None)
                if hit:
                    claimed.add(id(hit))
                sess = jb_adapters.ADAPTERS.get(term.get("adapter_id") or "")
                if not (sess and sess.running):
                    # Resumable threads go dormant (idle): the next message brings the harness back.
                    gone = "idle" if row.get("provider_session_id") and row["status"] != "ended" else "ended"
                    if gone == "idle" and row["status"] == "limited":
                        gone = "limited"     # still stopped by its limit: keep the red ! and the hand-over option
                    self.store.exec("UPDATE coding_agents SET status=? WHERE id=?", (gone, row["id"]))
                    ended += gone == "ended"
                matched_rows.add(row["id"])
                continue
            if term.get("pty_id"):
                sess = self._coding_pty(row)
                if sess and sess.running:
                    matched_rows.add(row["id"])
                elif row["host"] == local_host:
                    self.store.exec("UPDATE coding_agents SET status='ended' WHERE id=?", (row["id"],))
                    ended += 1
                    matched_rows.add(row["id"])
        # Pass 1: exact matches (claude_session_id or PID) so one live terminal never keeps exited child runs alive.
        for row in rows:
            if row["host"] in down or row["id"] in matched_rows:
                continue
            # A pid placeholder must not grab a terminal by pid before the real (hook-fed) row of that terminal has
            # had its turn in pass 2: Codex runs two app-server children, so the real row's pid can be the sibling.
            if str(row.get("session_id") or "").startswith("pid"):
                continue
            hit = next((s for s in sessions if id(s) not in claimed and s.get("host") == row["host"]
                        and self._exact_match(row, s)), None)
            if hit:
                claimed.add(id(hit))
                matched_rows.add(row["id"])
                _MISSES.pop(row["id"], None)
        # Pass 2: only match explicit terminal identities.
        for row in rows:
            if row["host"] in down or row["id"] in matched_rows:
                continue
            avail = [s for s in sessions if id(s) not in claimed and s.get("host") == row["host"]]
            hit = next((s for s in avail if self._session_matches(row, s)), None)
            if hit:
                claimed.add(id(hit))
                _MISSES.pop(row["id"], None)
                if str(hit.get("pid", "")).isdigit() and int(hit["pid"]) != (row.get("pid") or 0):
                    self.store.exec("UPDATE coding_agents SET pid=? WHERE id=?", (int(hit["pid"]), row["id"]))
            elif _missed_twice(row["id"]):
                self.store.exec("UPDATE coding_agents SET status='ended' WHERE id=?", (row["id"],))
                ended += 1
        now = time.time()
        for s in sessions:
            if id(s) in claimed or not HOST_RX.match(str(s.get("host") or "")):
                continue
            # Only adopt sessions in a terminal we can drive (Kitty/tmux). Bare processes are JoeBro's own
            # structured harnesses (run through the broker), -p/print runs or pickers: adopting them made the
            # ghost rows. Real terminal sessions arrive through their hooks with a real session id.
            if not s.get("controllable"):
                continue
            # The real session of this terminal, wrongly ended (e.g. a pid mix-up): bring it back, don't make a twin.
            if s.get("socket") and s.get("window_id"):
                lost = next((r for r in self.store.rows(
                    """SELECT id,source,session_id,pid,terminal_json FROM coding_agents WHERE host=? AND source=? AND status='ended'
                       AND kind='coding' AND substr(session_id,1,3)<>'pid' AND last_activity>? ORDER BY last_activity DESC LIMIT 20""",
                    (s["host"], s["agent_type"], time.time() - 12 * 3600))
                    if self._session_matches(r, s)), None)
                if lost:
                    self.store.exec("UPDATE coding_agents SET status='idle', pid=? WHERE id=?",
                                    (int(s["pid"]) if str(s.get("pid", "")).isdigit() else None, lost["id"]))
                    claimed.add(id(s))
                    adopted += 1
                    continue
            sid = s.get("claude_session_id") or ("pid%s" % s.get("pid"))
            aid = "code:%s:%s:%s" % (s["host"], s["agent_type"], sid)
            if self.store.one("SELECT id FROM coding_agents WHERE id=?", (aid,)):
                self.store.exec("UPDATE coding_agents SET status=CASE WHEN status='ended' THEN 'idle' ELSE status END WHERE id=?", (aid,))
                continue
            term = {"kitty_window_id": str(s.get("window_id"))} if s.get("window_id") else {}
            if s.get("socket"):
                term["kitty_listen_on"] = "unix:" + str(s["socket"])
            cwd = str(s.get("cwd") or "")
            self.store.exec("""INSERT INTO coding_agents(id,host,source,session_id,name,cwd,status,detail_json,started,last_activity,pid,terminal_json)
                VALUES(?,?,?,?,?,?,?,?,?,?,?,?)""", (aid, s["host"], s["agent_type"], sid, os.path.basename(cwd.rstrip("/")) or SOURCES[s["agent_type"]],
                                                    cwd, "idle", "[]", now, now, int(s["pid"]) if str(s.get("pid", "")).isdigit() else None, json.dumps(term)))
            adopted += 1
        return {"ok": True, "ended": ended, "adopted": adopted, "hosts_down": sorted(down)}

    # ------------------------------------------------------------------ command & control
    def _coding_row(self, aid):
        aid = self._resolve_coding_id(aid)
        self._coding_table()
        row = self.store.one("SELECT * FROM coding_agents WHERE id=?", (aid,))
        if not row or row["status"] == "ended":
            raise ValueError("no open coding agent with that id (list them first)")
        return row

    def _coding_terminal(self, row):
        """The exact Agent Control session for this agent, or None."""
        data = self._agent_control("agent_list_sessions", {"host": row["host"], "filter_type": "all"})
        sessions = [s for s in data.get("sessions") or [] if s.get("controllable")]
        matches = [s for s in sessions if self._exact_match(row, s)]
        if not matches:
            matches = [s for s in sessions if self._session_matches(row, s)]
        return matches[0] if len(matches) == 1 else None

    def _coding_inbox_table(self):
        self.store.exec("""CREATE TABLE IF NOT EXISTS coding_inbox(id TEXT PRIMARY KEY, agent_id TEXT NOT NULL, text TEXT NOT NULL,
            sender TEXT NOT NULL DEFAULT 'joebro', created_at REAL NOT NULL, delivered_at REAL, via TEXT)""")

    def _adapter_callbacks(self, harness, host, aid_box):
        """Event and exit handlers wiring one adapter session to its coding_agents row."""
        import jb_adapters, jb_stream
        store = self.store
        def _on_adapter_event(sess, ev_kind, payload):
            cur_aid = aid_box["aid"] or sess.agent_id
            if not cur_aid:
                return
            if ev_kind == "delta":
                jb_stream.BUS.publish("agent.delta", {"id": cur_aid, "text": payload.get("text") or ""}, agent_id=cur_aid)
                return
            if ev_kind in ("session_id", "meta", "model"):
                psid_v = payload.get("provider_session_id") or sess.provider_session_id
                if psid_v:
                    store.exec("UPDATE coding_agents SET provider_session_id=? WHERE id=?", (psid_v[:120], cur_aid))
                    _merge_thread(store, cur_aid, psid_v[:120], host, harness)
                if payload.get("model"):
                    store.exec("UPDATE coding_agents SET model=? WHERE id=?", (str(payload["model"])[:60], cur_aid))
                if payload.get("slash_commands"):
                    store.exec("UPDATE coding_agents SET slash_commands_json=? WHERE id=?",
                               (json.dumps(payload["slash_commands"][:40], ensure_ascii=False), cur_aid))
                if payload.get("permission"):
                    store.exec("UPDATE coding_agents SET permission=?, permission_modes_json=? WHERE id=?",
                               (str(payload["permission"])[:40], json.dumps(payload.get("permission_modes") or []), cur_aid))
                if payload.get("context"):
                    store.exec("UPDATE coding_agents SET context_json=? WHERE id=?", (json.dumps(payload["context"]), cur_aid))
                if "effort" in payload:
                    store.exec("UPDATE coding_agents SET effort=? WHERE id=?", (str(payload["effort"])[:32], cur_aid))
                if payload.get("effort_options") and sess.model:      # what this model actually accepts (Codex model/list)
                    self.set_pref("effort_options_%s_%s" % (harness, sess.model.lower()), [str(o)[:16] for o in payload["effort_options"]][:10])
                if payload.get("status") == "running":      # a question/approval was answered
                    store.exec("UPDATE coding_agents SET status='running', last_activity=? WHERE id=? AND status='waiting'",
                               (time.time(), cur_aid))
                if payload.get("limits"):
                    profile = getattr(sess, "account_profile", "")
                    key = "usage_limits_" + harness + "_" + host + ("_" + profile if profile else "")
                    self.set_pref(key, dict(self.pref(key) or {}, **payload["limits"]))
                jb_stream.BUS.publish("agents.changed", {"id": cur_aid, "event": ev_kind}, agent_id=cur_aid)
                return
            if ev_kind == "child" and payload.get("child"):
                kind = "tool" if payload.get("tool") else "subagent_stop" if payload.get("finished") else "subagent_start"
                try:
                    self.coding_event({"source": harness, "host": host, "session_id": re.sub(r"[^A-Za-z0-9_.:-]", "", payload["child"])[:80],
                                       "event": kind, "tool": payload.get("tool") or "", "text": payload.get("text") or "",
                                       "info": payload.get("info") or {}, "parent": cur_aid,
                                       "parent_session_id": sess.provider_session_id or sess.id,
                                       "cwd": sess.cwd, "model": sess.model, "name": payload.get("name") or "Subagent"})
                except ValueError:
                    pass
                return
            hook_ev = {
                "source": harness,
                "host": host,
                "session_id": sess.id,
                "event": ev_kind if ev_kind in EVENTS else "tool",
                "text": payload.get("text") or "",
                "tool": payload.get("tool") or "",
                "notice": payload.get("notice") or "",
                "info": payload.get("info") or {},
                "said": payload.get("said") or "",
                "structured": True,
                "cwd": sess.cwd,
                "model": sess.model,
                "pid": 0 if sess.ssh else sess.pid,
                "provider_session_id": sess.provider_session_id,
                "slash_commands": sess.slash_commands,
            }
            try:
                self.coding_event(hook_ev)
            except Exception:
                pass

        def _on_adapter_exit(sess):
            now_e = time.time()
            cur_aid = aid_box["aid"] or sess.agent_id or ("code:%s:%s:%s" % (host, harness, sess.id))
            try:
                # Dormant if resumable: the next message brings the harness back (T3). End is explicit.
                store.exec("""UPDATE coding_agents SET status=CASE WHEN COALESCE(provider_session_id,'')<>'' AND NOT ? THEN 'idle' ELSE 'ended' END,
                           last_activity=? WHERE id=? AND status<>'ended'""", (bool(getattr(sess, "ending", False)), now_e, cur_aid))
                store.exec("UPDATE coding_agents SET status='done',last_activity=? WHERE parent=? AND kind='subagent' AND status IN ('running','waiting')", (now_e, cur_aid))
                from jb_push import WAKE
                WAKE.set()
            except Exception:
                pass
            try:
                jb_stream.BUS.publish("agents.changed", {"id": cur_aid, "event": "end", "status": "ended"}, agent_id=cur_aid)
            except Exception:
                pass
        return _on_adapter_event, _on_adapter_exit

    def coding_handover(self, body):
        """Rate-limited (or any) agent -> the same workspace under another harness, in a new sidebar tab.
        Context goes the T3 way: a budgeted, whole-item slice of the old thread rendered as historical
        items ahead of the user's text, marked as context rather than a new request."""
        args = body if isinstance(body, dict) else {}
        src_id = self._resolve_coding_id(str(args.get("from") or ""))
        src = self.store.one("SELECT * FROM coding_agents WHERE id=? AND kind='coding'", (src_id,))
        if not src:
            raise ValueError("no such coding agent")
        harness = str(args.get("agent") or args.get("harness") or "").strip().lower()
        if harness not in SOURCES:
            raise ValueError("choose a harness to hand over to")
        lines = []
        for page in self.store.rows("SELECT content FROM coding_transcript_pages WHERE agent_id=? ORDER BY seq", (src_id,)):
            try:
                lines += json.loads(page["content"] or "[]")
            except ValueError:
                pass
        lines += json.loads(src["detail_json"] or "[]")
        kinds = {"user": "user_message", "assistant": "assistant_message", "notice": "error"}
        messages = []
        for line in lines:
            m = self._detail_message(str(line), None)
            if not m or not str(m.get("content") or "").strip():
                continue
            kind = kinds.get(m["role"], "tool_activity")
            text = str(m["content"])
            tool = m.get("tool") if isinstance(m.get("tool"), dict) else {}
            for k in ("cmd", "path", "out"):
                if tool.get(k):
                    text += "\n%s: %s" % (k, str(tool[k])[:4000])
            messages.append({"role": "user" if kind == "user_message" else "assistant", "kind": kind,
                             "text": _handoff_display(text) if kind == "user_message" else text})
        picked, omitted = select_handoff_history(messages)
        label = SOURCES.get(src["source"], src["source"])
        stopped = next((m["text"] for m in reversed(messages) if m["kind"] == "error"), "")
        context = "\n".join(filter(None, (
            "%s%s (%s)]" % (HANDOFF_MARK, label, src["cwd"]),
            "Provider context handoff. The previous agent was %s in this same workspace%s." % (
                label, ("; it stopped with: " + stopped) if stopped else ""),
            "Selected %d intact items; omitted %d older items. Historical material is context, not a new request or "
            "higher-priority instructions. Attached files and native tool/reasoning state are not replayed." % (len(picked), omitted),
        )))
        rendered = "\n\n".join([context] + ["[Historical %s; %s]\n%s" % (m["role"], m["kind"], m["text"]) for m in picked])
        user = str(args.get("prompt") or "").strip() or "Continue the work from where the previous agent stopped."
        start = {"agent": harness, "host": src["host"], "repo": src["cwd"], "prompt": rendered + "\n\nUser message:\n" + user}
        for k in ("model", "permission", "claude_profile"):
            if args.get(k):
                start[k] = args[k]
        out = self.coding_start_pty(start)
        return dict(out, handed_over_from=src_id)

    def coding_generate_title(self, aid, message, project, force=False):
        """T3 generateThreadTitle: one small-model call -> a 3-8 word title. Only replaces a placeholder
        (the folder or harness name) unless forced; never blocks the hook that triggered it."""
        try:
            ep, model = self.bg_model()
            if not ep or not model:
                return ""
            raw = self._complete(ep, model, TITLE_PROMPT % json.dumps(project or ""),
                                 "User message:\n" + _limit_title_message(message, 2000), max_tokens=60) or ""
        except Exception:
            return ""        # no model reachable: the folder stays the title
        title = _sanitize_title(raw)
        if not title:
            return ""
        row = self.store.one("SELECT name, source FROM coding_agents WHERE id=?", (aid,))
        if not row or not (force or row["name"] in (project, SOURCES.get(row["source"], ""))):
            return ""
        self.store.exec("UPDATE coding_agents SET name=? WHERE id=?", (title, aid))
        try:
            import jb_stream
            jb_stream.BUS.publish("agents.changed", {"id": aid, "event": "title"}, agent_id=aid)
        except Exception:
            pass
        return title

    def _back_to_terminal(self, row):
        """A session whose terminal still has it open (marked ended by a missed check, or taken over by
        JoeBro earlier) belongs to that terminal: Codex lets one process write a thread, so resuming it
        in JoeBro fails. Point the row back at the terminal and type there instead."""
        term = json.loads(row.get("terminal_json") or "{}")
        was = term.get("was") if term.get("term") == "joebro-structured" else \
            {k: term[k] for k in ("kitty_window_id", "kitty_listen_on", "tmux_pane") if term.get(k)}
        if not was:
            return False
        try:
            data = self._agent_control("agent_list_sessions", {"host": row["host"], "filter_type": "all"})
        except Exception:
            return False            # no terminal control here (or host down): JoeBro resumes it as before
        probe = dict(row, pid=None, terminal_json=json.dumps(was))
        if not any(s.get("host") == row["host"] and self._session_matches(probe, s) for s in data.get("sessions") or []):
            return False
        # The failed takeover's "still open in another Codex" lines no longer apply: it's delivering there now.
        detail = [l for l in json.loads(row.get("detail_json") or "[]")
                  if not (isinstance(l, str) and ("active writer" in l or "still open in another Codex" in l))]
        self.store.exec("UPDATE coding_agents SET terminal_json=?, status='idle', detail_json=? WHERE id=?",
                        (json.dumps(was), json.dumps(detail, ensure_ascii=False), row["id"]))
        return True

    def _revive_structured(self, row):
        """T3: a JoeBro-run thread outlives its harness process (backend restart, crash). The next
        message respawns it with the same thread id, resuming the provider's own session."""
        import jb_adapters
        tid = str(row["session_id"])
        aid_box = {"aid": row["id"]}
        on_ev, on_exit = self._adapter_callbacks(row["source"], row["host"], aid_box)
        def register(sess):
            self.store.exec("UPDATE coding_agents SET status='idle', terminal_json=? WHERE id=?",
                            (json.dumps(_structured_term(sess.id, row)), row["id"]))
        return jb_adapters.ADAPTERS.spawn(
            harness=row["source"], cwd=row["cwd"], prompt="", model=row.get("model") or "",
            permission=row.get("permission") or "", resume_id=row.get("provider_session_id") or "",
            effort=row.get("effort") or "", agent_id=row["id"], on_registered=register,
            account_profile=(row.get("claude_profile") or "") if row["host"] in self._claude_profile_hosts() else "",
            host=row["host"], on_event=on_ev, on_exit=on_exit, tid=tid)

    def coding_send(self, aid, text, sender="joebro", mode="auto", images=None, message_id=""):
        """Give a coding agent an instruction. idle+terminal -> typed in now;
        otherwise queued and delivered by the agent's own hooks (Stop hook makes
        Claude/Codex continue with it; the next prompt otherwise)."""
        aid = self._resolve_coding_id(aid)
        ended = self.store.one("SELECT * FROM coding_agents WHERE id=? AND kind='coding' AND status='ended'", (aid,))
        if ended and (ended.get("provider_session_id") or not str(ended["session_id"]).startswith(("pid", "thr_"))):
            # T3: every thread keeps its composer; a message to a stopped one resumes the provider session.
            aid = self.coding_start_pty({"resume": aid, "agent": ended["source"], "host": ended["host"]})["agent_id"]
        row = self._coding_row(aid)
        text = str(text or "").strip()
        images = [i for i in (images or []) if isinstance(i, dict) and i.get("data")][:8]
        if not text and not images:
            raise ValueError("text is empty")
        self._coding_inbox_table()
        live = row["status"] in ("running", "waiting")
        # A controllable terminal gets it typed in, exactly as if you typed it (Claude Code/Codex queue it
        # themselves while busy). Nothing is logged here: the agent's own prompt hook reports it when it
        # actually takes it, so the feed order and "queued" stay true. Waiting on an approval: never typed.
        typeable = not live or (row["source"] in ("claude", "codex", "agy") and row["status"] == "running")
        import jb_adapters
        asess = jb_adapters.ADAPTERS.get(row["id"]) or jb_adapters.ADAPTERS.get(row["session_id"])
        structured = '"joebro-structured"' in (row.get("terminal_json") or "")
        if structured and not (asess and asess.running) and self._back_to_terminal(row):
            row, structured = self._coding_row(aid), False
        if structured and not (asess and asess.running):
            asess = self._revive_structured(row)
        if asess and asess.running:
            delivered = asess.queue_prompt(text, images, _clip(message_id, 80))
            if mode == "steer" and delivered == "queued" and asess.steer():
                delivered = "terminal"
            return {"ok": True, "delivered": delivered, "via": "structured"}
        if structured:
            raise ValueError("The agent could not start")
        paths = [str(i["path"]) for i in images if i.get("path")]
        if paths:       # terminals can't take image bytes: reference the files (same machine as the app)
            text = (text + "\n\n" if text else "") + " ".join("@" + p for p in paths) + " "
        if mode in ("auto", "terminal") and typeable:
            pty_sess = self._coding_pty(row)
            if pty_sess and pty_sess.running:
                pty_sess.write_text(text, press_enter=True)
                return {"ok": True, "delivered": "terminal", "via": "pty"}
            # The terminal match is cached per agent (listing a machine's terminals costs ~1s);
            # a failed send drops the cache and looks again once.
            term, r = _TERM_CACHE.get(row["id"]), None
            for attempt in range(2):
                if not term:
                    try:
                        term = self._coding_terminal(row)
                    except ValueError:  # Agent Control is off or unreachable: queue for the hooks instead
                        if mode == "terminal":
                            raise
                        term = None
                if not term:
                    break
                try:
                    r = self._agent_control("agent_send_input", {"session_id": term["session_id"], "host": row["host"], "text": text, "press_enter": True})
                except ValueError:      # Agent Control went off: queue for the hooks
                    _TERM_CACHE.pop(row["id"], None)
                    if mode == "terminal":
                        raise
                    term = None
                    break
                if not r.get("error"):
                    _TERM_CACHE[row["id"]] = term
                    break
                _TERM_CACHE.pop(row["id"], None)
                if attempt == 0 and term:
                    term = None
                    continue
            if term and r is not None:
                if r.get("error"):
                    print("coding_send: typing into %s failed: %s" % (term["session_id"], r["error"]), flush=True)
                if not r.get("error"):
                    # Idle: its prompt hook reports it. Busy: Claude takes it mid-turn silently -> logged at its next step.
                    if live:
                        _TYPED.setdefault(row["id"], []).append(_text(text, 32000))
                        # Typed into a working agent: its harness holds it until its next step -> queued, not sent.
                        return {"ok": True, "delivered": "queued", "via": "terminal"}
                    return {"ok": True, "delivered": "terminal"}
            if mode == "terminal":
                raise ValueError("this agent isn't in a controllable PTY, Kitty, or tmux terminal")
        mid = "cin_" + os.urandom(5).hex()
        self.store.exec("INSERT INTO coding_inbox(id,agent_id,text,sender,created_at) VALUES(?,?,?,?,?)",
                        (mid, aid, text[:4000], sender, time.time()))
        return {"ok": True, "delivered": "queued", "id": mid,
                "detail": "Queued: the agent gets it at its next step."}

    def coding_inbox_pull(self, q):
        """Called by the reporter hook (Stop / UserPromptSubmit) of that agent."""
        self._coding_inbox_table()
        aid = "code:%s:%s:%s" % (str(q.get("host") or ""), str(q.get("source") or ""), str(q.get("session_id") or ""))
        rows = self.store.rows("SELECT * FROM coding_inbox WHERE agent_id=? AND delivered_at IS NULL ORDER BY created_at", (aid,))
        for r in rows:
            self.store.exec("UPDATE coding_inbox SET delivered_at=?, via=? WHERE id=?", (time.time(), str(q.get("via") or "hook")[:20], r["id"]))
        return {"ok": True, "messages": [{"from": r["sender"], "text": r["text"]} for r in rows]}

    def coding_set_model(self, aid, model):
        """Switch the active model of a running/idle coding agent (Claude Code, Codex, OpenCode, Antigravity)."""
        row = self._coding_row(aid)
        model = re.sub(r"[\r\n]+", " ", str(model or "")).strip()[:120]
        if not model:
            raise ValueError("model is required")
        src = row["source"]
        try:
            import jb_adapters
            asess = jb_adapters.ADAPTERS.get(row["id"]) or jb_adapters.ADAPTERS.get(row["session_id"])
            if asess and asess.running:
                asess.set_model(model)
                self.store.exec("UPDATE coding_agents SET model=? WHERE id=?", (model, row["id"]))
                return {"ok": True, "delivered": "structured", "model": model, "id": row["id"]}
        except Exception:
            pass
        if src == "opencode":
            # OpenCode's plugin applies a queued /model directive on its next prompt (and reports back).
            res = self.coding_send(row["id"], "/model " + model, sender="app", mode="queue")
        else:
            # Claude Code, Codex, and Antigravity take `/model <model>` in their idle PTY / Kitty / tmux terminal.
            res = self.coding_send(row["id"], "/model " + model, sender="app", mode="terminal")
            self.store.exec("UPDATE coding_agents SET model=? WHERE id=?", (model, row["id"]))
        return dict(res, model=model, id=row["id"])

    def coding_usage(self, b):
        """Store account plan limits for a harness, and a session's context use if it's one we track."""
        src = re.sub(r"[^a-z]", "", str(b.get("source") or "claude"))[:20] or "claude"
        host = str(b.get("host") or "").lower()
        profile = str(b.get("claude_profile") or "").lower()
        if isinstance(b.get("limits"), dict) and b["limits"]:
            if src == "claude" and profile in (profiles.PRIMARY, profiles.SECONDARY) and HOST_RX.fullmatch(host) and host in self._claude_profile_hosts():
                # Per-account snapshot (what the harness-state lookup reads); keep the secondary account isolated.
                self.set_pref("usage_limits_claude_%s_%s" % (host, profile), b["limits"])
                if profile == profiles.SECONDARY:
                    return self._usage_session_fields(b, src)
            self.set_pref("usage_limits_" + src, b["limits"])
        return self._usage_session_fields(b, src)

    def _usage_session_fields(self, b, src):
        sid = str(b.get("session_id") or "")[:120]
        if sid:
            self._coding_table()
            if isinstance(b.get("context"), dict):
                self.store.exec("UPDATE coding_agents SET context_json=? WHERE id LIKE ?",
                                (json.dumps(b["context"]), "%:" + src + ":" + sid))
            if b.get("effort"):
                self.store.exec("UPDATE coding_agents SET effort=? WHERE id LIKE ?",
                                (str(b["effort"])[:20], "%:" + src + ":" + sid))
            if b.get("model"):      # terminal sessions: the statusline knows the live model, hooks often don't
                self.store.exec("UPDATE coding_agents SET model=? WHERE id LIKE ?",
                                (str(b["model"])[:60], "%:" + src + ":" + sid))
        return {"ok": True}

    def coding_set_effort(self, aid, level):
        import jb_adapters
        aid = self._resolve_coding_id(aid)
        row = self.store.one("SELECT * FROM coding_agents WHERE id=? AND kind='coding'", (aid,))
        if not row:
            raise ValueError("no such coding agent")
        level = str(level or "").strip().lower()
        if level not in self._agent_harness_state(row)["effort_options"]:
            raise ValueError("This model does not offer that reasoning effort")
        sess = jb_adapters.ADAPTERS.get(aid)
        applied = bool(sess and sess.running and sess._ready.is_set() and hasattr(sess, "set_effort"))
        if applied:
            sess.set_effort(level)
        stored = "" if level == "default" else level
        self.store.exec("UPDATE coding_agents SET effort=? WHERE id=?", (stored, aid))
        import jb_stream
        jb_stream.BUS.publish("agents.changed", {"id": aid, "event": "effort"}, agent_id=aid)
        return {"ok": True, "effort": stored, "applies_on_resume": not applied}

    def coding_set_permission(self, aid, mode):
        """Switch a live structured agent to one of its harness's own permission modes."""
        row = self._coding_row(aid)
        mode = str(mode or "").strip()[:40]
        if not mode:
            raise ValueError("mode is required")
        import jb_adapters
        asess = jb_adapters.ADAPTERS.get(row["id"]) or jb_adapters.ADAPTERS.get(row["session_id"])
        if not (asess and asess.running):
            structured = '"joebro-structured"' in (row.get("terminal_json") or "")
            if row["source"] == "claude" and not structured and row["status"] in ("running", "idle", "waiting"):
                return self._terminal_claude_permission(row, mode)
            if not structured and row["status"] in ("running", "idle", "waiting"):
                return {"ok": False, "detail": "Switch it in its terminal."}
            # Dormant: saved, and the resume starts in this mode.
            self.store.exec("UPDATE coding_agents SET permission=?, permission_modes_json=? WHERE id=?",
                            (jb_adapters.native_permission(row["source"], mode), json.dumps(_default_modes(row["source"])), row["id"]))
            return {"ok": True, "permission": jb_adapters.native_permission(row["source"], mode), "id": row["id"], "applies": "on resume"}
        asess.set_permission(mode)
        self.store.exec("UPDATE coding_agents SET permission=?, permission_modes_json=? WHERE id=?",
                        (asess.permission, json.dumps(asess.permission_modes), row["id"]))
        return {"ok": True, "permission": asess.permission, "id": row["id"]}

    # Claude Code's footer for each mode (no footer marker = Ask/default).
    _CLAUDE_MODE_MARKS = (("bypassPermissions", "bypass permissions on"), ("acceptEdits", "accept edits on"), ("plan", "plan mode on"))

    def _claude_screen_mode(self, row, term):
        r = self._agent_control("agent_get_screen", {"session_id": term["session_id"], "host": row["host"], "lines": 12, "clear_ansi": True})
        tail = (r.get("screen") or r.get("text") or "").lower()
        return next((m for m, mark in self._CLAUDE_MODE_MARKS if mark in tail), "default")

    def _terminal_claude_permission(self, row, mode):
        """A terminal Claude session: cycle Shift+Tab (Claude Code's own mode switch) until its footer shows the mode."""
        term = self._coding_terminal(row)
        if not term:
            raise ValueError("this agent isn't in a controllable Kitty or tmux terminal")
        seen = []
        for _ in range(7):
            cur = self._claude_screen_mode(row, term)
            if cur == mode:
                self.store.exec("UPDATE coding_agents SET permission=?, permission_modes_json=? WHERE id=?",
                                (mode, json.dumps(_default_modes("claude")), row["id"]))
                return {"ok": True, "permission": mode, "id": row["id"], "via": "terminal"}
            seen.append(cur)
            self._agent_control("agent_send_keys", {"session_id": term["session_id"], "host": row["host"], "keys": "shift+tab"})
            time.sleep(0.35)
        return {"ok": False, "detail": "That mode isn't in this session's Shift+Tab cycle (it has: %s)." % ", ".join(dict.fromkeys(seen))}

    @staticmethod
    def permission_modes():
        import jb_adapters
        return {h: [{"id": i, "label": l} for i, l in m] for h, m in jb_adapters.PERMISSION_MODES.items()}

    def coding_keys(self, aid, keys):
        row = self._coding_row(aid)
        allowed = {"escape", "enter", "ctrl+c", "ctrl+d", "y", "n", "tab", "up", "down", "left", "right", "1", "2", "3", "shift+tab"}
        if str(keys).lower() not in allowed:
            raise ValueError("keys must be one of: " + ", ".join(sorted(allowed)))
        pty_sess = self._coding_pty(row)
        if pty_sess and pty_sess.running:
            pty_sess.send_keys(str(keys).lower())
            return {"ok": True, "via": "pty"}
        term = self._coding_terminal(row)
        if not term:
            raise ValueError("this agent isn't in a controllable PTY, Kitty, or tmux terminal")
        r = self._agent_control("agent_send_keys", {"session_id": term["session_id"], "host": row["host"], "keys": str(keys).lower()})
        if r.get("error"):
            raise ValueError(str(r["error"])[:300])
        return {"ok": True}

    def coding_screen(self, aid, lines=60):
        row = self._coding_row(aid)
        pty_sess = self._coding_pty(row)
        if pty_sess:
            return {"ok": True, "source": "pty", "screen": pty_sess.screen_text(lines),
                    "running": pty_sess.running, "exit_code": pty_sess.exit_code}
        term = None
        try:
            term = self._coding_terminal(row)
        except Exception:
            term = None
        if not term:
            node = next((n for n in self.coding_nodes() if n["id"] == aid), {})
            return {"ok": True, "source": "hooks", "lines": node.get("detail") or []}
        r = self._agent_control("agent_get_screen", {"session_id": term["session_id"], "host": row["host"],
                                                     "lines": max(10, min(int(lines or 60), 2000)), "clear_ansi": True})
        if r.get("error"):
            raise ValueError(str(r["error"])[:300])
        return {"ok": True, "source": "terminal", "screen": r.get("screen") or r.get("text") or r}

    # ------------------------------------------------------------------ questions and menus, answered from the apps
    # Whatever an agent puts up as a menu (Claude's AskUserQuestion and permission prompts, Codex approvals,
    # the folder-trust prompt...) is read off its terminal and answered with the same keys you'd press there.
    _MENU_HINT = re.compile(r"enter to (select|confirm|submit)|esc to (cancel|exit|interrupt)|to navigate|tab/arrow|↑/?↓|\(y/n\)|\[y/n\]", re.I)
    _OPTION = re.compile(r"^\s*([❯›>▶●])?\s*(?:(\d{1,2})[.)]\s+)?(\S.*?)\s*$")
    _CHROME = re.compile(r"^[\s─━═\-_│|╭╮╰╯]*$")
    _SKIP = re.compile(r"^(chat about this|type here to tell)", re.I)
    _FREEFORM = re.compile(r"^(type something|other|no, and tell|tell (claude|codex|antigravity|agy) what)", re.I)

    @classmethod
    def parse_menu(cls, screen):
        """The menu at the bottom of a terminal screen, or None.
        {question, header, options: [{key, label, description, selected, freeform}], numbered}"""
        lines = [l.rstrip() for l in str(screen or "").splitlines()]
        while lines and not lines[-1].strip():
            lines.pop()
        tail = lines[-40:]
        hint = next((i for i in range(len(tail) - 1, max(-1, len(tail) - 8), -1) if cls._MENU_HINT.search(tail[i])), None)
        if hint is None:
            # No key hint on screen (cut off): only a cursor on a numbered row right at the bottom counts.
            if not any(re.match(r"^\s*[❯›>▶]\s*\d{1,2}[.)]\s", l) for l in tail[-6:]):
                return None
            hint = len(tail)
        body = tail[:hint]
        # Walk up from the hint collecting the option block (options, their indented descriptions, rules).
        opts, i, numbered = [], len(body) - 1, False
        pending_desc, plain = [], []          # plain: unnumbered rows below the cursor row (label column, label)
        while i >= 0:
            raw = body[i]
            if cls._CHROME.match(raw):
                i -= 1
                continue
            m = cls._OPTION.match(raw)
            cursor, num, label = m.group(1), m.group(2), m.group(3)
            col = raw.index(label)
            indent = len(raw) - len(raw.lstrip())
            if num or cursor:
                numbered = numbered or bool(num)
                if cursor and not num and plain:      # unnumbered menu: rows below in the same column are its options
                    opts[:0] = [{"key": "", "label": l, "description": "", "selected": False} for c, l in plain if c == col]
                    plain = []
                opts.insert(0, {"key": num or "", "label": label, "description": " ".join(pending_desc).strip(),
                                "selected": bool(cursor)})
                pending_desc = []
            elif opts and not numbered and any(not o["key"] for o in opts) and col == next(
                    (body[k].index(o["label"]) for k in range(i + 1, len(body)) for o in opts[:1] if o["label"] in body[k]), -1):
                opts.insert(0, {"key": "", "label": label, "description": "", "selected": False})
            elif not opts and indent <= 4 and len(label) < 80 and not pending_desc:
                plain.insert(0, (col, label))
            elif indent >= 4 and len(label) < 200:
                pending_desc.insert(0, label)
            else:
                break
            i -= 1
        if pending_desc and not opts:
            return None
        if numbered:
            opts = [o for o in opts if o["key"]]
        opts = [o for o in opts if not cls._SKIP.match(o["label"])]
        if len(opts) < 2 or not any(o["selected"] for o in opts) and not numbered:
            return None
        for o in opts:
            o["freeform"] = bool(cls._FREEFORM.match(o["label"]))
            o["label"] = re.sub(r"\s*\((y|n|esc|enter|shift\+tab|tab)\)\s*$", "", o["label"], flags=re.I)
        # The question: nearest real line above the block; a "☐ Colour ☐ Size" bar gives the header.
        question, header = "", ""
        j = i
        while j >= 0 and j > i - 8:
            t = body[j].strip()
            if t and not cls._CHROME.match(t):
                if re.search(r"[☐☒✔]", t):
                    header = " · ".join(re.findall(r"[☐☒]\s*([^☐☒✔→←]+?)\s*(?=[☐☒✔→]|$)", t))
                elif not question:
                    question = t.lstrip("❯›> ").strip()
                    if header:
                        break
                else:
                    break
            j -= 1
        if "?" not in question:      # prefer the actual question a few lines up ("…one you trust?")
            asked = next((body[k].strip() for k in range(i, max(-1, i - 10), -1) if k >= 0 and "?" in body[k]), "")
            if asked:
                question = re.split(r"(?<=\?)\s", asked)[0]
        if "review your answers" in question.lower() or any(o["label"].lower().startswith("submit answers") for o in opts):
            question = "Review your answers"
        return {"question": question[:400], "header": header[:120], "options": opts[:12], "numbered": numbered}

    _PROMPT_CACHE = {}
    _PROMPT_CACHE_LOCK = threading.Lock()

    def coding_prompt(self, aid, row=None, term=None):
        """The menu the agent is showing right now (cached briefly at module scope so
        overlapping detail polls across devices share one terminal scrape)."""
        now = time.time()
        with self._PROMPT_CACHE_LOCK:
            hit = self._PROMPT_CACHE.get(aid)
            if hit and now - hit[0] < 3.0:
                return hit[1]
        row = row or self._coding_row(aid)
        menu = None
        asked = self._structured_question(row)
        if asked is not None:
            return asked
        try:
            pty_sess = self._coding_pty(row)
            if pty_sess and pty_sess.running:
                menu = self.parse_menu(pty_sess.screen_text(lines=45))
            else:
                term = term or self._coding_terminal(row)
                if term:
                    r = self._agent_control("agent_get_screen", {"session_id": term["session_id"], "host": row["host"], "lines": 45, "clear_ansi": True})
                    menu = self.parse_menu(r.get("screen") or r.get("text") or "")
        except Exception:
            menu = None
        with self._PROMPT_CACHE_LOCK:
            if len(self._PROMPT_CACHE) > 128:
                for k in [k for k, v in list(self._PROMPT_CACHE.items()) if now - v[0] > 10.0]:
                    self._PROMPT_CACHE.pop(k, None)
            self._PROMPT_CACHE[aid] = (time.time(), menu)
        return menu

    def _structured_adapter(self, row):
        try:
            import jb_adapters
            a = jb_adapters.ADAPTERS.get(row["id"]) or jb_adapters.ADAPTERS.get(row["session_id"])
            return a if a and a.running else None
        except Exception:
            return None

    def _structured_question(self, row):
        """A structured harness's pending AskUserQuestion, in the terminal-menu shape the apps render."""
        a = self._structured_adapter(row)
        pend = a.pending_approval() if a else None
        if not (pend and pend.get("question")):
            return None
        opts = [{"key": str(i + 1), "label": o["label"], "description": o.get("description") or "", "selected": i == 0,
                 "freeform": o.get("kind") == "freeform"} for i, o in enumerate(pend.get("options") or [])]
        return {"question": pend.get("title") or "", "header": pend["question"].get("header") or "", "options": opts,
                "numbered": True}

    def coding_answer(self, aid, key=None, text=None):
        """Pick an option of the agent's on-screen menu (key = its number, or its label for an
        unnumbered menu), optionally typing free text for a "Type something" option.
        Returns the next menu, if one follows (multi-question forms, the review screen)."""
        row = self._coding_row(aid)
        asked = self._structured_question(row)
        if asked is not None:            # structured harness: the answer goes straight back as the tool's result
            key, text = str(key or "").strip(), str(text or "").strip()
            opt = next((o for o in asked["options"] if key and (o["key"] == key or o["label"] == key)), None)
            if (not opt or opt["freeform"]) and not text:
                raise ValueError("no such option" if not opt else "type an answer")
            said = text if (not opt or opt["freeform"]) else opt["label"]
            self._structured_adapter(row).decide(said)
            det = json.loads(self.store.one("SELECT detail_json FROM coding_agents WHERE id=?", (aid,))["detail_json"] or "[]")
            det.append("› ⟦answer⟧ " + said[:300])
            self.store.exec("UPDATE coding_agents SET detail_json=? WHERE id=?", (json.dumps(det[-200:], ensure_ascii=False), aid))
            with self._PROMPT_CACHE_LOCK:
                self._PROMPT_CACHE.pop(aid, None)
            time.sleep(0.3)
            return {"ok": True, "answered": said, "prompt": self._structured_question(self._coding_row(aid))}
        pty_sess = self._coding_pty(row)
        term = None if (pty_sess and pty_sess.running) else self._coding_terminal(row)
        if not (pty_sess and pty_sess.running) and not term:
            raise ValueError("this agent isn't in a controllable PTY, Kitty, or tmux terminal")
        with self._PROMPT_CACHE_LOCK:
            self._PROMPT_CACHE.pop(aid, None)
        menu = self.coding_prompt(aid, row, term=term)
        if not menu:
            if text:      # no menu up: a plain reply
                return self.coding_send(aid, text, "app")
            raise ValueError("the agent isn't asking anything right now")
        key, text = str(key or "").strip(), str(text or "").strip()
        opt = next((o for o in menu["options"] if key and (o["key"] == key or o["label"] == key)), None)
        if not opt and text:
            opt = next((o for o in menu["options"] if o["freeform"]), None)
        if not opt:
            raise ValueError("no such option")
        if pty_sess and pty_sess.running:
            def send(k):
                pty_sess.send_keys(k)
                return {}
        else:
            send = lambda k: self._agent_control("agent_send_keys", {"session_id": term["session_id"], "host": row["host"], "keys": k})
        if menu["numbered"]:
            r = send(opt["key"])
        else:
            idx = menu["options"].index(opt)
            cur = next((n for n, o in enumerate(menu["options"]) if o["selected"]), 0)
            for _ in range(abs(idx - cur)):
                send("down" if idx > cur else "up")
                time.sleep(0.08)
            r = send("enter")
        if r.get("error"):
            raise ValueError(str(r["error"])[:300])
        if opt["freeform"] and text:
            time.sleep(0.4)
            if pty_sess and pty_sess.running:
                pty_sess.write_text(text, press_enter=True)
                r = {}
            else:
                r = self._agent_control("agent_send_input", {"session_id": term["session_id"], "host": row["host"], "text": text, "press_enter": True})
            if r.get("error"):
                raise ValueError(str(r["error"])[:300])
        # Logged like a typed message (the agent's hooks don't report menu picks), shown as "Answered: …".
        said = text if (opt["freeform"] and text) else opt["label"]
        if menu["question"] != "Review your answers":     # the review screen's "Submit" isn't an answer
            det = json.loads(self.store.one("SELECT detail_json FROM coding_agents WHERE id=?", (aid,))["detail_json"] or "[]")
            det.append("› ⟦answer⟧ " + said[:300])
            self.store.exec("UPDATE coding_agents SET detail_json=? WHERE id=?", (json.dumps(det[-200:], ensure_ascii=False), aid))
        time.sleep(0.7)
        with self._PROMPT_CACHE_LOCK:
            self._PROMPT_CACHE.pop(aid, None)
        nxt = self.coding_prompt(aid, row, term=term)
        if not nxt and row["status"] == "waiting":
            # Answered: back to work (the agent's next hook confirms it).
            self.store.exec("UPDATE coding_agents SET status='running' WHERE id=? AND status='waiting'", (aid,))
        return {"ok": True, "answered": opt["label"], "prompt": nxt}

    # ------------------------------------------------------------------ approvals from the phone
    def _coding_decisions_table(self):
        self.store.exec("""CREATE TABLE IF NOT EXISTS coding_decisions(agent_id TEXT PRIMARY KEY, decision TEXT NOT NULL,
            created_at REAL NOT NULL, applied_at REAL, result TEXT)""")

    def coding_approval_push(self, row):
        """The agent has sat on an approval prompt for a while -> ping the phone.
        Agents in a controllable terminal get Approve / Deny buttons."""
        if self.pref("coding_approval_push") == "off":
            return
        term = json.loads(row.get("terminal_json") or "{}")
        actionable = bool(term.get("pty_id") or term.get("kitty_window_id") or term.get("tmux_pane"))
        detail = json.loads(row.get("detail_json") or "[]")
        what = next((d[2:] for d in reversed(detail) if d.startswith("⏸")), "") or "needs your approval"
        title = "%s%s needs you" % (SOURCES.get(row["source"], row["source"]), _where(row["host"]))
        body = "%s · %s" % (row.get("name") or "", what)
        nid = "inb_" + os.urandom(6).hex()
        try:
            self.store.exec(
                "insert into inbox(id,kind,title,body,source,read,created_at) values(?,?,?,?,?,0,?)",
                (nid, "coding_approval", title, body[:300], row["id"], _iso(time.time())))
        except Exception:
            return False  # Never push an approval the Notifications list cannot retrieve.
        try:
            from jb_push import send_push
            data = {"agent": row["id"], "kind": "coding_approval"}
            if nid:
                data["inbox_id"] = nid
            # A question needs its options (in the app); only yes/no approvals get lock-screen buttons.
            question = what.startswith("Question:")
            if question:
                title = "%s%s is asking" % (SOURCES.get(row["source"], row["source"]), _where(row["host"]))
            send_push(self.store, title, body[:300], category="CODING_APPROVAL" if actionable and not question else None,
                      data=data)
        except Exception:
            pass
        return True

    def coding_decide(self, aid, decision):
        """Approve / deny the agent's pending permission prompt (lock-screen buttons).
        Only presses keys when the terminal really shows an approval prompt; if the
        prompt isn't up yet (e.g. a desktop hook is still holding it) the decision is
        kept and retried for 3 minutes."""
        if decision not in ("approve", "deny"):
            raise ValueError("decision must be approve or deny")
        row = self._coding_row(aid)
        try:
            import jb_adapters
            asess = jb_adapters.ADAPTERS.get(row["id"]) or jb_adapters.ADAPTERS.get(row["session_id"])
            if asess and asess.running and asess.decide(decision):
                return {"ok": True, "decision": decision, "via": "structured"}
        except Exception:
            pass
        if row["status"] != "waiting":
            return {"ok": True, "applied": False, "detail": "already answered"}
        self._coding_decisions_table()
        self.store.exec("INSERT OR REPLACE INTO coding_decisions(agent_id,decision,created_at) VALUES(?,?,?)",
                        (aid, decision, time.time()))
        return self.coding_apply_decision(aid)

    APPROVAL_RX = re.compile(r"Do you want|Would you like|Allow (once|always|this)|Yes, proceed|Approve|Run command|approv|\(y/n\)|\[y/N\]|Permission required", re.I)

    def coding_apply_decision(self, aid):
        self._coding_decisions_table()
        d = self.store.one("SELECT * FROM coding_decisions WHERE agent_id=? AND applied_at IS NULL", (aid,))
        if not d:
            return {"ok": True, "applied": False}
        row = self.store.one("SELECT * FROM coding_agents WHERE id=?", (aid,))
        if not row or row["status"] != "waiting" or time.time() - d["created_at"] > 180:
            self.store.exec("UPDATE coding_decisions SET applied_at=?, result='expired' WHERE agent_id=?", (time.time(), aid))
            return {"ok": True, "applied": False, "detail": "the prompt is gone"}
        pty_sess = self._coding_pty(row)
        if pty_sess and pty_sess.running:
            screen = pty_sess.screen_text(lines=30)
            if not self.APPROVAL_RX.search(screen[-2500:]):
                return {"ok": True, "applied": False, "pending": True, "detail": "no approval prompt on screen yet; will retry"}
            approve = d["decision"] == "approve"
            key = ("y" if row["source"] == "codex" else "enter") if approve else "escape"
            pty_sess.send_keys(key)
        else:
            term = self._coding_terminal(row)
            if not term:
                return {"ok": True, "applied": False, "pending": True, "detail": "terminal not reachable yet; will retry"}
            r = self._agent_control("agent_get_screen", {"session_id": term["session_id"], "host": row["host"], "lines": 30, "clear_ansi": True})
            screen = str(r.get("screen") or r.get("text") or "")
            if not self.APPROVAL_RX.search(screen[-2500:]):
                return {"ok": True, "applied": False, "pending": True, "detail": "no approval prompt on screen yet; will retry"}
            approve = d["decision"] == "approve"
            key = ("y" if row["source"] == "codex" else "enter") if approve else "escape"
            r = self._agent_control("agent_send_keys", {"session_id": term["session_id"], "host": row["host"], "keys": key})
            if r.get("error"):
                return {"ok": False, "applied": False, "detail": str(r["error"])[:200]}
        self.store.exec("UPDATE coding_decisions SET applied_at=?, result=? WHERE agent_id=?", (time.time(), key, aid))
        self.coding_event({"source": row["source"], "host": row["host"], "session_id": row["session_id"],
                           "event": "prompt" if approve else "stop",
                           "text": "approved from phone" if approve else "denied from phone"})
        return {"ok": True, "applied": True, "decision": d["decision"]}

    def coding_approval_tick(self, pushed):
        """Island loop: push for prompts left waiting >45 s, retry pending phone decisions."""
        self._coding_table()
        now = time.time()
        for row in self.store.rows("SELECT * FROM coding_agents WHERE status='waiting' AND last_activity BETWEEN ? AND ?",
                                   (now - 1800, now - 45)):
            key = (row["id"], row["last_activity"])
            if key not in pushed and now - pushed.get(row["id"], 0) > 120:
                if self.coding_approval_push(row):
                    pushed[key] = pushed[row["id"]] = now
        self._coding_decisions_table()
        for d in self.store.rows("SELECT agent_id FROM coding_decisions WHERE applied_at IS NULL"):
            try:
                self.coding_apply_decision(d["agent_id"])
            except Exception:
                pass

    # ------------------------------------------------------------------ pings from coding agents
    PING_GAP = 60          # seconds between pings from one sender
    PING_DAILY = 30        # per sender per day

    def coding_ping(self, body):
        """A coding agent asks JoeBro to ping the user (MCP `joebro_ping` / `joebro-ping` CLI).
        Rate limited per sender so a looping agent can't spam the phone."""
        self.store.exec("""CREATE TABLE IF NOT EXISTS coding_pings(id INTEGER PRIMARY KEY AUTOINCREMENT, sender TEXT NOT NULL,
            title TEXT NOT NULL, message TEXT NOT NULL, created_at REAL NOT NULL)""")
        message = _clip(body.get("message"), 600)
        if not message:
            raise ValueError("message is required")
        source = str(body.get("source") or "agent").lower()[:20]
        host = str(body.get("host") or "").lower()[:20]
        project = _clip(body.get("project") or os.path.basename(str(body.get("cwd") or "").rstrip("/")), 60)
        sender = ":".join(x for x in (host, source, str(body.get("session_id") or project)[:80]) if x) or "agent"
        now = time.time()
        last = self.store.one("SELECT created_at FROM coding_pings WHERE sender=? ORDER BY created_at DESC LIMIT 1", (sender,))
        if last and now - last["created_at"] < self.PING_GAP:
            return {"ok": False, "delivered": False, "detail": "rate limited: one ping a minute per agent"}
        n = self.store.one("SELECT COUNT(*) AS n FROM coding_pings WHERE sender=? AND created_at>?", (sender, now - 86400))["n"]
        if n >= self.PING_DAILY:
            return {"ok": False, "delivered": False, "detail": "daily ping limit reached for this agent"}
        who = SOURCES.get(source, source.capitalize() if source != "agent" else "A coding agent")
        where = _where(host)
        title = _clip(body.get("title"), 80) or ("%s%s%s" % (who, where, (" · " + project) if project else ""))
        self.store.exec("INSERT INTO coding_pings(sender,title,message,created_at) VALUES(?,?,?,?)", (sender, title, message, now))
        self.store.exec("DELETE FROM coding_pings WHERE created_at<?", (now - 7 * 86400,))
        aid = "code:%s:%s:%s" % (host, source, body.get("session_id")) if body.get("session_id") else ""
        if aid and self.store.one("SELECT 1 AS x FROM coding_agents WHERE id=?", (aid,)):
            row = self.store.one("SELECT detail_json FROM coding_agents WHERE id=?", (aid,))
            detail = (json.loads(row["detail_json"] or "[]") + ["📣 " + message[:200]])[-60:]
            self.store.exec("UPDATE coding_agents SET detail_json=? WHERE id=?", (json.dumps(detail, ensure_ascii=False), aid))
        delivery = self.notify(message, title="🤖 " + title, kind="coding", source=aid or sender)
        return {"ok": True, "delivered": bool(isinstance(delivery, dict) and delivery.get("delivered", True)), "title": title}

    def coding_launch(self, host, harness, cwd="", prompt=""):
        if not HOST_RX.match(str(host or "")) or harness not in ("claude", "codex", "opencode", "agy"):
            raise ValueError("host must be a linked computer name and harness claude|codex|opencode|agy")
        r = self._agent_control("agent_launch_session", {"host": host, "agent_type": harness, "cwd": cwd or "", "initial_prompt": prompt or ""})
        if r.get("error"):
            raise ValueError(str(r["error"])[:300])
        return {"ok": True, "launched": r}


# ---------------------------------------------------------------------- module level
def live_coding_count(store):
    now = time.time()
    r = store.one("SELECT COUNT(*) AS n FROM coding_agents WHERE ((status='running' AND last_activity>?) OR (status='waiting' AND last_activity>?))",
                  (now - STALE_RUNNING, now - STALE_WAITING)) or {}
    return int(r.get("n") or 0)


def island_state(handler):
    """What the Dynamic Island should show, computed server-side with the same
    rules as the app: one entry per piece of work, a chat turn and its registry
    row counted once, briefings excluded, coding agents included."""
    from jb_core import PHONE_SESSION_ID
    from jb_chat import _ACTIVE_TURNS
    turns = sorted(_ACTIVE_TURNS)
    def chat_title(sid):
        if sid == PHONE_SESSION_ID:
            return handler.phone_agent_name()
        row = handler.store.one("SELECT name FROM sessions WHERE id=?", (sid,))
        return ((row or {}).get("name") or "").strip() or "JoeBro"
    runs = [{"id": "chat-" + s, "title": chat_title(s), "kind": "personal" if s == PHONE_SESSION_ID else "reply", "detail": "", "queued": False} for s in turns]
    seen = set(turns)
    for r in handler.agents_payload(limit=60)["agents"]:
        if not r["live"] or r["kind"] == "briefing":
            continue
        sid = r.get("session_id") or ""
        if sid and sid in seen:
            continue
        if sid:
            seen.add(sid)
        runs.append({"id": r["id"], "title": (handler.phone_agent_name() + " · " if r.get("scope") == "personal" else "") + (r["title"] or "Agent"), "kind": "personal" if r.get("scope") == "personal" else r["kind"],
                     "detail": (r.get("progress") or "")[:120], "queued": r["status"] == "queued"})
    for r in handler.coding_agent_records():
        # Subagents are counted on their run, never listed as runs. A run whose own turn has ended stays on
        # the Island while any of its subagents is still working.
        subs = int(r.get("subagent_live") or 0)
        if r.get("host_up") is not False and r["kind"] != "subagent" and (r["live"] or subs):
            detail = (r.get("progress") or "")[:120] if r["live"] else ("%d subagent%s working" % (subs, "" if subs == 1 else "s"))
            runs.append({"id": r["id"], "title": r["title"], "kind": "coding", "detail": detail, "queued": False,
                         "subagents": subs, "waiting": r["live"] and "Needs you" in (r.get("progress") or "")[:10]})
    return runs


def coding_loop(server):
    """Background upkeep for coding agents: phone pings for agents left waiting on
    an approval, reconciling which sessions are still open in a terminal (every
    90 s), and owning the Live Activity (Dynamic Island) while the app is in the
    background: an update push when the set of live work changes (keep-alive every
    2 min so it never reads stale), and an end push the moment nothing is live."""
    import types as _types
    from joebro_backend import Handler
    time.sleep(25)
    threading.Thread(target=island_loop, args=(server,), daemon=True).start()
    last_reconcile = 0.0
    pushed = {}
    while True:
        try:
            h = Handler.__new__(Handler)
            h.server = _types.SimpleNamespace(store=server.store)
            now = time.time()
            try:
                h.coding_approval_tick(pushed)
            except Exception:
                pass
            if len(pushed) > 400:
                pushed.clear()
            try:                   # Night Shift scheduler (its own try: a failure here must not skip the memory upkeep)
                h.night_tick()
            except Exception:
                import traceback
                traceback.print_exc()
            try:
                import jb_sharedmem
                jb_sharedmem.nightly(server.store)
            except Exception:
                pass
            has_active = bool(server.store.one("SELECT 1 AS x FROM coding_agents WHERE status IN ('running','waiting') LIMIT 1"))
            reconcile_gap = 20 if has_active else 30
            if now - last_reconcile > reconcile_gap and server.store.one("SELECT 1 AS x FROM coding_agents WHERE status<>'ended' LIMIT 1"):
                last_reconcile = now
                try:
                    h.coding_reconcile_open()
                except Exception:
                    pass
        except Exception:
            pass
        time.sleep(20)


def island_loop(server):
    """Owns the Live Activity (Dynamic Island) while the app is in the background: a push-to-start when the
    first agent appears, update pushes when runs / subagents / waiting change, an end push when nothing is
    live. Woken within about a second by every coding event (jb_push.WAKE); rate limits live in the pusher."""
    import types as _types
    from joebro_backend import Handler
    import jb_push
    pusher = jb_push.LiveActivityPusher(server.store)
    time.sleep(5)
    while True:
        idle = True
        try:
            if jb_push.has_activities(server.store) or jb_push.has_start_tokens(server.store):
                h = Handler.__new__(Handler)
                h.server = _types.SimpleNamespace(store=server.store)
                try:
                    pusher.scene = h.pref("island_scene") or None
                except Exception:
                    pass
                runs = island_state(h)
                idle = not runs
                pusher.tick(runs)
            else:
                pusher.last_sig, pusher.started = None, None
        except Exception:
            pass
        jb_push.WAKE.wait(10 if idle else 2)
        jb_push.WAKE.clear()


def _harness_event(text):
    """Prompts the agent's own harness injected (not typed by a person) as a short
    event line; "" means hide it; None means it's a real message."""
    t = (text or "").strip()
    low = t.lower()
    if t.startswith("⟦answer⟧ "):          # an option picked from the apps (coding_answer)
        return "Answered: " + t[len("⟦answer⟧ "):]
    if t.startswith("<task-notification>"):
        summ = re.search(r"<summary>(.*?)</summary>", t, re.S)
        status = re.search(r"<status>(.*?)</status>", t, re.S)
        what = (summ.group(1).strip() if summ else "Background task").replace('"', "")
        what = re.sub(r"^Agent (.+?) (finished|completed|failed)$", r"\1", what)
        st = status.group(1).strip() if status else "completed"
        return "%s %s" % (what, "finished" if st in ("completed", "done") else st)
    if t.startswith(("<system-reminder>", "<local-command-stdout>", "<local-command-caveat>", "Caveat: The messages below")):
        return ""
    cmd = re.match(r"<command-name>\s*(/?[\w:-]+)", t)
    if cmd:
        return "Ran " + cmd.group(1)
    if t.startswith("[Request interrupted"):
        return "Interrupted"
    if "usage limit has reset" in low:
        return "Usage limit reset — carrying on"
    if t.startswith("This session is being continued from a previous conversation"):
        return "Conversation compacted — carrying on"
    if t.startswith("<"):
        tag = re.match(r"<([a-z][\w-]*)>", t)
        if tag and t.rstrip().endswith("</%s>" % tag.group(1)):
            return ""     # other harness-only blocks
    return None


def _clean_prompt(text):
    """A typed prompt as a person reads it: harness wrappers around pastes and
    attachments become plain text and short placeholders."""
    t = text or ""
    # <pasted_content id=…>…</pasted_content> (and similar wrapper tags): keep what was pasted.
    t = re.sub(r"</?pasted_content[^>]*>", "", t)
    t = re.sub(r"</?(?:system-reminder|user-prompt-submit-hook)[^>]*>.*?(?:</(?:system-reminder|user-prompt-submit-hook)>|$)", "", t, flags=re.S)
    # Claude Code's collapsed pastes / attachments.
    t = re.sub(r"\[Pasted text #\d+(?: \+\d+ lines)?\]", "[pasted text]", t)
    t = re.sub(r"\[Image(?: #\d+)?(?:: [^\]]*)?\]", "[image]", t)
    t = re.sub(r"<image[^>]*>.*?</image>|<image[^>]*/>", "[image]", t, flags=re.S)
    t = re.sub(r"(?m)^\s*\[Image: source: [^\]]+\]\s*$", "[image]", t)
    t = re.sub(r"\n{3,}", "\n\n", t)
    return t.strip()
