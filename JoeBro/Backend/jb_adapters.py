"""Structured protocol adapters for coding agents (T3 Code architecture).

Drives Claude Code, Antigravity (agy), Codex, and OpenCode over their native
structured protocols instead of scraping raw terminal PTYs:

  - claude   -> `claude --print --verbose --input-format stream-json --output-format stream-json --include-partial-messages`
  - agy      -> `agy acp` (Agent Client Protocol JSON-RPC 2.0 over stdio)
  - codex    -> `codex app-server` (Codex JSON-RPC 2.0 over stdio)
  - opencode -> `opencode run --format json` (structured NDJSON per turn with persistent session ID)

All adapters emit normalized events via `on_event(kind, payload)` so orchestration,
SQLite persistence, SSE streaming, macOS, and iOS stay 100% harness-agnostic.
"""
import json
import jb_profiles as profiles
import logging
import os
import re
import shutil
import signal
import subprocess
import threading
import time
import uuid

from jb_pty import _clean_env as clean_env, augmented_path


log = logging.getLogger("jb_adapters")


def resolve_binary(name):
    return shutil.which(name, path=augmented_path())


# Agents for another machine run THERE (where its sessions, repos and logins live), driven over
# SSH stdio — same structured protocol, just a remote pipe. host slug -> ssh alias.
# T3 ClaudeHome.CLAUDE_HOST_SESSION_VARIABLES: a claude spawned with these joins the parent's session.
CLAUDE_HOST_SESSION_VARIABLES = ("CLAUDECODE", "CLAUDE_CODE_SESSION_ID", "CLAUDE_CODE_HOST_SESSION_ID",
                                 "CLAUDE_CODE_CHILD_SESSION", "CLAUDE_CODE_SESSION_ATTENDED",
                                 "CLAUDE_CODE_MESSAGING_SOCKET", "CLAUDE_CODE_MESSAGING_TOKEN", "CLAUDE_CODE_EXECPATH",
                                 "CLAUDE_CODE_DESKTOP_APP_VERSION", "CLAUDE_EFFORT", "CLAUDE_PID",
                                 "CLAUDE_AGENT_SDK_VERSION")
SSH_HOSTS = json.loads(os.environ.get("JOEBRO_SSH_HOSTS") or '{"mac": "mac", "macbook": "mac", "pc": "pc"}')
LOCAL_HOST = (os.environ.get("JOEBRO_HOST_ID") or "").lower()


def _hostname_slug():
    import re, socket
    name = (socket.gethostname() or "").split(".")[0].lower()
    return re.sub(r"[^a-z0-9-]", "-", name)[:30].strip("-")


# The backend's own names: no host, "local"/"this-mac", JOEBRO_HOST_ID (comma list, like jb_core) and this
# machine's hostname slug. A harness for any of them spawns right here, never over SSH (prod: always).
LOCAL_HOSTS = {"", "local", "this-mac", _hostname_slug()} | {x.strip() for x in LOCAL_HOST.split(",") if x.strip()}


def ssh_alias(host):
    """SSH alias that reaches `host`'s harnesses, or None when they run on this machine."""
    h = str(host or "").strip().lower()
    return None if h in LOCAL_HOSTS else SSH_HOSTS.get(h)


def broker_popen(alias, argv, cwd, env=None, stage=None, **kw):
    """Run argv on another machine through ~/.local/lib/joebro/harness_broker.py (inside the GUI session
    there, so Keychain logins work). Only the thread tags travel, never our own config/token."""
    req = {"argv": list(argv), "cwd": cwd,
           "env": {k: v for k, v in (env or {}).items() if k in ("JOEBRO_THREAD_ID", "JOEBRO_HARNESS", "CLAUDE_CODE_ENTRYPOINT")}}
    if stage:
        req["files"] = stage
    # The request (staged images included) travels as stdin's first line: no argv size limit.
    remote = "exec python3 ~/.local/lib/joebro/harness_broker.py connect -"
    ssh = ["ssh", "-T", "-o", "BatchMode=yes", "-o", "ConnectTimeout=8", "-o", "ServerAliveInterval=15", alias, remote]
    keep_stdin = kw.get("stdin") == subprocess.PIPE
    kw["stdin"] = subprocess.PIPE
    proc = subprocess.Popen(ssh, env=os.environ.copy(), **kw)
    header = json.dumps(req) + "\n"
    proc.stdin.write(header if kw.get("text") else header.encode())
    proc.stdin.flush()
    if not keep_stdin:
        proc.stdin.close()
    return proc


def claude_profile_argv(argv, profile):
    """Use the requested configuration directory on the harness host."""
    if profile == profiles.PRIMARY:
        return ["env", "-u", "CLAUDE_CONFIG_DIR", *argv]
    if profile == profiles.SECONDARY:
        return ["/bin/sh", "-c", f'export CLAUDE_CONFIG_DIR="$HOME/{profiles.SECONDARY_DIR}"; exec "$@"', "joebro-claude", *argv]
    return list(argv)




def git_branch(cwd):
    try:
        r = subprocess.run(["git", "-C", cwd, "symbolic-ref", "--short", "-q", "HEAD"],
                           capture_output=True, text=True, timeout=2)
        return r.stdout.strip() if r.returncode == 0 else ""
    except Exception:
        return ""

HARNESS_BINS = {
    "claude": "claude",
    "agy": "agy",
    "codex": "codex",
    "opencode": "opencode",
}

HARNESS_NAMES = {"claude": "Claude Code", "codex": "Codex", "agy": "Antigravity", "opencode": "OpenCode"}
# What each CLI says when it has no usable sign-in (seen live: claude -p, codex app-server, agy acp).
SIGN_IN_RX = re.compile(r"not logged in|please run /login|authentication required|401 unauthorized|"
                        r"missing bearer or basic authentication|failed to authenticate|claude auth login|"
                        r"oauth token (has )?expired|login reached its time limit", re.I)

DEFAULT_SLASH_COMMANDS = {
    "claude": ["/model", "/compact", "/clear", "/cost", "/status"],
    "agy": ["/model", "/compact", "/plan", "/clear"],
    "codex": ["/model", "/compact", "/review", "/diff"],
    "opencode": ["/model", "/compact", "/clear"],
}


# Each harness's OWN permission modes (id, label), mildest first. agy's list is replaced by what ACP reports.
PERMISSION_MODES = {
    "claude": [("default", "Ask"), ("acceptEdits", "Accept edits"), ("plan", "Plan"), ("bypassPermissions", "Bypass permissions")],
    # T3's four runtime modes, in each harness's own ids.
    "codex": [("untrusted", "Ask"), ("accept-edits", "Accept edits"), ("auto", "Auto"), ("full-access", "Full access")],
    "agy": [("default", "Ask"), ("auto_edit", "Accept edits"), ("auto", "Auto"), ("yolo", "YOLO")],
    "opencode": [("ask", "Ask"), ("allow", "Allow all")],
}
FULL_MODES = {"bypassPermissions", "full-access", "allow", "yolo", "bypass"}   # every request auto-approved
CODEX_POLICY = {"untrusted": ("untrusted", "read-only"), "accept-edits": ("on-request", "workspace-write"),
                "auto": ("on-request", "workspace-write"), "full-access": ("never", "danger-full-access")}
CODEX_SANDBOX = {"read-only": {"type": "readOnly"}, "workspace-write": {"type": "workspaceWrite"},
                 "danger-full-access": {"type": "dangerFullAccess"}}
LEGACY_MODES = {"read-only": "untrusted", "accept-edits": "auto_edit"}   # ids from older JoeBro builds


def native_permission(harness, perm):
    """Map a native mode id (or legacy JoeBro ask/edits/full) to this harness's mode id."""
    ids = [m[0] for m in PERMISSION_MODES.get(harness, [])]
    perm = str(perm or "").strip()
    if perm not in ids and LEGACY_MODES.get(perm) in ids:
        perm = LEGACY_MODES[perm]
    if perm in ids or (harness == "agy" and perm and perm not in ("ask", "edits", "full")):
        return perm
    if not ids:
        return perm
    return {"ask": ids[0], "full": ids[-1]}.get(perm, ids[min(1, len(ids) - 1)])


def _label(inp):
    """A tool row's label: what the call is for (its description) before the raw command or path."""
    if not isinstance(inp, dict):
        return _short(inp, 160)
    for k in ("description", "command", "file_path", "path", "pattern", "query", "url", "prompt"):
        if inp.get(k):
            v = str(inp[k])
            return (os.path.basename(v.rstrip("/")) or v) if k in ("file_path", "path") else _short(v, 160)
    return ""


def _short(text, limit=240):
    s = " ".join(str(text or "").split())
    return s if len(s) <= limit else s[: limit - 1] + "…"



