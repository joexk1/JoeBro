"""Native PTY terminal manager for coding agents, modeled on T3 Code's TerminalManager.

Owns interactive CLI coding agents (Claude Code, Codex, OpenCode, Antigravity) directly
through POSIX pseudo-terminals (stdlib `pty` + `termios` + `fcntl`) — no Kitty sockets,
no tmux dependency, no external Agent Control MCP required. Both the macOS app and the
iOS companion can start, read, message, answer prompts, interrupt, and cleanly end
terminal agents through the exact same manager."""
import atexit
import collections
import fcntl
import glob
import os
import pty
import re
import select
import shutil
import signal
import struct
import subprocess
import termios
import threading
import time

import jb_nightworker as worker

# Mirrors T3 Code's TERMINAL_ENV_BLOCKLIST so spawned agents never target an unrelated
# enclosing terminal or multiplexer pane.
TERMINAL_ENV_BLOCKLIST = frozenset((
    "PORT",
    "ELECTRON_RENDERER_PORT",
    "ELECTRON_RUN_AS_NODE",
    "TMUX",
    "TMUX_PANE",
    "STY",
    "WINDOW",
    "ZELLIJ",
    "ZELLIJ_SESSION_NAME",
    "ZELLIJ_PANE_ID",
    "KITTY_WINDOW_ID",
    "KITTY_LISTEN_ON",
    "KITTY_PID",
    "ITERM_SESSION_ID",
))

EXTRA_PATH = (
    "~/.local/bin",
    "~/.npm-global/bin",
    "~/.opencode/bin",
    "~/.claude/local",
    "~/.cargo/bin",
    "~/bin",
    "/opt/homebrew/bin",
    "/opt/homebrew/sbin",
    "/usr/local/bin",
    "/usr/bin",
    "/bin",
)

BRACKETED_PASTE_START = b"\x1b[200~"
BRACKETED_PASTE_END = b"\x1b[201~"

KEY_MAP = {
    "escape": b"\x1b",
    "enter": b"\r",
    "ctrl+c": b"\x03",
    "ctrl+d": b"\x04",
    "y": b"y",
    "n": b"n",
    "tab": b"\t",
    "shift+tab": b"\x1b[Z",
    "up": b"\x1b[A",
    "down": b"\x1b[B",
    "right": b"\x1b[C",
    "left": b"\x1b[D",
    "1": b"1",
    "2": b"2",
    "3": b"3",
    "4": b"4",
    "5": b"5",
}

TRUST_PROMPT = re.compile(
    r"trust this folder|Do you trust the files|Trust and continue|trust the authors|Yes,\s*I trust",
    re.I,
)

# ANSI CSI, OSC, DCS, and 2-byte escape sequence stripper.
_ANSI_RX = re.compile(
    r"\x1b\][^\x07\x1b]*(?:\x07|\x1b\\)"  # OSC
    r"|\x1bP.*?\x1b\\"                     # DCS
    r"|\x1b\[[0-?]*[ -/]*[@-~]"            # CSI
    r"|\x1b[@-Z\\-_]"                      # 2-byte ESC
)
_CLEAR_RX = re.compile(r"\x1b\[2J|\x1b\[3J|\x1bc")

MAX_RAW_BYTES = 256 * 1024
MAX_SCREEN_LINES = 2000
MAX_RETAINED_INACTIVE = 32
DEFAULT_COLS = 120
DEFAULT_ROWS = 36


def augmented_path():
    """Ensure CLI tools installed via Homebrew, npm, cargo, nvm, or ~/.local/bin are found
    even when JoeBro is launched from a macOS .app bundle with a minimal PATH."""
    have = [p for p in os.environ.get("PATH", "").split(os.pathsep) if p]
    extra = [os.path.expanduser(p) for p in EXTRA_PATH]
    extra += sorted(glob.glob(os.path.expanduser("~/.nvm/versions/node/*/bin")), reverse=True)
    for p in extra:
        if p not in have and os.path.isdir(p):
            have.append(p)
    return os.pathsep.join(have)


