import shutil
import subprocess
import tempfile
import types
import unittest
import uuid
from pathlib import Path

import jb_nightworker as worker
import jb_sharedmem as sm
from jb_core import Store, now_iso
from joebro_backend import Handler

def uid():
    return uuid.uuid4().hex


class SubsystemsFixesTests(unittest.TestCase):
    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp(prefix="jb-subsys-fixes-"))
        self.store = Store(self.tmp / "data")
        self.h = Handler.__new__(Handler)
        self.h.server = types.SimpleNamespace(store=self.store, is_lan=False)

    def tearDown(self):
        self.store.close()
        shutil.rmtree(self.tmp, ignore_errors=True)

    def test_skills_filter_ignores_disabled_and_draft_without_network(self):
        now = now_iso()
        self.store.exec(
            "insert into skills(id,name,description,when_to_use,content,status,confidence,created_at,updated_at) values (?,?,?,?,?,?,?,?,?)",
            (uid(), "Deploy Widget", "deploy widget release", "deploy widget release",
             "Run `make deploy-widget`.", "active", 90, now, now),
        )
        self.store.exec(
            "insert into skills(id,name,description,when_to_use,content,status,confidence,created_at,updated_at) values (?,?,?,?,?,?,?,?,?)",
            (uid(), "Disabled Trap", "deploy widget release", "deploy widget release",
             "NEVER INJECT DISABLED SKILL", "disabled", 95, now, now),
        )
        self.store.exec(
            "insert into skills(id,name,description,when_to_use,content,status,confidence,created_at,updated_at) values (?,?,?,?,?,?,?,?,?)",
            (uid(), "Draft Trap", "deploy widget release", "deploy widget release",
             "NEVER INJECT DRAFT SKILL", "draft", 95, now, now),
        )
        # Ensure _complete would blow up if called by default
        self.h._complete = lambda *a, **kw: (_ for _ in ()).throw(AssertionError("router should be off by default"))
        ctx, names = self.h._use_relevant_skills("Please deploy widget release now")
        self.assertEqual(names, ["Deploy Widget"])
        self.assertIn("make deploy-widget", ctx)
        self.assertNotIn("NEVER INJECT", ctx)

    def test_briefing_reminder_facts_does_not_crash_without_extension(self):
        out = self.h.briefing_reminder_facts()
        self.assertIn("REMINDERS", out)

    def test_nightworker_permission_and_multi_followup_prompt(self):
        claude_argv = worker.agent_argv("claude", "fix bug", permission="full")
        self.assertIn("--dangerously-skip-permissions", claude_argv)
        codex_argv = worker.agent_argv("codex", "fix bug", permission="full")
        self.assertIn("--dangerously-bypass-approvals-and-sandbox", codex_argv)

        task = {
            "prompt": "Initial task specification",
            "test_command": "pytest",
            "followups": [
                {"text": "First follow-up note"},
                {"text": "Second follow-up note"},
            ],
        }
        prompt = self.h._night_prompt(task, "joebro/night/t1")
        self.assertIn("First follow-up note", prompt)
        self.assertIn("Second follow-up note", prompt)

    def test_sharedmem_preserves_long_facts_and_prioritises_repo_over_global(self):
        repo = self.tmp / "repo"
        repo.mkdir()
        subprocess.run(["git", "init", "-q", str(repo)], check=True)
        proj = sm.resolve_project(self.store, path=str(repo))

        long_cmd = (
            "Integration suite command: run `DATABASE_URL=postgres://localhost:5432/app_test "
            "REDIS_URL=redis://localhost:6379/2 pytest tests/integration -n auto --maxfail=1 "
            "--cov=app --cov-report=term-missing --reruns=1` before tagging any release candidate."
        )
        self.assertGreater(len(long_cmd), 210)
        sm.remember(self.store, proj, long_cmd, kind="command")
        for i in range(12):
            sm.remember(self.store, "global", f"Global background note number {i} about unrelated workspace trivia.", kind="context")

        brief_text, chosen, tokens = sm.brief(self.store, str(repo), budget=400)
        self.assertIn("--cov-report=term-missing --reruns=1", brief_text)
        self.assertLessEqual(tokens, 400)
        self.assertEqual(chosen[0]["project"], proj)

    def test_heartbeat_and_pulse_backoff_counters_are_independent(self):
        self.h.bg_note_run(spoke=False, prefix="pulse")
        self.h.bg_note_run(spoke=False, prefix="pulse")
        self.h.bg_note_run(spoke=False, prefix="pulse")
        self.assertEqual(self.h.pref("pulse_empty_runs"), 3)
        self.assertIsNone(self.h.pref("heartbeat_empty_runs"))
        self.assertEqual(self.h.bg_backoff_minutes(base=30, prefix="heartbeat"), 30)
        self.assertGreater(self.h.bg_backoff_minutes(base=30, prefix="pulse"), 30)


if __name__ == "__main__":
    unittest.main()