def tool_info(inp, out=None, tid=None):
    """T3-level detail for one tool call: the command / file / pattern, an edit's old and new text, and its output."""
    info = {}
    if isinstance(inp, dict):
        for src, dst, n in (("command", "cmd", 2000), ("CommandLine", "cmd", 2000), ("cmd", "cmd", 2000),
                            ("file_path", "path", 600), ("filePath", "path", 600), ("path", "path", 600),
                            ("TargetFile", "path", 600), ("AbsolutePath", "path", 600), ("notebook_path", "path", 600),
                            ("pattern", "pattern", 300), ("url", "url", 600), ("query", "query", 300),
                            ("description", "desc", 300), ("prompt", "prompt", 1200),
                            ("old_string", "old", 3000), ("new_string", "new", 3000), ("content", "new", 3000)):
            v = inp.get(src)
            if isinstance(v, (str, int, float)) and str(v) and dst not in info:
                info[dst] = str(v)[:n]
        if isinstance(inp.get("edits"), list) and "old" not in info:      # MultiEdit
            e = [x for x in inp["edits"] if isinstance(x, dict)]
            info["old"] = "\n".join(str(x.get("old_string") or "") for x in e)[:3000]
            info["new"] = "\n".join(str(x.get("new_string") or "") for x in e)[:3000]
    if out is not None:
        if isinstance(out, list):
            out = "\n".join(str(b.get("text") or "") for b in out if isinstance(b, dict) and b.get("type") == "text")
        elif isinstance(out, dict):
            out = out.get("stdout") or out.get("output") or out.get("content") or out.get("result") or ""
            if isinstance(out, list):
                out = "\n".join(str(b.get("text") or "") for b in out if isinstance(b, dict))
            elif isinstance(out, dict):
                out = out.get("content") or ""
        out = str(out or "")
        if out:
            info["out"] = out[:4000] + ("\n…" if len(out) > 4000 else "")
    if tid:
        info["id"] = str(tid)[:80]
    return info

class StructuredSession:
    """Base lifecycle for one live structured coding-agent session."""

    def __init__(self, session_id, harness, cwd, model="", permission="edits",
                 resume_id="", host="mac", on_event=None, on_exit=None):
        self.id = session_id                  # JoeBro thread token (e.g. thr_xxxxxxxxxx)
        self.agent_id = ""                    # canonical code:<host>:<harness>:<sid>
        self.harness = harness
        self.ssh = ssh_alias(host)
        self.cwd = str(cwd) if self.ssh else os.path.abspath(os.path.expanduser(cwd))
        self.branch = "" if self.ssh else git_branch(self.cwd)
        self.host = host
        self.model = model or ""
        self.permission = native_permission(harness, permission or "edits")
        self._requested_permission = str(permission or "").strip()   # agy: may be a mode only ACP lists
        self.permission_modes = [{"id": i, "label": l} for i, l in PERMISSION_MODES.get(harness, [])]
        self.provider_session_id = resume_id or ""
        self.slash_commands = list(DEFAULT_SLASH_COMMANDS.get(harness, []))
        self.pid = 0
        self.running = False
        self.busy = False
        self.started_at = time.time()
        self.last_activity = self.started_at
        self._on_event = on_event
        self._on_exit = on_exit
        self._lock = threading.Lock()
        self._proc = None
        self._closed = False
        self._pending_approval = None         # {id, title, detail, options: [{id, label, kind}]}
        self._approval_event = threading.Event()
        self._approval_choice = None
        self._streaming_text = []
        self._stage = {}             # files to write on the harness's machine before the next spawn
        self._ready = threading.Event()  # set once start() has finished (ok or not)
        self.effort = ""                 # reasoning effort, where the harness takes one per turn
        self.account_profile = ""
        self._turn_lock = threading.Lock()
        self._steering = False
        self.held = []                   # T3 queue: messages sent while busy, delivered when the turn ends

    def _bin(self, name):
        """Binary to run: bare name on a remote host (its login shell resolves it), else local path or None."""
        return name if self.ssh else resolve_binary(name)

    def _popen(self, argv, env, **kw):
        stage, self._stage = getattr(self, "_stage", {}), {}
        if not self.ssh:
            import base64
            for path, data in stage.items():
                with open(path, "wb") as f:
                    f.write(base64.b64decode(data))
            return subprocess.Popen(argv, cwd=self.cwd, env=env, **kw)
        return broker_popen(self.ssh, argv, self.cwd, env, stage, **kw)

    def emit(self, kind, **payload):
        self.last_activity = time.time()
        if kind == "stop":
            self._explain_sign_in(payload)
            # Claude's error result repeats its notice as the reply text: show it once, as the notice.
            if payload.get("notice") and str(payload.get("text") or "").strip() == str(payload["notice"]).strip():
                payload["text"] = ""
        if self._on_event:
            try:
                self._on_event(self, kind, payload)
            except Exception:
                pass
        if kind == "stop":
            with self._turn_lock:
                self.busy = False
                self._start_next_locked()

    def _explain_sign_in(self, payload):
        """A harness that isn't signed in answers with its own raw error (Claude "Not logged in", Codex 401,
        agy "Authentication required"): say plainly what to do instead."""
        said = " ".join(str(payload.get(k) or "") for k in ("text", "notice"))
        if not SIGN_IN_RX.search(said):
            return
        name = HARNESS_NAMES.get(self.harness, self.harness)
        profile = getattr(self, "account_profile", "") or ""
        if profile:
            name += " (%s account)" % profile.capitalize()
        import jb_auth
        if self.ssh and str(self.host or "").lower() != jb_auth._auth_host():
            payload["notice"] = "%s needs signing in again on %s. Sign in there, then send again." % (name, self.host)
        else:   # this machine, or the agents' Mac that Settings signs in on through the broker
            payload["notice"] = "%s needs signing in again %s. Sign in from Settings › Coding Agents, then send again." % (
                name, "on the %s" % ("Mac" if str(self.host).lower() in ("mac", "macbook") else self.host) if self.ssh else "on this Mac")
        if SIGN_IN_RX.search(str(payload.get("text") or "")):
            payload["text"] = ""

    def queue_prompt(self, text, images, message_id=""):
        with self._turn_lock:
            self.held.append((text, images, message_id))
            return "terminal" if self._start_next_locked() else "queued"

    def _start_next_locked(self):
        if not self.running or not self._ready.is_set() or self.busy or self._steering or not self.held:
            return False
        text, images, message_id = self.held.pop(0)
        self.busy = True

        def deliver():
            try:
                self.send_prompt(text, images, message_id=message_id)
            except Exception as exc:
                self.emit("stop", text="", notice=str(exc)[:300])

        threading.Thread(target=deliver, daemon=True).start()
        return True

    def _said(self):
        """Text written since the last tool call: it goes out with the next tool event (so it lands right
        before that tool row) or at the end of the turn. Never one wall at the end."""
        t = "".join(self._streaming_text).strip()
        self._streaming_text = []
        if t:
            self._said_any = True
        return t

    def _final(self, result=""):
        """End-of-turn text: what's left in the buffer; the harness's own result only if nothing was said."""
        t = self._said()
        if not t and not getattr(self, "_said_any", False):
            t = str(result or "").strip()
        self._said_any = False
        return t

    def steer(self):
        with self._turn_lock:
            if not self.held or self._steering:
                return 0
            if not self.busy:
                return int(self._start_next_locked())
            if not self.can_steer:
                return 0
            self._steering = True
            text, images, message_id = self.held[0]
        try:
            self.send_prompt(text, images, steer="now", message_id=message_id)
        except RuntimeError as exc:
            with self._turn_lock:
                if self.busy:
                    raise exc
            # The turn ended before the provider accepted the steer. Drain normally.
            return 0
        else:
            with self._turn_lock:
                self.held.pop(0)
            return 1
        finally:
            with self._turn_lock:
                self._steering = False
                self._start_next_locked()

    @property
    def can_steer(self):
        return False

    def _emit_prompt(self, text, images, message_id):
        self.emit("prompt", text="\n".join(([text] if text else []) + ["🖼 image"] * len(images)),
                  info={"images": [str(i["path"]) for i in images if i.get("path")][:8], "message_id": message_id})

    def start(self, initial_prompt=""):
        raise NotImplementedError

    def send_prompt(self, text, images=None, steer=False, message_id=""):
        """images: [{"mime": "image/png", "data": "<base64>"}] -> each harness's native image input (as T3)."""
        raise NotImplementedError

    def set_model(self, model):
        self.model = str(model or "").strip()
        self.emit("model", model=self.model)
        return True

    @property
    def full_access(self):
        return self.permission in FULL_MODES or "yolo" in self.permission.lower()

    def set_permission(self, mode):
        """Switch permission mode mid-session. Base: takes effect in JoeBro's auto-approve logic."""
        mode = str(mode or "").strip()
        # A mode the live session itself offers (agy's ACP list) is taken as is, never remapped.
        live = {m.get("id") for m in self.permission_modes if isinstance(m, dict)}
        self.permission = mode if mode in live else native_permission(self.harness, mode)
        self.emit("meta", permission=self.permission, permission_modes=self.permission_modes)
        return True

    def interrupt(self):
        if self._proc and self._proc.poll() is None:
            try:
                os.kill(self._proc.pid, signal.SIGINT)
            except OSError:
                pass
        # The provider's result settles the interrupted turn before the next prompt.

    def decide(self, decision):
        """Resolve a pending permission/approval prompt from macOS or iOS."""
        with self._lock:
            if not self._pending_approval:
                return False
            self._approval_choice = str(decision or "").strip()
            self._pending_approval = None
            self._approval_event.set()
            return True

    def pending_approval(self):
        with self._lock:
            return dict(self._pending_approval) if self._pending_approval else None

    def close(self, grace_s=1.5):
        with self._lock:
            if self._closed:
                return
            self._closed = True
            self.running = False
            self.busy = False
            self._approval_choice = "deny"
            self._approval_event.set()
            proc = self._proc
        if proc and proc.poll() is None:
            try:
                if proc.stdin:
                    proc.stdin.close()
            except Exception:
                pass
            try:
                os.killpg(proc.pid, signal.SIGTERM)
            except OSError:
                try:
                    proc.terminate()
                except OSError:
                    pass
            deadline = time.time() + grace_s
            while time.time() < deadline and proc.poll() is None:
                time.sleep(0.05)
            if proc.poll() is None:
                try:
                    os.killpg(proc.pid, signal.SIGKILL)
                except OSError:
                    try:
                        proc.kill()
                    except OSError:
                        pass
        if self._on_exit:
            try:
                self._on_exit(self)
            except Exception:
                pass


