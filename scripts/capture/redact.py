"""Redaction of the raw recordings (fail-closed).

Writes to --out only if the check for leftover traces finds nothing.
On a hit, --out stays untouched and the program exits with 1.
The deny file is mandatory (exception: --no-deny-file).
"""
import argparse
import getpass
import json
import os
import pathlib
import re
import shutil
import socket
import subprocess
import sys
import tempfile

REPO_ROOT = str(pathlib.Path(__file__).resolve().parents[2])
SECRET_KEY_RE = re.compile(
    r"(?i)^(authorization|cookies?|password|secret|client_secret|credentials?|private_key|session_?key"
    r"|api[_-]?key|x-api-key|x-goog-api-key|token|(access|refresh|id|auth|bearer|session|oauth)_?token)$"
)
# Values under these keys are replaced by "<DROPPED>", keeping the structure (CLI metadata).
DROP_KEYS = {"account", "memory_paths", "messaging_socket_path", "pid", "plugins", "skills", "slash_commands",
             "agents", "credential_expires_at", "signature", "apiKeySource", "orgId", "organization",
             "organization_id"}
# Values under these keys are neutralized, keeping the type (rate-limit and timestamp values, no secrets).
NEUTRALIZE_KEYS = {"utilization", "resetsAt", "resets_at", "overageStatus", "overageResetsAt", "overageDisabledReason",
                   "rateLimitType", "fast_mode_disabled_reason", "timestamp"}
# Below rate_limit_info (any depth) these keys are neutralized, keeping the type.
RATE_LIMIT_KEY = "rate_limit_info"
RATE_LIMIT_NEUTRALIZE_KEYS = {"status", "isUsingOverage"}
UUID_RE = re.compile(r"[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}")
_ID_RE = re.compile(r"\b(req|msg|toolu)_[A-Za-z0-9]{10,}\b")
_ID_PREFIX = {"req": "REQ", "msg": "MSG", "toolu": "TOOLU"}
_TOKEN_PATTERNS = (
    r"sk-ant-[\w-]+",
    r"ya29\.[\w.-]+",
    r"AIza[\w-]{20,}",
    r"Bearer\s+[\w.-]+",
    r"eyJ[\w-]+\.[\w-]+\.[\w-]+",
    r"gh[pousr]_[A-Za-z0-9]{20,}",
    r"github_pat_[A-Za-z0-9_]+",
    r"AKIA[0-9A-Z]{16}",
    r"xox[bp]-[\w-]+",
    r"1//0[\w-]+",
)
_TOKEN_RES = [re.compile(p) for p in _TOKEN_PATTERNS]
# macOS: /tmp, /var and /etc are symlinks to /private/...; recordings contain both spellings.
_PRIVATE_LINKED = ("/tmp/", "/var/", "/etc/")


def configured_root(env_name: str, leaf: str, environ: "dict[str, str] | None" = None) -> str:
    """Root path from the environment variable env_name, else <tempfile.gettempdir()>/agent-monitor-whip/<leaf>.

    An empty value counts as unset. The result is absolute and has no trailing slash.
    Symlinks are kept; guard_cwd compares physical paths (realpath).
    Same logic as capture.configured_root (scripts run with -I, so a shared module would not be importable).
    """
    env = os.environ if environ is None else environ
    value = env.get(env_name, "")
    if not value:
        value = os.path.join(tempfile.gettempdir(), "agent-monitor-whip", leaf)
    return os.path.abspath(os.path.expanduser(value))


def _file_id(path: str) -> "tuple[int, int] | None":
    """(st_dev, st_ino) of path, or None if it does not exist."""
    try:
        st = os.stat(path)
    except OSError:
        return None
    return (st.st_dev, st.st_ino)


def _ancestor_ids(path: str) -> "set[tuple[int, int]]":
    """File ids of path (if it exists) and of every existing ancestor up to /."""
    ids: "set[tuple[int, int]]" = set()
    current = os.path.realpath(path)
    while True:
        fid = _file_id(current)
        if fid is not None:
            ids.add(fid)
        parent = os.path.dirname(current)
        if parent == current:
            return ids
        current = parent


