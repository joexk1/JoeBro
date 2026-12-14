"""In-app harness sign-in, the T3 Code way (ClaudeAuth.ts, CodexCliAuth.ts, AntigravityDriver.codeLogin).

JoeBro never reads, stores or sends a harness's credentials. Each flow runs the harness's own login:
  - claude   `claude auth login --claudeai`: a BROWSER helper records the localhost-callback link the CLI
             wanted to open (same machine: no code needed); the printed claude.ai link shows a code that
             goes back to the CLI's stdin. Success = exit 0 + `claude auth status --json` loggedIn.
  - codex    a short-lived `codex app-server`: `account/login/start` {chatgpt | chatgptDeviceCode}, then
             `account/login/completed` and `account/read`. Codex keeps owning auth.json.
  - agy      `agy acp --login`: prints a Google link, reads the code (or landing URL) on stdin, exit 0.
  - opencode has no in-app sign-in (T3 neither): its providers are set up with `opencode auth login`.
Harnesses are signed in where they RUN: this machine for prod (the backend runs beside them), or the
auth host (JOEBRO_AUTH_HOST, else the first JOEBRO_CLAUDE_PROFILE_HOSTS entry) through the same SSH
harness broker the agents use, so Keychain logins land in that machine's GUI session. A host with two
Claude accounts gets one row each when configured. One flow per row.
"""
import json
import jb_profiles as profiles
import os
import re
import shutil
import subprocess
import tempfile
import threading
import time
import uuid

from jb_pty import _clean_env as clean_env, augmented_path

LOGIN_TIMEOUT_S = 600
STATUS_TIMEOUT_S = 30
NAMES = {"claude": "Claude Code", "codex": "Codex", "agy": "Antigravity", "opencode": "OpenCode"}
CLAUDE_HOSTS = re.compile(r"(?:^|\.)(?:claude\.ai|claude\.com|anthropic\.com)$")
_ESC = re.compile(r"\x1b\][^\x07\x1b]*(?:\x07|\x1b\\)|\x1b\[[0-9;?]*[A-Za-z]")
_LOCK = threading.Lock()
_FLOWS = {}          # harness -> Flow
_STATUS = {}         # harness -> (checked_at, status dict)


def _auth_host():
    h = (os.environ.get("JOEBRO_AUTH_HOST") or "").strip().lower()
    if not h:
        hosts = sorted(x.strip().lower() for x in os.environ.get("JOEBRO_CLAUDE_PROFILE_HOSTS", "").split(",") if x.strip())
        h = hosts[0] if hosts else ""
    return h


def _alias():
    """SSH alias of the machine the harnesses run on, or None when that's this one."""
    import jb_adapters
    h = _auth_host()
    return jb_adapters.ssh_alias(h) if h else None


def _where():
    h = _auth_host()
    return ("on the %s" % ("Mac" if h in ("mac", "macbook") else h.upper())) if _alias() else "on this Mac"


def _split(hid):
    """Split a harness name and its optional account alias."""
    harness, _, profile = str(hid or "").strip().lower().partition("~")
    return harness, profile if profile in (profiles.PRIMARY, profiles.SECONDARY) else ""


def _ids():
    """Rows to show: each harness once, Claude once per account on a two-account host."""
    two = _alias() and _auth_host() in {x.strip().lower() for x in os.environ.get("JOEBRO_CLAUDE_PROFILE_HOSTS", "").split(",")}
    return (["claude~" + profiles.PRIMARY, "claude~" + profiles.SECONDARY] if two else ["claude"]) + ["codex", "agy", "opencode"]


def _name(hid):
    harness, profile = _split(hid)
    return NAMES.get(harness, harness) + (" (%s account)" % profile.capitalize() if profile else "")


def _bin(name):
    # Remote: the bare name (the broker's login shell resolves it; exit 127 = not installed).
    return name if _alias() else shutil.which(name, path=augmented_path())