# ---------------------------------------------------------------------------
# 1. Claude Code Adapter (bidirectional stream-json NDJSON)
# ---------------------------------------------------------------------------
class ClaudeStreamSession(StructuredSession):
    can_steer = True

    def start(self, initial_prompt=""):
        bin_path = self._bin("claude")
        if not bin_path:
            raise FileNotFoundError("claude CLI not found in PATH")
        argv = [
            bin_path, "--print", "--verbose",
            "--input-format", "stream-json",
            "--output-format", "stream-json",
            "--include-partial-messages",
        ]
        argv += ["--permission-mode", self.permission]
        # T3 installs canUseTool in every mode (AskUserQuestion, ask rules): the CLI then asks JoeBro over stdio.
        argv += ["--permission-prompt-tool", "stdio"]
        if self.permission == "bypassPermissions":
            argv.append("--dangerously-skip-permissions")
        if self.model:
            argv += ["--model", self.model]
        if self.provider_session_id:
            argv += ["--resume", self.provider_session_id]

        argv = claude_profile_argv(argv, self.account_profile)

        env = clean_env()
        # T3 ClaudeHome.mergeClaudeProcessEnvironment: drop a parent Claude session's variables and set our own
        # entrypoint. The CLI default for -p is "sdk-cli", which `claude --resume` hides; "joebro" is listed,
        # so every session JoeBro starts can be resumed from a terminal in the same folder.
        for k in CLAUDE_HOST_SESSION_VARIABLES:
            env.pop(k, None)
        env["CLAUDE_CODE_ENTRYPOINT"] = "joebro"
        env["JOEBRO_THREAD_ID"] = self.id
        env["JOEBRO_HARNESS"] = "claude"
        self._proc = self._popen(
            argv, env=env,
            stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
            text=True, bufsize=1, start_new_session=True,
        )
        self.pid = self._proc.pid
        self.running = True
        threading.Thread(target=self._read_loop, daemon=True, name="jb-claude-" + self.id).start()
        self.poll_status()
        threading.Thread(target=self._drain_stderr, daemon=True).start()
        self.emit("start", pid=self.pid, provider_session_id=self.provider_session_id)
        if initial_prompt:
            self.send_prompt(initial_prompt)

    def send_prompt(self, text, images=None, steer=False, message_id=""):
        text = str(text or "").strip()
        images = [i for i in (images or []) if i.get("data")]
        if not text and not images:
            return
        self._ready.wait(180)
        if text.startswith("/model "):
            self.set_model(text[7:].strip())
        if not self._proc or self._proc.poll() is not None:
            raise RuntimeError("Claude session is not running")
        if not steer:
            self.busy = True
            self._streaming_text = []
        self._emit_prompt(text, images, message_id)
        content = ([{"type": "text", "text": text}] if text else []) + [
            {"type": "image", "source": {"type": "base64", "media_type": i.get("mime") or "image/png", "data": i["data"]}}
            for i in images]
        m = {"type": "user", "message": {"role": "user", "content": content if images else text}}
        if steer:
            # T3 ClaudeAdapterV2: steer with "next". "now" makes Claude Code cancel the tool calls in flight and
            # report them as a user refusal, which is what stopped agents dead on Enter-again.
            m["priority"] = "next"
        msg = json.dumps(m, ensure_ascii=False)
        with self._lock:
            self._proc.stdin.write(msg + "\n")
            self._proc.stdin.flush()

    def _control_reply(self, request_id, body):
        msg = {"type": "control_response", "response": {"subtype": "success", "request_id": request_id, "response": body}}
        with self._lock:
            if self._proc and self._proc.poll() is None:
                self._proc.stdin.write(json.dumps(msg, ensure_ascii=False) + "\n")
                self._proc.stdin.flush()

    def _ask(self, req_id, title, options, question=None):
        """Hold the CLI's request until the app answers (decide/answer). Returns the choice, or None."""
        with self._lock:
            self._approval_event.clear()
            self._approval_choice = None
            self._pending_approval = {"id": str(req_id), "title": _short(title, 400), "options": options,
                                      **({"question": question} if question else {})}
        self.emit("waiting", text=("Question: " if question else "") + _short(title, 180), options=options)
        self._approval_event.wait(timeout=1800.0)
        with self._lock:
            choice, self._pending_approval = self._approval_choice, None
        self.emit("meta", status="running")
        return None if choice in (None, "__cancelled__", "deny") and question else choice

    def _can_use_tool(self, ev):
        """T3 ClaudeAdapterV2 canUseTool: AskUserQuestion -> the app's question card; other asks -> Approve/Deny."""
        rid, req = ev.get("request_id"), ev.get("request") or {}
        tool, inp, tuid = str(req.get("tool_name") or ""), req.get("input") or {}, req.get("tool_use_id")
        try:
            if tool == "AskUserQuestion":
                answers = {}
                for q in (inp.get("questions") or []):
                    if not isinstance(q, dict):
                        continue
                    text = str(q.get("question") or "")
                    opts = [{"id": str(o.get("label") or ""), "label": str(o.get("label") or ""),
                             "description": str(o.get("description") or ""), "kind": "answer"}
                            for o in (q.get("options") or []) if isinstance(o, dict)]
                    opts.append({"id": "__other__", "label": "Type something", "kind": "freeform"})
                    got = self._ask(rid, text, opts, question={"header": str(q.get("header") or ""), "multi": bool(q.get("multiSelect"))})
                    if got is None:
                        self._control_reply(rid, {"behavior": "deny", "message": "User cancelled tool execution."})
                        return
                    answers[text] = got
                self._control_reply(rid, {"behavior": "allow", "updatedInput": {"questions": inp.get("questions"), "answers": answers},
                                          "toolUseID": tuid})
                return
            if self.full_access:
                self._control_reply(rid, {"behavior": "allow", "updatedInput": inp, "toolUseID": tuid})
                return
            detail = inp.get("command") or inp.get("file_path") or inp.get("url") or inp.get("pattern") or ""
            title = (req.get("display_name") or tool) + (": " + str(detail) if detail else "")
            label = "Approve plan" if tool == "ExitPlanMode" else "Approve"
            got = str(self._ask(rid, title, [{"id": "approve", "label": label, "kind": "allow"},
                                             {"id": "deny", "label": "Deny", "kind": "reject"}]) or "deny").lower()
            if got in ("approve", "accept", "allow", "yes", "y"):
                self._control_reply(rid, {"behavior": "allow", "updatedInput": inp, "toolUseID": tuid})
            else:
                self._control_reply(rid, {"behavior": "deny", "message": "The user denied this.", "toolUseID": tuid})
        except Exception:
            log.exception("can_use_tool failed")
            try:
                self._control_reply(rid, {"behavior": "deny", "message": "JoeBro couldn't ask the user."})
            except Exception:
                pass

    def interrupt(self):
        # Stop the turn, keep the session (a signal would kill ssh / the CLI).
        if self._proc and self._proc.poll() is None:
            req = {"type": "control_request", "request_id": "int_" + uuid.uuid4().hex[:8], "request": {"subtype": "interrupt"}}
            with self._lock:
                self._proc.stdin.write(json.dumps(req) + "\n")
                self._proc.stdin.flush()
        # The provider's result settles the interrupted turn before the next prompt.

    def set_permission(self, mode):
        super().set_permission(mode)
        if self._proc and self._proc.poll() is None:
            req = {"type": "control_request", "request_id": "perm_" + uuid.uuid4().hex[:8],
                   "request": {"subtype": "set_permission_mode", "mode": self.permission}}
            with self._lock:
                self._proc.stdin.write(json.dumps(req) + "\n")
                self._proc.stdin.flush()
        return True

    def _control(self, subtype, **fields):
        """Claude Code control request (what T3/the Agent SDK use); replies arrive as control_response."""
        if self._proc and self._proc.poll() is None:
            req = {"type": "control_request", "request_id": "q_%s_%s" % (subtype, uuid.uuid4().hex[:6]),
                   "request": dict(fields, subtype=subtype)}
            with self._lock:
                self._proc.stdin.write(json.dumps(req) + "\n")
                self._proc.stdin.flush()

    def poll_status(self):
        self._control("get_usage")
        self._control("get_settings")

    def set_effort(self, level):
        self._control("apply_flag_settings", settings={"effortLevel": str(level)})
        self._control("get_settings")
        return True

    def _drain_stderr(self):
        try:
            for i, line in enumerate(self._proc.stderr):
                if i < 40 and str(line).strip():
                    log.warning("%s %s stderr: %s", self.harness, self.id, str(line).rstrip()[:300])
        except Exception:
            pass

    def _read_loop(self):
        try:
            for raw in self._proc.stdout:
                try:
                    line = raw.strip()
                    if not line:
                        continue
                    try:
                        ev = json.loads(line)
                    except ValueError:
                        continue
                    try:
                        self._handle_event(ev)
                    except Exception:      # one odd event must never end the session
                        log.exception("adapter event failed: %s", line[:300])
                except Exception:      # one odd event must never end the session
                    log.exception("adapter line failed")
        except Exception:
            pass
        finally:
            self.running = False
            self.busy = False
            if not self._closed:
                self._closed = True
                if self._on_exit:
                    try:
                        self._on_exit(self)
                    except Exception:
                        pass

    def _handle_event(self, ev):
        et = ev.get("type")
        if ev.get("session_id") and not self.provider_session_id:
            self.provider_session_id = str(ev["session_id"])
            self.emit("session_id", provider_session_id=self.provider_session_id)
        if et == "control_request" and (ev.get("request") or {}).get("subtype") == "can_use_tool":
            threading.Thread(target=self._can_use_tool, args=(ev,), daemon=True).start()
            return
        if et == "control_cancel_request":       # the CLI withdrew its ask (interrupt): release the waiter
            with self._lock:
                if self._pending_approval and self._pending_approval.get("id") == str(ev.get("request_id")):
                    self._approval_choice, self._pending_approval = "__cancelled__", None
                    self._approval_event.set()
            return
        if et == "control_response":
            r = ev.get("response") or {}
            rid, body = str(r.get("request_id") or ""), r.get("response") or {}
            if rid.startswith("q_get_usage") and body.get("rate_limits"):
                lim = {}
                for k, v in body["rate_limits"].items():
                    if k in ("five_hour", "seven_day") and isinstance(v, dict) and v.get("utilization") is not None:
                        rs = v.get("resets_at")
                        try:
                            from datetime import datetime
                            rs = datetime.fromisoformat(str(rs)).timestamp() if rs else None
                        except ValueError:
                            rs = None
                        lim[k] = {"used": float(v["utilization"]) / 100, "resets": rs}
                if lim:
                    self.emit("meta", limits=lim)
            elif rid.startswith("q_get_settings"):
                self.auto_continue = bool((body.get("effective") or {}).get("autoContinueAtUsageLimit"))
                eff = (body.get("applied") or {}).get("effort")
                if eff:
                    self.emit("meta", effort=str(eff))
            return
        # T3 ClaudeAdapterV2: frames with parent_tool_use_id belong to a subagent, never the main thread.
        # Claude Code's own Subagent hooks already report each one as its own row (real agent id + name).
        if ev.get("parent_tool_use_id") and et in ("assistant", "user", "stream_event"):
            return
        if et == "system":
            if ev.get("model"):
                self.model = str(ev["model"])
            cmds = ev.get("slash_commands")
            if isinstance(cmds, list) and cmds:
                self.slash_commands = [("/" + c.lstrip("/")) for c in cmds if isinstance(c, str)]
            self.emit("meta", model=self.model, slash_commands=self.slash_commands,
                      provider_session_id=self.provider_session_id)
        elif et == "stream_event":
            inner = ev.get("event") or {}
            if inner.get("type") == "content_block_delta":
                delta = inner.get("delta") or {}
                if delta.get("type") == "text_delta" and delta.get("text"):
                    chunk = str(delta["text"])
                    self._streaming_text.append(chunk)
                    self.emit("delta", text=chunk)
        elif et == "assistant":
            msg = ev.get("message") or {}
            for blk in msg.get("content") or []:
                if not isinstance(blk, dict):
                    continue
                bt = blk.get("type")
                if bt == "tool_use":
                    name = str(blk.get("name") or "tool")
                    inp = blk.get("input") or {}
                    self.emit("tool", tool=name, text=_label(inp), info=tool_info(inp, tid=blk.get("id")), said=self._said())
                elif bt == "text" and blk.get("text") and not self._streaming_text:
                    self._streaming_text.append(str(blk["text"]))
                    self.emit("delta", text=str(blk["text"]))
        elif et == "user":      # tool results come back as a user message
            for blk in (ev.get("message") or {}).get("content") or []:
                if isinstance(blk, dict) and blk.get("type") == "tool_result":
                    self.emit("tool_done", info=tool_info(None, blk.get("content") or "", tid=blk.get("tool_use_id")))
        elif et == "rate_limit_event":
            # Account-wide plan windows: {"five_hour": {...}, "seven_day": {...}} -> used 0..1 + reset epoch.
            wins = (ev.get("rate_limit_info") or {}).get("unifiedWindows") or {}
            limits = {k: {"used": v.get("utilization"), "resets": v.get("resetsAt")}
                      for k, v in wins.items() if isinstance(v, dict)}
            if limits:
                self.emit("meta", limits=limits)
        elif et == "result":
            self.poll_status()
            usage = ev.get("usage") or {}
            last = (usage.get("iterations") or [usage])[-1] or {}
            used = sum(int(last.get(k) or 0) for k in ("input_tokens", "cache_read_input_tokens",
                                                       "cache_creation_input_tokens", "output_tokens"))
            window = max([int((m or {}).get("contextWindow") or 0) for m in (ev.get("modelUsage") or {}).values()] or [0])
            if used:
                self.emit("meta", context={"used": used, "window": window})
            final_text = self._final(ev.get("result"))
            _status, notice = claude_result_outcome(ev)   # T3 ClaudeAdapterV2.terminalStatusFromResult
            if notice and getattr(self, "auto_continue", False) and LIMIT_HINT.search(notice):
                # autoContinueAtUsageLimit: the harness will pick the turn back up by itself at reset; say so.
                notice = notice.rstrip(". ") + " \u00b7 Claude Code will continue automatically when the limit resets"
            self.emit("stop", text=final_text, notice=notice,
                      provider_session_id=self.provider_session_id,
                      cost_usd=ev.get("total_cost_usd"))


