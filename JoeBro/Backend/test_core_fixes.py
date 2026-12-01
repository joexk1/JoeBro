import json
import os
import shutil
import tempfile
import types
import unittest
from pathlib import Path

from jb_core import Store, cloak_text, mcp_call_tool, mcp_close_all
from joebro_backend import Handler


class CoreFixesTests(unittest.TestCase):
    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp(prefix="jb-core-fixes-"))
        self.store = Store(self.tmp / "data")
        self.work = self.tmp / "work"
        self.work.mkdir()
        self.h = Handler.__new__(Handler)
        self.h.server = types.SimpleNamespace(store=self.store, is_lan=False)

    def tearDown(self):
        mcp_close_all()
        self.store.close()
        shutil.rmtree(self.tmp, ignore_errors=True)

    def test_sqlite_wal_and_thread_connection_reuse(self):
        c1 = self.store.db()
        c2 = self.store.db()
        self.assertIs(c1, c2)
        mode = c1.execute("PRAGMA journal_mode").fetchone()[0].lower()
        self.assertEqual(mode, "wal")

    def test_cloak_mode_off_by_default_and_preserves_emails_and_code(self):
        self.assertFalse(bool(self.h.pref("cloak_mode")) is True)
        sample = "From: alice@example.com\nrender_pass = pipeline.begin()\nauth_token = os.getenv('TOKEN')"
        self.assertEqual(cloak_text(sample), sample)
        secret = "key = sk-proj-1234567890abcdefghijklmnop"
        self.assertIn("[API KEY]", cloak_text(secret))

    def test_structured_params_preserve_yaml_frontmatter_and_indentation(self):
        md = "---\ntitle: Deep Guide\nlanguage: rust\npath: /api/v1\n---\n\n# Heading\n    if ready:\n        return 1\n"
        self.h.execute_file_tool(
            self.work, "create_document", "",
            params={"path": "guide.md", "content": md},
        )
        self.assertEqual((self.work / "guide.md").read_text(), md)
        doc_row = self.store.one("select language from documents where file_path=?", (str((self.work / "guide.md").resolve()),))
        self.assertEqual(doc_row["language"], "md")

        # Indented multi-line find/replace must preserve leading spaces on line 1.
        self.h.execute_file_tool(
            self.work, "edit_document", "",
            params={
                "path": "guide.md",
                "find": "    if ready:\n        return 1",
                "replace": "    if ready:\n        return 42",
            },
        )
        self.assertIn("    if ready:\n        return 42", (self.work / "guide.md").read_text())

    def test_slice_lines_open_range_honours_budget(self):
        big = "\n".join(f"line-{i:04d}-" + ("x" * 90) for i in range(1, 1200))
        first_win = self.h._slice_lines(big, None)
        self.assertIn("Call read_file again with lines:", first_win)
        second_win = self.h._slice_lines(big, "201-")
        self.assertLessEqual(len(second_win), self.h.MAX_TOOL_OUTPUT_CHARS)
        self.assertIn("shown: lines 201-", second_win)
        self.assertIn("Call read_file again with lines:", second_win)

    def test_glob_and_grep_tools_and_dotfiles(self):
        (self.work / ".env.example").write_text("API_URL=http://localhost:8000\n")
        sub = self.work / "src"
        sub.mkdir()
        (sub / "engine.py").write_text("def compute_magic():\n    return 99\n")

        ls_out = self.h.execute_file_tool(self.work, "list_files", "", params={})
        self.assertIn(".env.example", ls_out)

        glob_out = self.h.execute_file_tool(self.work, "glob_files", "", params={"pattern": "**/*.py"})
        self.assertIn("src/engine.py", glob_out)

        grep_out = self.h.execute_file_tool(self.work, "grep_files", "", params={"pattern": "compute_magic"})
        self.assertIn("src/engine.py:1:", grep_out)

    def test_persistent_mcp_pool_reuses_process_and_drains_large_stderr(self):
        srv = self.tmp / "fake_mcp.py"
        srv.write_text(
            "#!/usr/bin/env python3\n"
            "import json, os, sys\n"
            "calls = 0\n"
            "for line in sys.stdin:\n"
            "    msg = json.loads(line)\n"
            "    m = msg.get('method')\n"
            "    if m == 'initialize':\n"
            "        sys.stdout.write(json.dumps({'jsonrpc':'2.0','id':msg['id'],'result':{'protocolVersion':'2024-11-05'}}) + '\\n')\n"
            "        sys.stdout.flush()\n"
            "    elif m == 'tools/call':\n"
            "        calls += 1\n"
            "        sys.stderr.write('E' * 120000 + '\\n')\n"
            "        sys.stderr.flush()\n"
            "        sys.stdout.write(json.dumps({'jsonrpc':'2.0','id':msg['id'],'result':{'content':[{'type':'text','text':f'pid={os.getpid()} calls={calls}'}]}})+'\\n')\n"
            "        sys.stdout.flush()\n"
        )
        os.chmod(srv, 0o755)
        out1, err1 = mcp_call_tool("python3", str(srv), "ping", {})
        out2, err2 = mcp_call_tool("python3", str(srv), "ping", {})
        self.assertFalse(err1)
        self.assertFalse(err2)
        self.assertIn("calls=1", out1)
        self.assertIn("calls=2", out2)
        self.assertEqual(out1.split()[0], out2.split()[0])  # exact same pooled server PID!


if __name__ == "__main__":
    unittest.main()