def _popen(argv, profile="", **kw):
    """Spawn a harness CLI where the harnesses run, as the given Claude account."""
    import jb_adapters
    argv = jb_adapters.claude_profile_argv(argv, profile)
    alias = _alias()
    if alias:
        return jb_adapters.broker_popen(alias, argv, "~/.", **kw)
    kw.setdefault("env", _env())
    kw.setdefault("cwd", os.path.expanduser("~"))
    return subprocess.Popen(argv, start_new_session=True, **kw)


def _env():
    import jb_adapters
    env = clean_env()
    for k in jb_adapters.CLAUDE_HOST_SESSION_VARIABLES + ("CLAUDE_CODE_ENTRYPOINT",):
        env.pop(k, None)
    return env


def claude_sign_in_url(text):
    """A claude.ai / anthropic sign-in link (T3 claudeSignInUrl); anything else is None."""
    from urllib.parse import urlsplit
    t = _ESC.sub("", str(text or "")).strip()
    if not t.startswith("https://") or len(t) > 16384 or re.search(r"\s", t):
        return None
    u = urlsplit(t)
    return t if (u.scheme == "https" and not u.username and not u.password and CLAUDE_HOSTS.search(u.hostname or "")) else None


class Flow:
    def __init__(self, hid):
        self.id = "auth_" + uuid.uuid4().hex[:10]
        self.key = hid
        self.harness, self.profile = _split(hid)
        harness = self.harness
        self.phase = "starting"       # starting | waiting | verifying | succeeded | failed | cancelled
        self.url = ""                 # link to open in the browser
        self.code_url = ""            # link whose page shows a code to paste back
        self.user_code = ""           # device code to type on the page (codex device flow)
        self.accepts_code = False
        self.message = "Starting %s sign-in…" % _name(hid)
        self.proc = None
        self.tmp = tempfile.mkdtemp(prefix="joebro-%s-login-" % harness)
        self.started = time.time()
        self.code_sent = False
        self.on_code = None           # callable(code) -> None
        self.on_cancel = None

    def public(self):
        return {"id": self.id, "harness": self.key, "phase": self.phase, "url": self.url,
                "code_url": self.code_url, "user_code": self.user_code,
                "accepts_code": self.accepts_code and not self.code_sent and self.phase == "waiting",
                "message": self.message}

    def finish(self, phase, message):
        if self.phase in ("succeeded", "failed", "cancelled"):
            return
        self.phase, self.message = phase, message
        self.url = self.code_url = self.user_code = ""
        self.accepts_code = False
        _STATUS.pop(self.key, None)
        self.stop()

    def stop(self):
        p = self.proc
        if p and p.poll() is None:
            try:
                p.terminate()
                p.wait(3)
            except Exception:
                try:
                    p.kill()
                except Exception:
                    pass
        shutil.rmtree(self.tmp, ignore_errors=True)


# ------------------------------------------------------------------ status

def _run(argv, timeout=STATUS_TIMEOUT_S, profile=""):
    p = None
    try:
        # Remote: keep the broker's stdin open (it carried the request header); communicate() closes it.
        p = _popen(argv, profile, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True,
                   stdin=subprocess.PIPE if _alias() else subprocess.DEVNULL)
        out, _ = p.communicate(timeout=timeout)
        return p.returncode, out
    except Exception:
        if p and p.poll() is None:
            p.kill()
        return None, ""


def _claude_status(path, profile=""):
    code, out = _run([path, "auth", "status", "--json"], profile=profile)
    if code == 127:
        return {"installed": False, "signed_in": None, "message": "Claude Code is not installed %s." % _where()}
    try:
        data = json.loads(out or "{}")
    except ValueError:
        data = {}
    if code is None and not data:
        return {"signed_in": None, "message": "Could not check Claude Code sign-in."}
    method = str(data.get("authMethod") or "")
    return {"signed_in": bool(code == 0 and data.get("loggedIn")),
            "method": {"claude.ai": "Claude subscription", "console": "Anthropic Console"}.get(method, "" if method == "none" else method)}