# T3 ClaudeAdapterV2: terminalStatusFromResult + resultUserFacingError + terminalResultError.
# A user interrupt ends the turn with is_error and subtype error_during_execution: that is "interrupted",
# never an error banner. Banner text comes from result.errors / terminal_reason, never the reply text.
_CTX_FULL = "Claude stopped: the prompt exceeds the model's context window. Run /compact or start a new thread."
_TERMINAL_ERRORS = {
    "malformed_tool_use_exhausted": "Claude gave up after repeated malformed tool calls.",
    "budget_exhausted": "Claude stopped: the turn's token budget was exhausted.",
    "structured_output_retry_exhausted": "Claude could not produce the requested structured output.",
    "tool_deferred_unavailable": "Claude could not resume a deferred tool call: the tool is no longer available.",
    "turn_setup_failed": "Claude could not start the turn.",
    "rapid_refill_breaker": "Claude stopped: the context refilled too quickly after compaction.",
    "prompt_too_long": _CTX_FULL,
    "image_error": "Claude stopped: an image in the conversation could not be processed.",
    "model_error": "Claude stopped: the model returned an error.",
}


LIMIT_HINT = re.compile(r"usage limit|rate.?limit|hit your (?:\d+-hour |weekly )?limit|limit reached|resets", re.I)


def split_limit_reply(text):
    """Antigravity says it's out of quota as a plain reply ("⚠ Individual quota reached…"): that's a usage
    limit (red !, hand-over offer), not an answer. Returns (reply, notice)."""
    t = (text or "").strip()
    if t.startswith("\u26a0") and (LIMIT_HINT.search(t) or "quota" in t.lower()):
        return "", t.lstrip("\u26a0\ufe0f ").strip()[:300]
    return text, ""


