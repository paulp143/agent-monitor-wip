"""Mitschnitt-Gerüst für die S0-Schnittstellen-Verifikation (Claude Code und agy).

Startet die CLIs nur in der Sandbox, nie im Repo, und schreibt Roh-Mitschnitte
nach RAW_ROOT. Die Roh-Mitschnitte werden nie committet (siehe redact.py).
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
import threading
import time

SANDBOX_ROOT = "/private/tmp/claude-NNN/s/000000000000/scratchpad/s0-sandbox"
RAW_ROOT = "/private/tmp/claude-NNN/s/000000000000/scratchpad/s0-raw"
HERE = os.path.dirname(os.path.abspath(__file__))
REPO_ROOT = str(pathlib.Path(HERE).parents[1])
FAKE_CLI = os.path.join(HERE, "fake_cli.py")
EXIT_OK, EXIT_GUARD, EXIT_TIMEOUT, EXIT_MARKER_MISSING, EXIT_EARLY, EXIT_REPO_DIRTY = 0, 2, 3, 4, 5, 6
EXIT_PRECEDENCE = [EXIT_REPO_DIRTY, EXIT_GUARD, EXIT_TIMEOUT, EXIT_EARLY, EXIT_MARKER_MISSING, EXIT_OK]  # erster zutreffender gewinnt
IDLE_TIMEOUT_S = 45
NAME_RE = re.compile(r"^[a-z0-9_]+$")
SEED_RE = re.compile(r"^[A-Za-z0-9._-]+$")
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
    """Schreibt jede Zeile als NDJSON-Datensatz {"t", "dir", "line"}. Thread-safe."""

    def __init__(self, path: str, t0: float):
        os.makedirs(os.path.dirname(path), exist_ok=True)
        self._f = open(path, "w", encoding="utf-8")
        self._t0 = t0
        self._lock = threading.Lock()

    def write(self, direction: str, line) -> None:
        rec = {"t": int((time.monotonic() - self._t0) * 1000), "dir": direction, "line": line}
        with self._lock:
            self._f.write(json.dumps(rec, ensure_ascii=False) + "\n")
            self._f.flush()

    def close(self) -> None:
        with self._lock:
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
    guard_cwd(path)
    if reuse:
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
    # Protokoll vor dem Schreiben: die Antwort der CLI kann nicht vor dem "in"-Datensatz stehen.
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
            rc = _wait(proc, 5)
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
                    rc = _wait(proc, 5) if sig != signal.SIGKILL else _wait(proc)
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
        base += ["--max-budget-usd", str(cfg["max_budget_usd_per_run"]), "--permission-prompts", "host"]
        claude_args = list(scn.get("claude_args", []))
        model_args = [] if "--model" in claude_args else ["--model", model or "haiku"]
        resume = ["--resume", resume_id] if resume_id else []
        return base + model_args + resume + claude_args + list(extra_args)
    raise ValueError(f"provider not implemented yet: {provider}")


def _stamm(scenario: str, tag) -> str:
    return f"{scenario}__{tag}" if tag else scenario


def _parse_args(argv):
    p = argparse.ArgumentParser(description="S0 Mitschnitt-Gerüst")
    p.add_argument("--provider", required=True, choices=PROVIDERS)
    p.add_argument("--scenario", required=True)
    p.add_argument("--model")
    p.add_argument("--timeout", type=int, default=120)
    p.add_argument("--policy", choices=["allow", "deny", "none"])
    p.add_argument("--raw-dir", default=RAW_ROOT)
    p.add_argument("--tag")
    p.add_argument("--dry-run", action="store_true")
    p.add_argument("--claude-initialize", action="store_true")
    p.add_argument("--close-stdin-after-send", action="store_true")
    p.add_argument("--real-config", action="store_true")
    p.add_argument("--budget-cap", type=float)
    p.add_argument("--extra-arg", action="append", default=[], dest="extra_args")
    return p.parse_args(argv)


def run_selftest(args) -> int:
    scenario = args.scenario
    if scenario not in SELFTEST_SCENARIOS:
        return EXIT_GUARD
    flags: "set[int]" = set()
    sandbox = prepare_sandbox(f"selftest_{scenario}", {})
    stamm = _stamm(scenario, args.tag)
    t0 = time.monotonic()
    tee = Tee(os.path.join(args.raw_dir, "selftest", f"{stamm}.ndjson"), t0)
    env = build_env()
    argv = [sys.executable, "-I", FAKE_CLI, scenario]
    tee.write("meta", {"argv": argv, "cwd": f"<SANDBOX>/selftest_{scenario}", "env_keys": sorted(env)})
    proc = spawn(argv, sandbox, env)
    q: queue.Queue = queue.Queue()
    readers = start_readers(proc, q, tee)
    deadline = time.monotonic() + args.timeout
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
    for t in readers:
        t.join(2)
    _close_pipes(proc)
    tee.write("meta", {"terminate": term_info, "duration_ms": int((time.monotonic() - t0) * 1000), "script_exit": pick_exit(flags)})
    tee.close()
    return pick_exit(flags)


def _close_pipes(proc: subprocess.Popen) -> None:
    for stream in (proc.stdin, proc.stdout, proc.stderr):
        if stream is not None and not stream.closed:
            stream.close()


def main(argv: "list[str] | None" = None) -> int:
    args = _parse_args(argv if argv is not None else sys.argv[1:])
    if args.tag is not None and not NAME_RE.fullmatch(args.tag):
        return EXIT_GUARD
    if args.provider == "selftest":
        return run_selftest(args)
    scn: dict = {}  # Szenario-Laden folgt in Task 4.
    cfg = dict(DEFAULT_CONFIG)
    resume_id = None
    argv_out = build_argv(args.provider, scn, args.model, cfg, args.extra_args, resume_id, real_config=args.real_config)
    if args.dry_run:
        print(json.dumps({"argv": argv_out, "first_lines": []}))
        return EXIT_OK
    return EXIT_GUARD


if __name__ == "__main__":
    with contextlib.suppress(BrokenPipeError):
        sys.exit(main())
