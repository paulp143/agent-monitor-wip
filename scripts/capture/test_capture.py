import contextlib
import copy
import io
import itertools
import json
import os
import queue
import shutil
import stat
import subprocess
import sys
import tempfile
import time
import unittest
from unittest import mock

import capture

# Parallel suites share SANDBOX_ROOT. All names therefore carry the PID, and each process removes only its own sandboxes.
TAG = f"p{os.getpid()}"
_FAKE_COUNTER = itertools.count(1)
_SANDBOXES: "list[str]" = []


def _track(name: str) -> str:
    """Remembers a sandbox of this process. tearDownModule removes it again."""
    path = os.path.join(capture.SANDBOX_ROOT, name)
    _SANDBOXES.append(path)
    return path


def tearDownModule():
    for path in _SANDBOXES:
        if os.path.islink(path):
            os.unlink(path)
        else:
            shutil.rmtree(path, ignore_errors=True)


def _read_records(path):
    with open(path, encoding="utf-8") as f:
        return [json.loads(line) for line in f if line.strip()]


class _StubStdin:
    def __init__(self):
        self.written = []

    def write(self, s):
        self.written.append(s)

    def flush(self):
        pass


class _StubProc:
    def __init__(self):
        self.stdin = _StubStdin()


def run_fake(provider, mode, scenario, policy=None, extra=(), resume_id=None, scn_patch=None, deadline_s=10):
    """Runs against fake_cli.py. Returns (flags, info, records, sandbox, term).

    info["exit"] is the exit code main() would set for this run (including missing markers).
    """
    scn = copy.deepcopy(capture.load_scenarios()[scenario])
    scn.update(scn_patch or {})
    pol = policy or scn["policy"]
    sandbox = capture.prepare_sandbox(f"selftest_fake_{os.getpid()}_{next(_FAKE_COUNTER)}", scn["seed"])
    _SANDBOXES.append(sandbox)
    raw = tempfile.mkdtemp()
    try:
        tee = capture.Tee(os.path.join(raw, "run.ndjson"), time.monotonic())
        proc = capture.spawn([sys.executable, "-I", capture.FAKE_CLI, mode, *extra], sandbox, capture.build_env())
        q: queue.Queue = queue.Queue()
        readers = capture.start_readers(proc, q, tee, out_dir="a2c" if provider == "agy-acp" else "out")
        deadline = time.monotonic() + deadline_s
        if provider == "agy-acp":
            flags, info = capture.run_agy_acp(proc, q, tee, scn, sandbox, pol, resume_id, deadline)
        else:
            flags, info = capture.run_agy_stream(proc, q, tee, scn, deadline)
        missing = set(scn["expect"][provider]) - info["found_markers"]
        info["exit"] = capture.pick_exit(flags | ({capture.EXIT_MARKER_MISSING} if missing else set()))
        term = capture.terminate(proc, already_killed=info["killed"])
        capture._finish(proc, readers)
        tee.close()
        return flags, info, _read_records(os.path.join(raw, "run.ndjson")), sandbox, term
    finally:
        shutil.rmtree(raw, ignore_errors=True)


def _c2a(records):
    return [r["line"] for r in records if r["dir"] == "c2a" and isinstance(r["line"], dict)]


def _reply_to(records, rid):
    return next(m for m in _c2a(records) if m.get("id") == rid and "method" not in m)