def claude_result_outcome(ev):
    """-> (status, notice): status is completed/interrupted/cancelled/failed; notice only when failed."""
    reason = ev.get("terminal_reason")
    errors = [e for e in (ev.get("errors") or []) if isinstance(e, str) and not e.startswith("[ede_diagnostic]")]
    hint = errors[0] if errors else None
    if ev.get("api_error_status") == 429 and not hint:
        hint = str(ev.get("result") or "Rate limited")
    if reason in ("aborted_tools", "aborted_streaming"):
        return "interrupted", ""
    term = (hint or "Claude gave up after repeated API errors.") if reason == "api_error" else \
           (hint or _CTX_FULL) if reason == "blocking_limit" else _TERMINAL_ERRORS.get(reason)
    if ev.get("subtype") == "success":
        if ev.get("api_error_status") == 529:
            return "failed", "API overloaded, try again shortly"
        if ev.get("api_error_status") == 429 or term or ev.get("is_error"):
            # success + is_error: the result text IS the harness's own error line ("You've hit your limit ·
            # resets 3:50pm (Europe/Amsterdam)"), passed through verbatim rather than paraphrased.
            return "failed", str(term or hint or ev.get("result") or "Claude stopped with an error")[:300]
        return "completed", ""
    low = "\n".join(errors).lower()
    if "interrupt" in low:
        return "interrupted", ""
    if "cancel" in low:
        return "cancelled", ""
    return "failed", str(term or hint or "Claude stopped with an error")[:300]


# ---------------------------------------------------------------------------
# 2. Antigravity Adapter (`agy acp` — ACP JSON-RPC 2.0 over stdio)
# ---------------------------------------------------------------------------
class AgyAcpSession(StructuredSession):
    def __init__(self, *args, **kwargs):
        super().__init__(*args, **kwargs)
        self._rpc_id = 0
        self._pending_rpc = {}     # id -> (threading.Event, result_box)
        self._acp_session_id = ""

    def _send_rpc(self, method, params=None, timeout=30.0):
        with self._lock:
            self._rpc_id += 1
            rid = self._rpc_id
            ev = threading.Event()
            box = {}
            self._pending_rpc[rid] = (ev, box)
            req = {"jsonrpc": "2.0", "id": rid, "method": method, "params": params or {}}
            self._proc.stdin.write(json.dumps(req, ensure_ascii=False) + "\n")
            self._proc.stdin.flush()
        if not ev.wait(timeout):
            with self._lock:
                self._pending_rpc.pop(rid, None)
            raise TimeoutError("ACP %s timed out" % method)
        if "error" in box:
            raise RuntimeError(str(box["error"]))
        return box.get("result") or {}

    def _send_notify(self, method, params=None):
        if not self._proc or self._proc.poll() is not None:
            return
        with self._lock:
            msg = {"jsonrpc": "2.0", "method": method, "params": params or {}}
            self._proc.stdin.write(json.dumps(msg, ensure_ascii=False) + "\n")
            self._proc.stdin.flush()

    def _reply_rpc(self, req_id, result):
        with self._lock:
            if self._closed or not self._proc or self._proc.poll() is not None:
                return
            msg = {"jsonrpc": "2.0", "id": req_id, "result": result}
            try:
                self._proc.stdin.write(json.dumps(msg, ensure_ascii=False) + "\n")
                self._proc.stdin.flush()
            except (OSError, ValueError):
                if not self._proc.stdin.closed and self._proc.poll() is None:
                    raise

    def start(self, initial_prompt=""):
        bin_path = self._bin("agy")
        if not bin_path:
            raise FileNotFoundError("agy CLI not found in PATH")
        argv = [bin_path, "acp"]
        env = clean_env()
        env["JOEBRO_THREAD_ID"] = self.id
        env["JOEBRO_HARNESS"] = "agy"
        self._proc = self._popen(
            argv, env=env,
            stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
            text=True, bufsize=1, start_new_session=True,
        )
        self.pid = self._proc.pid
        self.running = True
        threading.Thread(target=self._read_loop, daemon=True, name="jb-agy-" + self.id).start()
        threading.Thread(target=self._drain_stderr, daemon=True).start()

        # ACP handshake: initialize -> session/load (if resuming) or session/new
        hello = self._send_rpc("initialize", {
            "protocolVersion": 1,
            "clientCapabilities": {},
            "clientInfo": {"name": "joebro", "version": "2.0.0"},
        }, timeout=20.0)
        if self.provider_session_id:
            params = {"sessionId": self.provider_session_id, "cwd": self.cwd, "mcpServers": []}
            capabilities = hello.get("agentCapabilities") or {}
            resume = (capabilities.get("sessionCapabilities") or {}).get("resume")
            method = "session/resume" if resume is not None and resume is not False else "session/load"
            res = self._send_rpc(method, params, timeout=20.0)
            self._acp_session_id = str(res.get("sessionId") or self.provider_session_id)
        else:
            res = self._send_rpc("session/new", {"cwd": self.cwd, "mcpServers": []}, timeout=20.0)
            self._acp_session_id = str(res.get("sessionId") or res.get("id") or "")
            if self._acp_session_id:
                self.provider_session_id = self._acp_session_id
        self._default_model = ((res.get("models") or {}).get("currentModelId") or "")
        if self.effort and (self.model or self._default_model).rsplit("-", 1)[-1] in ("low","medium","high","xhigh","max","none"):
            self.model = (self.model or self._default_model).rsplit("-", 1)[0] + "-" + self.effort
        if self.model and self._acp_session_id:
            try:
                self._send_rpc("session/set_model", {"sessionId": self._acp_session_id, "modelId": self.model}, timeout=10.0)
            except Exception:
                pass
        modes = (res or {}).get("modes") or {} if isinstance(res, dict) else {}
        avail = [{"id": str(m.get("id")), "label": str(m.get("name") or m.get("id"))}
                 for m in (modes.get("availableModes") or []) if isinstance(m, dict) and m.get("id")]
        if avail:
            native_ids = {m["id"] for m in avail}
            # JoeBro's own auto-approve levels only where Antigravity has no native equivalent (no doubles).
            covered = {"auto_edit": "accept-edits" in native_ids}
            avail.extend(m for m in self.permission_modes
                         if m["id"] in ("auto_edit", "yolo") and m["id"] not in native_ids and not covered.get(m["id"]))
            self.permission_modes = avail
            if self._requested_permission in native_ids:
                self.permission = self._requested_permission
            if self.permission not in {m["id"] for m in avail}:
                self.permission = modes.get("currentModeId") or avail[0]["id"]
        if self._acp_session_id and self.permission != (modes.get("currentModeId") or "default"):
            self._set_acp_mode()
        self.emit("meta", permission=self.permission, permission_modes=self.permission_modes,
                  model=self.model or self._default_model)
        self.emit("start", pid=self.pid, provider_session_id=self.provider_session_id)
        if initial_prompt:
            self.send_prompt(initial_prompt)

    def set_model(self, model):
        self.model = str(model or "").strip()
        if self._acp_session_id and self.model:
            try:
                self._send_rpc("session/set_model", {"sessionId": self._acp_session_id, "modelId": self.model}, timeout=10.0)
            except Exception:
                pass
        self.effort = ""
        self.emit("model", model=self.model, effort=self.effort)
        return True

    def set_effort(self, level):
        model = self.model or self._default_model
        base = model.rsplit("-", 1)[0]
        variant = base + "-" + level
        self._send_rpc("session/set_model", {"sessionId": self._acp_session_id, "modelId": variant}, timeout=10.0)
        self.model = variant
        self.effort = level
        self.emit("meta", model=variant, effort=level)
        return True

    can_steer = True

    def send_prompt(self, text, images=None, steer=False, message_id=""):
        text = str(text or "").strip()
        images = [i for i in (images or []) if i.get("data")]
        if not text and not images:
            return
        self._ready.wait(180)
        if not self._acp_session_id:
            raise RuntimeError("Antigravity ACP session not initialized")
        self.busy = True
        if not steer:
            self._streaming_text = []
        self._prompt_revision = getattr(self, "_prompt_revision", 0) + 1
        revision = self._prompt_revision
        self._emit_prompt(text, images, message_id)

        def _run_turn():
            try:
                self._send_rpc("session/prompt", {
                    "sessionId": self._acp_session_id,
                    "prompt": ([{"type": "text", "text": text}] if text else []) +
                              [{"type": "image", "mimeType": i.get("mime") or "image/png", "data": i["data"]} for i in images],
                }, timeout=3600.0)
                if revision != self._prompt_revision:
                    return
                final, notice = split_limit_reply(self._final())
                self.emit("stop", text=final, notice=notice, provider_session_id=self.provider_session_id)
            except Exception as exc:
                if revision == self._prompt_revision:
                    self.emit("stop", text="", notice=str(exc)[:300])

        threading.Thread(target=_run_turn, daemon=True).start()

    def interrupt(self):
        if self._acp_session_id:
            self._send_notify("session/cancel", {"sessionId": self._acp_session_id})

    def _drain_stderr(self):
        try:
            for _ in self._proc.stderr:
                pass
        except Exception:
            pass

    def _read_loop(self):
        try:
            for raw in self._proc.stdout:
                try:
                    line = raw.strip()
                    if not line:
                        continue
                    try:
                        msg = json.loads(line)
                    except ValueError:
                        continue
                    # Response to our outbound request
                    if "id" in msg and "method" not in msg:
                        rid = msg["id"]
                        with self._lock:
                            pair = self._pending_rpc.pop(rid, None)
                        if pair:
                            ev, box = pair
                            if "error" in msg:
                                box["error"] = msg["error"]
                            else:
                                box["result"] = msg.get("result")
                            ev.set()
                        continue
                    method = msg.get("method")
                    params = msg.get("params") or {}
                    if method == "session/update":
                        self._handle_update(params)
                    elif method == "session/request_permission" and "id" in msg:
                        threading.Thread(target=self._handle_permission, args=(msg["id"], params), daemon=True).start()
                except Exception:      # one odd event must never end the session
                    log.exception("adapter line failed")
        except Exception:
            pass
        finally:
            self.running = False
            self.busy = False
            with self._lock:
                for _, (ev, box) in list(self._pending_rpc.items()):
                    box["error"] = "ACP process exited"
                    ev.set()
                self._pending_rpc.clear()
            if not self._closed:
                self._closed = True
                if self._on_exit:
                    try:
                        self._on_exit(self)
                    except Exception:
                        pass

    def _handle_update(self, params):
        upd = params.get("update") or params
        ut = str(upd.get("sessionUpdate") or upd.get("type") or "")
        if ut == "agent_message_chunk":
            content = upd.get("content") or {}
            txt = content.get("text") if isinstance(content, dict) else str(content)
            if txt:
                self._streaming_text.append(txt)
                self.emit("delta", text=txt)
        elif ut in ("tool_call", "tool_call_update"):
            title = str(upd.get("title") or upd.get("name") or "tool")
            status = str(upd.get("status") or "")
            tid = upd.get("toolCallId")
            if ut == "tool_call":
                inp = upd.get("rawInput") if isinstance(upd.get("rawInput"), dict) else {}
                locs = upd.get("locations") or []
                if locs and isinstance(locs[0], dict) and locs[0].get("path") and "path" not in inp:
                    inp = dict(inp, path=locs[0]["path"])
                self.emit("tool", tool=title, text=_label(inp) or _short(status, 80), info=tool_info(inp, tid=tid), said=self._said())
            if status in ("completed", "failed"):
                out = upd.get("rawOutput")
                if out is None:
                    out = [c.get("content") for c in upd.get("content") or [] if isinstance(c, dict) and isinstance(c.get("content"), dict)]
                self.emit("tool_done", info=tool_info(None, out if out else "", tid=tid))
        elif ut == "available_commands_update":
            cmds = upd.get("availableCommands") or []
            parsed = [("/" + str(c.get("name") or "").lstrip("/")) for c in cmds if isinstance(c, dict) and c.get("name")]
            if parsed:
                self.slash_commands = parsed
                self.emit("meta", slash_commands=self.slash_commands)

    def _set_acp_mode(self):
        try:
            # T3: agy rejects yolo/auto_edit as session modes; those stay "default" and JoeBro answers its asks.
            mode = "default" if self.permission in ("yolo", "auto_edit") else self.permission
            try:
                self._send_rpc("session/set_mode", {"sessionId": self._acp_session_id, "modeId": mode}, timeout=10.0)
            except Exception:
                if mode != "default":       # no native Auto on this session
                    self._send_rpc("session/set_mode", {"sessionId": self._acp_session_id, "modeId": "default"}, timeout=10.0)
        except Exception:
            pass

    def set_permission(self, mode):
        super().set_permission(mode)
        if self._acp_session_id:
            threading.Thread(target=self._set_acp_mode, daemon=True).start()
        return True

    def _handle_permission(self, req_id, params):
        opts = params.get("options") or []
        tool = params.get("toolCall") or {}
        title = str(tool.get("title") or params.get("title") or "Permission requested")
        # Auto-approve what the mode allows (YOLO: everything; Accept edits: file edits and reads).
        kind = str(tool.get("kind") or "").lower()
        if self.full_access or (self.permission == "auto_edit" and kind in ("edit", "read", "search", "think")):
            allow = next((o for o in opts if "allow" in str(o.get("kind") or "").lower()), opts[0] if opts else None)
            if allow:
                self._reply_rpc(req_id, {"outcome": {"outcome": "selected", "optionId": allow["optionId"]}})
                return
        formatted_opts = [{"id": str(o.get("optionId") or i), "label": str(o.get("name") or o.get("kind") or "Allow"),
                           "kind": str(o.get("kind") or "")} for i, o in enumerate(opts)]
        with self._lock:
            self._approval_event.clear()
            self._approval_choice = None
            self._pending_approval = {"id": str(req_id), "title": title, "options": formatted_opts}
        self.emit("waiting", text=title, options=formatted_opts)
        self._approval_event.wait(timeout=600.0)
        choice = (self._approval_choice or "deny").lower()
        chosen = None
        for o in formatted_opts:
            if o["id"].lower() == choice:
                chosen = o["id"]
                break
        if not chosen:
            want_allow = choice in ("approve", "allow", "yes", "y", "1")
            for o in formatted_opts:
                if want_allow and "allow" in o["kind"].lower():
                    chosen = o["id"]; break
                if not want_allow and ("reject" in o["kind"].lower() or "deny" in o["kind"].lower()):
                    chosen = o["id"]; break
        if chosen:
            self._reply_rpc(req_id, {"outcome": {"outcome": "selected", "optionId": chosen}})
        else:
            self._reply_rpc(req_id, {"outcome": {"outcome": "cancelled"}})