class _CodexRpc:
    """Minimal JSON-RPC client over a private `codex app-server` (T3 withCodexAppServerClient)."""

    def __init__(self, path, cwd):
        self.proc = _popen([path, "app-server"], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                           stderr=subprocess.DEVNULL, text=True, bufsize=1, **({} if _alias() else {"cwd": cwd}))
        self._id = 0
        self._waiting = {}
        self._lock = threading.Lock()
        self.notifications = []
        self.notified = threading.Condition()
        threading.Thread(target=self._read, daemon=True).start()

    def _read(self):
        try:
            for line in self.proc.stdout:
                try:
                    msg = json.loads(line)
                except ValueError:
                    continue
                if "id" in msg and msg.get("id") in self._waiting:
                    ev, box = self._waiting.pop(msg["id"])
                    box.update(msg)
                    ev.set()
                elif msg.get("method"):
                    with self.notified:
                        self.notifications.append(msg)
                        self.notified.notify_all()
        except Exception:
            pass
        with self.notified:
            self.notified.notify_all()

    def request(self, method, params=None, timeout=30):
        with self._lock:
            self._id += 1
            rid = self._id
            ev, box = threading.Event(), {}
            self._waiting[rid] = (ev, box)
            self.proc.stdin.write(json.dumps({"jsonrpc": "2.0", "id": rid, "method": method, "params": params or {}}) + "\n")
            self.proc.stdin.flush()
        if not ev.wait(timeout):
            raise TimeoutError("Codex did not answer %s" % method)
        if "error" in box:
            raise RuntimeError(str((box["error"] or {}).get("message") or box["error"]))
        return box.get("result") or {}

    def close(self):
        try:
            self.proc.terminate()
            self.proc.wait(3)
        except Exception:
            try:
                self.proc.kill()
            except Exception:
                pass


def _codex_status(path):
    rpc = None
    try:
        rpc = _CodexRpc(path, os.path.expanduser("~"))
        rpc.request("initialize", {"clientInfo": {"name": "joebro", "version": "2.0.0"}}, timeout=20)
        acct = rpc.request("account/read", {"refreshToken": False}, timeout=20).get("account")
        kind = str((acct or {}).get("type") or "")
        return {"signed_in": bool(acct), "method": {"chatgpt": "ChatGPT account", "apiKey": "API key"}.get(kind, kind)}
    except Exception:
        return {"signed_in": None, "message": "Could not check Codex sign-in."}
    finally:
        if rpc:
            rpc.close()


def harness_status(hid, force=False):
    now = time.time()
    harness, profile = _split(hid)
    hit = _STATUS.get(hid)
    if hit and not force and now - hit[0] < 60:
        return dict(hit[1])
    path = _bin({"agy": "agy"}.get(harness, harness))
    st = {"id": hid, "name": _name(hid), "installed": bool(path), "where": _where(),
          "signed_in": None, "method": "", "can_sign_in": harness in ("claude", "codex", "agy"), "message": ""}
    if not path:
        st["message"] = "%s is not installed %s." % (NAMES.get(harness, harness), _where())
    elif harness == "claude":
        st.update(_claude_status(path, profile))
    elif harness == "codex":
        st.update(_codex_status(path))
    elif harness == "agy":
        # T3 reads agy's sign-in only from a live ACP session; JoeBro does not open one just to check.
        st["message"] = "Sign in again if Antigravity says it needs it."
    else:
        st["message"] = "Set up OpenCode's providers in Terminal with `opencode auth login`."
    _STATUS[hid] = (now, dict(st))
    return st


def status_all(force=False):
    out = []
    threads = []
    res = {}

    def one(h):
        try:
            res[h] = harness_status(h, force)
        except Exception as exc:
            res[h] = {"id": h, "name": _name(h), "installed": False, "signed_in": None, "message": str(exc)[:200]}

    for h in _ids():
        t = threading.Thread(target=one, args=(h,), daemon=True)
        t.start()
        threads.append(t)
    for t in threads:
        t.join(STATUS_TIMEOUT_S + 5)
    for h in _ids():
        st = res.get(h) or {"id": h, "name": _name(h), "installed": False, "signed_in": None}
        f = _FLOWS.get(h)
        if f:
            st["flow"] = f.public()
        out.append(st)
    return out