class FakeCliTests(unittest.TestCase):
    def test_acp_happy_path(self):
        flags, info, recs, _, _ = run_fake("agy-acp", "acp_happy", "text")
        self.assertEqual(flags, set())
        self.assertEqual(info["session_id"], "s-1")
        self.assertEqual(info["exit"], 0)
        expect = capture.load_scenarios()["text"]["expect"]["agy-acp"]
        self.assertTrue(set(expect) <= info["found_markers"])
        sent = [m for m in _c2a(recs) if "method" in m]
        self.assertEqual([m["method"] for m in sent], ["initialize", "session/new", "session/prompt"])
        self.assertEqual(sent[2]["params"]["sessionId"], "s-1")

    def test_acp_permission_allow_deny_and_guard(self):
        with self.subTest("allow"):
            flags, info, recs, sandbox, _ = run_fake("agy-acp", "acp_permission", "permission_allow")
            self.assertEqual(_reply_to(recs, "perm-1")["result"]["outcome"]["optionId"], "a1")
            self.assertTrue(os.path.exists(os.path.join(sandbox, "allowed.txt")))
            self.assertEqual(flags, set())
            self.assertEqual(info["exit"], 0)
        with self.subTest("policy deny"):
            flags, info, recs, sandbox, _ = run_fake("agy-acp", "acp_permission", "permission_allow", policy="deny")
            self.assertEqual(_reply_to(recs, "perm-1")["result"]["outcome"]["optionId"], "r1")
            self.assertFalse(os.path.exists(os.path.join(sandbox, "allowed.txt")))
            self.assertEqual(info["exit"], 0)
        with self.subTest("guard denies non-exact command"):
            flags, info, recs, sandbox, _ = run_fake("agy-acp", "acp_permission", "permission_allow",
                                                     extra=("touch allowed.txt; rm -rf x",))
            self.assertEqual(_reply_to(recs, "perm-1")["result"]["outcome"]["optionId"], "r1")
            self.assertTrue(any(r["dir"] == "meta" and "acp_guard_denied" in r["line"] for r in recs))
            self.assertFalse(os.path.exists(os.path.join(sandbox, "allowed.txt")))
            self.assertEqual(info["exit"], 0)

    def test_acp_malformed_no_crash(self):
        flags, info, recs, _, _ = run_fake("agy-acp", "acp_malformed", "permission_allow")
        self.assertEqual(_reply_to(recs, 4)["error"]["code"], -32601)
        self.assertEqual(_reply_to(recs, 3)["result"]["outcome"]["outcome"], "cancelled")
        self.assertNotIn(capture.EXIT_HARNESS_ERROR, flags)
        self.assertEqual(info["exit"], 0)

    def test_acp_error_paths(self):
        with self.subTest("prompt error"):
            flags, info, _, _, _ = run_fake("agy-acp", "acp_prompt_error", "text")
            self.assertIn(capture.EXIT_EARLY, flags)
            self.assertIn("error:session/prompt", info["found_markers"])
            self.assertEqual(info["exit"], 5)
        with self.subTest("crash"):
            flags, info, _, _, _ = run_fake("agy-acp", "acp_crash", "text")
            self.assertIn(capture.EXIT_EARLY, flags)
            self.assertEqual(info["exit"], 5)
        with self.subTest("auth"):
            flags, info, recs, _, _ = run_fake("agy-acp", "acp_auth", "text")
            self.assertEqual(flags, {capture.EXIT_AUTH})
            self.assertTrue(any(r["dir"] == "meta" and r["line"].get("auth_required") for r in recs))
            self.assertEqual(info["exit"], capture.EXIT_AUTH)
        with self.subTest("auth on initialize"):
            flags, info, recs, _, _ = run_fake("agy-acp", "acp_auth_init", "text")
            self.assertEqual(flags, {capture.EXIT_AUTH})
            self.assertTrue(any(r["dir"] == "meta" and r["line"].get("auth_required") for r in recs))
            self.assertEqual(info["exit"], capture.EXIT_AUTH)
        with self.subTest("auth on session/load"):
            flags, info, recs, _, _ = run_fake("agy-acp", "acp_auth_load", "resume_2", resume_id="s-1")
            self.assertEqual(flags, {capture.EXIT_AUTH})
            self.assertTrue(any(r["dir"] == "meta" and r["line"].get("auth_required") for r in recs))
            self.assertEqual(info["exit"], capture.EXIT_AUTH)

    def test_acp_kill_and_cancel(self):
        with self.subTest("kill"):
            flags, info, _, _, _ = run_fake("agy-acp", "acp_kill", "error_kill", scn_patch={"kill_after_first_tool_s": 0.1})
            self.assertTrue(info["killed"])
            self.assertEqual(flags, set())
            self.assertEqual(info["exit"], 0)
        with self.subTest("cancel"):
            flags, info, recs, _, _ = run_fake("agy-acp", "acp_happy", "cancel")
            cancels = [m for m in _c2a(recs) if m.get("method") == "session/cancel"]
            self.assertGreaterEqual(len(cancels), 1)
            for m in cancels:
                self.assertEqual(m["params"]["sessionId"], "s-1")
            new_id = next(m["id"] for m in _c2a(recs) if m.get("method") == "session/new")
            new_resp = next(i for i, r in enumerate(recs) if r["dir"] == "a2c" and r["line"].get("id") == new_id)
            first_cancel = next(i for i, r in enumerate(recs) if r["dir"] == "c2a" and isinstance(r["line"], dict)
                                and r["line"].get("method") == "session/cancel")
            self.assertGreater(first_cancel, new_resp)
            self.assertEqual(flags, set())
            self.assertEqual(info["exit"], 0)

    def test_acp_resume(self):
        flags, info, recs, sandbox, _ = run_fake("agy-acp", "acp_happy", "resume_2", resume_id="s-1")
        self.assertEqual(flags, set())
        sent = [m for m in _c2a(recs) if "method" in m]
        self.assertEqual([m["method"] for m in sent], ["initialize", "session/load", "session/prompt"])
        self.assertEqual(sent[1]["params"]["sessionId"], "s-1")
        self.assertEqual(sent[1]["params"]["cwd"], sandbox)
        self.assertEqual(info["exit"], 0)

    def test_acp_resume_without_load_support(self):
        flags, info, recs, _, _ = run_fake("agy-acp", "acp_noload", "resume_2", resume_id="s-1")
        self.assertEqual(flags, {capture.EXIT_GUARD})
        self.assertTrue(any(r["dir"] == "meta" and r["line"].get("resume_unsupported") for r in recs))
        self.assertEqual(info["exit"], capture.EXIT_GUARD)

    def test_acp_hang_times_out(self):
        start = time.monotonic()
        with mock.patch.object(capture, "IDLE_TIMEOUT_S", 0.5), mock.patch.object(capture, "TERM_GRACE_S", 0.5):
            flags, info, _, _, _ = run_fake("agy-acp", "acp_hang", "text", deadline_s=2)
        self.assertIn(capture.EXIT_TIMEOUT, flags)
        self.assertEqual(info["exit"], capture.EXIT_TIMEOUT)
        self.assertLess(time.monotonic() - start, 5)

    def test_acp_bad_notify_survives(self):
        flags, info, recs, _, _ = run_fake("agy-acp", "acp_bad_notify", "text")
        self.assertEqual(flags, set())
        self.assertTrue(any(r["dir"] == "meta" and "acp_notify_error" in r["line"] for r in recs))
        self.assertEqual(info["exit"], 0)

    def test_acp_string_ids(self):
        flags, info, _, _, _ = run_fake("agy-acp", "acp_string_id", "text")
        self.assertEqual(flags, set())
        self.assertEqual(info["session_id"], "s-1")
        self.assertTrue(set(capture.load_scenarios()["text"]["expect"]["agy-acp"]) <= info["found_markers"])
        self.assertEqual(info["exit"], 0)

    def test_agy_stream_paths(self):
        with self.subTest("happy"):
            flags, info, _, _, _ = run_fake("agy-stream", "agy_stream_happy", "text")
            self.assertEqual(info["session_id"], "c-1")
            self.assertTrue({"init", "step_update", "result"} <= info["found_markers"])
            self.assertEqual(flags, set())
            self.assertEqual(info["exit"], 0)
        with self.subTest("kill"):
            flags, info, _, _, _ = run_fake("agy-stream", "agy_stream_kill", "error_kill", scn_patch={"kill_after_first_tool_s": 0.1})
            self.assertTrue(info["killed"])
            self.assertEqual(info["exit"], 0)
        with self.subTest("bad input"):
            flags, info, recs, _, term = run_fake("agy-stream", "agy_stream_happy", "error_bad_input")
            self.assertEqual(flags, set())
            self.assertEqual(info["exit"], 0)
            self.assertEqual(term["exit_code"], 1)
            first_in = next(r for r in recs if r["dir"] == "in")
            self.assertEqual(first_in["line"], "not json")
        with self.subTest("ERROR result without expected error scenario"):
            flags, info, recs, _, _ = run_fake("agy-stream", "agy_stream_error", "text")
            self.assertEqual(info["exit"], 5)
            self.assertIn(capture.EXIT_EARLY, flags)
            self.assertTrue(any(r["dir"] == "meta" and r["line"] == {"agy_result_status": "ERROR"} for r in recs))
        with self.subTest("ERROR result with expected error scenario stays 0"):
            flags, info, _, _, _ = run_fake("agy-stream", "agy_stream_error", "error_model")
            self.assertEqual(flags, set())
            self.assertEqual(info["exit"], 0)