def _is_same_or_ancestor(a: str, b: str) -> bool:
    """True if a is b or an ancestor of b.

    Compares inode identity, so case variants and firmlinks (e.g. /System/Volumes/Data/...)
    cannot bypass the check (data-volume roots are mapped by _strip_data_volume). Falls back to a realpath string comparison when a does not exist.
    """
    fid = _file_id(a)
    if fid is not None:
        return fid in _ancestor_ids(b)
    ra, rb = os.path.realpath(a), os.path.realpath(b)
    return rb == ra or rb.startswith(ra.rstrip(os.sep) + os.sep)


_DATA_VOLUME = "/system/volumes/data"


def _strip_data_volume(real: str) -> str:
    """real without a leading /System/Volumes/Data firmlink prefix (matched case-insensitively)."""
    low = real.lower()
    if low == _DATA_VOLUME:
        return os.sep
    if low.startswith(_DATA_VOLUME + os.sep):
        return real[len(_DATA_VOLUME):]
    return real


def root_problem(path: str, repo_root: str, home: str) -> "str | None":
    """Reason why path is unsafe as a sandbox or raw root, else None.

    Rejects: "/" itself, paths with fewer than 3 components (e.g. /opt),
    HOME itself or any ancestor of HOME, the repo itself, any ancestor of the repo,
    and anything inside the repo. All comparisons use inode identity (falls back to realpath strings for paths that do not exist yet).
    """
    real = os.path.realpath(path)
    logical = _strip_data_volume(real)
    parts = pathlib.PurePath(logical).parts
    if logical == os.sep or len(parts) < 3:
        return "root too broad"
    if _is_same_or_ancestor(real, home):
        return "root is HOME or an ancestor of HOME"
    if _is_same_or_ancestor(real, repo_root):
        return "root is the repo or an ancestor of the repo"
    if _is_same_or_ancestor(repo_root, real):
        return "root lies inside the repo"
    return None


def path_variants(root: str) -> "list[str]":
    """Spellings of a root path: as configured and physical (realpath), each with and without /private.

    Longest first, so the regex alternation takes the longest match.
    """
    variants: list[str] = []
    for p in (root, os.path.realpath(root)):
        candidates = [p]
        if p.startswith("/private/"):
            candidates.append(p[len("/private"):])
        elif p.startswith(_PRIVATE_LINKED):
            candidates.append("/private" + p)
        for c in candidates:
            if c not in variants:
                variants.append(c)
    return sorted(variants, key=len, reverse=True)


def sandbox_re(root: str) -> "re.Pattern":
    """Sandbox root in all spellings, optionally followed by the first subdirectory (the sandbox name).

    The root must end at a path boundary: /x/s0-sandboxfoo does not match.
    """
    alternation = "|".join(re.escape(v) for v in path_variants(root))
    return re.compile(r"(?:" + alternation + r")(?![^/\s\"'])(?:/[^/\s\"']+)?")


SANDBOX_ROOT = configured_root("S0_SANDBOX_ROOT", "s0-sandbox")
RAW_ROOT = configured_root("S0_RAW_ROOT", "s0-raw")
LEAK_PATTERNS: list[str] = [
    r"/Users/",
    r"-Users-",
    r"(?i)%2FUsers%2F",
    r"(?:/private)?/var/folders/",
    r"/tmp/claude-\d+",
    r"-(?:private-)?var-folders-",
    *(re.escape(v) for v in path_variants(SANDBOX_ROOT) + path_variants(RAW_ROOT)),
    r"[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}",
    r"sk-ant-",
    r"ya29\.",
    r"AIza[0-9A-Za-z_-]{20,}",
    *_TOKEN_PATTERNS,
    r"\b(req|msg)_[A-Za-z0-9]{10,}",
]
DENY_FILE_DEFAULT = os.path.expanduser("~/.config/agent-monitor-whip/redact-deny.txt")

_SANDBOX_RE = sandbox_re(SANDBOX_ROOT)
_TMP_RE = re.compile(r"(?:/private)?/tmp/claude-\d+/[^\s\"']*")
_VAR_FOLDERS_RE = re.compile(r"(?:/private)?/var/folders/[^\s\"']*")
_DASH_TMP_RE = re.compile(r"-private-tmp-claude-\d+[A-Za-z0-9._-]*")
_DASH_VAR_FOLDERS_RE = re.compile(r"-(?:private-)?var-folders-[A-Za-z0-9._-]*")
_DASH_USERS_RE = re.compile(r"-Users-[A-Za-z0-9._-]+")
_PCT_USERS_RE = re.compile(r"(?i)%2FUsers%2F[^%\s\"']+")
_USERS_RE = re.compile(r"/Users/[^/\s\"']+")
_EMAIL_RE = re.compile(r"[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}")