# ------------------------------------------------------------------ flows

def _start_claude(flow, path, mode):
    captured = os.path.join(flow.tmp, "url")
    partial = captured + ".partial"
    env = _env()
    if mode == "code":
        env["BROWSER"] = "true"          # the CLI reads BROWSER=true as "no browser": it only prints its link
    else:
        helper = os.path.join(flow.tmp, "browser")
        with open(helper, "w") as f:
            f.write("#!/bin/sh\nprintf '%%s\\n' \"$1\" > '%s' && mv '%s' '%s'\n" % (partial, partial, captured))
        os.chmod(helper, 0o700)
        env["BROWSER"] = helper
    # Remote: the CLI opens the browser on its own machine (localhost callback lands there); the printed
    # claude.ai link + pasted code works from anywhere else (e.g. the phone).
    flow.proc = _popen([path, "auth", "login", "--claudeai"], flow.profile, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                       stderr=subprocess.PIPE, text=True, bufsize=1, **({} if _alias() else {"env": env, "cwd": flow.tmp}))

    def submit(code):
        flow.proc.stdin.write(code + "\n")
        flow.proc.stdin.flush()

    flow.on_code = submit

    def read_stdout():
        try:
            for line in flow.proc.stdout:
                clean = _ESC.sub(" ", line)
                for part in re.split(r"[\s\x07]+", clean):
                    url = claude_sign_in_url(part)
                    if url and not flow.code_url:
                        flow.code_url = url
                        flow.accepts_code = True
                        _waiting(flow)
        except Exception:
            pass

    def read_stderr():
        # The CLI rejects a malformed code with one stderr line and asks again: show it, take another.
        try:
            for line in flow.proc.stderr:
                said = _ESC.sub(" ", line).strip()
                if flow.code_sent and flow.phase == "verifying" and said and "https://" not in said:
                    flow.code_sent = False
                    flow.phase, flow.message = "waiting", said[:300]
        except Exception:
            pass

    def watch_capture():
        while flow.proc.poll() is None and flow.phase in ("starting", "waiting"):
            if not getattr(flow, "captured", False) and os.path.exists(captured):
                try:
                    with open(captured) as f:
                        url = claude_sign_in_url(f.read())
                except OSError:
                    url = None
                if url:
                    flow.url = url          # the localhost-callback link: no code needed on this machine
                    flow.captured = True
                    _waiting(flow)
            time.sleep(0.2)

    def wait_exit():
        rc = flow.proc.wait()
        if flow.phase in ("cancelled", "failed", "succeeded"):
            return
        flow.phase, flow.message = "verifying", "Checking Claude Code sign-in…"
        if rc == 0 and _claude_status(path, flow.profile).get("signed_in"):
            flow.finish("succeeded", "Signed in to Claude Code.")
        else:
            flow.finish("failed", "Claude Code could not finish sign-in. Start sign-in again.")

    for fn in (read_stdout, read_stderr, watch_capture, wait_exit):
        threading.Thread(target=fn, daemon=True).start()


def _waiting(flow):
    if flow.phase not in ("starting", "waiting"):
        return
    if not flow.url:
        flow.url = flow.code_url
    flow.phase = "waiting"
    if flow.harness == "claude" and _alias():
        flow.message = ("Claude opened sign-in in the browser %s. Not there? Open the link here and paste "
                        "the code claude.ai shows." % _where())
    elif flow.harness == "claude":
        flow.message = ("Finish signing in in your browser. If claude.ai shows a code, paste it here."
                        if flow.accepts_code else "Finish signing in in your browser.")
    elif flow.harness == "agy":
        flow.message = "Sign in with Google, then paste the code from the Antigravity page (or that page's full URL)."
    elif flow.user_code:
        flow.message = "Open the link and enter the code %s." % flow.user_code
    else:
        flow.message = "Finish signing in to ChatGPT in your browser."