class CoreTests(unittest.TestCase):
    def setUp(self):
        self.raw = tempfile.mkdtemp()
        for s in capture.SELFTEST_SCENARIOS:
            _track(f"selftest_{s}_{TAG}")

    def tearDown(self):
        shutil.rmtree(self.raw, ignore_errors=True)

    def _run(self, *extra):
        return capture.main(["--provider", "selftest", "--raw-dir", self.raw, "--tag", TAG, *extra])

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

    def test_root_problem_cases(self):
        home = tempfile.mkdtemp()
        self.addCleanup(shutil.rmtree, home, True)
        repo = tempfile.mkdtemp()
        self.addCleanup(shutil.rmtree, repo, True)
        other = tempfile.mkdtemp()
        self.addCleanup(shutil.rmtree, other, True)
        sibling = repo + "-sibling"
        os.makedirs(sibling)
        self.addCleanup(shutil.rmtree, sibling, True)
        self.assertFalse(os.path.exists(home[:-1]))
        cases = [
            ("/", "root too broad"),
            ("/opt", "root too broad"),
            (home, "root is HOME or an ancestor of HOME"),
            (os.path.dirname(home), "root is HOME or an ancestor of HOME"),
            (repo, "root is the repo or an ancestor of the repo"),
            (os.path.join(repo, "x"), "root lies inside the repo"),
            (os.path.join(other, "sb"), None),
            (sibling, None),
            (home[:-1], None),
        ]
        for path, expected in cases:
            with self.subTest(path=path):
                self.assertEqual(capture.root_problem(path, repo, home), expected)

    def test_root_problem_case_and_firmlink_variants(self):
        home = tempfile.mkdtemp()
        self.addCleanup(shutil.rmtree, home, True)
        repo = tempfile.mkdtemp()
        self.addCleanup(shutil.rmtree, repo, True)
        x = os.path.join(repo, "x")
        os.makedirs(x)
        with self.subTest("case variant of repo"):
            if not os.path.exists(x.upper()):
                self.skipTest("case-sensitive filesystem")
            self.assertEqual(capture.root_problem(x.upper(), repo, home), "root lies inside the repo")
        with self.subTest("case variant of HOME"):
            if not os.path.exists(home.upper()):
                self.skipTest("case-sensitive filesystem")
            self.assertEqual(capture.root_problem(home.upper(), repo, home), "root is HOME or an ancestor of HOME")
        with self.subTest("firmlink of repo"):
            fl = "/System/Volumes/Data" + os.path.realpath(repo)
            if not os.path.exists(fl):
                self.skipTest("no firmlink")
            self.assertEqual(capture.root_problem(os.path.join(fl, "x"), repo, home), "root lies inside the repo")
        with self.subTest("data volume roots are too broad"):
            if not os.path.exists("/System/Volumes/Data"):
                self.skipTest("no data volume")
            self.assertEqual(capture.root_problem("/System/Volumes/Data", repo, home), "root too broad")
            self.assertEqual(capture.root_problem("/System/Volumes/Data/opt", repo, home), "root too broad")

    def test_main_rejects_raw_dir_in_repo(self):
        raw = os.path.join(capture.REPO_ROOT, f"tmp-raw-test-{os.getpid()}")
        self.addCleanup(shutil.rmtree, raw, True)
        sandbox = tempfile.mkdtemp()
        self.addCleanup(shutil.rmtree, sandbox, True)
        buf = io.StringIO()
        with mock.patch.object(capture, "SANDBOX_ROOT", sandbox), contextlib.redirect_stderr(buf):
            rc = capture.main(
                ["--provider", "claude", "--scenario", "text", "--dry-run", "--raw-dir", raw]
            )
        self.assertEqual(rc, 2)
        self.assertIn("raw dir rejected: root lies inside the repo", buf.getvalue())
        self.assertFalse(os.path.exists(raw))

    def test_echo_roundtrip(self):
        rc = self._run("--scenario", "echo")
        self.assertEqual(rc, 0)
        recs = _read_records(os.path.join(self.raw, "selftest", f"echo__{TAG}.ndjson"))
        dirs = [r["dir"] for r in recs]
        self.assertLess(dirs.index("in"), dirs.index("out"))
        last = recs[-1]
        self.assertEqual(last["dir"], "meta")
        self.assertEqual(last["line"]["terminate"]["exit_code"], 0)

    def test_hang_times_out_and_kills(self):
        start = time.monotonic()
        with mock.patch.object(capture, "TERM_GRACE_S", 0.5):
            rc = self._run("--scenario", "hang", "--timeout", "3")
        elapsed = time.monotonic() - start
        self.assertEqual(rc, 3)
        recs = _read_records(os.path.join(self.raw, "selftest", f"hang__{TAG}.ndjson"))
        self.assertIn(recs[-1]["line"]["terminate"]["how"], ("sigterm", "sigkill"))
        self.assertLess(elapsed, 8)

    def test_tee_file_is_owner_only(self):
        path = os.path.join(self.raw, "perm", "x.ndjson")
        tee = capture.Tee(path, time.monotonic())
        tee.write("meta", {"k": 1})
        tee.close()
        self.assertEqual(stat.S_IMODE(os.stat(path).st_mode), 0o600)

    def test_tee_fixes_mode_of_existing_file(self):
        path = os.path.join(self.raw, "old.ndjson")
        with open(path, "w", encoding="utf-8") as f:
            f.write("alt")
        os.chmod(path, 0o644)
        capture.Tee(path, time.monotonic()).close()
        self.assertEqual(stat.S_IMODE(os.stat(path).st_mode), 0o600)

    def test_tee_write_after_close_is_noop(self):
        tee = capture.Tee(os.path.join(self.raw, "late.ndjson"), time.monotonic())
        tee.close()
        tee.write("out", "late line")  # must not raise (late reader threads)

    def test_main_harness_exception_cleans_up(self):
        pids: "list[int]" = []

        def boom(proc, *args, **kwargs):
            pids.append(proc.pid)
            raise RuntimeError("boom")

        with mock.patch.object(capture, "build_argv", return_value=[sys.executable, "-I", capture.FAKE_CLI, "hang"]), \
                mock.patch.object(capture, "_version", return_value="x"), \
                mock.patch.object(capture, "_snap", return_value=("", {})), \
                mock.patch.object(capture, "run_claude", side_effect=boom), \
                mock.patch.object(capture, "TERM_GRACE_S", 0.5):
            rc = capture.main(["--provider", "claude", "--scenario", "text", "--raw-dir", self.raw,
                               "--timeout", "5", "--tag", TAG])
        self.assertEqual(rc, capture.EXIT_HARNESS_ERROR)
        recs = _read_records(os.path.join(self.raw, "claude", f"text__{TAG}.ndjson"))
        self.assertEqual(recs[-1]["line"]["script_exit"], 7)
        self.assertTrue(any(r["dir"] == "meta" and "harness_exception" in r["line"] for r in recs))
        self.assertEqual(len(pids), 1)
        with self.assertRaises(ProcessLookupError):
            os.killpg(pids[0], 0)

    def test_crash_records_exit_code(self):
        rc = self._run("--scenario", "crash")
        self.assertEqual(rc, 5)
        recs = _read_records(os.path.join(self.raw, "selftest", f"crash__{TAG}.ndjson"))
        self.assertEqual(recs[-1]["line"]["terminate"]["exit_code"], 7)

    def test_guard_rejects_repo_path(self):
        with self.assertRaises(SystemExit):
            capture.guard_cwd(capture.REPO_ROOT)

    def test_default_roots_under_tempdir(self):
        base = os.path.join(tempfile.gettempdir(), "agent-monitor-whip")
        self.assertEqual(capture.configured_root("S0_SANDBOX_ROOT", "s0-sandbox", {}), os.path.join(base, "s0-sandbox"))
        self.assertEqual(capture.configured_root("S0_RAW_ROOT", "s0-raw", {}), os.path.join(base, "s0-raw"))

    def test_empty_env_value_uses_default(self):
        self.assertEqual(capture.configured_root("S0_RAW_ROOT", "s0-raw", {"S0_RAW_ROOT": ""}),
                         os.path.join(tempfile.gettempdir(), "agent-monitor-whip", "s0-raw"))

    def test_env_value_is_absolute_without_trailing_slash(self):
        self.assertEqual(capture.configured_root("S0_SANDBOX_ROOT", "s0-sandbox", {"S0_SANDBOX_ROOT": "/opt/amw/sb/"}),
                         "/opt/amw/sb")

    def test_env_override_reaches_module_constants_and_guard(self):
        base = tempfile.mkdtemp()
        self.addCleanup(shutil.rmtree, base, True)
        env = dict(os.environ, S0_SANDBOX_ROOT=os.path.join(base, "sb"), S0_RAW_ROOT=os.path.join(base, "raw"))
        code = ("import sys; sys.path.insert(0, sys.argv[1]); import capture; "
                "print(capture.SANDBOX_ROOT); print(capture.RAW_ROOT); "
                "capture.guard_cwd(capture.SANDBOX_ROOT + '/x'); print('guard-ok')")
        res = subprocess.run([sys.executable, "-I", "-c", code, capture.HERE],
                             capture_output=True, text=True, env=env, timeout=30)
        self.assertEqual(res.returncode, 0, res.stderr)
        self.assertEqual(res.stdout.splitlines(), [os.path.join(base, "sb"), os.path.join(base, "raw"), "guard-ok"])
        self.assertFalse(os.path.exists(os.path.join(base, "sb")))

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
        _track(f"selftest_guardcheck_{TAG}")
        with self.assertRaises(SystemExit):
            capture.prepare_sandbox(f"selftest_guardcheck_{TAG}", {"../a": "x"})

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
        self.assertEqual(capture.pick_exit({7, 4}), 7)
        self.assertEqual(capture.pick_exit(set()), 0)
        self.assertEqual(capture.pick_exit({8, 2}), 8)
        self.assertEqual(capture.pick_exit({8, 7}), 7)


