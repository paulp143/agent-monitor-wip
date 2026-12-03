"""Fake-CLI für den Selbsttest des Mitschnitt-Gerüsts. Startet keine echte CLI.

Aufruf: python3 -I fake_cli.py {echo|hang|crash}
"""
import json
import os
import signal
import sys
import time


def emit(obj):
    print(json.dumps(obj), flush=True)


def main():
    mode = sys.argv[1]
    if mode == "echo":
        for line in sys.stdin:
            emit({"type": "echo", "line": line.rstrip("\n")})
        return 0
    if mode == "hang":
        signal.signal(signal.SIGINT, signal.SIG_IGN)
        emit({"type": "ready"})
        time.sleep(600)
        return 0
    if mode == "crash":
        emit({"type": "ready"})
        os._exit(7)
    return 2


if __name__ == "__main__":
    sys.exit(main())