def _start_codex(flow, path, mode):
    rpc = _CodexRpc(path, flow.tmp)
    flow.proc = rpc.proc
    login = {}

    def cancel():
        if login.get("id"):
            try:
                rpc.request("account/login/cancel", {"loginId": login["id"]}, timeout=5)
            except Exception:
                pass
    flow.on_cancel = cancel

    def run():
        try:
            rpc.request("initialize", {"clientInfo": {"name": "joebro", "version": "2.0.0"}}, timeout=20)
            started = rpc.request("account/login/start",
                                  {"type": "chatgptDeviceCode" if mode == "device" else "chatgpt"}, timeout=30)
            login["id"] = started.get("loginId")
            url = str(started.get("authUrl") or started.get("verificationUrl") or "")
            if not re.match(r"^https?://", url):
                return flow.finish("failed", "Codex returned an invalid sign-in link.")
            flow.url = url
            flow.user_code = str(started.get("userCode") or "").strip()[:256]
            _waiting(flow)
            deadline = time.time() + LOGIN_TIMEOUT_S
            seen = 0
            while time.time() < deadline and flow.phase == "waiting":
                with rpc.notified:
                    if len(rpc.notifications) == seen:
                        if rpc.proc.poll() is not None:
                            return flow.finish("failed", "Codex stopped before sign-in finished. Start again.")
                        rpc.notified.wait(1)
                    batch, seen = rpc.notifications[seen:], len(rpc.notifications)
                for n in batch:
                    p = n.get("params") or {}
                    if n.get("method") == "account/login/completed" and p.get("loginId") == login["id"]:
                        if not p.get("success"):
                            err = str(p.get("error") or "")
                            return flow.finish("failed", "ChatGPT refused device code sign-in. Turn it on for Codex in "
                                               "ChatGPT security settings." if re.search(
                                                   r"device code login is not enabled|status 40[34]", err, re.I)
                                               else "Codex could not finish ChatGPT sign-in. Start again.")
                        flow.phase, flow.message = "verifying", "Checking Codex sign-in…"
                        acct = rpc.request("account/read", {"refreshToken": False}, timeout=20).get("account")
                        return flow.finish("succeeded" if acct else "failed",
                                           "Signed in to Codex." if acct else "Codex did not report a signed-in account. Start again.")
            if flow.phase == "waiting":
                cancel()
                flow.finish("failed", "Sign-in timed out. Start again.")
        except FileNotFoundError:
            flow.finish("failed", "Codex is not installed. Install Codex, then sign in.")
        except Exception:
            flow.finish("failed", "Could not start Codex sign-in. Try again.")

    threading.Thread(target=run, daemon=True).start()


def _start_agy(flow, path, mode):
    env = _env()
    env.pop("DISPLAY", None)
    flow.proc = _popen([path, "acp", "--login"], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                       stderr=subprocess.DEVNULL, text=True, bufsize=1, **({} if _alias() else {"env": env, "cwd": flow.tmp}))

    def submit(code):
        flow.proc.stdin.write(code + "\n")
        flow.proc.stdin.flush()

    flow.on_code = submit

    def read_stdout():
        try:
            for line in flow.proc.stdout:
                t = line.strip()
                if t.startswith("https://accounts.google.com/") and not flow.url and not re.search(r"\s", t):
                    flow.url = t
                    flow.accepts_code = True
                    _waiting(flow)
        except Exception:
            pass

    def wait_exit():
        rc = flow.proc.wait()
        if flow.phase in ("cancelled", "failed", "succeeded"):
            return
        if rc == 0:
            flow.finish("succeeded", "Signed in to Antigravity with Google.")
        else:
            flow.finish("failed", "Antigravity could not finish Google sign-in. Start sign-in again.")

    for fn in (read_stdout, wait_exit):
        threading.Thread(target=fn, daemon=True).start()


