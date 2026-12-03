import contextlib
import io
import json
import os
import shutil
import tempfile
import time
import unittest
from unittest import mock

import capture


def _read_records(path):
    with open(path, encoding="utf-8") as f:
        return [json.loads(line) for line in f if line.strip()]


class CoreTests(unittest.TestCase):
    def setUp(self):
        self.raw = tempfile.mkdtemp()

    def tearDown(self):
        shutil.rmtree(self.raw, ignore_errors=True)

    def _run(self, *extra):
        return capture.main(["--provider", "selftest", "--raw-dir", self.raw, *extra])

    def test_dry_run_prints_argv_no_process(self):
        buf = io.StringIO()
        with contextlib.redirect_stdout(buf):
            rc = capture.main(
                ["--provider", "claude", "--scenario", "permission_allow", "--dry-run", "--raw-dir", self.raw]
            )
        self.assertEqual(rc, 0)
        out = json.loads(buf.getvalue())
        self.assertEqual(out["argv"][0], "claude")
        self.assertFalse(os.path.exists(os.path.join(self.raw, "claude")))

    def test_echo_roundtrip(self):
        rc = self._run("--scenario", "echo")
        self.assertEqual(rc, 0)
        recs = _read_records(os.path.join(self.raw, "selftest", "echo.ndjson"))
        dirs = [r["dir"] for r in recs]
        self.assertLess(dirs.index("in"), dirs.index("out"))
        last = recs[-1]
        self.assertEqual(last["dir"], "meta")
        self.assertEqual(last["line"]["terminate"]["exit_code"], 0)

    def test_hang_times_out_and_kills(self):
        start = time.monotonic()
        rc = self._run("--scenario", "hang", "--timeout", "3")
        elapsed = time.monotonic() - start
        self.assertEqual(rc, 3)
        recs = _read_records(os.path.join(self.raw, "selftest", "hang.ndjson"))
        self.assertIn(recs[-1]["line"]["terminate"]["how"], ("sigterm", "sigkill"))
        self.assertLess(elapsed, 20)

    def test_crash_records_exit_code(self):
        rc = self._run("--scenario", "crash")
        self.assertEqual(rc, 5)
        recs = _read_records(os.path.join(self.raw, "selftest", "crash.ndjson"))
        self.assertEqual(recs[-1]["line"]["terminate"]["exit_code"], 7)

    def test_guard_rejects_repo_path(self):
        with self.assertRaises(SystemExit):
            capture.guard_cwd(capture.REPO_ROOT)

    def test_guard_rejects_sandbox_root_itself(self):
        with self.assertRaises(SystemExit):
            capture.guard_cwd(capture.SANDBOX_ROOT)

    def test_prepare_sandbox_rejects_traversal(self):
        target = os.path.join(capture.SANDBOX_ROOT, "..", "x")
        existed = os.path.exists(target)
        with self.assertRaises(SystemExit):
            capture.prepare_sandbox("../x", {})
        self.assertEqual(os.path.exists(target), existed)

    def test_prepare_sandbox_rejects_bad_seed_name(self):
        with self.assertRaises(SystemExit):
            capture.prepare_sandbox("selftest_guardcheck", {"../a": "x"})

    def test_parse_line_nonjson_and_crlf(self):
        self.assertEqual(capture.parse_line("abc\r\n"), "abc")

    def test_build_env_strips_claude_vars(self):
        with mock.patch.dict(os.environ, {"CLAUDECODE": "1", "ANTHROPIC_X": "y", "PATH": "/bin"}):
            env = capture.build_env()
        self.assertFalse(any(k.startswith(("CLAUDE", "ANTHROPIC")) for k in env))
        self.assertEqual(env.get("PATH"), "/bin")

    def test_pick_exit_precedence(self):
        self.assertEqual(capture.pick_exit({4, 3}), 3)
        self.assertEqual(capture.pick_exit({6, 5}), 6)
        self.assertEqual(capture.pick_exit(set()), 0)


if __name__ == "__main__":
    unittest.main()
