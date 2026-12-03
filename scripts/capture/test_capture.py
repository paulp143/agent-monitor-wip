import contextlib
import io
import json
import os
import shutil
import stat
import sys
import tempfile
import time
import unittest
from unittest import mock

import capture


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
        with mock.patch.object(capture, "TERM_GRACE_S", 0.5):
            rc = self._run("--scenario", "hang", "--timeout", "3")
        elapsed = time.monotonic() - start
        self.assertEqual(rc, 3)
        recs = _read_records(os.path.join(self.raw, "selftest", "hang.ndjson"))
        self.assertIn(recs[-1]["line"]["terminate"]["how"], ("sigterm", "sigkill"))
        self.assertLess(elapsed, 8)

    def test_tee_file_is_owner_only(self):
        path = os.path.join(self.raw, "perm", "x.ndjson")
        tee = capture.Tee(path, time.monotonic())
        tee.write("meta", {"k": 1})
        tee.close()
        self.assertEqual(stat.S_IMODE(os.stat(path).st_mode), 0o600)

    def test_tee_write_after_close_is_noop(self):
        tee = capture.Tee(os.path.join(self.raw, "late.ndjson"), time.monotonic())
        tee.close()
        tee.write("out", "late line")  # darf nicht werfen (späte Reader-Threads)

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
                               "--timeout", "5", "--tag", "selftest_exc"])
        self.assertEqual(rc, capture.EXIT_HARNESS_ERROR)
        recs = _read_records(os.path.join(self.raw, "claude", "text__selftest_exc.ndjson"))
        self.assertEqual(recs[-1]["line"]["script_exit"], 7)
        self.assertTrue(any(r["dir"] == "meta" and "harness_exception" in r["line"] for r in recs))
        self.assertEqual(len(pids), 1)
        with self.assertRaises(ProcessLookupError):
            os.killpg(pids[0], 0)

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
        self.assertEqual(capture.pick_exit({7, 4}), 7)
        self.assertEqual(capture.pick_exit(set()), 0)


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
                 "--extra-arg=--setting-sources", "--extra-arg="]
            )
        self.assertEqual(rc, 0)
        argv = json.loads(buf.getvalue())["argv"]
        self.assertEqual(argv[-2:], ["--setting-sources", ""])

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
        s._notify(note("agent_message_chunk"))  # kein Prompt läuft
        s.prompt_pending = True
        s._notify(note("tool_call"))  # falscher Update-Typ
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
            ("execute exakt, Cwd außerhalb", {"kind": "execute", "rawInput": {"command": "touch allowed.txt", "Cwd": "/Users/x"}}, ex, (False, "path outside sandbox")),
            ("move, destination außerhalb", {"kind": "move", "rawInput": {"destination": "/tmp/x"}}, ["move"], (False, "path outside sandbox")),
            ("ohne kind", {"rawInput": {"command": "touch allowed.txt"}}, ex, (False, "kind not allowed")),
            ("kind other mit CommandLine", {"kind": "other", "rawInput": {"CommandLine": "touch allowed.txt"}}, ex, (False, "kind not allowed")),
            ("rawInput als String", {"kind": "execute", "rawInput": "x"}, ex, (False, "rawInput not an object")),
            ("execute exakt erlaubt", {"kind": "execute", "rawInput": {"command": "/bin/ls"}}, ex, (True, "")),
            ("read innerhalb", {"kind": "read", "locations": [{"path": sandbox}]}, ["read"], (True, "")),
        ]
        for name, tool_call, kinds, expected in cases:
            with self.subTest(name):
                allow_command = "/bin/ls" if name == "execute exakt erlaubt" else "touch allowed.txt"
                self.assertEqual(allowed(tool_call, allow_command, kinds, sandbox), expected)
        edit = {"kind": "edit", "locations": [{"path": "hello.txt"}]}
        self.assertEqual(allowed(edit, "x", ["edit"], sandbox), (True, ""))
        outside = {"kind": "edit", "locations": [{"path": "../x"}]}
        self.assertEqual(allowed(outside, None, ["edit"], sandbox), (False, "path outside sandbox"))
        self.assertEqual(allowed({"kind": "edit"}, None, ["edit"], sandbox), (False, "no path for file operation"))
        self.assertEqual(allowed({"kind": "fetch"}, None, ["execute"], sandbox), (False, "kind not allowed"))
        self.assertEqual(allowed({"kind": "think"}, None, ["think"], sandbox), (True, ""))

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

    def test_file_tools_includes_read(self):
        self.assertIn("Read", capture.FILE_TOOLS)
        self.assertNotIn("WRITE_TOOLS", dir(capture))

    def test_effective_timeout_uses_config_default(self):
        cfg = {"default_timeout_s": 77}
        self.assertEqual(capture.effective_timeout(None, cfg), 77)
        self.assertEqual(capture.effective_timeout(5, cfg), 5)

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
                  "expect", "expect_early", "resume_of", "interrupt_after_first"]
        for name, scn in self.scns.items():
            for f in fields:
                self.assertIn(f, scn, f"{name} fehlt {f}")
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
            if name not in ("tool_result", "file_edit", "permission_allow", "error_kill", "todo", "ask_user"):
                self.assertEqual(scn["acp_allow_kinds"], [], name)
                self.assertIsNone(scn["allow_command"], name)

    def test_resume_reuses_sandbox(self):
        path = capture.prepare_sandbox("selftest_resume", {})
        keep = os.path.join(path, "keep.txt")
        with open(keep, "w", encoding="utf-8") as f:
            f.write("x")
        capture.prepare_sandbox("selftest_resume", {}, reuse=True)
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