def start(hid, mode="browser"):
    hid = str(hid or "").strip().lower()
    harness, _ = _split(hid)
    if harness not in ("claude", "codex", "agy"):
        raise ValueError("%s has no in-app sign-in" % NAMES.get(harness, harness or "This harness"))
    path = _bin(harness)
    if not path:
        raise ValueError("%s is not installed %s" % (NAMES[harness], _where()))
    with _LOCK:
        old = _FLOWS.get(hid)
        if old and old.phase in ("starting", "waiting", "verifying"):
            old.finish("cancelled", "Sign-in was restarted.")
        flow = Flow(hid)
        _FLOWS[hid] = flow
    try:
        {"claude": _start_claude, "codex": _start_codex, "agy": _start_agy}[harness](flow, path, mode)
    except Exception:
        flow.finish("failed", "Could not start %s sign-in." % NAMES[harness])
        return flow.public()

    def expire():
        time.sleep(LOGIN_TIMEOUT_S)
        if flow.phase in ("starting", "waiting"):
            if flow.on_cancel:
                flow.on_cancel()
            flow.finish("failed", "Sign-in timed out. Start again.")
    threading.Thread(target=expire, daemon=True).start()
    # The link usually appears within a second or two: answer with it when we can.
    deadline = time.time() + 20
    while time.time() < deadline and flow.phase == "starting":
        time.sleep(0.1)
    # Claude prints its claude.ai link first; on this machine the browser link it then opens is better.
    deadline = time.time() + 3
    while harness == "claude" and mode != "code" and not _alias() and time.time() < deadline and flow.phase == "waiting" \
            and not getattr(flow, "captured", False):
        time.sleep(0.1)
    if flow.phase == "starting" and flow.proc and flow.proc.poll() is not None:
        flow.finish("failed", "%s stopped before it showed a sign-in link." % NAMES[harness])
    return flow.public()


def submit_code(harness, code):
    """Send the one-time code back to the waiting CLI. Never logged or stored."""
    flow = _FLOWS.get(str(harness or "").lower())
    if not flow or flow.phase != "waiting" or not flow.on_code or not flow.accepts_code:
        raise ValueError("No sign-in is waiting for a code. Start sign-in again.")
    if flow.code_sent:
        raise ValueError("A code was already sent. Start sign-in again to retry.")
    code = str(code or "").strip()
    ok = (re.fullmatch(r"[\w./~-]{1,2048}", code) or re.fullmatch(r"https://\S{1,16000}", code)) if flow.harness == "agy" \
        else (0 < len(code) <= 4096 and not re.search(r"\s", code))
    if not ok:
        raise ValueError("Paste the code the sign-in page shows, then try again.")
    flow.code_sent = True
    flow.on_code(code)
    flow.phase, flow.message = "verifying", "Finishing sign-in…"
    return flow.public()


def cancel(harness):
    flow = _FLOWS.get(str(harness or "").lower())
    if flow and flow.phase in ("starting", "waiting", "verifying"):
        if flow.on_cancel:
            flow.on_cancel()
        flow.finish("cancelled", "Sign-in was cancelled.")
    return flow.public() if flow else {}


def flow_state(harness):
    flow = _FLOWS.get(str(harness or "").lower())
    return flow.public() if flow else {}


def logout(hid):
    hid = str(hid or "").lower()
    harness, profile = _split(hid)
    path = _bin(harness)
    if not path:
        raise ValueError("%s is not installed %s" % (NAMES.get(harness, harness), _where()))
    _STATUS.pop(hid, None)
    if harness == "claude":
        code, _ = _run([path, "auth", "logout"], profile=profile)
        if code != 0:
            raise ValueError("Could not sign out of Claude Code.")
        return {"ok": True, "detail": "Signed out of Claude Code."}
    if harness == "codex":
        rpc = _CodexRpc(path, os.path.expanduser("~"))
        try:
            rpc.request("initialize", {"clientInfo": {"name": "joebro", "version": "2.0.0"}}, timeout=20)
            rpc.request("account/logout", None, timeout=30)
        except Exception:
            raise ValueError("Codex could not sign out. Try again.")
        finally:
            rpc.close()
        return {"ok": True, "detail": "Signed out of Codex."}
    raise ValueError("Sign out of %s from its own settings." % NAMES.get(harness, harness))
