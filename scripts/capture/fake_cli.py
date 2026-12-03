"""Fake-CLI für den Selbsttest und die Harness-Tests. Startet keine echte CLI.

Aufruf: python3 -I fake_cli.py MODUS [ARG]

- Selbsttest: echo, hang, crash
- agy acp: acp_happy, acp_permission, acp_prompt_error, acp_crash, acp_malformed, acp_auth, acp_kill,
  acp_hang (antwortet auf session/prompt nicht), acp_noload (initialize ohne loadSession),
  acp_bad_notify (kaputte session/update-Notifications), acp_string_id (Antworten mit String-IDs),
  acp_auth_init (initialize mit Anmeldefehler), acp_auth_load (session/load mit Anmeldefehler)
  (ARG bei acp_permission und acp_kill ist der Befehl, Standard "touch allowed.txt")
- agy stream: agy_stream_happy, agy_stream_kill (Nicht-JSON-Eingabe: ERROR-Result, Exit 1),
  agy_stream_error (init, danach ERROR-Result)

Auf EOF von stdin wird mit Exit 0 beendet.
"""
import json
import os
import signal
import sys
import time


def emit(obj):
    print(json.dumps(obj), flush=True)


def read_line():
    return sys.stdin.readline()


def read_req():
    """Nächste JSON-Zeile von stdin, None bei EOF. Nicht-JSON-Zeilen werden übersprungen."""
    while True:
        line = read_line()
        if not line:
            return None
        try:
            return json.loads(line)
        except ValueError:
            continue


STRING_IDS = False  # acp_string_id: jede Antwort trägt die ID als String


def reply(req_id, result=None, error=None):
    msg = {"jsonrpc": "2.0", "id": str(req_id) if STRING_IDS else req_id}
    if error is not None:
        msg["error"] = error
    else:
        msg["result"] = result
    emit(msg)


def update(payload):
    emit({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": "s-1", "update": payload}})


def tool_call_update(cmd):
    update({"sessionUpdate": "tool_call", "toolCallId": "t1", "kind": "execute", "title": "touch",
            "rawInput": {"command": cmd}})


def permission_request():
    emit({"jsonrpc": "2.0", "id": "perm-1", "method": "session/request_permission",
          "params": {"sessionId": "s-1", "toolCall": {"toolCallId": "t1"},
                     "options": [{"optionId": "a1", "name": "Allow", "kind": "allow_once"},
                                 {"optionId": "a2", "name": "Always", "kind": "allow_always"},
                                 {"optionId": "r1", "name": "Reject", "kind": "reject_once"}]}})


def wait_permission_answer():
    """Liest stdin, bis die Antwort auf perm-1 kommt. Gibt sie zurück, None bei EOF."""
    while True:
        req = read_req()
        if req is None:
            return None
        if req.get("id") == "perm-1":
            return req


def acp_prompt(mode, cmd, rid):
    if mode == "acp_bad_notify":
        # Kaputte Notifications: params ist eine Liste, update ist ein String.
        emit({"jsonrpc": "2.0", "method": "session/update", "params": [1]})
        emit({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": "s-1", "update": "x"}})
        reply(rid, {"stopReason": "end_turn"})
    elif mode in ("acp_happy", "acp_string_id"):
        update({"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "hi"}})
        update({"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "hi"}})
        reply(rid, {"stopReason": "end_turn"})
    elif mode == "acp_permission":
        tool_call_update(cmd)
        permission_request()
        answer = wait_permission_answer()
        if answer is None:
            return False
        if answer.get("result", {}).get("outcome", {}).get("optionId") == "a1":
            with open("allowed.txt", "w", encoding="utf-8") as f:
                f.write("ok\n")
        reply(rid, {"stopReason": "end_turn"})
    elif mode == "acp_prompt_error":
        reply(rid, error={"code": -32000, "message": "model failed"})
    elif mode == "acp_crash":
        os._exit(1)
    elif mode == "acp_malformed":
        emit({"jsonrpc": "2.0", "id": 3, "method": "session/request_permission",
              "params": {"sessionId": "s-1", "options": None,
                         "toolCall": {"toolCallId": "t9", "rawInput": "touch x"}}})
        emit({"jsonrpc": "2.0", "id": 4, "method": "fs/read_text_file", "params": {"path": "/etc/hosts"}})
        for _ in range(2):
            if read_req() is None:
                return False
        reply(rid, {"stopReason": "end_turn"})
    elif mode == "acp_kill":
        tool_call_update(cmd)
        time.sleep(600)
    elif mode == "acp_hang":
        time.sleep(600)
    return True


def acp_main(mode, extra):
    global STRING_IDS
    STRING_IDS = mode == "acp_string_id"
    cmd = extra[0] if extra else "touch allowed.txt"
    while True:
        req = read_req()
        if req is None:
            return 0
        method = req.get("method")
        rid = req.get("id")
        if method is None or rid is None:
            continue  # Antworten und Notifications (z. B. session/cancel) bleiben unbeantwortet
        if method == "initialize":
            if mode == "acp_auth_init":
                reply(rid, error={"code": -32000, "message": "Authentication required"})
                continue
            caps = {} if mode == "acp_noload" else {"loadSession": True}
            reply(rid, {"protocolVersion": 1, "agentCapabilities": caps})
        elif method == "session/new":
            if mode == "acp_auth":
                reply(rid, error={"code": -32000, "message": "Authentication required"})
                continue
            update({"sessionUpdate": "available_commands_update", "availableCommands": []})
            reply(rid, {"sessionId": "s-1"})
        elif method == "session/load":
            if mode == "acp_auth_load":
                reply(rid, error={"code": -32000, "message": "Authentication required"})
                continue
            reply(rid, {})
        elif method == "session/prompt":
            if not acp_prompt(mode, cmd, rid):
                return 0
        else:
            reply(rid, error={"code": -32601, "message": "Method not found"})


def agy_stream_main(mode):
    first = True
    while True:
        line = read_line()
        if not line:
            return 0
        try:
            json.loads(line)
        except ValueError:
            emit({"event": "result", "result": {"status": "ERROR", "error": {"message": "invalid input"}}})
            return 1  # agy-Doku: bad input -> ERROR result, Exit 1
        if first:
            emit({"event": "init", "conversation_id": "c-1", "init": {"cwd": "."}})
            first = False
        if mode == "agy_stream_error":
            emit({"event": "result", "result": {"status": "ERROR", "error": {"message": "model failed"}}})
            return 0
        emit({"event": "step_update", "step_update": {"step_index": 0, "state": "DONE",
                                                      "step_type": "agent_response", "text_delta": "hi"}})
        emit({"event": "step_update", "step_update": {"step_index": 1, "state": "ACTIVE",
                                                      "step_type": "tool", "tool_name": "run_command"}})
        if mode == "agy_stream_kill":
            time.sleep(600)
        emit({"event": "result", "result": {"conversation_id": "c-1", "status": "SUCCESS"}})


def main(argv):
    mode = argv[1]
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
    if mode.startswith("acp_"):
        return acp_main(mode, argv[2:])
    if mode.startswith("agy_stream_"):
        return agy_stream_main(mode)
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv))