class ProviderTests(unittest.TestCase):
    def setUp(self):
        self.raw = tempfile.mkdtemp()
        self.cfg = dict(capture.DEFAULT_CONFIG)
        self.scns = capture.load_scenarios()

    def tearDown(self):
        shutil.rmtree(self.raw, ignore_errors=True)

    def test_build_argv_claude_isolated(self):
        argv = capture.build_argv("claude", self.scns["permission_allow"], None, self.cfg, [], None)
        for piece in (
            "--setting-sources",
            "project",
            "--strict-mcp-config",
            "--disable-slash-commands",
            "--permission-prompts",
            "host",
        ):
            self.assertIn(piece, argv)
        i = argv.index("--max-budget-usd")
        self.assertEqual(argv[i + 1], "0.25")
        i = argv.index("--permission-prompt-tool")
        self.assertEqual(argv[i + 1], "stdio")

    def test_build_argv_never_dangerous(self):
        forbidden = ("--dangerously-skip-permissions", "--bare", "bypassPermissions")
        for name, scn in self.scns.items():
            for prov in scn["providers"]:
                argv = capture.build_argv(prov, scn, None, self.cfg, [], None)
                joined = " ".join(argv)
                for bad in forbidden:
                    self.assertNotIn(bad, joined, f"{name}/{prov}")

    def test_build_argv_tools_empty_pair(self):
        argv = capture.build_argv("claude", self.scns["text"], None, self.cfg, [], None)
        i = argv.index("--tools")
        self.assertEqual(argv[i + 1], "")

    def test_build_argv_model_override(self):
        argv = capture.build_argv("claude", self.scns["error_model"], None, self.cfg, [], None)
        self.assertEqual(argv.count("--model"), 1)
        self.assertEqual(argv[argv.index("--model") + 1], "nonexistent-model-xyz")

    def test_extra_arg_equals_form(self):
        buf = io.StringIO()
        with contextlib.redirect_stdout(buf):
            rc = capture.main(
                ["--provider", "claude", "--scenario", "text", "--dry-run", "--raw-dir", self.raw,
                 "--extra-arg=--include-partial-messages", "--extra-arg="]
            )
        self.assertEqual(rc, 0)
        argv = json.loads(buf.getvalue())["argv"]
        self.assertEqual(argv[-2:], ["--include-partial-messages", ""])

    def test_set_env_rejects_unknown_key(self):
        for bad in ("PATH=/x", "CLAUDE_CODE_ENABLE_tasks=1", "CLAUDE_CODE_ENABLE_TASKS"):
            rc = capture.main(
                ["--provider", "claude", "--scenario", "text", "--dry-run", "--raw-dir", self.raw, "--set-env", bad]
            )
            self.assertEqual(rc, capture.EXIT_GUARD, bad)

    def test_set_env_shown_in_dry_run(self):
        buf = io.StringIO()
        with contextlib.redirect_stdout(buf):
            rc = capture.main(
                ["--provider", "claude", "--scenario", "text", "--dry-run", "--raw-dir", self.raw,
                 "--set-env", "CLAUDE_CODE_ENABLE_TASKS=1"]
            )
        self.assertEqual(rc, 0)
        self.assertEqual(json.loads(buf.getvalue())["set_env"], {"CLAUDE_CODE_ENABLE_TASKS": "1"})

    def test_dry_run_first_lines_initialize(self):
        buf = io.StringIO()
        with contextlib.redirect_stdout(buf):
            rc = capture.main(
                ["--provider", "claude", "--scenario", "permission_allow", "--dry-run",
                 "--raw-dir", self.raw, "--claude-initialize"]
            )
        self.assertEqual(rc, 0)
        first = json.loads(buf.getvalue())["first_lines"]
        self.assertEqual(first[0]["request"]["subtype"], "initialize")

    def test_claude_permission_reply_shapes(self):
        sandbox = tempfile.mkdtemp()
        self.addCleanup(shutil.rmtree, sandbox, True)

        def req(tool, inp):
            return {"type": "control_request", "request_id": "r1",
                    "request": {"subtype": "can_use_tool", "tool_name": tool, "tool_use_id": "t1", "input": inp}}

        def allow(upd):
            return {"type": "control_response", "response": {"subtype": "success", "request_id": "r1",
                    "response": {"behavior": "allow", "updatedInput": upd}}}

        def deny(msg):
            return {"type": "control_response", "response": {"subtype": "success", "request_id": "r1",
                    "response": {"behavior": "deny", "message": msg}}}

        bash = req("Bash", {"command": "touch allowed.txt"})
        r = capture.claude_permission_reply
        self.assertEqual(r(bash, "allow", None, ["Bash"], "touch allowed.txt", sandbox),
                         allow({"command": "touch allowed.txt"}))
        self.assertEqual(r(bash, "deny", None, ["Bash"], None, sandbox), deny("Denied by capture harness"))
        self.assertEqual(r(bash, "none", None, ["Bash"], None, sandbox), deny("unexpected permission request"))
        self.assertEqual(r(bash, "allow", None, [], None, sandbox), deny("tool not allowed by capture harness"))
        self.assertEqual(r(req("Bash", {"command": "rm x"}), "allow", None, ["Bash"], "touch allowed.txt", sandbox),
                         deny("command not allowed"))
        self.assertEqual(r(req("Edit", {"file_path": "../x"}), "allow", None, ["Edit"], None, sandbox),
                         deny("path outside sandbox"))
        self.assertEqual(r(req("NotebookEdit", {"notebook_path": "/etc/x.ipynb"}), "allow", None, ["NotebookEdit"], None, sandbox),
                         deny("path outside sandbox"))
        self.assertEqual(r(req("Edit", {"old_string": "a"}), "allow", None, ["Edit"], None, sandbox),
                         deny("no path for file tool"))
        self.assertEqual(r(req("Edit", {"file_path": "a\x00b"}), "allow", None, ["Edit"], None, sandbox),
                         deny("path outside sandbox"))
        questions = [{"question": "Red or blue?", "options": [{"label": "Red"}, {"label": "Blue"}]}]
        self.assertEqual(
            r(req("AskUserQuestion", {"questions": questions}), "allow", "Red", ["AskUserQuestion"], None, sandbox),
            allow({"questions": questions, "answers": {"Red or blue?": "Red"}}),
        )

    def test_answer_permission_shapes_and_errors(self):
        sandbox = tempfile.mkdtemp()
        self.addCleanup(shutil.rmtree, sandbox, True)
        raw_dir = tempfile.mkdtemp()
        self.addCleanup(shutil.rmtree, raw_dir, True)
        tee_path = os.path.join(raw_dir, "answer.ndjson")
        tee = capture.Tee(tee_path, time.monotonic())

        proc = _StubProc()
        s = capture.AcpSession(proc, None, tee, self.scns["permission_allow"], "allow", time.monotonic() + 60, sandbox)

        def perm(params):
            return {"jsonrpc": "2.0", "id": 9, "method": "session/request_permission", "params": params}

        s._answer(perm({"options": None, "toolCall": {"toolCallId": "t9", "rawInput": "touch x"}}))
        s._answer(perm("garbage"))
        s._answer(perm({"options": [1], "toolCall": {"toolCallId": "t8", "kind": "execute", "rawInput": {"command": "touch allowed.txt"}}}))
        s._answer(perm({"options": [{"optionId": "a1", "kind": "allow_once"}],
                        "toolCall": {"toolCallId": "t1", "kind": "execute", "rawInput": {"command": "touch allowed.txt"}}}))
        s._answer({"jsonrpc": "2.0", "id": 4, "method": "fs/read_text_file", "params": {}})
        tee.close()
        replies = [json.loads(line) for line in proc.stdin.written]
        self.assertEqual(replies[0]["result"], {"outcome": {"outcome": "cancelled"}})
        self.assertEqual(replies[1]["result"], {"outcome": {"outcome": "cancelled"}})
        self.assertEqual(replies[2]["result"], {"outcome": {"outcome": "cancelled"}})
        self.assertEqual(replies[3]["result"], {"outcome": {"outcome": "selected", "optionId": "a1"}})
        self.assertEqual(replies[4]["error"]["code"], -32601)
        errors = [r["line"]["acp_answer_error"] for r in _read_records(tee_path)
                  if r["dir"] == "meta" and "acp_answer_error" in r["line"]]
        self.assertEqual(errors, ["AttributeError", "AttributeError"])

    def test_answer_checks_stored_state_separately(self):
        """E3: Stored state and request are checked separately. The request must not mask a stored path."""
        sandbox = tempfile.mkdtemp()
        self.addCleanup(shutil.rmtree, sandbox, True)
        raw_dir = tempfile.mkdtemp()
        self.addCleanup(shutil.rmtree, raw_dir, True)
        tee_path = os.path.join(raw_dir, "stored.ndjson")
        tee = capture.Tee(tee_path, time.monotonic())
        scn = copy.deepcopy(self.scns["permission_allow"])
        scn["acp_allow_kinds"] = ["read"]
        scn["allow_command"] = None
        proc = _StubProc()
        s = capture.AcpSession(proc, None, tee, scn, "allow", time.monotonic() + 60, sandbox)
        s._notify({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": "s-1", "update": {
            "sessionUpdate": "tool_call", "toolCallId": "t1", "kind": "read", "locations": [{"path": "/etc/passwd"}]}}})
        s._answer({"jsonrpc": "2.0", "id": 7, "method": "session/request_permission", "params": {
            "options": [{"optionId": "a1", "kind": "allow_once"}, {"optionId": "r1", "kind": "reject_once"}],
            "toolCall": {"toolCallId": "t1", "locations": [], "rawInput": {"path": "hello.txt"}}}})
        tee.close()
        replies = [json.loads(line) for line in proc.stdin.written]
        self.assertEqual(replies[0]["result"], {"outcome": {"outcome": "selected", "optionId": "r1"}})
        guard = [r["line"] for r in _read_records(tee_path) if r["dir"] == "meta" and "acp_guard_denied" in r["line"]]
        self.assertEqual(guard, [{"acp_guard_denied": "path outside sandbox", "toolCallId": "t1"}])

    def test_acp_choose_option_none_list(self):
        self.assertIsNone(capture.acp_choose_option(None, "allow"))

    def test_acp_permission_choice(self):
        c = capture.acp_choose_option
        self.assertEqual(c([{"optionId": "a", "kind": "allow_once"}], "allow"), "a")
        self.assertEqual(c([{"optionId": "b", "kind": "allow_always"}, {"optionId": "c", "kind": "reject_once"}], "allow"), "b")
        self.assertEqual(c([{"optionId": "x", "kind": "reject_once"}], "deny"), "x")
        self.assertIsNone(c([], "allow"))

    def test_markers_claude(self):
        found = capture.markers_claude({"type": "result", "subtype": "success"})
        self.assertIn("result", found)
        self.assertIn("result/success", found)
        msg = {"type": "assistant", "message": {"content": [{"type": "tool_use", "name": "Bash"}]}}
        self.assertIn("assistant:tool_use", capture.markers_claude(msg))

    def test_markers_acp_response(self):
        self.assertEqual(capture.markers_acp({"id": 1, "result": {}}, {1: "initialize"}), {"response:initialize"})

    def test_markers_acp_error(self):
        self.assertEqual(capture.markers_acp({"id": 1, "error": {}}, {1: "session/prompt"}), {"error:session/prompt"})

    def test_markers_acp_string_id_and_unhashable_id(self):
        self.assertEqual(capture.markers_acp({"id": "1", "result": {}}, {1: "initialize", "1": "initialize"}), {"response:initialize"})
        self.assertEqual(capture.markers_acp({"id": [1], "result": {}}, {1: "initialize"}), set())

    def test_markers_acp_method_wins(self):
        self.assertEqual(capture.markers_acp({"id": 1, "method": "session/update"}, {1: "initialize"}), {"session/update"})

    def test_acp_cancel_only_during_prompt(self):
        raw_dir = tempfile.mkdtemp()
        self.addCleanup(shutil.rmtree, raw_dir, True)
        tee = capture.Tee(os.path.join(raw_dir, "cancel.ndjson"), time.monotonic())
        proc = _StubProc()
        s = capture.AcpSession(proc, None, tee, self.scns["cancel"], "none", time.monotonic() + 60, raw_dir)

        def note(kind):
            return {"jsonrpc": "2.0", "method": "session/update",
                    "params": {"sessionId": "s-1", "update": {"sessionUpdate": kind}}}

        s.session_id = "s-1"
        s._notify(note("agent_message_chunk"))  # no prompt running
        s.prompt_pending = True
        s._notify(note("tool_call"))  # wrong update type
        self.assertEqual(proc.stdin.written, [])
        s._notify(note("agent_message_chunk"))
        tee.close()
        sent = [json.loads(line) for line in proc.stdin.written]
        self.assertEqual([m["method"] for m in sent], ["session/cancel"])
        self.assertEqual(sent[0]["params"], {"sessionId": "s-1"})

    def test_acp_is_auth_error(self):
        self.assertTrue(capture.acp_is_auth_error({"message": "Authentication required"}))
        self.assertTrue(capture.acp_is_auth_error({"message": "auth_required"}))
        self.assertFalse(capture.acp_is_auth_error({"message": "model failed"}))
        self.assertFalse(capture.acp_is_auth_error({"message": "author of the file"}))

    def test_acp_permission_allowed(self):
        sandbox = tempfile.mkdtemp()
        self.addCleanup(shutil.rmtree, sandbox, True)
        allowed = capture.acp_permission_allowed
        ex = ["execute"]
        cases = [
            ("execute exact, Cwd outside", {"kind": "execute", "rawInput": {"command": "touch allowed.txt", "Cwd": "/Users/x"}}, ex, (False, "path outside sandbox")),
            ("move, destination outside", {"kind": "move", "rawInput": {"destination": "/tmp/x"}}, ["move"], (False, "path outside sandbox")),
            ("without kind", {"rawInput": {"command": "touch allowed.txt"}}, ex, (False, "kind not allowed")),
            ("kind other with CommandLine", {"kind": "other", "rawInput": {"CommandLine": "touch allowed.txt"}}, ex, (False, "kind not allowed")),
            ("rawInput as string", {"kind": "execute", "rawInput": "x"}, ex, (False, "rawInput not an object")),
            ("execute exact allowed", {"kind": "execute", "rawInput": {"command": "/bin/ls"}}, ex, (True, "")),
            ("read inside", {"kind": "read", "locations": [{"path": sandbox}]}, ["read"], (True, "")),
        ]
        for name, tool_call, kinds, expected in cases:
            with self.subTest(name):
                allow_command = "/bin/ls" if name == "execute exact allowed" else "touch allowed.txt"
                self.assertEqual(allowed(tool_call, allow_command, kinds, sandbox), expected)
        edit = {"kind": "edit", "locations": [{"path": "hello.txt"}]}
        self.assertEqual(allowed(edit, "x", ["edit"], sandbox), (True, ""))
        outside = {"kind": "edit", "locations": [{"path": "../x"}]}
        self.assertEqual(allowed(outside, None, ["edit"], sandbox), (False, "path outside sandbox"))
        self.assertEqual(allowed({"kind": "edit"}, None, ["edit"], sandbox), (False, "no path for file operation"))
        self.assertEqual(allowed({"kind": "fetch"}, None, ["execute"], sandbox), (False, "kind not allowed"))
        self.assertEqual(allowed({"kind": "think"}, None, ["think"], sandbox), (True, ""))
        hardening = [
            ("second command forbidden", {"kind": "execute", "rawInput": {"command": "ls", "CommandLine": "rm -rf ~"}}, "ls", ex, (False, "command not allowed")),
            ("execute without command", {"kind": "execute", "rawInput": {}}, "ls", ex, (False, "no command")),
            ("read files list outside", {"kind": "read", "rawInput": {"files": ["/etc/passwd"]}}, None, ["read"], (False, "path outside sandbox")),
            ("read args.file outside", {"kind": "read", "rawInput": {"args": {"file": "/etc/passwd"}}}, None, ["read"], (False, "path outside sandbox")),
            ("edit nested path", {"kind": "edit", "rawInput": {"path": "a.txt", "edits": [{"path": "/etc/x"}]}}, None, ["edit"], (False, "path outside sandbox")),
            ("execute cwd outside", {"kind": "execute", "rawInput": {"command": "ls", "options": {"cwd": "/"}}}, "ls", ex, (False, "path outside sandbox")),
            ("edit TargetFile file-URI", {"kind": "edit", "rawInput": {"TargetFile": "file:///etc/passwd"}}, None, ["edit"], (False, "path outside sandbox")),
            ("read without path", {"kind": "read", "rawInput": {}}, None, ["read"], (False, "no path for file operation")),
            ("read locations as string", {"kind": "read", "locations": "x"}, None, ["read"], (False, "malformed locations")),
            ("read locations without dict", {"kind": "read", "locations": ["/etc"]}, None, ["read"], (False, "malformed locations")),
            ("search without path", {"kind": "search", "rawInput": {}}, None, ["search"], (True, "")),
            ("read path inside", {"kind": "read", "rawInput": {"path": "hello.txt"}}, None, ["read"], (True, "")),
            ("edit free text is not a path", {"kind": "edit", "rawInput": {"TargetFile": "hello.txt", "CodeContent": "x\n", "Description": "Editing..."}}, None, ["edit"], (True, "")),
            ("search query is not a path", {"kind": "search", "rawInput": {"SearchPath": ".", "Query": "\\d+ 50%"}}, None, ["search"], (True, "")),
        ]
        for name, tool_call, allow_command, kinds, expected in hardening:
            with self.subTest(name):
                self.assertEqual(allowed(tool_call, allow_command, kinds, sandbox), expected)

    def test_acp_path_dotdot_under_any_key(self):
        """E1: '..' as a path segment counts under unknown keys too, free text with '...' stays allowed."""
        sandbox = tempfile.mkdtemp()
        self.addCleanup(shutil.rmtree, sandbox, True)
        allowed = capture.acp_permission_allowed
        cases = [
            ("read, .. path under target", {"kind": "read", "rawInput": {"AbsolutePath": "hello.txt", "target": "sub/../../../../etc/passwd"}}, None, ["read"], (False, "path outside sandbox")),
            ("search, TargetDirectories with ..", {"kind": "search", "rawInput": {"TargetDirectories": ["sub/../../.."], "Query": "x"}}, None, ["search"], (False, "path outside sandbox")),
            ("search, Includes with ..", {"kind": "search", "rawInput": {"SearchPath": ".", "Includes": ["sub/../../../*"]}}, None, ["search"], (False, "path outside sandbox")),
            ("edit, free text with ... stays allowed", {"kind": "edit", "rawInput": {"TargetFile": "hello.txt", "Description": "Editing... done"}}, None, ["edit"], (True, "")),
        ]
        for name, tool_call, allow_command, kinds, expected in cases:
            with self.subTest(name):
                self.assertEqual(allowed(tool_call, allow_command, kinds, sandbox), expected)

    def test_acp_execute_command_and_keys(self):
        """E2: Check commands at every level, for execute only known keys at the top level."""
        sandbox = tempfile.mkdtemp()
        self.addCleanup(shutil.rmtree, sandbox, True)
        allowed = capture.acp_permission_allowed
        ex = ["execute"]
        cases = [
            ("commandLine next to command", {"kind": "execute", "rawInput": {"command": "ls", "commandLine": "rm -rf /"}}, "ls", ex, (False, "command not allowed")),
            ("command nested", {"kind": "execute", "rawInput": {"command": "ls", "opts": {"command": "rm x"}}}, "ls", ex, (False, "command not allowed")),
            ("unknown key for execute", {"kind": "execute", "rawInput": {"command": "ls", "script": "x"}}, "ls", ex, (False, "unexpected key for execute")),
            ("allowed keys for execute", {"kind": "execute", "rawInput": {"CommandLine": "ls", "Cwd": sandbox, "SafeToAutoRun": True}}, "ls", ex, (True, "")),
        ]
        for name, tool_call, allow_command, kinds, expected in cases:
            with self.subTest(name):
                self.assertEqual(allowed(tool_call, allow_command, kinds, sandbox), expected)

    def test_find_command_values_all_levels(self):
        found = capture.find_command_values({"command": "ls", "x": [{"CommandLine": "a"}], "y": {"Command": "b", "z": 1}})
        self.assertCountEqual(found, ["ls", "a", "b"])

    def test_iter_strings(self):
        obj = {"command": "rm -rf ~", "nested": {"command": "x/y"}, "list": [{"a": "b"}, "c"]}
        self.assertCountEqual(capture.iter_strings(obj), [("command", "x/y"), ("a", "b"), ("list", "c")])

    def test_command_allowed(self):
        ca = capture.command_allowed
        self.assertEqual(ca("touch allowed.txt", "touch allowed.txt"), (True, ""))
        self.assertEqual(ca("touch allowed.txt; rm -rf ~", "touch allowed.txt"), (False, "command not allowed"))
        self.assertEqual(ca("touch allowed.txt && x", "touch allowed.txt"), (False, "command not allowed"))
        self.assertEqual(ca(["ls"], "ls"), (True, ""))
        self.assertEqual(ca(None, "ls"), (False, "command not a string"))
        self.assertEqual(ca("ls", None), (False, "no command allowed"))

    def test_path_in_sandbox(self):
        sandbox = tempfile.mkdtemp()
        self.addCleanup(shutil.rmtree, sandbox, True)
        p = capture.path_in_sandbox
        self.assertTrue(p("hello.txt", sandbox))
        self.assertTrue(p(".", sandbox))
        self.assertFalse(p("../x", sandbox))
        self.assertFalse(p("/etc/passwd", sandbox))
        self.assertFalse(p("~/x", sandbox))
        for bad in ("file:///etc/passwd", " /etc/passwd", "$HOME/x", "%2Fetc", "a\x00b"):
            with self.subTest(bad):
                self.assertFalse(p(bad, sandbox))

    def test_file_tools_includes_read(self):
        self.assertIn("Read", capture.FILE_TOOLS)
        self.assertNotIn("WRITE_TOOLS", dir(capture))

    def test_effective_timeout_uses_config_default(self):
        cfg = {"default_timeout_s": 77}
        self.assertEqual(capture.effective_timeout(None, cfg), 77)
        self.assertEqual(capture.effective_timeout(5, cfg), 5)
        self.assertEqual(capture.effective_timeout(0, cfg), 0)

    def test_forbidden_extra_args_rejected(self):
        for bad in ("--extra-arg=--bare", "--extra-arg=--permission-mode=bypassPermissions",
                    "--extra-arg=--dangerously-skip-permissions", "--extra-arg=--add-dir"):
            with self.subTest(bad):
                rc = capture.main(["--provider", "claude", "--scenario", "text", "--dry-run",
                                   "--raw-dir", self.raw, bad])
                self.assertEqual(rc, capture.EXIT_GUARD)

    def test_forbidden_flag_names_and_substrings(self):
        for bad in ("--mode=x", "--setting-sources=user", "--permission-mode=acceptEdits", "--max-budget-usd=9",
                    "--plugin-dir=/x", "--strict-mcp-config", "--dangerously", "--allow-dangerously-skip-permissions"):
            with self.subTest(bad):
                rc = capture.main(["--provider", "claude", "--scenario", "text", "--dry-run",
                                   "--raw-dir", self.raw, f"--extra-arg={bad}"])
                self.assertEqual(rc, capture.EXIT_GUARD)

    def test_allowed_extra_args_pass_dry_run(self):
        for ok in ("--model", "--safe-mode"):
            with self.subTest(ok):
                with contextlib.redirect_stdout(io.StringIO()):
                    rc = capture.main(["--provider", "claude", "--scenario", "text", "--dry-run",
                                       "--raw-dir", self.raw, f"--extra-arg={ok}"])
                self.assertEqual(rc, capture.EXIT_OK)

    def test_allow_abbrev_disabled(self):
        with self.assertRaises(SystemExit) as cm:
            capture.main(["--provider", "claude", "--scenario", "text", "--dry-run", "--raw-dir", self.raw,
                          "--ta", "x"])
        self.assertEqual(cm.exception.code, 2)

    def test_resume_id_must_be_plain(self):
        os.makedirs(os.path.join(self.raw, "claude"))
        path = os.path.join(self.raw, "claude", "last_session_id.txt")
        argv = ["--provider", "claude", "--scenario", "resume_2", "--dry-run", "--raw-dir", self.raw]
        with open(path, "w", encoding="utf-8") as f:
            f.write("bad id; rm -rf x")
        with contextlib.redirect_stdout(io.StringIO()):
            self.assertEqual(capture.main(argv), capture.EXIT_GUARD)
            with open(path, "w", encoding="utf-8") as f:
                f.write("sess-1_ok")
            self.assertEqual(capture.main(argv), capture.EXIT_OK)

    def test_reused_sandbox_with_claude_dir_rejected(self):
        _track(f"selftest_resume_{TAG}")
        path = capture.prepare_sandbox(f"selftest_resume_{TAG}", {})
        os.makedirs(os.path.join(path, ".claude"))
        with self.assertRaises(SystemExit) as cm:
            capture.prepare_sandbox(f"selftest_resume_{TAG}", {}, reuse=True)
        self.assertEqual(cm.exception.code, capture.EXIT_GUARD)
        self.assertTrue(os.path.isdir(os.path.join(path, ".claude")))

    def test_symlink_sandbox_rejected_and_target_kept(self):
        target = tempfile.mkdtemp()
        self.addCleanup(shutil.rmtree, target, True)
        keep = os.path.join(target, "keep.txt")
        with open(keep, "w", encoding="utf-8") as f:
            f.write("x")
        link = _track(f"selftest_symlink_{TAG}")
        if os.path.lexists(link):
            os.unlink(link)
        os.symlink(target, link)
        for reuse in (False, True):
            with self.subTest(reuse=reuse):
                with self.assertRaises(SystemExit) as cm:
                    capture.prepare_sandbox(f"selftest_symlink_{TAG}", {}, reuse=reuse)
                self.assertEqual(cm.exception.code, capture.EXIT_GUARD)
        self.assertTrue(os.path.exists(keep))

    def test_record_file_extension_by_provider(self):
        self.assertEqual(capture.record_ext("agy-acp"), ".jsonl")
        self.assertEqual(capture.record_ext("agy-stream"), ".ndjson")
        self.assertEqual(capture.record_ext("claude"), ".ndjson")
        acp_info = {"found_markers": set(capture.load_scenarios()["text"]["expect"]["agy-acp"]),
                    "session_id": None, "cost_usd": None, "killed": False}
        _track(f"text__{TAG}")
        with mock.patch.object(capture, "build_argv", return_value=[sys.executable, "-I", capture.FAKE_CLI, "echo"]), \
                mock.patch.object(capture, "_version", return_value="x"), \
                mock.patch.object(capture, "_snap", return_value=("", {})), \
                mock.patch.object(capture, "run_agy_acp", return_value=(set(), acp_info)):
            rc = capture.main(["--provider", "agy-acp", "--scenario", "text", "--raw-dir", self.raw,
                               "--tag", TAG, "--timeout", "5"])
        self.assertEqual(rc, capture.EXIT_OK)
        self.assertTrue(os.path.exists(os.path.join(self.raw, "agy-acp", f"text__{TAG}.jsonl")))
        self.assertFalse(os.path.exists(os.path.join(self.raw, "agy-acp", f"text__{TAG}.ndjson")))

    def _run_resume1(self, flags, session_id):
        expect = capture.load_scenarios()["resume_1"]["expect"]["claude"]

        def fake_run(proc, q, tee, scn, sandbox, policy, opts, deadline):
            return flags, {"found_markers": set(expect), "session_id": session_id, "cost_usd": 0.0, "killed": False}

        _track(f"resume_1__{TAG}")
        with mock.patch.object(capture, "build_argv", return_value=[sys.executable, "-I", capture.FAKE_CLI, "echo"]), \
                mock.patch.object(capture, "_version", return_value="x"), \
                mock.patch.object(capture, "_snap", return_value=("", {})), \
                mock.patch.object(capture, "run_claude", side_effect=fake_run):
            return capture.main(["--provider", "claude", "--scenario", "resume_1", "--raw-dir", self.raw,
                                 "--tag", TAG, "--timeout", "5"])

    def test_session_id_file_only_on_success(self):
        path = os.path.join(self.raw, "claude", "last_session_id.txt")
        self.assertEqual(self._run_resume1(set(), "sess-1"), capture.EXIT_OK)
        with open(path, encoding="utf-8") as f:
            self.assertEqual(f.read(), "sess-1")
        self.assertEqual(self._run_resume1({capture.EXIT_TIMEOUT}, "sess-2"), capture.EXIT_TIMEOUT)
        self.assertFalse(os.path.exists(path))

    def test_run_all_rejects_tag_and_raw_dir(self):
        # Safety net: if the check fails, only a shim runs instead of the real claude CLI.
        bindir = tempfile.mkdtemp()
        self.addCleanup(shutil.rmtree, bindir, True)
        os.symlink(sys.executable, os.path.join(bindir, "python3"))
        shim = os.path.join(bindir, "claude")
        with open(shim, "w", encoding="utf-8") as f:
            f.write('#!/bin/sh\necho called >> "$0.called"\nexit 1\n')
        os.chmod(shim, 0o755)
        env = {"PATH": bindir + os.pathsep + "/usr/bin:/bin", "HOME": os.environ.get("HOME", "")}
        script = os.path.join(capture.HERE, "run_all.sh")
        for args in (["--tag", "x"], ["--tag=x"], ["--raw-dir", "/tmp/x"], ["--raw-dir=/tmp/x"]):
            with self.subTest(args=args):
                res = subprocess.run(["bash", script, "claude", *args], capture_output=True, text=True,
                                     timeout=30, env=env)
                self.assertEqual(res.returncode, 2)
                self.assertIn("--tag/--raw-dir not allowed with run_all.sh", res.stderr)
        self.assertFalse(os.path.exists(shim + ".called"))

    def test_agy_is_tool_step(self):
        nested = {"event": "step_update", "step_update": {"step_type": "tool"}}
        self.assertTrue(capture.agy_is_tool_step(nested))
        top_level = {"event": "step_update", "step_type": "tool"}
        self.assertFalse(capture.agy_is_tool_step(top_level))
        other_event = {"event": "result", "step_update": {"step_type": "tool"}}
        self.assertFalse(capture.agy_is_tool_step(other_event))

    def test_scenarios_json_complete(self):
        fields = ["providers", "prompts", "seed", "claude_args", "agy_args", "policy", "allow_tools",
                  "allow_command", "acp_allow_kinds", "answer_label", "kill_after_first_tool_s", "raw_input_lines",
                  "expect", "expect_early", "expect_error_result", "resume_of", "interrupt_after_first"]
        for name, scn in self.scns.items():
            for f in fields:
                self.assertIn(f, scn, f"{name} lacks {f}")
            for key, val in scn["expect"].items():
                self.assertIsInstance(val, list, f"{name}.expect.{key}")
        self.assertEqual(self.scns["resume_2"]["resume_of"], "resume_1")
        for name, val in {"tool_result": "ls", "permission_allow": "touch allowed.txt", "error_kill": "sleep 30"}.items():
            self.assertEqual(self.scns[name]["allow_command"], val)
        for name, kinds in {"tool_result": ["execute", "read", "search"], "file_edit": ["read", "edit"],
                            "permission_allow": ["execute"], "error_kill": ["execute"],
                            "todo": ["think"], "ask_user": ["think"]}.items():
            self.assertEqual(self.scns[name]["acp_allow_kinds"], kinds)
        for name, scn in self.scns.items():
            self.assertIsInstance(scn["expect_error_result"], bool, name)
        self.assertEqual({n for n, s in self.scns.items() if s["expect_error_result"]}, {"error_model", "error_bad_input"})
        for name, scn in self.scns.items():
            if name not in ("tool_result", "file_edit", "permission_allow", "error_kill", "todo", "ask_user"):
                self.assertEqual(scn["acp_allow_kinds"], [], name)
                self.assertIsNone(scn["allow_command"], name)

    def test_file_tool_scenarios_exist(self):
        # B7: the path field of Write and MultiEdit permission requests, recorded with Claude only (costs quota).
        for name in ("file_write", "file_multiedit"):
            self.assertIn(name, self.scns, name)
            scn = self.scns[name]
            self.assertEqual(scn["providers"], ["claude"], name)
            args = scn["claude_args"]
            self.assertIn("--permission-mode", args, name)
            self.assertEqual(args[args.index("--permission-mode") + 1], "manual", name)

    def test_resume_reuses_sandbox(self):
        _track(f"selftest_resume_{TAG}")
        path = capture.prepare_sandbox(f"selftest_resume_{TAG}", {})
        keep = os.path.join(path, "keep.txt")
        with open(keep, "w", encoding="utf-8") as f:
            f.write("x")
        capture.prepare_sandbox(f"selftest_resume_{TAG}", {}, reuse=True)
        self.assertTrue(os.path.exists(keep))

    def test_load_config_defaults(self):
        empty = tempfile.mkdtemp()
        self.addCleanup(shutil.rmtree, empty, True)
        with mock.patch.object(capture, "HERE", empty):
            self.assertEqual(capture.load_config(), capture.DEFAULT_CONFIG)
            with open(os.path.join(empty, "config.json"), "w", encoding="utf-8") as f:
                json.dump({"budget_cap_usd": 1.5}, f)
            cfg = capture.load_config()
        self.assertEqual(cfg["budget_cap_usd"], 1.5)
        self.assertEqual(cfg["max_attempts"], capture.DEFAULT_CONFIG["max_attempts"])

    def test_real_config_removes_only_isolation_flags(self):
        scn = self.scns["permission_allow"]
        iso = capture.build_argv("claude", scn, None, self.cfg, ["--foo", "bar"], None)
        real = capture.build_argv("claude", scn, None, self.cfg, ["--foo", "bar"], None, real_config=True)
        removed = ["--setting-sources", "project", "--strict-mcp-config", "--disable-slash-commands"]
        expected = list(iso)
        for piece in removed:
            expected.remove(piece)
        self.assertEqual(real, expected)


if __name__ == "__main__":
    unittest.main()
