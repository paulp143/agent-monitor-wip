import io
import json
import os
import shutil
import stat
import subprocess
import sys
import tempfile
import unittest
from unittest import mock

import redact
from redact import Redactor


class RedactTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.mkdtemp()

    def tearDown(self):
        shutil.rmtree(self.tmp, ignore_errors=True)

    def _write(self, d, name, text):
        os.makedirs(d, exist_ok=True)
        with open(os.path.join(d, name), "w", encoding="utf-8") as f:
            f.write(text)

    def test_paths_emails_tokens_replaced(self):
        r = Redactor("/Users/x", [])
        src = (
            redact.SANDBOX_ROOT + "/permission_allow/a.txt "
            "/Users/x/foo /var/folders/ab/T/x a@b.de sk-ant-abc"
        )
        out = r.redact_str(src)
        self.assertIn("<SANDBOX>", out)
        self.assertIn("<HOME>", out)
        self.assertIn("<TMP>", out)
        self.assertIn("<EMAIL>", out)
        self.assertIn("<TOKEN>", out)
        self.assertEqual(redact.find_leaks(out, []), [])

    def test_uuid_stable_mapping(self):
        m = {}
        r = Redactor("/Users/x", [], uuid_map=m)
        a = r.redact_str("id 11111111-2222-4333-8444-555555555555")
        b = r.redact_str("again 11111111-2222-4333-8444-555555555555 and 99999999-2222-4333-8444-555555555555")
        self.assertIn("<UUID-1>", a)
        self.assertIn("<UUID-1>", b)
        self.assertIn("<UUID-2>", b)
        self.assertEqual(len(m), 2)

    def test_secret_keys_redacted_but_token_counts_kept(self):
        r = Redactor("/Users/x", [])
        obj = {"authorization": "x", "input_tokens": 5, "max_tokens": 9}
        self.assertEqual(
            r.redact_obj(obj),
            {"authorization": "<REDACTED>", "input_tokens": 5, "max_tokens": 9},
        )

    def test_dict_keys_redacted(self):
        r = Redactor("/Users/x", [])
        self.assertEqual(r.redact_obj({"/Users/x/a": 1}), {"<HOME>/a": 1})

    def test_literals_redacted_case_insensitive(self):
        r = Redactor("/Users/x", ["exampleuser42"])
        self.assertEqual(r.redact_str("ExampleUser42 did"), "<PRIVATE> did")

    def test_fail_closed_on_leak(self):
        src = self.tmp + "/in"
        out = self.tmp + "/out"
        self._write(src, "a.ndjson", json.dumps({"p": "/Users/x"}) + "\n")
        with mock.patch.object(Redactor, "redact_str", lambda self, s: s), mock.patch("sys.stderr", new=io.StringIO()):
            rc = redact.main(["--in", src, "--out", out, "--no-deny-file"])
        self.assertEqual(rc, 1)
        self.assertTrue(not os.path.exists(out) or os.listdir(out) == [])

    def test_map_file_roundtrip(self):
        mapfile = os.path.join(self.tmp, "map.json")
        uuid = "11111111-2222-4333-8444-555555555555"
        results = []
        for run in ("run1", "run2"):
            src = os.path.join(self.tmp, run + "_in")
            out = os.path.join(self.tmp, run + "_out")
            self._write(src, "a.ndjson", json.dumps({"id": uuid}) + "\n")
            rc = redact.main(["--in", src, "--out", out, "--map-file", mapfile, "--no-deny-file"])
            self.assertEqual(rc, 0)
            with open(os.path.join(out, "a.ndjson"), encoding="utf-8") as f:
                results.append(json.loads(f.readline())["id"])
        self.assertEqual(results[0], results[1])
        self.assertEqual(results[0], "<UUID-1>")

    def test_map_and_output_files_owner_only(self):
        mapfile = os.path.join(self.tmp, "map.json")
        with open(mapfile, "w", encoding="utf-8") as f:
            f.write("{}")
        os.chmod(mapfile, 0o644)
        src = os.path.join(self.tmp, "in")
        out = os.path.join(self.tmp, "out")
        self._write(src, "a.ndjson", json.dumps({"id": "11111111-2222-4333-8444-555555555555"}) + "\n")
        self.assertEqual(redact.main(["--in", src, "--out", out, "--map-file", mapfile, "--no-deny-file"]), 0)
        self.assertEqual(stat.S_IMODE(os.stat(mapfile).st_mode), 0o600)
        self.assertEqual(stat.S_IMODE(os.stat(os.path.join(out, "a.ndjson")).st_mode), 0o600)

    def test_neutralize_keys(self):
        r = Redactor("/Users/x", [])
        out = r.redact_obj({"rate_limit_info": {"utilization": 0.42, "status": "allowed", "resetsAt": 1764800000}})
        self.assertEqual(out, {"rate_limit_info": {"utilization": 0, "status": "<NEUTRAL>", "resetsAt": 0}})

    def test_rate_limit_status_neutralized_only_below_key(self):
        r = Redactor("/Users/x", [])
        out = r.redact_obj({"rate_limit_info": {"status": "allowed", "isUsingOverage": True}, "status": "ok"})
        self.assertEqual(out, {"rate_limit_info": {"status": "<NEUTRAL>", "isUsingOverage": False}, "status": "ok"})
        deep = r.redact_obj({"a": [{"rate_limit_info": {"x": {"isUsingOverage": True}}}]})
        self.assertEqual(deep, {"a": [{"rate_limit_info": {"x": {"isUsingOverage": False}}}]})

    def test_neutralize_keeps_types(self):
        r = Redactor("/Users/x", [])
        out = r.redact_obj({"overageStatus": "rejected", "timestamp": "2026", "rateLimitType": None,
                            "fast_mode_disabled_reason": {"a": 1, "b": [True]}, "resets_at": 5.5})
        self.assertEqual(out, {"overageStatus": "<NEUTRAL>", "timestamp": "<NEUTRAL>", "rateLimitType": None,
                               "fast_mode_disabled_reason": {"a": 0, "b": [False]}, "resets_at": 0})

    def test_drop_keys(self):
        r = Redactor("/Users/x", [])
        out = r.redact_obj({"account": {"a": 1}, "plugins": [{"name": "a", "source": "b"}],
                            "signature": "xyz", "rate_limit_info": {"x": 1}, "empty": [], "skills": []})
        self.assertEqual(out["account"], {"a": "<DROPPED>"})
        self.assertEqual(out["plugins"], [{"name": "<DROPPED>", "source": "<DROPPED>"}])
        self.assertEqual(out["signature"], "<DROPPED>")
        self.assertEqual(out["rate_limit_info"], {"x": 1})
        self.assertEqual(out["skills"], [])

    def test_secret_keys_extended(self):
        r = Redactor("/Users/x", [])
        keys = ("token", "session_token", "private_key", "x-goog-api-key", "accessToken")
        out = r.redact_obj({k: "v" for k in keys})
        self.assertEqual(set(out.values()), {"<REDACTED>"})
        self.assertEqual(r.redact_obj({"input_tokens": 5}), {"input_tokens": 5})

    def test_literal_adjacent_chars(self):
        self.assertEqual(Redactor("/Users/x", ["abcdefg"]).redact_str("x_abcdefg1"), "x_<PRIVATE>1")
        self.assertEqual(Redactor("/Users/x", ["abc"]).redact_str("abcx"), "abcx")
        self.assertEqual(Redactor("/Users/x", ["abc"]).redact_str("x-abc-y"), "x-<PRIVATE>-y")

    def test_home_prefix_boundary(self):
        out = Redactor("/Users/ab", []).redact_str("/Users/abc/x")
        self.assertNotIn("<HOME>c", out)
        self.assertEqual(out, "<HOME>/x")

    def test_dashed_and_percent_paths(self):
        out = Redactor("/Users/x", []).redact_str(
            "-Users-exampleuser42-projects-x and -private-tmp-claude-999-s-abc and %2FUsers%2Fexampleuser42%2Fdoc")
        self.assertNotIn("exampleuser42", out)
        self.assertIn("<HOME-DASHED>", out)
        self.assertIn("<TMP>", out)
        self.assertNotIn("%2FUsers%2F", out)
        self.assertEqual(redact.find_leaks(out, []), [])

    def test_dashed_var_folders_path(self):
        out = Redactor("/Users/x", []).redact_str(
            "<HOME>/.claude/projects/-private-var-folders-ab-cd12-T-agent-monitor-whip-s0-sandbox-x/1.jsonl "
            "-var-folders-ab-cd12-T-y")
        self.assertNotIn("cd12", out)
        self.assertEqual(out.count("<TMP>"), 2)
        self.assertEqual(redact.find_leaks(out, []), [])

    def test_roots_match_capture(self):
        import capture
        self.assertEqual(redact.SANDBOX_ROOT, capture.SANDBOX_ROOT)
        self.assertEqual(redact.RAW_ROOT, capture.RAW_ROOT)
        for env in ({}, {"S0_SANDBOX_ROOT": "/opt/amw/sb/"}, {"S0_SANDBOX_ROOT": ""}):
            self.assertEqual(redact.configured_root("S0_SANDBOX_ROOT", "s0-sandbox", env),
                             capture.configured_root("S0_SANDBOX_ROOT", "s0-sandbox", env))

    def test_root_problem_matches_capture(self):
        import capture
        home = tempfile.mkdtemp()
        self.addCleanup(shutil.rmtree, home, True)
        repo = tempfile.mkdtemp()
        self.addCleanup(shutil.rmtree, repo, True)
        other = tempfile.mkdtemp()
        self.addCleanup(shutil.rmtree, other, True)
        sibling = repo + "-sibling"
        os.makedirs(sibling)
        self.addCleanup(shutil.rmtree, sibling, True)
        x = os.path.join(repo, "x")
        os.makedirs(x)
        paths = ["/", "/opt", home, os.path.dirname(home), repo,
                 os.path.join(repo, "x"), os.path.join(other, "sb"), sibling, x.upper()]
        fl = "/System/Volumes/Data" + os.path.realpath(repo)
        if os.path.exists(fl):
            paths.append(os.path.join(fl, "x"))
        for path in paths:
            with self.subTest(path=path):
                self.assertEqual(redact.root_problem(path, repo, home), capture.root_problem(path, repo, home))

    def test_path_variants_add_and_strip_private(self):
        self.assertIn("/private/var/folders/ab/T/amw/s0-sandbox", redact.path_variants("/var/folders/ab/T/amw/s0-sandbox"))
        self.assertIn("/var/folders/ab/T/amw/s0-sandbox", redact.path_variants("/private/var/folders/ab/T/amw/s0-sandbox"))
        self.assertIn("/tmp/amw-sb", redact.path_variants("/private/tmp/amw-sb"))
        self.assertEqual(redact.path_variants("/opt/amw-sb"), ["/opt/amw-sb"])

    def test_configured_sandbox_all_spellings_redacted(self):
        r = Redactor("/Users/x", [])
        for variant in redact.path_variants(redact.SANDBOX_ROOT):
            self.assertEqual(r.redact_str(variant + "/permission_allow/a.txt"), "<SANDBOX>/a.txt", variant)
            self.assertEqual(r.redact_str('"' + variant + '"'), '"<SANDBOX>"', variant)

    def test_sandbox_re_custom_root_ends_at_path_boundary(self):
        rx = redact.sandbox_re("/opt/amw-sb")
        self.assertEqual(rx.sub("<SANDBOX>", "/opt/amw-sb/name/f /opt/amw-sb /opt/amw-sbx"),
                         "<SANDBOX>/f <SANDBOX> /opt/amw-sbx")

    def test_env_override_changes_sandbox_and_leaks(self):
        code = ("import sys; sys.path.insert(0, sys.argv[1]); import redact; "
                "r = redact.Redactor('/Users/x', []); "
                "print(r.redact_str('/opt/amw-test-sb/n/a')); "
                "print(len(redact.find_leaks('/opt/amw-test-sb/n', [])))")
        env = dict(os.environ, S0_SANDBOX_ROOT="/opt/amw-test-sb")
        res = subprocess.run([sys.executable, "-I", "-c", code, os.path.dirname(os.path.abspath(redact.__file__))],
                             capture_output=True, text=True, env=env, timeout=30)
        self.assertEqual(res.returncode, 0, res.stderr)
        lines = res.stdout.splitlines()
        self.assertEqual(lines[0], "<SANDBOX>/a")
        self.assertGreaterEqual(int(lines[1]), 1)

    def test_new_token_patterns(self):
        r = Redactor("/Users/x", [])
        src = f"eyJhbGciOi.eyJzdWIiOi.SflKxwRJSM ghp_{'a' * 36} AKIA{'A' * 16} github_pat_11ABC_xyz"
        out = r.redact_str(src)
        for fragment in ("eyJ", "ghp_", "AKIA", "github_pat_"):
            self.assertNotIn(fragment, out)
        self.assertEqual(redact.find_leaks(out, []), [])

    def test_id_pseudonyms_stable(self):
        m = {}
        r = Redactor("/Users/x", [], uuid_map=m)
        self.assertEqual(r.redact_str("req_abcdefghijk1 msg_abcdefghijk2 toolu_abcdefghijk3"),
                         "<REQ-1> <MSG-1> <TOOLU-1>")
        self.assertEqual(r.redact_str("again req_abcdefghijk1 and req_zzzzzzzzzzz9"),
                         "again <REQ-1> and <REQ-2>")

    def test_key_collision_suffix(self):
        out = Redactor("/Users/x", []).redact_obj({"a@b.de": 1, "c@d.de": 2})
        self.assertEqual(out, {"<EMAIL>": 1, "<EMAIL>#2": 2})

    def test_deny_file_required(self):
        src = os.path.join(self.tmp, "in")
        out = os.path.join(self.tmp, "out")
        self._write(src, "a.ndjson", json.dumps({"p": "x"}) + "\n")
        missing = os.path.join(self.tmp, "none.txt")
        err = io.StringIO()
        with mock.patch("sys.stderr", new=err):
            rc = redact.main(["--in", src, "--out", out, "--deny-file", missing])
        self.assertEqual(rc, 1)
        self.assertIn("deny file missing or empty", err.getvalue())
        self.assertEqual(redact.main(["--in", src, "--out", out, "--deny-file", missing, "--no-deny-file"]), 0)

    def test_map_file_in_repo_rejected(self):
        src = os.path.join(self.tmp, "in")
        self._write(src, "a.ndjson", json.dumps({"p": "x"}) + "\n")
        mapfile = os.path.join(redact.REPO_ROOT, "scripts", "capture", "selftest_map_never_written.json")
        with mock.patch("sys.stderr", new=io.StringIO()):
            rc = redact.main(["--in", src, "--out", os.path.join(self.tmp, "out"), "--map-file", mapfile, "--no-deny-file"])
        self.assertEqual(rc, 2)
        self.assertFalse(os.path.exists(mapfile))

    def test_probe_file_rejected(self):
        src = os.path.join(self.tmp, "in")
        out = os.path.join(self.tmp, "out")
        self._write(src, "x__pc4.ndjson", json.dumps({"p": "x"}) + "\n")
        with mock.patch("sys.stderr", new=io.StringIO()) as err:
            rc = redact.main(["--in", src, "--out", out, "--no-deny-file"])
        self.assertEqual(rc, 1)
        self.assertIn("probe file not allowed as fixture: x__pc4.ndjson", err.getvalue())
        self.assertFalse(os.path.exists(out))

    def test_tmp_cleaned_on_exception(self):
        src = os.path.join(self.tmp, "in")
        out = os.path.join(self.tmp, "out")
        tmpdir = os.path.join(self.tmp, "fixed_tmp")
        os.makedirs(tmpdir)
        self._write(src, "a.ndjson", json.dumps({"p": "x"}) + "\n")
        with mock.patch("tempfile.mkdtemp", return_value=tmpdir), \
                mock.patch.object(redact, "redact_file", side_effect=RuntimeError("boom")):
            with self.assertRaises(RuntimeError):
                redact.main(["--in", src, "--out", out, "--no-deny-file"])
        self.assertFalse(os.path.exists(tmpdir))
        self.assertTrue(not os.path.exists(out) or os.listdir(out) == [])

    def test_deny_file_parsing(self):
        path = os.path.join(self.tmp, "deny.txt")
        with open(path, "w", encoding="utf-8") as f:
            f.write("# comment\n\n  secretword  \nanother\n")
        self.assertEqual(redact.load_deny_file(path), ["secretword", "another"])
        self.assertEqual(redact.load_deny_file(os.path.join(self.tmp, "missing.txt")), [])


if __name__ == "__main__":
    unittest.main()
