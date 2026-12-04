"""Capture harness for the S0 interface verification (Claude Code and agy).

Starts the CLIs only inside the sandbox, never in the repo, and writes raw recordings
to RAW_ROOT. Raw recordings are never committed (see redact.py).
Both roots can be set via S0_SANDBOX_ROOT and S0_RAW_ROOT (see configured_root).
"""
import argparse
import contextlib
import hashlib
import json
import os
import pathlib
import queue
import re
import shutil
import signal
import subprocess
import sys
import tempfile
import threading
import time


def configured_root(env_name: str, leaf: str, environ: "dict[str, str] | None" = None) -> str:
    """Root path from the environment variable env_name, else <tempfile.gettempdir()>/agent-monitor-whip/<leaf>.

    An empty value counts as unset. The result is absolute and has no trailing slash.
    Symlinks are kept; guard_cwd compares physical paths (realpath).
    Same logic as redact.configured_root; test_redact checks that both agree.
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


SANDBOX_ROOT = configured_root("S0_SANDBOX_ROOT", "s0-sandbox")
RAW_ROOT = configured_root("S0_RAW_ROOT", "s0-raw")
HERE = os.path.dirname(os.path.abspath(__file__))
REPO_ROOT = str(pathlib.Path(HERE).parents[1])
FAKE_CLI = os.path.join(HERE, "fake_cli.py")
EXIT_OK, EXIT_GUARD, EXIT_TIMEOUT, EXIT_MARKER_MISSING, EXIT_EARLY, EXIT_REPO_DIRTY, EXIT_HARNESS_ERROR, EXIT_AUTH = 0, 2, 3, 4, 5, 6, 7, 8
EXIT_PRECEDENCE = [EXIT_REPO_DIRTY, EXIT_HARNESS_ERROR, EXIT_AUTH, EXIT_GUARD, EXIT_TIMEOUT, EXIT_EARLY, EXIT_MARKER_MISSING, EXIT_OK]  # first match wins
IDLE_TIMEOUT_S = 45
TERM_GRACE_S = 5
NAME_RE = re.compile(r"^[a-z0-9_]+$")
SEED_RE = re.compile(r"^[A-Za-z0-9._-]+$")
SET_ENV_KEY_RE = re.compile(r"^CLAUDE_CODE_ENABLE_[A-Z_]+$")
RESUME_ID_RE = re.compile(r"[A-Za-z0-9][A-Za-z0-9_-]*")
# Flags that control isolation and permissions. They belong only in scenarios.json and the base argv, never in --extra-arg.
FORBIDDEN_FLAGS = ("--bare", "--add-dir", "--settings", "--mcp-config", "--allowedTools", "--allowed-tools",
                   "--permission-mode", "--permission-prompt-tool", "--setting-sources", "--plugin-dir", "--agents",
                   "--mode", "--strict-mcp-config", "--disable-slash-commands", "--max-budget-usd")
FORBIDDEN_SUBSTRINGS = ("--dangerously", "--allow-dangerously-skip-permissions", "bypassPermissions")
ENV_ALLOW = ("PATH", "HOME", "USER", "LOGNAME", "LANG", "LC_ALL", "TERM", "TMPDIR", "SHELL")
DEFAULT_CONFIG = {
    "budget_cap_usd": 4.0,
    "max_budget_usd_per_run": 0.25,
    "default_timeout_s": 120,
    "max_attempts": 2,
}
PROVIDERS = ("claude", "agy-stream", "agy-acp", "selftest")
SELFTEST_SCENARIOS = ("echo", "hang", "crash")


class Tee:
    """Writes every line as an NDJSON record {"t", "dir", "line"}. Thread-safe."""

    def __init__(self, path: str, t0: float):
        os.makedirs(os.path.dirname(path), exist_ok=True)
        fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
        os.fchmod(fd, 0o600)  # also for an existing file with a different mode
        self._f = os.fdopen(fd, "w", encoding="utf-8")
        self._t0 = t0
        self._lock = threading.Lock()
        self._closed = False

    def write(self, direction: str, line) -> None:
        rec = {"t": int((time.monotonic() - self._t0) * 1000), "dir": direction, "line": line}
        with self._lock:
            if self._closed:
                return
            self._f.write(json.dumps(rec, ensure_ascii=False) + "\n")
            self._f.flush()

    def close(self) -> None:
        with self._lock:
            self._closed = True
            self._f.close()


def parse_line(raw: str):
    stripped = raw.rstrip("\r\n")
    try:
        return json.loads(stripped)
    except ValueError:
        return stripped


def guard_cwd(path: str) -> None:
    p = os.path.realpath(path)
    sandbox = os.path.realpath(SANDBOX_ROOT)
    repo = os.path.realpath(REPO_ROOT)
    if not p.startswith(sandbox + os.sep):
        raise SystemExit(EXIT_GUARD)
    if p.startswith(repo + os.sep) or p == repo:
        raise SystemExit(EXIT_GUARD)


def prepare_sandbox(sandbox_name: str, seed: "dict[str, str]", reuse: bool = False) -> str:
    if not NAME_RE.fullmatch(sandbox_name):
        raise SystemExit(EXIT_GUARD)
    path = os.path.join(SANDBOX_ROOT, sandbox_name)
    if os.path.islink(path):
        raise SystemExit(EXIT_GUARD)
    guard_cwd(path)
    if reuse:
        if os.path.exists(os.path.join(path, ".claude")):
            raise SystemExit(EXIT_GUARD)
        os.makedirs(path, exist_ok=True)
        return path
    shutil.rmtree(path, ignore_errors=True)
    os.makedirs(path)
    for name, content in seed.items():
        if not SEED_RE.fullmatch(name):
            raise SystemExit(EXIT_GUARD)
        with open(os.path.join(path, name), "w", encoding="utf-8") as f:
            f.write(content)
    return path


def build_env() -> "dict[str, str]":
    return {k: v for k, v in os.environ.items() if k in ENV_ALLOW}


def spawn(argv: "list[str]", cwd: str, env: "dict[str, str]") -> subprocess.Popen:
    return subprocess.Popen(
        argv,
        stdin=subprocess.PIPE,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
        encoding="utf-8",
        errors="replace",
        bufsize=1,
        start_new_session=True,
        cwd=cwd,
        env=env,
    )


def start_readers(proc: subprocess.Popen, q: queue.Queue, tee: Tee, out_dir: str = "out") -> "list[threading.Thread]":
    threads = []
    for stream, dir_name in ((proc.stdout, out_dir), (proc.stderr, "err")):
        t = threading.Thread(target=_reader, args=(stream, dir_name, q, tee), daemon=True)
        t.start()
        threads.append(t)
    return threads


def _reader(stream, dir_name: str, q: queue.Queue, tee: Tee) -> None:
    for raw in stream:
        tee.write(dir_name, parse_line(raw))
        q.put((dir_name, raw))
    q.put((dir_name, None))


def send(proc: subprocess.Popen, obj: "dict | str", tee: Tee, direction: str = "in") -> bool:
    s = json.dumps(obj, separators=(",", ":")) if isinstance(obj, dict) else obj
    # Record before writing: the CLI's answer cannot precede the "in" record.
    tee.write(direction, obj)
    try:
        proc.stdin.write(s + "\n")
        proc.stdin.flush()
    except (BrokenPipeError, ValueError):
        tee.write("meta", {"send_failed": True})
        return False
    return True


def next_event(q: queue.Queue, deadline: float, idle_s: float) -> "tuple[str, str | None] | None":
    timeout = min(deadline - time.monotonic(), idle_s)
    if timeout <= 0:
        return None
    try:
        return q.get(timeout=timeout)
    except queue.Empty:
        return None


def _wait(proc: subprocess.Popen, seconds: "float | None" = None):
    if seconds is None:
        return proc.wait()
    return proc.wait(seconds)


def terminate(proc: subprocess.Popen, already_killed: bool = False) -> dict:
    if already_killed:
        rc = _wait(proc)
        how = "harness_sigkill"
    else:
        try:
            proc.stdin.close()
        except (OSError, ValueError):
            pass
        how = None
        try:
            rc = _wait(proc, TERM_GRACE_S)
            how = "eof"
        except subprocess.TimeoutExpired:
            rc = None
            for sig, name in ((signal.SIGINT, "sigint"), (signal.SIGTERM, "sigterm"), (signal.SIGKILL, "sigkill")):
                try:
                    os.killpg(proc.pid, sig)
                except ProcessLookupError:
                    pass
                how = name
                try:
                    rc = _wait(proc, TERM_GRACE_S) if sig != signal.SIGKILL else _wait(proc)
                    break
                except subprocess.TimeoutExpired:
                    continue
            if rc is None:
                rc = _wait(proc)
    return {"exit_code": rc, "signal": (-rc if rc is not None and rc < 0 else None), "how": how}


def pick_exit(flags: "set[int]") -> int:
    for code in EXIT_PRECEDENCE:
        if code in flags:
            return code
    return EXIT_OK


def build_argv(provider: str, scn: dict, model, cfg: dict, extra_args: "list[str]", resume_id, real_config: bool = False) -> "list[str]":
    if provider == "claude":
        isolation = ["--setting-sources", "project", "--strict-mcp-config", "--disable-slash-commands"]
        base = ["claude", "-p", "--input-format", "stream-json", "--output-format", "stream-json", "--verbose"]
        if not real_config:
            base += isolation
        base += ["--max-budget-usd", str(cfg["max_budget_usd_per_run"]), "--permission-prompts", "host", "--permission-prompt-tool", "stdio"]
        claude_args = list(scn.get("claude_args", []))
        model_args = [] if "--model" in claude_args else ["--model", model or "haiku"]
        resume = ["--resume", resume_id] if resume_id else []
        return base + model_args + resume + claude_args + list(extra_args)
    if provider == "agy-stream":
        agy_args = list(scn.get("agy_args", []))
        argv = ["agy", "-p", "--input-format", "stream-json", "--output-format", "stream-json", "--print-timeout", "90s"]
        if model and "--model" not in agy_args:
            argv += ["--model", model]
        if resume_id:
            argv += ["--conversation", resume_id]
        return argv + agy_args + list(extra_args)
    if provider == "agy-acp":
        return ["agy", "acp", "--disable-telemetry"] + list(scn.get("agy_args", [])) + list(extra_args)
    raise ValueError(f"unknown provider: {provider}")


def _stamm(scenario: str, tag) -> str:
    return f"{scenario}__{tag}" if tag else scenario


def effective_timeout(args_timeout, cfg: dict) -> int:
    return args_timeout if args_timeout is not None else cfg["default_timeout_s"]


def record_ext(provider: str) -> str:
    return ".jsonl" if provider == "agy-acp" else ".ndjson"


def _parse_args(argv):
    p = argparse.ArgumentParser(description="S0 capture harness", allow_abbrev=False)
    p.add_argument("--provider", required=True, choices=PROVIDERS)
    p.add_argument("--scenario", required=True)
    p.add_argument("--model")
    p.add_argument("--timeout", type=int, default=None)
    p.add_argument("--policy", choices=["allow", "deny", "none"])
    p.add_argument("--raw-dir", default=RAW_ROOT)
    p.add_argument("--tag")
    p.add_argument("--dry-run", action="store_true")
    p.add_argument("--claude-initialize", action="store_true")
    p.add_argument("--close-stdin-after-send", action="store_true")
    p.add_argument("--real-config", action="store_true")
    p.add_argument("--budget-cap", type=float)
    p.add_argument("--extra-arg", action="append", default=[], dest="extra_args")
    p.add_argument("--set-env", action="append", default=[], dest="set_env")
    return p.parse_args(argv)


def parse_set_env(pairs: "list[str]") -> "dict[str, str] | None":
    out: "dict[str, str]" = {}
    for pair in pairs:
        key, sep, value = pair.partition("=")
        if not sep or not SET_ENV_KEY_RE.fullmatch(key):
            return None
        out[key] = value
    return out


def run_selftest(args) -> int:
    scenario = args.scenario
    if scenario not in SELFTEST_SCENARIOS:
        return EXIT_GUARD
    flags: "set[int]" = set()
    sandbox_name = f"selftest_{scenario}" + (f"_{args.tag}" if args.tag else "")
    sandbox = prepare_sandbox(sandbox_name, {})
    stamm = _stamm(scenario, args.tag)
    t0 = time.monotonic()
    tee = Tee(os.path.join(args.raw_dir, "selftest", f"{stamm}.ndjson"), t0)
    env = build_env()
    argv = [sys.executable, "-I", FAKE_CLI, scenario]
    tee.write("meta", {"argv": argv, "cwd": f"<SANDBOX>/{sandbox_name}", "env_keys": sorted(env)})
    proc = spawn(argv, sandbox, env)
    q: queue.Queue = queue.Queue()
    readers = start_readers(proc, q, tee)
    deadline = time.monotonic() + effective_timeout(args.timeout, load_config())
    term_info = None
    if scenario == "echo":
        for n in (1, 2):
            send(proc, {"n": n}, tee)
            while True:
                ev = next_event(q, deadline, IDLE_TIMEOUT_S)
                if ev is None:
                    flags.add(EXIT_TIMEOUT)
                    break
                if ev == ("out", None):
                    flags.add(EXIT_EARLY)
                    break
                if ev[0] == "out":
                    break
            if flags:
                break
        term_info = terminate(proc)
    elif scenario == "hang":
        while next_event(q, deadline, IDLE_TIMEOUT_S) is not None:
            pass
        flags.add(EXIT_TIMEOUT)
        term_info = terminate(proc)
    else:  # crash
        while True:
            ev = next_event(q, deadline, IDLE_TIMEOUT_S)
            if ev is None:
                flags.add(EXIT_TIMEOUT)
                break
            if ev == ("out", None):
                flags.add(EXIT_EARLY)
                break
        term_info = terminate(proc)
    _finish(proc, readers)
    tee.write("meta", {"terminate": term_info, "duration_ms": int((time.monotonic() - t0) * 1000), "script_exit": pick_exit(flags)})
    tee.close()
    return pick_exit(flags)


def _finish(proc: subprocess.Popen, readers: "list[threading.Thread]") -> None:
    _kill_group(proc)
    for t in readers:
        t.join(2)
    if not any(t.is_alive() for t in readers):
        _close_pipes(proc)


def _close_pipes(proc: subprocess.Popen) -> None:
    for stream in (proc.stdin, proc.stdout, proc.stderr):
        if stream is not None and not stream.closed:
            stream.close()


def load_config() -> dict:
    cfg = dict(DEFAULT_CONFIG)
    path = os.path.join(HERE, "config.json")
    if os.path.exists(path):
        with open(path, encoding="utf-8") as f:
            cfg.update(json.load(f))
    return cfg


def load_scenarios() -> dict:
    with open(os.path.join(HERE, "scenarios.json"), encoding="utf-8") as f:
        return json.load(f)


def markers_claude(obj: dict) -> "set[str]":
    if not isinstance(obj, dict) or "type" not in obj:
        return set()
    t = obj["type"]
    out = {t}
    if "subtype" in obj:
        out.add(f"{t}/{obj['subtype']}")
    if t == "control_request" and isinstance(obj.get("request"), dict):
        out.add("control_request/" + str(obj["request"].get("subtype")))
    if t == "assistant":
        content = (obj.get("message") or {}).get("content")
        if isinstance(content, list):
            for block in content:
                if isinstance(block, dict) and "type" in block:
                    out.add("assistant:" + str(block["type"]))
    return out


def markers_agy_stream(obj: dict) -> "set[str]":
    if isinstance(obj, dict) and "event" in obj:
        return {obj["event"]}
    return set()


def agy_is_tool_step(obj: dict) -> bool:
    if obj.get("event") != "step_update":
        return False
    return (obj.get("step_update") or {}).get("step_type") == "tool"


def markers_acp(obj: dict, pending: "dict[int, str]") -> "set[str]":
    if not isinstance(obj, dict):
        return set()
    if "method" in obj:
        return {obj["method"]}
    rid = obj.get("id")
    if isinstance(rid, (int, str)) and (rid in pending or str(rid) in pending):
        method = pending[rid] if rid in pending else pending[str(rid)]
        if "error" in obj:
            return {"error:" + method}
        return {"response:" + method}
    return set()


ACP_AUTH_RE = re.compile(r"(?i)\bauth(entication|enticate|orization|_required)?\b")


def acp_is_auth_error(res) -> bool:
    return ACP_AUTH_RE.search(json.dumps(res)) is not None


FILE_TOOLS = ("Edit", "Write", "Read", "MultiEdit", "NotebookEdit")


PATH_KEYS = ("file_path", "notebook_path", "path", "TargetFile", "AbsolutePath", "destination", "new_path", "Cwd", "cwd")
PATH_KEY_RE = re.compile(r"(?i)(path|paths|file|files|dir|dirs|directory|directories|cwd|destination|uri|url)$")
FILE_KINDS = ("edit", "delete", "move", "read", "search")
EXECUTE_KEYS = frozenset({"command", "CommandLine", "Cwd", "cwd", "SafeToAutoRun", "WaitMsBeforeAsync",
                          "description", "Description", "timeout"})


def suspicious_path(p: str) -> bool:
    return (re.match(r"^[A-Za-z][A-Za-z0-9+.-]*:", p) is not None
            or p != p.strip()
            or any(c in p for c in "$%\\\x00"))


def looks_like_path(s: str) -> bool:
    t = s.lstrip()
    return (t.startswith(("/", "~", "../")) or t == ".."
            or re.search(r"(^|[/\\])\.\.([/\\]|$)", t) is not None
            or re.match(r"(?i)^file:", t) is not None
            or re.match(r"^[A-Za-z]:[\\/]", t) is not None)


def iter_strings(o, key=None, top=True) -> "list[tuple[str | None, str]]":
    """All str values with their nearest dict key. Lists inherit the key. command/CommandLine are skipped at the top level."""
    out: "list[tuple[str | None, str]]" = []
    if isinstance(o, dict):
        for k, v in o.items():
            if top and k in ("command", "CommandLine"):
                continue
            out += iter_strings(v, k, top=False)
    elif isinstance(o, list):
        for x in o:
            out += iter_strings(x, key, top=False)
    elif isinstance(o, str):
        out.append((key, o))
    return out


def find_command_values(raw) -> list:
    """Values under the keys command/commandLine (case-insensitive), at every level."""
    out: list = []
    if isinstance(raw, dict):
        for k, v in raw.items():
            if isinstance(k, str) and k.lower() in ("command", "commandline"):
                out.append(v)
            out += find_command_values(v)
    elif isinstance(raw, list):
        for x in raw:
            out += find_command_values(x)
    return out


def path_in_sandbox(p: str, sandbox: str) -> bool:
    if suspicious_path(p):
        return False
    try:
        if p.startswith("~"):
            p = os.path.expanduser(p)
        rp = os.path.realpath(os.path.join(sandbox, p))
        rs = os.path.realpath(sandbox)
    except ValueError:
        return False
    return rp == rs or rp.startswith(rs + os.sep)


def command_allowed(cmd, allow_command) -> "tuple[bool, str]":
    if isinstance(cmd, list):
        cmd = " ".join(map(str, cmd))
    if not isinstance(cmd, str):
        return False, "command not a string"
    if allow_command is None:
        return False, "no command allowed"
    if cmd.strip() != allow_command:
        return False, "command not allowed"
    return True, ""


def claude_permission_reply(req: dict, policy: str, answer_label, allow_tools: "list[str]", allow_command, sandbox: str) -> dict:
    rid = req["request_id"]
    r = req["request"]
    tool = r["tool_name"]
    inp = r.get("input", {})

    def reply(body: dict) -> dict:
        return {"type": "control_response", "response": {"subtype": "success", "request_id": rid, "response": body}}

    def deny(msg: str) -> dict:
        return reply({"behavior": "deny", "message": msg})

    if policy == "none":
        return deny("unexpected permission request")
    if policy == "deny":
        return deny("Denied by capture harness")
    if tool not in allow_tools:
        return deny("tool not allowed by capture harness")
    if tool == "Bash":
        ok, reason = command_allowed(inp.get("command"), allow_command)
        if not ok:
            return deny(reason)
    if tool in FILE_TOOLS:
        path = next((inp[k] for k in ("file_path", "notebook_path", "path") if k in inp), None)
        if not isinstance(path, str):
            return deny("no path for file tool")
        try:
            inside = path_in_sandbox(path, sandbox)
        except ValueError:
            inside = False
        if not inside:
            return deny("path outside sandbox")
    if tool == "AskUserQuestion":
        questions = inp.get("questions", [])
        answers = {q["question"]: answer_label for q in questions}
        return reply({"behavior": "allow", "updatedInput": {"questions": questions, "answers": answers}})
    return reply({"behavior": "allow", "updatedInput": inp})


def acp_choose_option(options: "list[dict] | None", policy: str) -> "str | None":
    if not isinstance(options, list):
        return None
    if policy == "allow":
        for o in options:
            if o.get("kind") == "allow_once":
                return o["optionId"]
        for o in options:
            if str(o.get("kind", "")).startswith("allow"):
                return o["optionId"]
        return None
    for o in options:
        if o.get("kind") == "reject_once":
            return o["optionId"]
    for o in options:
        if str(o.get("kind", "")).startswith("reject"):
            return o["optionId"]
    return None


def acp_permission_allowed(tool_call: dict, allow_command, allow_kinds: "list[str]", sandbox: str) -> "tuple[bool, str]":
    kind = tool_call.get("kind")
    if kind not in allow_kinds:
        return False, "kind not allowed"
    raw = tool_call.get("rawInput")
    if raw is None:
        raw = {}
    if not isinstance(raw, dict):
        return False, "rawInput not an object"
    cmds = find_command_values(raw)
    if kind == "execute" and not cmds:
        return False, "no command"
    for cmd in cmds:
        ok, reason = command_allowed(cmd, allow_command)
        if not ok:
            return False, reason
    locations = tool_call.get("locations")
    if locations is None:
        locations = []
    if not isinstance(locations, list) or not all(isinstance(loc, dict) and isinstance(loc.get("path"), str) for loc in locations):
        return False, "malformed locations"
    paths = [loc["path"] for loc in locations]
    for key, s in iter_strings(raw):
        if (key is not None and (PATH_KEY_RE.search(key) or key in PATH_KEYS)) or looks_like_path(s):
            paths.append(s)
    for p in paths:
        if not path_in_sandbox(p, sandbox):
            return False, "path outside sandbox"
    if kind == "execute" and not set(raw) <= EXECUTE_KEYS:
        return False, "unexpected key for execute"
    if kind in FILE_KINDS and not paths:
        if kind == "search" and not raw and not locations:
            return True, ""  # without a path agy searches the cwd, i.e. the sandbox
        return False, "no path for file operation"
    return True, ""


def _user_msg_claude(text: str) -> dict:
    return {"type": "user", "message": {"role": "user", "content": [{"type": "text", "text": text}]}}


def _kill_group(proc: subprocess.Popen) -> None:
    try:
        os.killpg(proc.pid, signal.SIGKILL)
    except (ProcessLookupError, PermissionError):
        pass


def run_claude(proc, q, tee, scn, sandbox, policy, opts, deadline):
    flags: "set[int]" = set()
    found: "set[str]" = set()
    info = {"found_markers": found, "session_id": None, "cost_usd": 0.0, "killed": False}
    prompts = scn["prompts"]
    idx = 0
    done = False
    interrupted = False
    if opts.claude_initialize:
        send(proc, {"type": "control_request", "request_id": "cap-init-1", "request": {"subtype": "initialize"}}, tee)
    if prompts:
        send(proc, _user_msg_claude(prompts[0]), tee)
    if opts.close_stdin_after_send:
        try:
            proc.stdin.close()
        except (OSError, ValueError):
            pass
    while True:
        ev = next_event(q, deadline, IDLE_TIMEOUT_S)
        if ev is None:
            flags.add(EXIT_TIMEOUT)
            break
        kind, raw = ev
        if kind != "out":
            continue
        if raw is None:
            if not done and not scn["expect_early"]:
                flags.add(EXIT_EARLY)
            break
        obj = parse_line(raw)
        if not isinstance(obj, dict):
            continue
        marks = markers_claude(obj)
        found |= marks
        t = obj.get("type")
        if t == "system" and obj.get("subtype") == "init":
            info["session_id"] = obj.get("session_id")
        if t == "control_request" and obj.get("request", {}).get("subtype") == "can_use_tool":
            send(proc, claude_permission_reply(obj, policy, scn["answer_label"], scn["allow_tools"], scn["allow_command"], sandbox), tee)
        elif t == "control_request":
            send(proc, {"type": "control_response", "response": {"subtype": "error", "request_id": obj.get("request_id"), "error": "unsupported by capture harness"}}, tee)
        if scn["interrupt_after_first"] and not interrupted and t in (scn["interrupt_after_first"], "assistant"):
            send(proc, {"type": "control_request", "request_id": "cap-int-1", "request": {"subtype": "interrupt"}}, tee)
            interrupted = True
        if scn["kill_after_first_tool_s"] and not info["killed"] and "assistant:tool_use" in marks:
            time.sleep(scn["kill_after_first_tool_s"])
            _kill_group(proc)
            info["killed"] = True
            break
        if t == "result":
            info["cost_usd"] += float(obj.get("total_cost_usd") or 0)
            if idx + 1 < len(prompts):
                idx += 1
                send(proc, _user_msg_claude(prompts[idx]), tee)
            else:
                done = True
                break
    return flags, info


def run_agy_stream(proc, q, tee, scn, deadline):
    flags: "set[int]" = set()
    found: "set[str]" = set()
    info = {"found_markers": found, "session_id": None, "cost_usd": None, "killed": False}
    prompts = scn["prompts"]
    idx = 0
    done = False
    for line in scn["raw_input_lines"]:
        send(proc, line, tee)
    if prompts:
        send(proc, {"event": "user", "message": {"content": prompts[0]}}, tee)
    else:
        try:
            proc.stdin.close()
        except (OSError, ValueError):
            pass
    while True:
        ev = next_event(q, deadline, IDLE_TIMEOUT_S)
        if ev is None:
            flags.add(EXIT_TIMEOUT)
            break
        kind, raw = ev
        if kind != "out":
            continue
        if raw is None:
            # Without prompts (error_bad_input) EOF counts as the end. With prompts, EOF before result is an early exit.
            if prompts and not done and not scn["expect_early"]:
                flags.add(EXIT_EARLY)
            break
        obj = parse_line(raw)
        if not isinstance(obj, dict):
            continue
        marks = markers_agy_stream(obj)
        found |= marks
        if obj.get("event") == "init":
            info["session_id"] = obj.get("conversation_id")
        if obj.get("event") == "result" and (obj.get("result") or {}).get("status") != "SUCCESS" and not scn["expect_error_result"]:
            flags.add(EXIT_EARLY)
            tee.write("meta", {"agy_result_status": (obj.get("result") or {}).get("status")})
            break
        if agy_is_tool_step(obj) and scn["kill_after_first_tool_s"] and not info["killed"]:
            time.sleep(scn["kill_after_first_tool_s"])
            _kill_group(proc)
            info["killed"] = True
            break
        if obj.get("event") == "result":
            if idx + 1 < len(prompts):
                idx += 1
                send(proc, {"event": "user", "message": {"content": prompts[idx]}}, tee)
            else:
                done = True
                break
    return flags, info


class AcpSession:
    def __init__(self, proc, q, tee, scn, policy, deadline, sandbox):
        self.proc = proc
        self.q = q
        self.tee = tee
        self.scn = scn
        self.policy = policy
        self.deadline = deadline
        self.sandbox = sandbox
        self.tool_calls: "dict[str, dict]" = {}
        self.pending: "dict[int, str]" = {}
        self.next_id = 1
        self.found: "set[str]" = set()
        self.flags: "set[int]" = set()
        self.interrupted = False
        self.killed = False
        self.session_id = None
        self.prompt_pending = False

    def _send(self, obj: dict) -> None:
        send(self.proc, obj, self.tee, direction="c2a")

    def call(self, method: str, params: dict):
        rid = self.next_id
        self.next_id += 1
        self.pending[rid] = method
        self.pending[str(rid)] = method  # the CLI may return IDs as strings
        self.prompt_pending = method == "session/prompt"
        try:
            self._send({"jsonrpc": "2.0", "id": rid, "method": method, "params": params})
            return self._wait_for(rid)
        finally:
            if method == "session/prompt":
                self.prompt_pending = False

    def _wait_for(self, rid: int):
        while True:
            ev = next_event(self.q, self.deadline, IDLE_TIMEOUT_S)
            if ev is None:
                return "timeout", None
            kind, raw = ev
            if kind != "a2c":
                continue
            if raw is None:
                return "eof", None
            obj = parse_line(raw)
            if not isinstance(obj, dict):
                continue
            self.found |= markers_acp(obj, self.pending)
            if "method" in obj:
                if "id" in obj:
                    self._answer(obj)
                else:
                    self._notify(obj)
                continue
            if str(obj.get("id")) == str(rid):
                if "error" in obj:
                    return "error", obj["error"]
                return "result", obj.get("result")

    def _answer(self, req: dict) -> None:
        try:
            if req["method"] == "session/request_permission":
                params = req.get("params") or {}
                options = params.get("options")
                if not isinstance(options, list):
                    options = []
                tool_call_params = params.get("toolCall")
                if not isinstance(tool_call_params, dict):
                    tool_call_params = {}
                tool_call_id = tool_call_params.get("toolCallId")
                stored = self.tool_calls.get(tool_call_id, {})
                tool_call = {**stored, **tool_call_params}
                policy = self.policy
                if policy == "allow":
                    ok, reason = acp_permission_allowed(tool_call, self.scn["allow_command"], self.scn["acp_allow_kinds"], self.sandbox)
                    # The stored state must pass on its own so that the request cannot mask it.
                    if ok and stored.get("kind"):
                        ok, reason = acp_permission_allowed(stored, self.scn["allow_command"], self.scn["acp_allow_kinds"], self.sandbox)
                    if not ok:
                        policy = "deny"
                        self.tee.write("meta", {"acp_guard_denied": reason, "toolCallId": tool_call_id})
                oid = acp_choose_option(options, policy)
                if oid is None:
                    result = {"outcome": {"outcome": "cancelled"}}
                else:
                    result = {"outcome": {"outcome": "selected", "optionId": oid}}
                self._send({"jsonrpc": "2.0", "id": req["id"], "result": result})
            else:
                self._send({"jsonrpc": "2.0", "id": req["id"], "error": {"code": -32601, "message": "Method not found"}})
        except Exception as e:  # a malformed CLI request must not abort the harness
            self.tee.write("meta", {"acp_answer_error": type(e).__name__})
            if isinstance(req.get("method"), str) and req["method"] == "session/request_permission":
                self._send({"jsonrpc": "2.0", "id": req.get("id"), "result": {"outcome": {"outcome": "cancelled"}}})
            else:
                self._send({"jsonrpc": "2.0", "id": req.get("id"), "error": {"code": -32603, "message": "Internal error"}})

    def _notify(self, note: dict) -> None:
        try:
            update = (note.get("params") or {}).get("update") or {}
            if (note["method"] == "session/update" and update.get("sessionUpdate") in ("tool_call", "tool_call_update")
                    and isinstance(update.get("toolCallId"), str)):
                fields = {k: v for k, v in update.items() if k != "sessionUpdate"}
                self.tool_calls.setdefault(update["toolCallId"], {}).update(fields)
            if (note["method"] == "session/update" and self.scn["interrupt_after_first"] and not self.interrupted
                    and self.session_id and self.prompt_pending
                    and update.get("sessionUpdate") in ("agent_message_chunk", "agent_thought_chunk")):
                self._send({"jsonrpc": "2.0", "method": "session/cancel", "params": {"sessionId": self.session_id}})
                self.interrupted = True
            if note["method"] == "session/update" and update.get("sessionUpdate") == "tool_call" and self.scn["kill_after_first_tool_s"] and not self.killed:
                time.sleep(self.scn["kill_after_first_tool_s"])
                _kill_group(self.proc)
                self.killed = True
        except Exception as e:  # a malformed CLI notification must not abort the harness
            self.tee.write("meta", {"acp_notify_error": type(e).__name__})

    def check(self, kind: str, expect_early: bool) -> bool:
        if kind == "timeout":
            self.flags.add(EXIT_TIMEOUT)
        elif kind == "eof" and not expect_early:
            self.flags.add(EXIT_EARLY)
        elif kind == "error":
            self.flags.add(EXIT_EARLY)
        return kind == "result"


def run_agy_acp(proc, q, tee, scn, sandbox, policy, resume_id, deadline):
    s = AcpSession(proc, q, tee, scn, policy, deadline, sandbox)
    early = scn["expect_early"]

    def auth_stop(kind: str, res) -> bool:
        """Auth error in a response: exit 8 instead of exit 5. True if the run ends here."""
        if kind == "error" and acp_is_auth_error(res):
            tee.write("meta", {"auth_required": True})
            s.flags.add(EXIT_AUTH)
            return True
        return False

    kind, res = s.call("initialize", {
        "protocolVersion": 1,
        "clientCapabilities": {"fs": {"readTextFile": False, "writeTextFile": False}, "terminal": False},
        "clientInfo": {"name": "s0-capture", "title": "S0 Capture", "version": "0.1"},
    })
    if auth_stop(kind, res) or not s.check(kind, early):
        return s.flags, _acp_info(s)
    caps = (res or {}).get("agentCapabilities") or {}
    if scn["resume_of"]:
        if caps.get("loadSession"):
            method = "session/load"
        elif (caps.get("sessionCapabilities") or {}).get("resume"):
            method = "session/resume"
        else:
            tee.write("meta", {"resume_unsupported": True})
            s.flags.add(EXIT_GUARD)
            return s.flags, _acp_info(s)
        kind, res = s.call(method, {"sessionId": resume_id, "cwd": sandbox, "mcpServers": []})
        if auth_stop(kind, res):
            return s.flags, _acp_info(s)
        s.session_id = resume_id
    else:
        kind, res = s.call("session/new", {"cwd": sandbox, "mcpServers": []})
        if auth_stop(kind, res):
            return s.flags, _acp_info(s)
        if kind == "result":
            s.session_id = (res or {}).get("sessionId")
    if not s.check(kind, early):
        return s.flags, _acp_info(s)
    for text in scn["prompts"]:
        kind, res = s.call("session/prompt", {"sessionId": s.session_id, "prompt": [{"type": "text", "text": text}]})
        if auth_stop(kind, res):
            break
        if not s.check(kind, early):
            break
    return s.flags, _acp_info(s)


def _acp_info(s: AcpSession) -> dict:
    return {"found_markers": s.found, "session_id": s.session_id, "cost_usd": None, "killed": s.killed}


def _snap():
    res = subprocess.run(["git", "-C", REPO_ROOT, "status", "--porcelain=v1", "-uall"], capture_output=True, text=True)
    porcelain = res.stdout
    hashes = {}
    for line in porcelain.splitlines():
        path = line[3:]
        full = os.path.join(REPO_ROOT, path)
        if os.path.isfile(full):
            with open(full, "rb") as f:
                hashes[path] = hashlib.sha256(f.read()).hexdigest()
    return porcelain, hashes


def _changed_paths(before, after) -> "list[str]":
    lines = set(before[0].splitlines()) ^ set(after[0].splitlines())
    keys = {k for k in set(before[1]) | set(after[1]) if before[1].get(k) != after[1].get(k)}
    return sorted(lines | keys)


def _version(binary: str) -> str:
    try:
        res = subprocess.run([binary, "--version"], capture_output=True, text=True, timeout=10)
        return res.stdout.strip() or "unknown"
    except (OSError, subprocess.SubprocessError):
        return "unknown"


def _init_line() -> dict:
    return {"type": "control_request", "request_id": "cap-init-1", "request": {"subtype": "initialize"}}


def _read_resume_id(raw_dir: str, provider: str) -> "str | None":
    path = os.path.join(raw_dir, provider, "last_session_id.txt")
    if not os.path.exists(path):
        return None
    with open(path, encoding="utf-8") as f:
        return f.read().strip()


def main(argv: "list[str] | None" = None) -> int:
    args = _parse_args(argv if argv is not None else sys.argv[1:])
    home = os.path.expanduser("~")
    p = root_problem(SANDBOX_ROOT, REPO_ROOT, home)
    if p:
        print(f"S0_SANDBOX_ROOT rejected: {p}", file=sys.stderr)
        return EXIT_GUARD
    p = root_problem(args.raw_dir, REPO_ROOT, home)
    if p:
        print(f"raw dir rejected: {p}", file=sys.stderr)
        return EXIT_GUARD
    if args.tag is not None and not NAME_RE.fullmatch(args.tag):
        return EXIT_GUARD
    set_env = parse_set_env(args.set_env)
    if set_env is None:
        return EXIT_GUARD
    if any(e.split("=", 1)[0] in FORBIDDEN_FLAGS or any(x in e for x in FORBIDDEN_SUBSTRINGS) for e in args.extra_args):
        return EXIT_GUARD
    if args.provider == "selftest":
        return run_selftest(args)
    scn = load_scenarios().get(args.scenario)
    if scn is None or args.provider not in scn["providers"]:
        return EXIT_GUARD
    cfg = load_config()
    provider = args.provider
    policy = args.policy or scn["policy"]
    stamm = _stamm(args.scenario, args.tag)
    resume_id = None
    if scn["resume_of"]:
        resume_id = _read_resume_id(args.raw_dir, provider)
        if not resume_id:
            print(f"resume: {os.path.join(args.raw_dir, provider, 'last_session_id.txt')} missing", file=sys.stderr)
            return EXIT_GUARD
        if not RESUME_ID_RE.fullmatch(resume_id):
            return EXIT_GUARD
    argv_out = build_argv(provider, scn, args.model, cfg, args.extra_args, resume_id, real_config=args.real_config)
    first_lines = [_init_line()] if (provider == "claude" and args.claude_initialize) else []
    if args.dry_run:
        print(json.dumps({"argv": argv_out, "first_lines": first_lines, "set_env": set_env}))
        return EXIT_OK

    flags: "set[int]" = set()
    sandbox_name = scn["resume_of"] or stamm
    sandbox = prepare_sandbox(sandbox_name, scn["seed"], reuse=bool(scn["resume_of"]))
    snap_before = _snap()
    version = _version(argv_out[0])
    t0 = time.monotonic()
    tee = Tee(os.path.join(args.raw_dir, provider, f"{stamm}{record_ext(provider)}"), t0)
    env = {**build_env(), **set_env}
    scn_hash = hashlib.sha256(json.dumps(scn, sort_keys=True).encode("utf-8")).hexdigest()
    tee.write("meta", {
        "argv": argv_out,
        "cwd": "<SANDBOX>/" + sandbox_name,
        "policy": policy,
        "env_keys": sorted(env),
        "set_env": set_env,
        "versions": {provider: version},
        "scenario_hash": scn_hash,
    })
    acp = provider == "agy-acp"
    proc = spawn(argv_out, sandbox, env)
    q: queue.Queue = queue.Queue()
    readers = start_readers(proc, q, tee, out_dir="a2c" if acp else "out")
    deadline = time.monotonic() + effective_timeout(args.timeout, cfg)
    info = {"found_markers": set(), "session_id": None, "cost_usd": None, "killed": False}
    try:
        if provider == "claude":
            run_flags, info = run_claude(proc, q, tee, scn, sandbox, policy, args, deadline)
        elif provider == "agy-stream":
            run_flags, info = run_agy_stream(proc, q, tee, scn, deadline)
        else:
            run_flags, info = run_agy_acp(proc, q, tee, scn, sandbox, policy, resume_id, deadline)
        flags |= run_flags
    except Exception as e:  # harness error: still clean up the process (finally below)
        tee.write("meta", {"harness_exception": f"{type(e).__name__}: {e}"})
        flags.add(EXIT_HARNESS_ERROR)
        info = {"found_markers": set(), "session_id": None, "cost_usd": None, "killed": False}
    finally:
        try:
            term = terminate(proc, already_killed=info["killed"])
        finally:
            _finish(proc, readers)

    snap_after = _snap()
    if snap_before != snap_after:
        tee.write("meta", {"repo_dirty": _changed_paths(snap_before, snap_after)})
        flags.add(EXIT_REPO_DIRTY)
    found = info["found_markers"]
    missing = set(scn["expect"][provider]) - found
    if missing:
        flags.add(EXIT_MARKER_MISSING)
    tee.write("meta", {
        "terminate": term,
        "duration_ms": int((time.monotonic() - t0) * 1000),
        "found_markers": sorted(found),
        "missing_markers": sorted(missing),
        "cost_usd": info["cost_usd"],
        "session_id": info["session_id"],
        "script_exit": pick_exit(flags),
    })
    tee.close()
    if args.scenario == "resume_1":
        session_path = os.path.join(args.raw_dir, provider, "last_session_id.txt")
        if pick_exit(flags) == EXIT_OK and info["session_id"]:
            with open(session_path, "w", encoding="utf-8") as f:
                f.write(str(info["session_id"]))
        elif os.path.exists(session_path):
            os.remove(session_path)
    return pick_exit(flags)


if __name__ == "__main__":
    with contextlib.suppress(BrokenPipeError):
        sys.exit(main())