def _strip_ansi(text):
    return _ANSI_RX.sub("", text)


def _apply_cr(line):
    """Collapse carriage returns on a single line the way a terminal overwrites progress bars."""
    if "\r" not in line:
        return line
    parts = line.split("\r")
    buf = []
    for part in parts:
        if not part:
            continue
        if len(part) >= len(buf):
            buf = list(part)
        else:
            buf[: len(part)] = list(part)
    return "".join(buf)


def _clean_env(extra=None):
    env = {k: v for k, v in os.environ.items() if k not in TERMINAL_ENV_BLOCKLIST}
    env["PATH"] = augmented_path()
    env["TERM"] = "xterm-256color"
    env["COLORTERM"] = "truecolor"
    env.setdefault("LANG", "en_US.UTF-8")
    env.setdefault("LC_ALL", "en_US.UTF-8")
    if extra:
        for k, v in extra.items():
            if v is not None:
                env[str(k)] = str(v)
    return env


def _set_winsize(fd, cols, rows):
    cols = max(20, min(int(cols or DEFAULT_COLS), 400))
    rows = max(6, min(int(rows or DEFAULT_ROWS), 200))
    try:
        fcntl.ioctl(fd, termios.TIOCSWINSZ, struct.pack("HHHH", rows, cols, 0, 0))
    except OSError:
        pass
    return cols, rows


