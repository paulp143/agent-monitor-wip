"""Bereinigung der Roh-Mitschnitte (fail-closed).

Schreibt nur dann nach --out, wenn die Prüfung auf Restspuren keinen Treffer hat.
Bei einem Treffer bleibt --out unberührt und das Programm endet mit 1.
"""
import argparse
import getpass
import json
import os
import re
import shutil
import socket
import sys
import tempfile

SECRET_KEY_RE = re.compile(r"(?i)^(authorization|cookie|password|secret|client_secret|api[_-]?key|x-api-key|(access|refresh|id|auth|bearer)_?token)$")
UUID_RE = re.compile(r"[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}")
LEAK_PATTERNS: list[str] = [
    r"/Users/",
    r"(?:/private)?/var/folders/",
    r"/tmp/claude-\d+",
    r"[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}",
    r"sk-ant-",
    r"ya29\.",
    r"AIza[0-9A-Za-z_-]{20,}",
]
DENY_FILE_DEFAULT = os.path.expanduser("~/.config/agent-monitor-whip/redact-deny.txt")

_SANDBOX_RE = re.compile(r"(?:/private)?/tmp/claude-NNN/s/000000000000/scratchpad/s0-sandbox(?:/[^/\s\"']+)?")
_TMP_RE = re.compile(r"(?:/private)?/tmp/claude-\d+/[^\s\"']*")
_VAR_FOLDERS_RE = re.compile(r"(?:/private)?/var/folders/[^\s\"']*")
_USERS_RE = re.compile(r"/Users/[^/\s\"']+")
_EMAIL_RE = re.compile(r"[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}")
_TOKEN_RES = [re.compile(p) for p in (r"sk-ant-[\w-]+", r"ya29\.[\w.-]+", r"AIza[\w-]{20,}", r"Bearer\s+[\w.-]+")]


class Redactor:
    def __init__(self, home: str, extra_literals: "list[str]", uuid_map: "dict[str, str] | None" = None):
        self.home = home
        self.literals = sorted(extra_literals, key=len, reverse=True)
        self.uuid_map = uuid_map if uuid_map is not None else {}

    def _uuid(self, m: "re.Match") -> str:
        u = m.group(0).lower()
        if u not in self.uuid_map:
            self.uuid_map[u] = f"<UUID-{len(self.uuid_map) + 1}>"
        return self.uuid_map[u]

    def redact_str(self, s: str) -> str:
        s = _SANDBOX_RE.sub("<SANDBOX>", s)
        s = _TMP_RE.sub("<TMP>", s)
        s = _VAR_FOLDERS_RE.sub("<TMP>", s)
        if self.home:
            s = s.replace(self.home, "<HOME>")
        s = _USERS_RE.sub("<HOME>", s)
        s = _EMAIL_RE.sub("<EMAIL>", s)
        for rx in _TOKEN_RES:
            s = rx.sub("<TOKEN>", s)
        for lit in self.literals:
            s = re.sub(r"(?i)\b" + re.escape(lit) + r"\b", "<PRIVATE>", s)
        s = UUID_RE.sub(lambda m: self._uuid(m), s)
        return s

    def redact_obj(self, o):
        if isinstance(o, dict):
            out = {}
            for k, v in o.items():
                new_k = self.redact_str(k)
                if SECRET_KEY_RE.match(k):
                    out[new_k] = "<REDACTED>"
                else:
                    out[new_k] = self.redact_obj(v)
            return out
        if isinstance(o, list):
            return [self.redact_obj(x) for x in o]
        if isinstance(o, str):
            return self.redact_str(o)
        return o


def load_deny_file(path: "str | None") -> "list[str]":
    if not path or not os.path.exists(path):
        return []
    out = []
    with open(path, encoding="utf-8") as f:
        for line in f:
            s = line.strip()
            if not s or s.startswith("#"):
                continue
            out.append(s)
    return out


def default_literals(deny: "list[str]") -> "list[str]":
    user = getpass.getuser()
    host = socket.gethostname()
    candidates = [user, host, host.split(".")[0]] + list(deny)
    out: list[str] = []
    for c in candidates:
        if c and len(c) >= 3 and c not in out:
            out.append(c)
    return out


def find_leaks(text: str, literals: "list[str]") -> "list[str]":
    found: list[str] = []
    for pat in LEAK_PATTERNS:
        for m in re.finditer(pat, text):
            found.append(_describe(pat, text, m))
    for lit in literals:
        for m in re.finditer(r"(?i)\b" + re.escape(lit) + r"\b", text):
            found.append(_describe(lit, text, m))
    return found


def _describe(pattern: str, text: str, m: "re.Match") -> str:
    ctx = text[max(0, m.start() - 20): m.end() + 20].replace("\n", " ")[:40]
    return f"{pattern} | {ctx}"


def redact_file(src: str, dst: str, r: Redactor) -> None:
    with open(src, encoding="utf-8") as fin, open(dst, "w", encoding="utf-8") as fout:
        for line in fin:
            if not line.strip():
                continue
            try:
                obj = json.loads(line)
            except ValueError:
                fout.write(r.redact_str(line.rstrip("\r\n")) + "\n")
                continue
            fout.write(json.dumps(r.redact_obj(obj), ensure_ascii=False) + "\n")


def main(argv: "list[str] | None" = None) -> int:
    p = argparse.ArgumentParser(description="Bereinigt Roh-Mitschnitte fail-closed")
    p.add_argument("--in", dest="in_dir", required=True)
    p.add_argument("--out", required=True)
    p.add_argument("--map-file")
    p.add_argument("--deny-file", default=DENY_FILE_DEFAULT)
    args = p.parse_args(argv if argv is not None else sys.argv[1:])

    uuid_map: dict[str, str] = {}
    if args.map_file and os.path.exists(args.map_file):
        with open(args.map_file, encoding="utf-8") as f:
            uuid_map = json.load(f)
    deny = load_deny_file(args.deny_file)
    literals = default_literals(deny)
    r = Redactor(os.path.expanduser("~"), literals, uuid_map)

    names = sorted(n for n in os.listdir(args.in_dir) if n.endswith((".ndjson", ".jsonl")))
    tmp = tempfile.mkdtemp()
    for name in names:
        redact_file(os.path.join(args.in_dir, name), os.path.join(tmp, name), r)

    leaks = []
    for name in names:
        with open(os.path.join(tmp, name), encoding="utf-8") as f:
            text = f.read()
        for hit in find_leaks(text, literals):
            leaks.append((name, hit))
    if leaks:
        for name, hit in leaks:
            print(f"LEAK {name}: {hit}", file=sys.stderr)
        shutil.rmtree(tmp, ignore_errors=True)
        return 1

    os.makedirs(args.out, exist_ok=True)
    for name in names:
        shutil.move(os.path.join(tmp, name), os.path.join(args.out, name))
    shutil.rmtree(tmp, ignore_errors=True)
    if args.map_file:
        with open(args.map_file, "w", encoding="utf-8") as f:
            json.dump(uuid_map, f, ensure_ascii=False, indent=2)
    return 0


if __name__ == "__main__":
    sys.exit(main())