# ---------------------------------------------------------------------------
# 3. Codex Adapter (`codex app-server` — JSON-RPC 2.0 over stdio)
# ---------------------------------------------------------------------------
def codex_efforts(model):
    """Reasoning efforts one model/list entry supports, in Codex's own order."""
    return [str(e.get("reasoningEffort")) for e in (model or {}).get("supportedReasoningEfforts") or []
            if isinstance(e, dict) and e.get("reasoningEffort")]


class CodexAppServerSession(StructuredSession):
    def __init__(self, *args, **kwargs):
        super().__init__(*args, **kwargs)
        self._rpc_id = 0
        self._pending_rpc = {}
        self._thread_id = ""
        self._turn_id = ""

    def _send_rpc(self, method, params=None, timeout=30.0):
        with self._lock:
            self._rpc_id += 1
            rid = self._rpc_id
            ev = threading.Event()
            box = {}
            self._pending_rpc[rid] = (ev, box)
            req = {"jsonrpc": "2.0", "id": rid, "method": method, "params": params or {}}
            self._proc.stdin.write(json.dumps(req, ensure_ascii=False) + "\n")
            self._proc.stdin.flush()
        if not ev.wait(timeout):
            with self._lock:
                self._pending_rpc.pop(rid, None)
            raise TimeoutError("Codex %s timed out" % method)
        if "error" in box:
            raise RuntimeError(str(box["error"]))
        return box.get("result") or {}

    def _reply_rpc(self, req_id, result):
        with self._lock:
            if self._closed or not self._proc or self._proc.poll() is not None:
                return
            msg = {"jsonrpc": "2.0", "id": req_id, "result": result}
            try:
                self._proc.stdin.write(json.dumps(msg, ensure_ascii=False) + "\n")
                self._proc.stdin.flush()
            except (OSError, ValueError):
                if not self._proc.stdin.closed and self._proc.poll() is None:
                    raise

    def start(self, initial_prompt=""):
        bin_path = self._bin("codex")
        if not bin_path:
            raise FileNotFoundError("codex CLI not found in PATH")
        env = clean_env()
        env["JOEBRO_THREAD_ID"] = self.id
        env["JOEBRO_HARNESS"] = "codex"
        self._proc = self._popen(
            [bin_path, "app-server"], env=env,
            stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
            text=True, bufsize=1, start_new_session=True,
        )
        self.pid = self._proc.pid
        self.running = True
        threading.Thread(target=self._read_loop, daemon=True, name="jb-codex-" + self.id).start()
        threading.Thread(target=self._drain_stderr, daemon=True).start()

        self._send_rpc("initialize", {"clientInfo": {"name": "joebro", "version": "2.0.0"}}, timeout=20.0)
        approval, sandbox = CODEX_POLICY.get(self.permission, CODEX_POLICY["auto"])
        resumed = False
        if self.provider_session_id:
            try:
                res = self._send_rpc("thread/resume", {
                    "threadId": self.provider_session_id,
                    "cwd": self.cwd,
                    "approvalPolicy": approval,
                    "sandbox": sandbox,
                }, timeout=20.0)
                t = res.get("thread") or res
                self._thread_id = str(t.get("id") or self.provider_session_id)
                self.effort = self.effort or str(res.get("reasoningEffort") or "")
                resumed = True
            except Exception as exc:
                if "active writer" in str(exc):
                    # Codex lets one process write a thread: it's still open elsewhere (usually a terminal).
                    raise RuntimeError("this session is still open in another Codex (usually a terminal). "
                                       "Close it there, or carry on in that terminal, then send again. "
                                       "Your message wasn't delivered.") from exc
                raise RuntimeError("Could not resume Codex session: %s" % exc) from exc
        if not resumed:
            params = {"cwd": self.cwd, "approvalPolicy": approval, "sandbox": sandbox}
            if self.model:
                params["model"] = self.model
            res = self._send_rpc("thread/start", params, timeout=20.0)
            t = res.get("thread") or res
            self._thread_id = str(t.get("id") or "")
            self.effort = self.effort or str(res.get("reasoningEffort") or "")
            if self._thread_id:
                self.provider_session_id = self._thread_id
        self.emit("start", pid=self.pid, provider_session_id=self.provider_session_id)
        self.emit("meta", effort=self.effort or "medium")       # Codex's default when config names none
        self.model = self.model or str(res.get("model") or "")
        threading.Thread(target=self._read_efforts, daemon=True).start()
        threading.Thread(target=self._read_rate_limits, daemon=True).start()
        if initial_prompt:
            self.send_prompt(initial_prompt)

    def _read_efforts(self):
        """T3 CodexProvider: the efforts a model takes come from model/list (supportedReasoningEfforts),
        never a fixed list; a level the model doesn't support fails every turn."""
        try:
            models, cursor = [], None
            for _ in range(5):
                r = self._send_rpc("model/list", {"cursor": cursor} if cursor else {}, timeout=8.0)
                models += r.get("data") or []
                cursor = r.get("nextCursor")
                if not cursor:
                    break
        except (RuntimeError, OSError):
            return
        m = (next((m for m in models if m.get("model") == self.model), None)
             or next((m for m in models if m.get("isDefault")), None) or {})
        opts = codex_efforts(m)
        if opts:
            self.emit("meta", effort_options=opts, model=self.model or str(m.get("model") or ""))

    def _emit_rate_limits(self, report):
        from jb_harness_state import windows
        limits = windows(report)
        if limits:
            self.emit("meta", limits=limits)

    def _read_rate_limits(self):
        try:
            self._emit_rate_limits(self._send_rpc("account/rateLimits/read", timeout=8.0))
        except (RuntimeError, OSError):
            pass

    def send_prompt(self, text, images=None, steer=False, message_id=""):
        text = str(text or "").strip()
        images = [i for i in (images or []) if i.get("data")]
        if not text and not images:
            return
        self._ready.wait(180)
        if not self._thread_id:
            raise RuntimeError("Codex thread not initialized")
        params = {"threadId": self._thread_id, "input": ([{"type": "text", "text": text}] if text else []) + [
            {"type": "image", "url": "data:%s;base64,%s" % (i.get("mime") or "image/png", i["data"])} for i in images]}
        if self.model:
            params["model"] = self.model
        approval, sandbox = CODEX_POLICY.get(self.permission, CODEX_POLICY["auto"])
        if self.effort:
            params["effort"] = self.effort             # per turn, as T3 (resume drops a pinned effort)
        params["approvalPolicy"] = approval            # per turn, as T3: a mode switch applies next message
        params["sandboxPolicy"] = CODEX_SANDBOX[sandbox]
        if self.permission == "auto":
            params["approvalsReviewer"] = "auto_review"

        if steer:
            turn_id = self._turn_id
            if not turn_id:
                raise RuntimeError("The Codex turn is still starting")
            steer_params = {"threadId": self._thread_id, "expectedTurnId": turn_id, "input": params["input"]}
            if message_id:
                steer_params["clientUserMessageId"] = message_id
            try:
                self._send_rpc("turn/steer", steer_params, timeout=10.0)
            except TimeoutError:
                # The provider might have accepted the RPC before its response was lost.
                self.emit("tool", tool="Steer", text="Codex delivery could not be confirmed")
                return
            self._emit_prompt(text, images, message_id)
            return

        self.busy = True
        self._streaming_text = []
        self._emit_prompt(text, images, message_id)

        def _kick():
            try:
                self._send_rpc("turn/start", params, timeout=30.0)
            except Exception as exc:
                self.emit("stop", text="", notice=str(exc)[:300])

        threading.Thread(target=_kick, daemon=True).start()

    @property
    def can_steer(self):
        return bool(self._turn_id)

    def interrupt(self):
        if self._thread_id and self._turn_id:
            self._send_rpc("turn/interrupt", {"threadId": self._thread_id, "turnId": self._turn_id}, timeout=5.0)

    def _drain_stderr(self):
        try:
            for _ in self._proc.stderr:
                pass
        except Exception:
            pass

    def _read_loop(self):
        try:
            for raw in self._proc.stdout:
                try:
                    line = raw.strip()
                    if not line:
                        continue
                    try:
                        msg = json.loads(line)
                    except ValueError:
                        continue
                    if "id" in msg and "method" not in msg:
                        rid = msg["id"]
                        with self._lock:
                            pair = self._pending_rpc.pop(rid, None)
                        if pair:
                            ev, box = pair
                            if "error" in msg:
                                box["error"] = msg["error"]
                            else:
                                box["result"] = msg.get("result")
                            ev.set()
                        continue
                    method = str(msg.get("method") or "")
                    params = msg.get("params") or {}
                    if method == "turn/started":
                        self._turn_id = str((params.get("turn") or {}).get("id") or "")
                    elif method == "account/rateLimits/updated":
                        self._emit_rate_limits(params)
                    elif method == "thread/tokenUsage/updated":
                        usage = params.get("tokenUsage") or {}
                        last = usage.get("last") or {}
                        if last.get("totalTokens") is not None:
                            self.emit("meta", context={"used": last["totalTokens"], "window": usage.get("modelContextWindow") or 0})
                    elif method == "item/agentMessage/delta":
                        delta = str(params.get("delta") or "")
                        if delta:
                            self._streaming_text.append(delta)
                            self.emit("delta", text=delta)
                    elif method == "item/started":
                        item = params.get("item") or {}
                        it = str(item.get("type") or "")
                        if it in ("commandExecution", "fileChange", "mcpToolCall"):
                            label = str(item.get("command") or item.get("tool") or it)
                            inp = {"command": item.get("command") or ""}
                            ch = item.get("changes") or []
                            if ch and isinstance(ch[0], dict):
                                inp["path"] = ch[0].get("path") or ""
                                inp["new_string"] = str(ch[0].get("diff") or "")
                            self.emit("tool", tool=it, text=_short(label, 140), info=tool_info(inp, tid=item.get("id")), said=self._said())
                    elif method == "item/completed":
                        item = params.get("item") or {}
                        if item.get("type") == "collabAgentToolCall":
                            states = item.get("agentsStates") or {}
                            for child in set(item.get("receiverThreadIds") or ()) | set(states):
                                state = states.get(child) or {}
                                status = str(state.get("status") or "").lower()
                                if status in ("completed", "errored", "shutdown", "notfound", "interrupted"):
                                    self.emit("child", child=child, finished=True)
                                elif item.get("tool") == "spawnAgent":
                                    self.emit("child", child=child, finished=False)
                        if str(item.get("type") or "") in ("commandExecution", "mcpToolCall"):
                            out = item.get("aggregatedOutput") or item.get("result") or ""
                            self.emit("tool_done", info=tool_info(None, out, tid=item.get("id")))
                    elif method == "turn/completed":
                        self._turn_id = ""
                        final = self._final()
                        turn = params.get("turn") or {}
                        err = (turn.get("error") or {}).get("message") if isinstance(turn.get("error"), dict) else ""
                        self.emit("stop", text=final, notice=str(err or "")[:300],
                                  provider_session_id=self.provider_session_id)
                    elif "requestApproval" in method and "id" in msg:
                        threading.Thread(target=self._handle_approval, args=(msg["id"], method, params), daemon=True).start()
                except Exception:      # one odd event must never end the session
                    log.exception("adapter line failed")
        except Exception:
            pass
        finally:
            self.running = False
            self.busy = False
            if not self._closed:
                self._closed = True
                if self._on_exit:
                    try:
                        self._on_exit(self)
                    except Exception:
                        pass

    def set_effort(self, level):
        self.effort = str(level or "").lower()
        self.emit("meta", effort=self.effort)          # applies from the next turn
        return True

    def _handle_approval(self, req_id, method, params):
        title = str(params.get("command") or params.get("reason") or method)
        if self.full_access:
            self._reply_rpc(req_id, {"decision": "accept"})
            return
        with self._lock:
            self._approval_event.clear()
            self._approval_choice = None
            self._pending_approval = {
                "id": str(req_id),
                "title": _short(title, 180),
                "options": [{"id": "accept", "label": "Approve", "kind": "allow"},
                            {"id": "decline", "label": "Deny", "kind": "reject"}],
            }
        self.emit("waiting", text=_short(title, 180))
        self._approval_event.wait(timeout=600.0)
        choice = (self._approval_choice or "decline").lower()
        decision = "accept" if choice in ("accept", "approve", "allow", "yes", "y") else "decline"
        self._reply_rpc(req_id, {"decision": decision})