class PtySession:
    """One backend-owned PTY process running a coding agent CLI."""

    def __init__(self, pty_id, harness, cwd, argv, env, cols=DEFAULT_COLS, rows=DEFAULT_ROWS,
                 model="", permission="", resume_id="", worktree="", branch="", on_exit=None):
        self.pty_id = pty_id
        self.harness = harness
        self.cwd = cwd
        self.argv = list(argv)
        self.model = model or ""
        self.permission = permission or ""
        self.resume_id = resume_id or ""
        self.worktree = worktree or ""
        self.branch = branch or ""
        self.agent_id = ""
        self.cols = cols
        self.rows = rows
        self.created_at = time.time()
        self.last_output_at = self.created_at
        self.exited_at = None
        self.exit_code = None
        self.running = True
        self._on_exit = on_exit
        self._lock = threading.Lock()
        self._raw = collections.deque()
        self._raw_bytes = 0
        self._lines = collections.deque(maxlen=MAX_SCREEN_LINES)
        self._partial = ""
        self._trust_checked = False
        self._closing = False

        master_fd, slave_fd = pty.openpty()
        self.cols, self.rows = _set_winsize(slave_fd, cols, rows)
        try:
            self.proc = subprocess.Popen(
                self.argv,
                cwd=cwd,
                env=env,
                stdin=slave_fd,
                stdout=slave_fd,
                stderr=slave_fd,
                start_new_session=True,
                close_fds=True,
            )
        except Exception:
            os.close(master_fd)
            os.close(slave_fd)
            raise
        os.close(slave_fd)
        self.master_fd = master_fd
        self.pid = self.proc.pid
        # Non-blocking reads on the master fd.
        try:
            fl = fcntl.fcntl(self.master_fd, fcntl.F_GETFL)
            fcntl.fcntl(self.master_fd, fcntl.F_SETFL, fl | os.O_NONBLOCK)
        except OSError:
            pass
        self._reader = threading.Thread(target=self._read_loop, name="jb-pty-" + pty_id, daemon=True)
        self._reader.start()

    def _append_output(self, chunk_bytes):
        now = time.time()
        text = chunk_bytes.decode("utf-8", "replace")
        with self._lock:
            self.last_output_at = now
            self._raw.append(chunk_bytes)
            self._raw_bytes += len(chunk_bytes)
            while self._raw_bytes > MAX_RAW_BYTES and self._raw:
                self._raw_bytes -= len(self._raw.popleft())
            if _CLEAR_RX.search(text):
                # Keep a visual separator rather than losing all scrollback.
                if self._partial:
                    self._lines.append(_apply_cr(self._partial))
                    self._partial = ""
            clean = _strip_ansi(text)
            if not clean:
                return
            combined = self._partial + clean
            parts = combined.split("\n")
            for line in parts[:-1]:
                self._lines.append(_apply_cr(line))
            self._partial = parts[-1]

    def _maybe_accept_trust(self):
        if self._trust_checked or time.time() - self.created_at > 15.0:
            self._trust_checked = True
            return
        screen = self.screen_text(lines=30)
        if not TRUST_PROMPT.search(screen):
            return
        self._trust_checked = True
        # Find the "yes/trust" option row and send the arrows + Enter directly into the PTY.
        rows = []
        for line in screen.splitlines():
            m = re.match(r"^\s*([❯›>])?\s*(?:(\d)[.)]\s+)?(\S.{0,70})$", line)
            if m and (m.group(1) or m.group(2) or (rows and line.startswith(" "))) and len(line.strip()) < 75:
                rows.append((bool(m.group(1)), m.group(2), m.group(3).strip()))
            elif rows and not line.strip():
                continue
            elif rows and any(r[0] for r in rows):
                break
            else:
                rows = []
        yes = next((n for n, r in enumerate(rows) if re.match(r"(yes|trust|i trust)", r[2], re.I)), None)
        if yes is None:
            keys = ["enter"]
        else:
            cur = next((n for n, r in enumerate(rows) if r[0]), 0)
            keys = (["down"] * (yes - cur) if yes > cur else ["up"] * (cur - yes)) + ["enter"]
        for k in keys:
            self.send_keys(k)
            time.sleep(0.08)

    def _read_loop(self):
        try:
            while True:
                fd = self.master_fd
                if fd is None or fd < 0:
                    break
                try:
                    r, _, _ = select.select([fd], [], [], 0.25)
                except (OSError, ValueError):
                    break
                if r:
                    try:
                        data = os.read(fd, 16384)
                        if not data:
                            break
                        self._append_output(data)
                        if not self._trust_checked:
                            self._maybe_accept_trust()
                    except BlockingIOError:
                        pass
                    except OSError:
                        break
                elif self.proc.poll() is not None:
                    # Drain any remaining bytes after child exit.
                    for _ in range(8):
                        try:
                            data = os.read(fd, 16384)
                            if not data:
                                break
                            self._append_output(data)
                        except OSError:
                            break
                    break
        finally:
            rc = self.proc.poll()
            if rc is None:
                try:
                    rc = self.proc.wait(timeout=1.0)
                except subprocess.TimeoutExpired:
                    rc = None
            with self._lock:
                self.running = False
                self.exit_code = rc
                self.exited_at = time.time()
                fd = self.master_fd
                self.master_fd = None
            if fd is not None and fd >= 0:
                try:
                    os.close(fd)
                except OSError:
                    pass
            if self._on_exit:
                try:
                    self._on_exit(self)
                except Exception:
                    pass

    def write_bytes(self, data):
        with self._lock:
            fd = self.master_fd
            if not self.running or fd is None or fd < 0:
                raise ValueError("terminal session is not running")
        view = memoryview(data)
        total = 0
        while total < len(view):
            try:
                n = os.write(fd, view[total:])
                if n <= 0:
                    break
                total += n
            except BlockingIOError:
                select.select([], [fd], [], 0.2)
            except OSError as exc:
                raise ValueError("terminal write failed: %s" % exc)

    def write_text(self, text, press_enter=True):
        s = str(text or "")
        payload = s.encode("utf-8", "replace")
        if "\n" in s:
            self.write_bytes(BRACKETED_PASTE_START + payload + BRACKETED_PASTE_END)
        else:
            self.write_bytes(payload)
        if press_enter:
            time.sleep(0.05)
            self.write_bytes(b"\r")

    def send_keys(self, key):
        seq = KEY_MAP.get(str(key or "").lower())
        if not seq:
            raise ValueError("unsupported key: %s" % key)
        self.write_bytes(seq)

    def resize(self, cols, rows):
        with self._lock:
            fd = self.master_fd
            if fd is None or fd < 0:
                return
            self.cols, self.rows = _set_winsize(fd, cols, rows)
        try:
            os.killpg(self.pid, signal.SIGWINCH)
        except OSError:
            pass

    def screen_text(self, lines=80):
        n = max(10, min(int(lines or 80), MAX_SCREEN_LINES))
        with self._lock:
            out = list(self._lines)
            if self._partial:
                out.append(_apply_cr(self._partial))
        return "\n".join(out[-n:])

    def interrupt(self):
        """Send Escape to interrupt the current turn without closing the session."""
        self.send_keys("escape")

    def close(self, grace_s=1.5):
        """Gracefully terminate the process group (SIGTERM -> grace -> SIGKILL)."""
        if self._closing:
            return
        self._closing = True
        if self.proc.poll() is None:
            try:
                os.killpg(self.pid, signal.SIGTERM)
            except OSError:
                pass
            deadline = time.time() + max(0.2, float(grace_s))
            while time.time() < deadline and self.proc.poll() is None:
                time.sleep(0.08)
            if self.proc.poll() is None:
                try:
                    os.killpg(self.pid, signal.SIGKILL)
                except OSError:
                    pass
                try:
                    self.proc.wait(timeout=1.0)
                except subprocess.TimeoutExpired:
                    pass
        with self._lock:
            self.running = False
            if self.exited_at is None:
                self.exited_at = time.time()
            if self.exit_code is None:
                self.exit_code = self.proc.poll()
            fd = self.master_fd
            self.master_fd = None
        if fd is not None and fd >= 0:
            try:
                os.close(fd)
            except OSError:
                pass

    def snapshot(self):
        return {
            "pty_id": self.pty_id,
            "agent_id": self.agent_id,
            "harness": self.harness,
            "cwd": self.cwd,
            "worktree": self.worktree,
            "branch": self.branch,
            "model": self.model,
            "permission": self.permission,
            "pid": self.pid,
            "cols": self.cols,
            "rows": self.rows,
            "running": self.running,
            "exit_code": self.exit_code,
            "created_at": self.created_at,
            "last_output_at": self.last_output_at,
        }


