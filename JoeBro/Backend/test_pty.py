"""Unit tests for the native PTY terminal manager (jb_pty) and coding-agent lifecycle."""
import os
import sys
import tempfile
import time
import types
import unittest

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from pathlib import Path
from jb_core import Store
import jb_pty
from jb_coding import CodingAgentsMixin


class FakeHandler(CodingAgentsMixin):
    def __init__(self, store):
        self.server = types.SimpleNamespace(store=store)

    @property
    def store(self):
        return self.server.store


class PtySessionTests(unittest.TestCase):
    def test_pty_spawn_write_screen_resize_and_close(self):
        td = tempfile.mkdtemp()
        sess = jb_pty.PtySession(
            pty_id="pty_test1",
            harness="claude",
            cwd=td,
            argv=[sys.executable, "-u", "-c", "import sys; print('READY'); line = sys.stdin.readline().strip(); print('ECHO:' + line); sys.stdin.readline()"],
            env=jb_pty._clean_env({"JOEBRO_PTY_SESSION_ID": "pty_test1"}),
            cols=100,
            rows=30,
        )
        try:
            deadline = time.time() + 5
            while time.time() < deadline and "READY" not in sess.screen_text():
                time.sleep(0.05)
            self.assertIn("READY", sess.screen_text())
            sess.write_text("hello pty", press_enter=True)
            deadline = time.time() + 5
            while time.time() < deadline and "ECHO:hello pty" not in sess.screen_text():
                time.sleep(0.05)
            self.assertIn("ECHO:hello pty", sess.screen_text())
            sess.resize(132, 42)
            self.assertEqual((sess.cols, sess.rows), (132, 42))
            self.assertTrue(sess.running)
        finally:
            sess.close(grace_s=1.0)
        self.assertFalse(sess.running)

    def test_clean_env_strips_multiplexer_vars(self):
        orig_tmux = os.environ.get("TMUX_PANE")
        orig_kitty = os.environ.get("KITTY_WINDOW_ID")
        os.environ["TMUX_PANE"] = "%99"
        os.environ["KITTY_WINDOW_ID"] = "42"
        try:
            env = jb_pty._clean_env({"JOEBRO_PTY_SESSION_ID": "pty_abc"})
            self.assertNotIn("TMUX_PANE", env)
            self.assertNotIn("KITTY_WINDOW_ID", env)
            self.assertEqual(env["JOEBRO_PTY_SESSION_ID"], "pty_abc")
            self.assertEqual(env["TERM"], "xterm-256color")
        finally:
            if orig_tmux is None:
                os.environ.pop("TMUX_PANE", None)
            else:
                os.environ["TMUX_PANE"] = orig_tmux
            if orig_kitty is None:
                os.environ.pop("KITTY_WINDOW_ID", None)
            else:
                os.environ["KITTY_WINDOW_ID"] = orig_kitty

    def test_coding_event_seq_and_end_lifecycle(self):
        td = tempfile.mkdtemp()
        store = Store(Path(td))
        h = FakeHandler(store)
        r1 = h.coding_event({"source": "claude", "host": "mac", "session_id": "s1", "event": "start", "cwd": td, "event_seq": 1})
        self.assertTrue(r1["ok"])
        h.coding_event({"source": "claude", "host": "mac", "session_id": "s1", "event": "prompt", "text": "do work", "event_seq": 2})
        h.coding_event({"source": "claude", "host": "mac", "session_id": "s1", "event": "stop", "text": "done", "event_seq": 4})
        # Out-of-order earlier tool event (seq 3 < 4) must not overwrite idle back to running.
        stale = h.coding_event({"source": "claude", "host": "mac", "session_id": "s1", "event": "tool", "tool": "Bash", "event_seq": 3})
        self.assertTrue(stale.get("stale"))
        row = store.one("SELECT status FROM coding_agents WHERE id=?", (r1["id"],))
        self.assertEqual(row["status"], "idle")
        # End session cleanly.
        out, code = h.coding_end(r1["id"])
        self.assertEqual(code, 200)
        self.assertEqual(out["status"], "ended")
        # Late stop event right after end must not resurrect the session.
        late = h.coding_event({"source": "claude", "host": "mac", "session_id": "s1", "event": "stop", "text": "late", "event_seq": 5})
        self.assertTrue(late.get("ignored"))
        row2 = store.one("SELECT status FROM coding_agents WHERE id=?", (r1["id"],))
        self.assertEqual(row2["status"], "ended")

    def test_capabilities_probe(self):
        td = tempfile.mkdtemp()
        store = Store(Path(td))
        h = FakeHandler(store)
        caps = h.coding_capabilities()
        self.assertTrue(caps["ok"])
        self.assertEqual([x["id"] for x in caps["harnesses"]], ["claude", "codex", "opencode", "agy"])
        self.assertIn("claude", caps["models"])
        self.assertTrue(len(caps["hosts"]) >= 1)


if __name__ == "__main__":
    unittest.main()