# ---------------------------------------------------------------------------
# 4. OpenCode Adapter (`opencode run --format json` with persistent session ID)
# ---------------------------------------------------------------------------
class OpenCodeJsonSession(StructuredSession):
    def start(self, initial_prompt=""):
        if not self._bin("opencode"):
            raise FileNotFoundError("opencode CLI not found in PATH")
        self.running = True
        self.emit("start", pid=os.getpid(), provider_session_id=self.provider_session_id)
        if initial_prompt:
            self.send_prompt(initial_prompt)

    def set_effort(self, level):
        self.effort = "" if level == "default" else level
        self.emit("meta", effort=self.effort)
        return True

    def set_model(self, model):
        self.effort = ""
        self.emit("meta", effort=self.effort)
        return super().set_model(model)

    def send_prompt(self, text, images=None, steer=False, message_id=""):
        text = str(text or "").strip()
        images = [i for i in (images or []) if i.get("data")]
        if not text and not images:
            return
        self._ready.wait(180)
        bin_path = self._bin("opencode")
        if not bin_path:
            raise FileNotFoundError("opencode CLI not found in PATH")
        self.busy = True
        self._streaming_text = []
        self._emit_prompt(text, images, message_id)

        def _run():
            argv = [bin_path, "run", "--format", "json"]
            if self.provider_session_id:
                argv += ["--session", self.provider_session_id]
            if self.model:
                model = self.model.partition("#")[0]
                argv += ["-m", model + ("#" + self.effort if self.effort else "")]
            for i in images:          # opencode attaches files: stage them on the harness's machine
                ext = (i.get("mime") or "image/png").split("/")[-1].replace("jpeg", "jpg")
                path = "/tmp/joebro-img-%s.%s" % (uuid.uuid4().hex[:10], ext)
                self._stage[path] = i["data"]
                argv += ["-f", path]
            argv.append(text or "See the attached image.")
            env = clean_env()
            env["JOEBRO_THREAD_ID"] = self.id
            env["JOEBRO_HARNESS"] = "opencode"
            notice = ""
            try:
                self._proc = self._popen(
                    argv, env=env,
                    stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                    text=True, bufsize=1, start_new_session=True,
                )
                self.pid = self._proc.pid
                empty_steps = 0
                for raw in self._proc.stdout:
                    try:
                        line = raw.strip()
                        if not line:
                            continue
                        try:
                            ev = json.loads(line)
                        except ValueError:
                            continue
                        sid = ev.get("sessionID") or ev.get("session_id")
                        if sid and not self.provider_session_id:
                            self.provider_session_id = str(sid)
                            self.emit("session_id", provider_session_id=self.provider_session_id)
                        part = ev.get("part") or {}
                        et = str(ev.get("type") or part.get("type") or "")
                        # OpenCode retries an unreachable model forever as bare step_starts (seen: a local
                        # llama.cpp server that isn't running). Four empty steps in a row = stop and say why.
                        empty_steps = empty_steps + 1 if et == "step_start" else (0 if et in ("text", "tool_use", "tool") else empty_steps)
                        if empty_steps >= 4:
                            m = (self.model or "").partition("#")[0] or "its default model"
                            notice = ("OpenCode can't get an answer from %s. If it's a local model, start its server "
                                      "(e.g. llama.cpp), or pick another model." % m)
                            try:
                                self._proc.terminate()
                            except Exception:
                                pass
                            break
                        if et == "text":
                            txt = str(part.get("text") or ev.get("text") or "")
                            if txt:
                                self._streaming_text.append(txt)
                                self.emit("delta", text=txt)
                        elif et == "error":     # e.g. its model provider is unreachable: say so, never a silent "done"
                            err = ev.get("error") if isinstance(ev.get("error"), dict) else {}
                            notice = str(err.get("message") or ev.get("message") or "OpenCode reported an error")
                            notice = notice if notice.lower().startswith("opencode") else "OpenCode: " + notice
                        elif et in ("tool_use", "tool"):
                            tool_name = str(part.get("tool") or ev.get("tool") or "tool")
                            st = part.get("state") if isinstance(part.get("state"), dict) else {}
                            inp = st.get("input") if isinstance(st.get("input"), dict) else {}
                            title = part.get("title") or st.get("title") or ""
                            self.emit("tool", tool=tool_name, text=_short(title, 120) or _label(inp), info=tool_info(inp, tid=part.get("callID") or part.get("id")), said=self._said())
                            if st.get("output"):
                                self.emit("tool_done", info=tool_info(None, st["output"], tid=part.get("callID") or part.get("id")))
                    except Exception:      # one odd event must never end the session
                        log.exception("adapter line failed")
                self._proc.wait()
                final = self._final()
                self.emit("stop", text=final, notice=notice, provider_session_id=self.provider_session_id)
            except Exception as exc:
                self.emit("stop", text="", notice=str(exc)[:300])

        threading.Thread(target=_run, daemon=True, name="jb-oc-" + self.id).start()