def _literal_re(lit: str) -> "re.Pattern":
    """From 5 characters on as a substring, shorter literals only as a whole word (no letters/digits at the edges)."""
    if len(lit) >= 5:
        return re.compile("(?i)" + re.escape(lit))
    return re.compile(r"(?i)(?<![A-Za-z0-9])" + re.escape(lit) + r"(?![A-Za-z0-9])")


class Redactor:
    def __init__(self, home: str, extra_literals: "list[str]", uuid_map: "dict[str, str] | None" = None):
        self.home = home
        self.literals = sorted(extra_literals, key=len, reverse=True)
        self._literal_res = [_literal_re(lit) for lit in self.literals]
        self.uuid_map = uuid_map if uuid_map is not None else {}

    def _pseudo(self, key: str, prefix: str) -> str:
        """Stable placeholder per key. The counter runs per prefix."""
        if key not in self.uuid_map:
            n = sum(1 for v in self.uuid_map.values() if v.startswith(f"<{prefix}-")) + 1
            self.uuid_map[key] = f"<{prefix}-{n}>"
        return self.uuid_map[key]

    def redact_str(self, s: str) -> str:
        s = _SANDBOX_RE.sub("<SANDBOX>", s)
        s = _TMP_RE.sub("<TMP>", s)
        s = _VAR_FOLDERS_RE.sub("<TMP>", s)
        s = _DASH_TMP_RE.sub("<TMP>", s)
        s = _DASH_VAR_FOLDERS_RE.sub("<TMP>", s)
        s = _DASH_USERS_RE.sub("<HOME-DASHED>", s)
        s = _PCT_USERS_RE.sub("<HOME>", s)
        if self.home:
            s = re.sub(re.escape(self.home) + r"(?![A-Za-z0-9_.-])", "<HOME>", s)
        s = _USERS_RE.sub("<HOME>", s)
        s = _EMAIL_RE.sub("<EMAIL>", s)
        for rx in _TOKEN_RES:
            s = rx.sub("<TOKEN>", s)
        for rx in self._literal_res:
            s = rx.sub("<PRIVATE>", s)
        s = UUID_RE.sub(lambda m: self._pseudo(m.group(0).lower(), "UUID"), s)
        s = _ID_RE.sub(lambda m: self._pseudo(m.group(0), _ID_PREFIX[m.group(1)]), s)
        return s

    @staticmethod
    def _unique_key(out: dict, key: str) -> str:
        if key not in out:
            return key
        i = 2
        while f"{key}#{i}" in out:
            i += 1
        return f"{key}#{i}"

    def _drop_shape(self, o):
        """Structure is kept: dict keeps its keys, list keeps one sample element, scalars are replaced."""
        if isinstance(o, dict):
            out: dict = {}
            for k, v in o.items():
                out[self._unique_key(out, self.redact_str(k))] = self._drop_shape(v)
            return out
        if isinstance(o, list):
            return [self._drop_shape(o[0])] if o else []
        return "<DROPPED>"

    def _neutral_shape(self, o):
        """Structure is kept, values are replaced by type: str -> "<NEUTRAL>", number -> 0, bool -> False, None stays."""
        if isinstance(o, dict):
            out: dict = {}
            for k, v in o.items():
                out[self._unique_key(out, self.redact_str(k))] = self._neutral_shape(v)
            return out
        if isinstance(o, list):
            return [self._neutral_shape(x) for x in o]
        if o is None:
            return None
        if isinstance(o, bool):
            return False
        if isinstance(o, (int, float)):
            return 0
        return "<NEUTRAL>"

    def redact_obj(self, o, in_rate: bool = False):
        """in_rate: we are below a rate_limit_info key (any depth)."""
        if isinstance(o, dict):
            out = {}
            for k, v in o.items():
                new_k = self._unique_key(out, self.redact_str(k))
                if k in DROP_KEYS:
                    out[new_k] = self._drop_shape(v)
                elif k in NEUTRALIZE_KEYS or (in_rate and k in RATE_LIMIT_NEUTRALIZE_KEYS):
                    out[new_k] = self._neutral_shape(v)
                elif SECRET_KEY_RE.match(k):
                    out[new_k] = "<REDACTED>"
                else:
                    out[new_k] = self.redact_obj(v, in_rate or k == RATE_LIMIT_KEY)
            return out
        if isinstance(o, list):
            return [self.redact_obj(x, in_rate) for x in o]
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


