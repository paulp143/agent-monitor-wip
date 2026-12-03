import io
import json
import os
import shutil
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
            "/private/tmp/claude-NNN/s/000000000000/scratchpad/s0-sandbox/permission_allow/a.txt "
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
            rc = redact.main(["--in", src, "--out", out])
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
            rc = redact.main(["--in", src, "--out", out, "--map-file", mapfile, "--deny-file", os.path.join(self.tmp, "none.txt")])
            self.assertEqual(rc, 0)
            with open(os.path.join(out, "a.ndjson"), encoding="utf-8") as f:
                results.append(json.loads(f.readline())["id"])
        self.assertEqual(results[0], results[1])
        self.assertEqual(results[0], "<UUID-1>")

    def test_deny_file_parsing(self):
        path = os.path.join(self.tmp, "deny.txt")
        with open(path, "w", encoding="utf-8") as f:
            f.write("# Kommentar\n\n  secretword  \nanother\n")
        self.assertEqual(redact.load_deny_file(path), ["secretword", "another"])
        self.assertEqual(redact.load_deny_file(os.path.join(self.tmp, "fehlt.txt")), [])


if __name__ == "__main__":
    unittest.main()