ADAPTER_CLASSES = {
    "claude": ClaudeStreamSession,
    "agy": AgyAcpSession,
    "codex": CodexAppServerSession,
    "opencode": OpenCodeJsonSession,
}


class AdapterManager:
    def __init__(self):
        self._lock = threading.Lock()
        self._sessions = {}         # thread_id -> StructuredSession
        self._by_agent_id = {}      # code:... -> thread_id

    def spawn(self, harness, cwd, prompt="", model="", permission="edits",
              resume_id="", host="mac", on_event=None, on_exit=None, tid=None, effort="",
              agent_id="", on_registered=None, account_profile=""):
        cls = ADAPTER_CLASSES.get(harness)
        if not cls:
            raise ValueError("Unsupported harness: %s" % harness)
        tid = tid or "thr_" + uuid.uuid4().hex[:10]
        sess = cls(
            session_id=tid, harness=harness, cwd=cwd, model=model,
            permission=permission, resume_id=resume_id, host=host,
            on_event=on_event, on_exit=self._wrap_exit(tid, on_exit),
        )
        # T3: the thread exists at once; the harness boots in the background (ACP/app-server handshakes
        # take seconds). Prompts sent meanwhile wait for it; a failed boot reports as the agent's own message.
        sess.running = True
        sess.effort = effort
        sess.account_profile = account_profile
        sess.agent_id = agent_id
        with self._lock:
            existing = self._sessions.get(tid)
            if existing and existing.running:
                return existing
            if on_registered:
                on_registered(sess)
            self._sessions[tid] = sess
            if agent_id:
                self._by_agent_id[agent_id] = tid

        def boot():
            try:
                if prompt:
                    sess.queue_prompt(prompt, [])
                sess.start()
                if sess._closed and sess._proc and sess._proc.poll() is None:   # ended while booting
                    sess._closed = False
                    sess.close()
            except Exception as exc:
                log.exception("boot %s", harness)
                sess.emit("stop", text="Couldn't start %s: %s" % (harness, exc), notice=str(exc)[:200])
                sess.close()
            finally:
                with sess._turn_lock:
                    sess._ready.set()
                    sess._start_next_locked()
        threading.Thread(target=boot, daemon=True, name="jb-boot-" + tid).start()
        return sess

    def _wrap_exit(self, tid, on_exit):
        def _cb(sess):
            with self._lock:
                if self._sessions.get(tid) is not sess:
                    return
                self._sessions.pop(tid, None)
                self._by_agent_id = {k: v for k, v in self._by_agent_id.items() if v != tid}
            if on_exit:
                on_exit(sess)
        return _cb

    def link_agent_id(self, tid, agent_id):
        with self._lock:
            sess = self._sessions.get(tid)
            if sess and agent_id:
                sess.agent_id = agent_id
                self._by_agent_id[agent_id] = tid

    def get(self, key):
        if not key:
            return None
        with self._lock:
            if key in self._sessions:
                return self._sessions[key]
            tid = self._by_agent_id.get(key)
            if tid and tid in self._sessions:
                return self._sessions[tid]
            for s in self._sessions.values():
                if s.provider_session_id and key.endswith(":" + s.provider_session_id):
                    return s
                if key.endswith(":" + s.id):
                    return s
            return None

    def list_sessions(self):
        with self._lock:
            return list(self._sessions.values())

    def close_all(self):
        for s in self.list_sessions():
            try:
                s.close(grace_s=0.5)
            except Exception:
                pass


ADAPTERS = AdapterManager()