def _command_output(argv: "list[str]") -> str:
    try:
        return subprocess.run(argv, capture_output=True, text=True, timeout=5).stdout.strip()
    except (OSError, subprocess.SubprocessError):
        return ""


def default_literals(deny: "list[str]") -> "list[str]":
    user = getpass.getuser()
    host = socket.gethostname()
    candidates = [
        user,
        host,
        host.split(".")[0],
        _command_output(["git", "config", "user.name"]),
        _command_output(["git", "config", "user.email"]),
        _command_output(["scutil", "--get", "ComputerName"]),
    ] + list(deny)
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
        for m in _literal_re(lit).finditer(text):
            found.append(_describe(lit, text, m))
    return found


def _describe(pattern: str, text: str, m: "re.Match") -> str:
    ctx = text[max(0, m.start() - 20): m.end() + 20].replace("\n", " ")[:40]
    return f"{pattern} | {ctx}"


def _open_private(path: str):
    """Writes readable by the owner only (0600), also for an existing file with a different mode."""
    fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    os.fchmod(fd, 0o600)
    return os.fdopen(fd, "w", encoding="utf-8")


def redact_file(src: str, dst: str, r: Redactor) -> None:
    with open(src, encoding="utf-8") as fin, _open_private(dst) as fout:
        for line in fin:
            if not line.strip():
                continue
            try:
                obj = json.loads(line)
            except ValueError:
                fout.write(r.redact_str(line.rstrip("\r\n")) + "\n")
                continue
            fout.write(json.dumps(r.redact_obj(obj), ensure_ascii=False) + "\n")


def _inside_repo(path: str) -> bool:
    real = os.path.realpath(path)
    repo = os.path.realpath(REPO_ROOT)
    return real == repo or real.startswith(repo + os.sep)


def main(argv: "list[str] | None" = None) -> int:
    p = argparse.ArgumentParser(description="Bereinigt Roh-Mitschnitte fail-closed")
    p.add_argument("--in", dest="in_dir", required=True)
    p.add_argument("--out", required=True)
    p.add_argument("--map-file")
    p.add_argument("--deny-file", default=DENY_FILE_DEFAULT)
    p.add_argument("--no-deny-file", action="store_true")
    args = p.parse_args(argv if argv is not None else sys.argv[1:])

    if args.map_file and _inside_repo(args.map_file):
        print("map file must not lie inside the repo", file=sys.stderr)
        return 2
    names = sorted(n for n in os.listdir(args.in_dir) if n.endswith((".ndjson", ".jsonl")))
    for name in names:
        if "__" in name:
            print(f"probe file not allowed as fixture: {name}", file=sys.stderr)
            return 1
    deny = [] if args.no_deny_file else load_deny_file(args.deny_file)
    if not args.no_deny_file and not deny:
        print("deny file missing or empty", file=sys.stderr)
        return 1

    uuid_map: dict[str, str] = {}
    if args.map_file and os.path.exists(args.map_file):
        with open(args.map_file, encoding="utf-8") as f:
            uuid_map = json.load(f)
    literals = default_literals(deny)
    r = Redactor(os.path.expanduser("~"), literals, uuid_map)

    tmp = tempfile.mkdtemp()
    try:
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
            return 1

        os.makedirs(args.out, exist_ok=True)
        for name in names:
            dst = os.path.join(args.out, name)
            shutil.move(os.path.join(tmp, name), dst)
            os.chmod(dst, 0o600)
        if args.map_file:
            with _open_private(args.map_file) as f:
                json.dump(uuid_map, f, ensure_ascii=False, indent=2)
        return 0
    finally:
        shutil.rmtree(tmp, ignore_errors=True)


if __name__ == "__main__":
    sys.exit(main())
