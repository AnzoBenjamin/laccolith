"""Native Windows release smoke test. Only the local fixture receives HTTP requests."""
from contextlib import closing
import hashlib
import http.server
import json
import os
from pathlib import Path
import re
import sqlite3
import subprocess
import sys
import tempfile
import threading


def completion(text=None, *, tool=None, arguments=None):
    delta = {"content": text}
    if tool:
        delta = {"tool_calls": [{"index": 0, "id": "fixture-call", "type": "function",
                                 "function": {"name": tool, "arguments": json.dumps(arguments)}}]}
    choice = {"index": 0, "delta": delta, "finish_reason": "tool_calls" if tool else "stop"}
    return ("data: " + json.dumps({"choices": [choice]}) + "\n\ndata: [DONE]\n\n").encode()


class Provider(http.server.BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def reply(self, mime, body):
        self.send_response(200)
        self.send_header("Content-Type", mime)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def reject(self):
        self.server.errors.append((self.command, self.path))
        self.send_error(400)

    def do_GET(self):
        if self.path != "/v1/models" or "Authorization" in self.headers:
            return self.reject()
        if not self.server.catalog_available:
            return self.send_error(503)
        self.reply("application/json", b'{"data":[{"id":"fixture","context_length":32768}]}')

    def do_POST(self):
        if (self.path != "/v1/chat/completions" or "Authorization" in self.headers
                or not self.server.responses):
            return self.reject()
        body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        if body.get("model") != "fixture" or body.get("stream") is not True:
            return self.reject()
        self.server.messages.append(body["messages"])
        self.reply("text/event-stream", self.server.responses.pop(0))


def isolated_environment(root):
    # Retain Windows' runtime locations, without any inherited provider credentials
    # or configured proxies. Native system executables are the only PATH entries.
    env = {k: os.environ[k] for k in ("SystemRoot", "WINDIR", "COMSPEC") if k in os.environ}
    env["PATH"] = str(Path(env["SystemRoot"], "System32"))
    for name in ("HOME", "USERPROFILE", "APPDATA", "LOCALAPPDATA", "XDG_CONFIG_HOME",
                 "XDG_STATE_HOME", "TMPDIR", "TMP", "TEMP"):
        env[name] = str(root)
    env["NO_PROXY"] = "*"
    return env


def exercise(cli, version, root, server):
    workspace = root / "project λ with spaces"
    workspace.mkdir()
    source = workspace / "notes λ.txt"
    before, after = b"original-value\r\n", b"approved-value\r\n"
    source.write_bytes(before)
    options = dict(cwd=workspace, env=isolated_environment(root), text=True, encoding="utf-8",
                   stdout=subprocess.PIPE, stderr=subprocess.PIPE)

    def run(*args, code=0):
        p = subprocess.run([cli, *args], stdin=subprocess.DEVNULL, timeout=30, **options)
        assert p.returncode == code, (args, p.returncode, p.stdout, p.stderr)
        assert not server.errors, server.errors
        return p.stdout

    def rows(*args, code=0):
        return [json.loads(line) for line in run(*args, "--json", code=code).splitlines()]

    def expect(*responses):
        assert not server.responses, "previous model replies were not consumed"
        server.responses.extend(responses)
        server.messages.clear()

    def review(prompt, required_preview, *, wrong=False, timeout_ms=None):
        args = [cli, "-p", prompt, "--json", "--review"]
        if timeout_ms:
            args.extend(["--command-timeout-ms", str(timeout_ms)])
        with subprocess.Popen(args, stdin=subprocess.PIPE, **options) as child:
            # An approval prompt must flush before the CLI waits for input.
            watchdog = threading.Timer(30, child.kill)
            watchdog.start()
            try:
                events = []
                for line in child.stdout:
                    row = json.loads(line)
                    events.append(row)
                    if row["event"] == "approval_required":
                        assert all(item in row["preview"] for item in required_preview), row
                        assert re.fullmatch("[0-9a-f]{64}", row["digest"]), row
                        token = "invalid" if wrong else row["digest"]
                        child.stdin.write(f"approve {token}\n")
                        child.stdin.flush()
                assert child.wait() == (3 if wrong else 0), (events, child.stderr.read())
            finally:
                watchdog.cancel()
                if child.poll() is None:
                    child.kill()
        assert sum(e["event"] == "approval_required" for e in events) == 1, events
        assert events[-1]["status"] == ("approval_required" if wrong else "completed"), events
        assert not server.responses and not server.errors, (server.responses, server.errors)
        return events

    assert "Open the interactive terminal" in run("--help")
    caps = json.loads(run("--capabilities", "--json"))
    assert caps["sys_abi_version"] == 5 and not caps["has_openat_nofollow"] and not caps["is_tty"]
    assert run("--version").strip() == f"laccolith {caps['version']} (sys-abi 5)"
    if version:
        assert caps["version"] == version, caps
    assert "workspace trust: not granted" in run("doctor")
    assert "workspace trust: not granted" in run()
    assert not run("provider", "list").strip()
    assert rows("-p", "without credentials", code=2)[-1]["status"] == "unconfigured"
    run("doctor", "--command-timeout-ms", "0", code=2)
    run("init", code=2)
    run("provider", "add", "bad", "--base-url", "http://127.0.0.1", code=2)
    assert not run("provider", "list").strip()

    url = f"http://127.0.0.1:{server.server_port}/v1"
    run("provider", "add", "loopback", "--dialect", "openai_chat_completions",
        "--base-url", url, "--model", "fixture", "--credential-ref", "none")
    run("provider", "set-default", "loopback")
    assert "Provider discovery available" in run("doctor", "provider", "loopback")
    server.catalog_available = False
    assert "metadata discovery unavailable" in run("doctor", "provider", "loopback")
    server.catalog_available = True
    assert not server.messages
    policy = run("trust", "inspect").strip().split("policy_digest=")[1]
    run("trust", "grant", policy)
    assert "trusted=true" in run("trust")

    expect(completion("first answer λ"))
    first = rows("-p", "first question")
    assert first[-1]["status"] == "completed" and len(server.messages) == 1, first
    assert "first answer λ" in [e.get("delta") for e in first]
    sid = first[0]["session_id"]
    expect(completion(tool="read_file", arguments={"path": source.name}), completion("read ok"))
    second = rows("resume", sid, "-p", "now read the notes")
    assert second[0]["session_id"] == sid and second[-1]["status"] == "completed", second
    assert [e["ok"] for e in second if e["event"] == "tool_executed"] == [True]
    assert len(server.messages) == 2 and not server.responses
    assert "first answer λ" in [m.get("content") for m in server.messages[0]]
    result = server.messages[-1][-1]
    assert result["role"] == "tool" and result["tool_call_id"] == "fixture-call"
    assert "original-value" in result["content"]
    assert json.loads(run("inspect", sid))["turn"] == 2 and sid in run("sessions")

    edit = completion(tool="edit_file", arguments={"path": source.name,
                      "old_text": "original-value", "new_text": "approved-value"})
    expect(edit)
    stopped = rows("-p", "propose edit", code=3)
    assert stopped[-1]["status"] == "approval_required" and source.read_bytes() == before
    assert not any(e["event"] == "tool_executed" for e in stopped)

    def digest(data):
        return hashlib.blake2b(data, digest_size=32).hexdigest()

    preview = ["- original-value", "+ approved-value", "basis " + digest(before),
               "result " + digest(after)]
    expect(edit)
    review("reject wrong digest", preview, wrong=True)
    assert source.read_bytes() == before
    expect(edit, completion("edited"))
    edited = review("apply once", preview)
    assert [e["ok"] for e in edited if e["event"] == "tool_executed"] == [True]
    assert source.read_bytes() == after
    edit_sid = edited[0]["session_id"]
    recovery = json.loads(run("recover", edit_sid, "--confirm", "--json"))
    assert recovery["pending_effects"] == 0 and source.read_bytes() == after
    history = rows("replay", edit_sid)
    assert history[-1]["event"] == "replay_completed" and history[-1]["pending_effects"] == 0
    [receipt] = [json.loads(e["payload"]) for e in history if e.get("kind") == "edit_settled.v1"]
    assert (receipt["path"], receipt["preimage"], receipt["postimage"]) == (
        source.name, digest(before), digest(after))
    assert len(server.messages) == 2, "recovery or replay unexpectedly contacted the model"

    # ping uses only the loopback address. Its interval gives the supervisor
    # a deterministic deadline without relying on a shell or console input.
    for command, limit, timeout in [("whoami.exe", 10000, False), ("ping.exe -n 20 127.0.0.1", 200, True)]:
        expect(completion(tool="run_command", arguments={"command": command, "mode": "pipe"}),
               completion("command observed"))
        events = review("observe a native process", ["$ " + command, f"Command timeout {limit} ms"],
                        timeout_ms=limit)
        assert [e["ok"] for e in events if e["event"] == "tool_executed"] == [not timeout]
        assert f"timed_out={str(timeout).lower()}" in server.messages[-1][-1]["content"]
        journal = rows("replay", events[0]["session_id"])
        [start] = [json.loads(e["payload"]) for e in journal if e.get("kind") == "process_admitted.v1"]
        [end] = [json.loads(e["payload"]) for e in journal if e.get("kind") == "process_result.v1"]
        assert start["timeout_ms"] == limit and start["operation_id"] == end["operation_id"]
        assert end["timed_out"] == timeout and end["cleanup_observed"], end
        assert end["exit_code"] == (-1 if timeout else 0) and journal[-1]["pending_effects"] == 0

    outside = root / "outside"
    outside.write_bytes(b"x")
    expect(completion(tool="edit_file", arguments={"path": "../outside", "old_text": "x", "new_text": "y"}),
           completion("denied"))
    refusal = rows("-p", "reject traversal")
    assert refusal[-1]["status"] == "completed" and not server.responses
    assert not any(e["event"] == "approval_required" or e.get("ok") for e in refusal)
    assert "Denied:" in server.messages[-1][-1]["content"]
    assert outside.read_bytes() == b"x" and source.read_bytes() == after
    # A broken provider stream cannot authorize a partial tool call.
    partial = completion(tool="edit_file", arguments={"path": source.name,
                         "old_text": "approved-value", "new_text": "unapproved-value"})
    expect(partial.split(b"data: [DONE]")[0])
    broken = rows("-p", "incomplete stream", code=6)
    assert broken[-1]["status"] == "uncertain" and not server.responses
    assert not any(e["event"] in ("approval_required", "tool_executed") for e in broken)
    interrupted = broken[0]["session_id"]
    pending = json.loads(run("inspect", interrupted))
    assert pending["status"] == "uncertain" and pending["pending_effects"] == 1
    [op] = pending["pending"]
    assert op["kind"] == "provider" and op["resolvable"]
    acknowledged = json.loads(run("resolve", interrupted, op["operation_id"],
                                  "--acknowledge-unknown", "--json"))
    assert acknowledged["status"] == "acknowledged_not_retried" and len(server.messages) == 1
    assert source.read_bytes() == after
    run("trust", "revoke")
    assert "trusted=false" in run("trust")

    [database] = list(root.rglob("journal.db"))
    with closing(sqlite3.connect(database.as_uri() + "?mode=ro", uri=True)) as db:
        assert db.execute("PRAGMA integrity_check").fetchall() == [("ok",)]
        assert any(sid in line for line in db.iterdump()), "resumed session missing from SQLite"
        assert any(edit_sid in line for line in db.iterdump()), "edit session missing from SQLite"


def main():
    if len(sys.argv) not in (2, 3) or os.name != "nt" or not __debug__:
        raise SystemExit("Run native Windows Python with assertions enabled: windows_cli.py CLI.exe [version]")
    cli = Path(sys.argv[1]).resolve(strict=True)
    original = hashlib.sha256(cli.read_bytes()).digest()
    with tempfile.TemporaryDirectory(prefix="laccolith win ") as tmp, \
            http.server.ThreadingHTTPServer(("127.0.0.1", 0), Provider) as server:
        server.messages, server.responses, server.errors = [], [], []
        server.catalog_available = True
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        try:
            exercise(cli, sys.argv[2] if len(sys.argv) == 3 else None, Path(tmp), server)
        finally:
            server.shutdown()
            thread.join()
    assert hashlib.sha256(cli.read_bytes()).digest() == original, "CLI changed during test"
    print("Windows CLI loopback, approval, process supervision and SQLite replay passed")


if __name__ == "__main__":
    main()