class PtyManager:
    """Thread-safe registry of all backend-owned PTY coding-agent sessions."""

    def __init__(self):
        self._lock = threading.Lock()
        self._sessions = {}           # pty_id -> PtySession
        self._by_agent = {}           # agent_id -> pty_id
        self._probe_cache = (0.0, [])

    def _prune_inactive(self):
        inactive = [s for s in self._sessions.values() if not s.running]
        if len(inactive) <= MAX_RETAINED_INACTIVE:
            return
        inactive.sort(key=lambda s: s.exited_at or s.created_at)
        for s in inactive[: len(inactive) - MAX_RETAINED_INACTIVE]:
            self._sessions.pop(s.pty_id, None)
            if s.agent_id and self._by_agent.get(s.agent_id) == s.pty_id:
                self._by_agent.pop(s.agent_id, None)

    def spawn(self, harness, cwd, prompt="", model="", permission="edits", resume_id="",
              worktree=False, cols=DEFAULT_COLS, rows=DEFAULT_ROWS, extra_env=None, on_exit=None):
        harness = str(harness or "claude").strip().lower()
        if harness not in worker.INTERACTIVE:
            raise ValueError("unknown harness: %s" % harness)
        cwd = os.path.realpath(os.path.expanduser(str(cwd or "").strip()))
        if not cwd or not os.path.isdir(cwd):
            raise ValueError("folder does not exist: %s" % cwd)

        path_str = augmented_path()
        cli_bin = worker.INTERACTIVE[harness][0]
        resolved = shutil.which(cli_bin, path=path_str)
        if not resolved:
            raise ValueError("%s is not installed on this Mac (not found in PATH)" % worker.NAMES.get(harness, harness))

        pty_id = "pty_" + os.urandom(5).hex()
        wt_path = ""
        branch = ""
        run_cwd = cwd
        if worktree:
            wt_root = os.path.join(os.path.expanduser("~"), ".local", "share", "joebro", "worktrees")
            prep = worker.prepare(cwd, pty_id, prompt[:40] or harness, wt_root)
            run_cwd = prep["worktree"]
            wt_path = prep["worktree"]
            branch = prep["branch"]
        else:
            code, b = worker.git(cwd, "symbolic-ref", "--short", "-q", "HEAD")
            if code == 0:
                branch = b

        argv = worker.session_argv(
            harness,
            prompt=prompt or "",
            model=model or "",
            resume_id=resume_id or "",
            permission=permission or "",
        )
        argv[0] = resolved

        env = _clean_env({
            "JOEBRO_PTY_SESSION_ID": pty_id,
            "JOEBRO_HARNESS": harness,
            **(extra_env or {}),
        })

        sess = PtySession(
            pty_id=pty_id,
            harness=harness,
            cwd=run_cwd,
            argv=argv,
            env=env,
            cols=cols,
            rows=rows,
            model=model,
            permission=permission,
            resume_id=resume_id,
            worktree=wt_path,
            branch=branch,
            on_exit=on_exit,
        )
        with self._lock:
            self._sessions[pty_id] = sess
            self._prune_inactive()
        return sess

    def get(self, pty_id):
        with self._lock:
            return self._sessions.get(str(pty_id or ""))

    def link_agent_id(self, pty_id, agent_id):
        if not pty_id or not agent_id:
            return
        with self._lock:
            sess = self._sessions.get(pty_id)
            if not sess:
                return
            sess.agent_id = agent_id
            self._by_agent[agent_id] = pty_id

    def find_for_row(self, row):
        """Find the live PtySession owning a coding_agents DB row (by pty_id, agent_id, or pid)."""
        if not row:
            return None
        aid = row.get("id") or ""
        term_raw = row.get("terminal_json") or "{}"
        pty_id = ""
        if isinstance(term_raw, str) and "pty_id" in term_raw:
            import json
            try:
                pty_id = json.loads(term_raw).get("pty_id") or ""
            except ValueError:
                pty_id = ""
        elif isinstance(term_raw, dict):
            pty_id = term_raw.get("pty_id") or ""
        pid = row.get("pid")
        with self._lock:
            if pty_id and pty_id in self._sessions:
                return self._sessions[pty_id]
            mapped = self._by_agent.get(aid)
            if mapped and mapped in self._sessions:
                return self._sessions[mapped]
            if pid:
                for s in self._sessions.values():
                    if s.running and s.pid == pid:
                        return s
        return None

    def list_sessions(self, include_inactive=False):
        with self._lock:
            items = list(self._sessions.values())
        return [s.snapshot() for s in items if include_inactive or s.running]

    def close(self, pty_id):
        sess = self.get(pty_id)
        if not sess:
            return False
        sess.close()
        return True

    def close_all(self):
        with self._lock:
            items = list(self._sessions.values())
        for s in items:
            if s.running:
                try:
                    s.close(grace_s=0.5)
                except Exception:
                    pass

    def probe_harnesses(self, force=False):
        now = time.time()
        ts, cached = self._probe_cache
        if not force and cached and now - ts < 30.0:
            return cached
        path_str = augmented_path()
        out = []
        for hid in ("claude", "codex", "opencode", "agy"):
            cli = worker.INTERACTIVE[hid][0]
            found = shutil.which(cli, path=path_str) or ""
            out.append({
                "id": hid,
                "name": worker.NAMES.get(hid, hid),
                "installed": bool(found),
                "path": found,
            })
        self._probe_cache = (now, out)
        return out


PTY = PtyManager()
atexit.register(PTY.close_all)
