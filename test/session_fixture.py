"""Exercise session ownership, rewind and cancellation through a real PTY and CLI."""
import fcntl
import http.server
import json
import os
from pathlib import Path
import pty
import re
import select
import signal
import sqlite3
import subprocess
import struct
import sys
import tempfile
import threading
import termios
import time


def progress(label):
    print(f"session fixture: {label}", file=sys.stderr, flush=True)

cli = Path(sys.argv[1]).resolve()
requests = []
offered_tools = []
models = []
started = threading.Event()
release = threading.Event()
silent = threading.Event()
release_silent = threading.Event()
release_preview = threading.Event()
hold_catalog = threading.Event()
catalog_waiting = threading.Event()
release_catalog = threading.Event()


def event(value):
    return b"data: " + json.dumps(value).encode() + b"\n\n"


class Fixture(http.server.BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_GET(self):
        assert self.path == "/v1/models"
        if hold_catalog.is_set():
            catalog_waiting.set()
            release_catalog.wait(10)
            return
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.end_headers()
        self.wfile.write(b'{"data":[{"id":"local","context_length":32000},'
                         b'{"id":"other","input_token_limit":64000,"max_output_tokens":2048}]}')

    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        offered_tools.append({t["function"]["name"] for t in body.get("tools", [])})
        requests.append(body["messages"])
        models.append(body["model"])
        last = body["messages"][-1]
        text = last.get("content", "").split("\n")[0]
        if text == "silent-request":
            silent.set()
            release_silent.wait(15)
            return
        if text == "unexpected-disconnect":
            return
        if text == "model-timeout":
            time.sleep(2)
            return
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.end_headers()
        try:
            if text == "cancel-me":
                delta = {"content": "waiting ", "tool_calls": [{"index": 0, "id": "partial",
                         "type": "function", "function": {"name": "delete_file", "arguments": '{"path":"foo'}}]}
                self.wfile.write(event({"choices": [{"index": 0, "delta": delta}],
                                        "usage": {"prompt_tokens": 21, "completion_tokens": 4}}))
                self.wfile.flush()
                started.set()
                release.wait(10)
            if text in ("timeout-pipe", "timeout-pty"):
                delta = {"tool_calls": [{"index": 0, "id": "slow", "type": "function",
                         "function": {"name": "run_command", "arguments": json.dumps({
                             "command": "sleep 3", "mode": text.split("-")[1]})}}]}
                reason = "tool_calls"
            elif text == "interrupt-command":
                delta = {"tool_calls": [{"index": 0, "id": "interrupt", "type": "function",
                         "function": {"name": "run_command", "arguments": json.dumps({
                             "command": "echo ran >> marker; sleep 1"})}}]}
                reason = "tool_calls"
            elif text in ("native-plan", "advance-plan", "stale-plan"):
                first = text == "native-plan"
                tasks = [{"id": "new" if first else "1", "title": "Inspect module",
                          "status": "in_progress" if first else "completed"},
                         {"id": "new" if first else "2", "title": "Implement change",
                          "status": "pending" if first else "in_progress"}]
                args = {"revision": "1" if text == "advance-plan" else "0", "tasks": tasks}
                delta = {"tool_calls": [{"index": 0, "id": f"plan-{len(requests)}", "type": "function",
                         "function": {"name": "update_plan", "arguments": json.dumps(args)}}]}
                reason = "tool_calls"
            elif last["role"] == "tool" and text.startswith('{"revision":'):
                delta = {"content": "plan recorded"}
                reason = "stop"
            elif text == "plan-ui":
                delta = {"content": "## Plan\n- [x] Inspect files\n- [-] Fix renderer\n- [ ] Run tests"}
                reason = "stop"
            elif text == "plan-done":
                delta = {"content": "## Plan\n- [x] Inspect files\n- [x] Fix renderer\n- [x] Run tests"}
                reason = "stop"
            elif text == "read-parity":
                delta = {"tool_calls": [{"index": 0, "id": f"parity-{len(requests)}", "type": "function",
                    "function": {"name": "read_file", "arguments": '{"path":"foo"}'}}]}
                reason = "tool_calls"
            elif text == "echo-secrets":
                self.wfile.write(event({"choices": [{"index": 0, "delta": {"content": "Authorization: Bea"}}]}))
                delta = {"content": "rer PlantedMarker1234\n"}
                reason = "stop"
            elif text == "stream-preview":
                for part in ["Safe preview AKIAPLANTED", "TEST12345\nAuthorization: Bea"]:
                    self.wfile.write(event({"choices": [{"index": 0, "delta": {"content": part}}]}))
                    self.wfile.flush()
                    # Prove a preview arrives before the provider finishes.
                    if part.startswith("Safe"):
                        release_preview.wait(10)
                    time.sleep(.09)
                parts = ["rer PlantedMarker1234\n"] + ["word "] * 100
                self.wfile.write(b"".join(event({"choices": [{"index": 0, "delta": {"content": part}}]})
                                          for part in parts))
                delta = {"content": "stream-end"}
                reason = "stop"
            elif text == "update-file":
                delta = {"tool_calls": [{"index": 0, "id": f"update-{len(requests)}", "type": "function",
                         "function": {"name": "edit_file", "arguments": json.dumps({
                         "path": "file.txt", "old_text": "start", "new_text": "next start"})}}]}
                reason = "tool_calls"
            elif text in ("repeat", "change-command", "shell-syntax", "repeat-pty", "edit-twice", "cross-file"):
                if text in ("edit-twice", "cross-file"):
                    tools = [("edit_file", {"path": "file.txt", "old_text": "start", "new_text": "second"}),
                             ("edit_file", {"path": "file.txt" if text == "edit-twice" else "other.txt",
                                            "old_text": "second", "new_text": "end"})]
                else:
                    changed = {"change-command": "echo exact extra", "shell-syntax": "echo exact; echo extra"}
                    tools = [("run_command", {"command": "echo exact"}),
                             ("run_command", {"command": changed.get(text, "echo exact"),
                                              "mode": "pty" if text == "repeat-pty" else "pipe"})]
                delta = {"tool_calls": [{"index": i, "id": f"call-{len(requests)}-{i}", "type": "function",
                         "function": {"name": tool, "arguments": json.dumps(args)}}
                         for i, (tool, args) in enumerate(tools)]}
                reason = "tool_calls"
            elif text == "approval":
                delta = {"tool_calls": [{"index": 0, "id": "need-grant", "type": "function",
                         "function": {"name": "delete_file", "arguments": '{"path":"foo"}'}}]}
                reason = "tool_calls"
            elif text == "discard-this-turn":
                delta = {"tool_calls": [{"index": 0, "id": "old-read", "type": "function",
                         "function": {"name": "read_file", "arguments": '{"path":"foo"}'}}]}
                reason = "tool_calls"
            else:
                delta = {"content": "answer for " + text}
                reason = "stop"
            self.wfile.write(event({"choices": [{"index": 0, "delta": delta}]}))
            self.wfile.write(event({"choices": [{"index": 0, "delta": {}, "finish_reason": reason}]}))
            if text == "show-usage":
                self.wfile.write(event({"choices": [], "usage": {"prompt_tokens": 21,
                    "completion_tokens": 4, "prompt_tokens_details": {"cached_tokens": 15}}}))
            self.wfile.write(b"data: [DONE]\n\n")
        except (BrokenPipeError, ConnectionResetError):
            pass


BEGIN_FRAME = b"\x1b[?2026h"
END_FRAME = b"\x1b[?2026l"
POSITION = re.compile(rb"\x1b\[(\d+);(\d+)H")


class Terminal:
    def __init__(self, opts, *args, size=(80, 24), executable=cli):
        self.master, slave = pty.openpty()
        fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", size[1], size[0], 0, 0))
        self.process = subprocess.Popen([executable, *args], stdin=slave, stdout=slave, stderr=slave, **opts)
        os.close(slave)
        flags = fcntl.fcntl(self.master, fcntl.F_GETFL)
        fcntl.fcntl(self.master, fcntl.F_SETFL, flags | os.O_NONBLOCK)
        self.buf = b""
        self.trace = bytearray()
        self.consumed = 0
        self.screen = []
        self.last_write = b""

    def resize(self, width, height):
        fcntl.ioctl(self.master, termios.TIOCSWINSZ, struct.pack("HHHH", height, width, 0, 0))

    def project(self, frame):
        # The main renderer only replaces whole rows, preserving ANSI styling.
        # Validate the wire format independently of the expected screen text.
        self.last_write = frame
        if frame.startswith(b"\x1b[H\x1b[2J"):
            self.screen = frame[7:].split(b"\r\n")
        elif frame.startswith(b"\x1b[H"):
            self.screen = frame[3:].split(b"\r\n")
            assert all(row.startswith(b"\x1b[2K") for row in self.screen), frame
        else:
            positions = list(POSITION.finditer(frame))
            assert positions and positions[0].start() == 0 and self.screen, frame
            for i, match in enumerate(positions):
                row, col = map(int, match.groups())
                assert 1 <= row <= len(self.screen), frame
                end = positions[i + 1].start() if i + 1 < len(positions) else len(frame)
                content = frame[match.end():end]
                if content:
                    assert col == 1 and content.startswith(b"\x1b[2K") and b"\n" not in content, frame
                    self.screen[row - 1] = content
                else:
                    assert end == len(frame) and row == len(self.screen), frame

    def _drain(self):
        while select.select([self.master], [], [], 0)[0]:
            try:
                chunk = os.read(self.master, 65536)
            except BlockingIOError:
                break
            if not chunk:
                break
            self.buf += chunk

    def send(self, keys):
        deadline = time.monotonic() + 20
        while keys:
            remaining = deadline - time.monotonic()
            assert remaining > 0, ("PTY send timeout", len(keys), self.buf[-1500:])
            readable, writable, _ = select.select([self.master], [self.master], [], min(remaining, 0.1))
            if readable:
                self._drain()
            if writable:
                try:
                    count = os.write(self.master, keys[:4096])
                    keys = keys[count:]
                except BlockingIOError:
                    pass

    def wait(self, needle, timeout=10):
        until = time.monotonic() + timeout
        while needle not in self.buf:
            remaining = until - time.monotonic()
            assert remaining > 0 and select.select([self.master], [], [], remaining)[0], (needle, self.buf[-1500:])
            try:
                self.buf += os.read(self.master, 16384)
            except OSError as ex:
                raise AssertionError(self.buf[-1500:]) from ex
        prefix, self.buf = self.buf.split(needle, 1)
        self.trace.extend(prefix + needle)
        while (end := self.trace.find(END_FRAME, self.consumed)) >= 0:
            start = self.trace.find(BEGIN_FRAME, self.consumed, end)
            assert start >= 0
            self.project(bytes(self.trace[start + len(BEGIN_FRAME):end]))
            self.consumed = end + len(END_FRAME)

    def close(self):
        try:
            if self.process.poll() is None:
                self.send(b"\x03")
            deadline = time.monotonic() + 10
            while self.process.poll() is None:
                if time.monotonic() >= deadline:
                    raise AssertionError(self.buf[-1500:])
                if select.select([self.master], [], [], 0.05)[0]:
                    try:
                        self.buf += os.read(self.master, 65536)
                    except OSError:
                        break
            assert self.process.wait(timeout=1) == 0
        finally:
            if self.process.poll() is None:
                self.process.kill()
                self.process.wait()
            os.close(self.master)


with tempfile.TemporaryDirectory() as home, http.server.ThreadingHTTPServer(("127.0.0.1", 0), Fixture) as server:
    threading.Thread(target=server.serve_forever, daemon=True).start()
    cwd = Path(home, "repo").resolve()
    cwd.mkdir()
    (cwd / "foo").write_text("old-tool-result")
    env = {"HOME": home, "TMPDIR": home, "PATH": os.environ["PATH"], "NO_PROXY": "*", "TERM": "xterm"}
    opts = dict(cwd=cwd, env=env)

    # Force both PTY queues past capacity: the peer writes a large frame
    # before consuming the paste. A write-only driver deadlocks here.
    peer = Terminal(opts, "-c", """
import os, tty
tty.setraw(0)
os.write(1, b'ready')
frame = b'x' * 131072 + b'frame-end'
while frame:
    frame = frame[os.write(1, frame):]
expected = b'abcdefgh' * 16384
while expected:
    chunk = os.read(0, 4096)
    assert chunk and expected.startswith(chunk)
    expected = expected[len(chunk):]
os.write(1, b'paste-complete')
assert os.read(0, 1) == bytes([3])
""", executable=sys.executable)
    try:
        peer.wait(b"ready")
        peer.send(b"abcdefgh" * 16384)
        peer.wait(b"frame-end")
        peer.wait(b"paste-complete")
    finally:
        peer.close()
    progress("bidirectional PTY backpressure passed")

    def run(*args, code=0):
        proc = subprocess.Popen([cli, *args], text=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                                start_new_session=True, **opts)
        try:
            stdout, stderr = proc.communicate(timeout=10)
        except subprocess.TimeoutExpired:
            try:
                os.killpg(proc.pid, signal.SIGKILL)
            except ProcessLookupError:
                pass
            stdout, stderr = proc.communicate(timeout=5)
            raise AssertionError(("command timeout", args, stdout, stderr))
        assert proc.returncode == code, (args, proc.returncode, stdout, stderr)
        return stdout

    def rows(*args, code=0):
        return [json.loads(line) for line in run(*args, code=code).splitlines()]

    run("provider", "add", "local", "--dialect", "openai_chat_completions", "--model", "local",
        "--base-url", f"http://127.0.0.1:{server.server_port}/v1", "--credential-ref", "none")
    env.update(LACCOLITH_MODEL_TIMEOUT_MS="1750", LACCOLITH_COMMAND_TIMEOUT_MS="3050")
    assert "model 1750 ms · command 3050 ms" in run("doctor")
    assert "model 1750 ms · command 3050 ms" in run("--capabilities")
    assert "model 123 ms · command 456 ms" in run("--model-timeout-ms", "123", "doctor", "--command-timeout-ms", "456")
    env["LACCOLITH_MODEL_TIMEOUT_MS"] = "bad"
    run("-p", "never-dispatched", "--json", code=2)
    assert "model 27 ms · command 3050 ms" in run("doctor", "--model-timeout-ms", "27")
    env.pop("LACCOLITH_MODEL_TIMEOUT_MS")
    env["LACCOLITH_COMMAND_TIMEOUT_MS"] = "0"
    run("-p", "never-dispatched", "--json", code=2)
    env.pop("LACCOLITH_COMMAND_TIMEOUT_MS")
    assert not requests

    # A rollback-journal writer prevents enabling WAL. Initialization must
    # fail before the CLI accepts work, and a later clean open can recover.
    run("sessions")
    [journal_path] = Path(home, ".local", "state", "laccolith").glob("*/journal.db")
    writer = sqlite3.connect(journal_path)
    try:
        assert writer.execute("PRAGMA journal_mode=DELETE").fetchone() == ("delete",)
        writer.execute("BEGIN IMMEDIATE")
        unavailable = json.loads(run("replay", "--json", code=6))
        assert unavailable == dict(schema_version=1, event="storage_unavailable",
                                   status="incomplete", exit_code=6), unavailable
    finally:
        writer.close()
    run("sessions")
    with sqlite3.connect(journal_path) as reopened:
        assert reopened.execute("PRAGMA journal_mode").fetchone() == ("wal",)
    reopened.close()
    progress("storage initialization refusal and WAL recovery passed")

    # Neither initial discovery nor an explicit refresh may strand the user
    # in raw mode when the catalog endpoint accepts but sends no headers.
    hold_catalog.set()
    catalog_cwd = Path(home, "catalog-only")
    catalog_cwd.mkdir()
    catalog_env = dict(env, XDG_STATE_HOME=str(Path(home, "catalog-state")))
    catalog_ui = Terminal(dict(cwd=catalog_cwd, env=catalog_env))
    try:
        assert catalog_waiting.wait(5)
        catalog_ui.wait(b"Loading models")
        catalog_ui.resize(90, 24)
        catalog_ui.wait(b"Loading models")
        catalog_ui.send(b"\x03")
        catalog_ui.wait(b"Model discovery cancelled", timeout=2)
        catalog_waiting.clear()
        catalog_ui.send(b"/models\r")
        assert catalog_waiting.wait(5)
        catalog_ui.wait(b"Loading models")
        catalog_ui.send(b"\x1b")
        catalog_ui.wait(b"Model refresh cancelled", timeout=2)
        hold_catalog.clear()
        catalog_ui.send(b"/models\r")
        catalog_ui.wait(b"Select a model", timeout=3)
        catalog_ui.send(b"other\r")
        catalog_ui.wait(b"Switched model to other")
        assert not requests
    finally:
        hold_catalog.clear()
        release_catalog.set()
        catalog_ui.close()
    # Dropping a PTY during a silent lookup must also cancel and join
    # the worker. There is no further input to wake a forgotten poll loop.
    hold_catalog.set()
    release_catalog.clear()
    catalog_waiting.clear()
    dropped = Terminal(dict(cwd=catalog_cwd, env=catalog_env), "tui")
    try:
        assert catalog_waiting.wait(5)
        dropped.wait(b"Loading models")
        os.close(dropped.master)
        dropped.master = None
        assert dropped.process.wait(timeout=3) == 6, dropped.process.returncode
    finally:
        if dropped.master is not None:
            os.close(dropped.master)
        if dropped.process.poll() is None:
            dropped.process.kill()
            dropped.process.wait()
        hold_catalog.clear()
        release_catalog.set()
    assert not requests
    progress("silent startup and catalog refresh, resize, cancellation and retry passed")

    # A file mention never grants workspace disclosure. Redacted data is
    # withheld on both live continuations and history re-use after revocation.
    (cwd / "report.txt").write_text("trusted-only\nAPI_TOKEN=PlantedMarker1234\n")
    assert "trusted=false" in run("trust", "inspect")
    rows("-p", "first launch", "--json")
    assert "trusted=true" in run("trust", "inspect")
    assert {"read_file", "edit_file", "run_command", "update_plan"} <= offered_tools[-1]
    for flag in ("--model-timeout-ms", "--command-timeout-ms"):
        rows("-p", flag, "--json")
        assert requests[-1][-1]["content"].startswith(flag)
    before = len(requests)
    timed_out = rows("--model-timeout-ms", "150", "-p", "model-timeout", "--json", code=6)
    assert any(e["event"] == "uncertain_disconnect" and "timed out after 150 ms" in e["message"]
               for e in timed_out), timed_out
    timeout_sid = timed_out[0]["session_id"]
    assert json.loads(run("inspect", timeout_sid))["pending_effects"] == 1
    rows("resume", timeout_sid, "-p", "do not retry", "--json", code=6)
    assert len(requests) == before + 1
    run("trust", "revoke")
    before = len(requests)
    rows("-p", "attach @report.txt", "--json", code=3)
    assert len(requests) == before and "trusted=false" in run("trust", "inspect")
    run("trust", "grant", run("trust").strip().split("policy_digest=")[1])
    protected = rows("-p", "attach @report.txt", "--json")[0]["session_id"]
    assert "trusted-only" in json.dumps(requests[-1]) and "PlantedMarker" not in json.dumps(requests[-1])
    assert "PlantedMarker" not in run("replay", protected, "--json")
    run("provider", "add", "second", "--dialect", "openai_chat_completions", "--model", "local",
        "--base-url", f"http://127.0.0.1:{server.server_port}/v1", "--credential-ref", "none")
    run("provider", "set-default", "second")
    before = len(requests)
    rows("reexecute", protected, "--confirm", "--json", code=3)
    assert len(requests) == before
    rows("resume", protected, "-p", "new-route", "--json")
    assert "trusted-only" not in json.dumps(requests[-1])
    env["FIXTURE_KEY"] = "CredentialOne"
    run("provider", "add", "keyed", "--dialect", "openai_chat_completions", "--model", "local",
        "--base-url", f"http://127.0.0.1:{server.server_port}/v1", "--credential-ref", "env:FIXTURE_KEY")
    run("provider", "set-default", "keyed")
    principal = rows("-p", "key-principal-one", "--json")[0]["session_id"]
    env["FIXTURE_KEY"] = "CredentialTwo"
    rows("resume", principal, "-p", "key-principal-two", "--json")
    assert "key-principal-one" not in json.dumps(requests[-1])
    assert "CredentialOne" not in run("replay", principal, "--json")
    run("provider", "set-default", "local")
    scoped = rows("-p", "discard-this-turn", "--json")[0]["session_id"]
    run("trust", "revoke")
    before = len(requests)
    rows("reexecute", scoped, "--confirm", "--json", code=3)
    assert len(requests) == before
    rows("resume", scoped, "-p", "untrusted", "--json")
    assert "old-tool-result" not in json.dumps(requests[-1])
    run("trust", "grant", run("trust").strip().split("policy_digest=")[1])
    rows("resume", scoped, "-p", "regranted", "--json")
    assert "old-tool-result" not in json.dumps(requests[-1])
    leaked = rows("-p", "echo-secrets", "--json")
    assert "PlantedMarker" not in json.dumps(leaked) + run("replay", leaked[0]["session_id"], "--json")
    # Always applies only to the advertised, reviewed scope. It is not
    # reconstructed from journal entries or copied into a new live session.
    def review(prompt, replies, code, resume=None):
        seen = []
        command = [cli, "-p", prompt, "--json", "--review"]
        if resume is not None:
            command = [cli, "resume", resume, "-p", prompt, "--json", "--review"]
        with subprocess.Popen(command, stdin=subprocess.PIPE,
                              stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, **opts) as p:
            try:
                for line in p.stdout:
                    row = json.loads(line)
                    seen.append(row)
                    if row["event"] == "approval_required":
                        choice = replies.pop(0)
                        if choice == "always":
                            assert row["always_scope"], row
                        p.stdin.write(choice + " " + row["digest"] + "\n")
                        p.stdin.flush()
                assert p.wait(timeout=10) == code and not replies, (p.stderr.read(), seen)
            finally:
                if p.poll() is None:
                    p.kill()
                    p.wait()
        return seen

    def proposals(seen):
        return [e for e in seen if e["event"] == "approval_required"]

    def check_timeout(sid, origin, is_pty, limit):
        journal = rows("replay", sid, "--json")
        [admission] = [json.loads(r["payload"]) for r in journal if r.get("kind") == "process_admitted.v1"]
        [result] = [json.loads(r["payload"]) for r in journal if r.get("kind") == "process_result.v1"]
        assert (admission["origin"], admission["pty"], admission["timeout_ms"]) == (origin, is_pty, limit)
        assert result["operation_id"] == admission["operation_id"]
        assert result["timed_out"] and result["cleanup_observed"], result
        assert json.loads(run("inspect", sid))["pending_effects"] == 0

    env["LACCOLITH_COMMAND_TIMEOUT_MS"] = "125"
    for mode in ("pipe", "pty"):
        slow = review("timeout-" + mode, ["approve"], 0)
        assert "Command timeout 125 ms" in proposals(slow)[0]["preview"]
        assert [r["ok"] for r in slow if r["event"] == "tool_executed"] == [False]
        assert "timed_out=true" in requests[-1][-1]["content"]
        check_timeout(slow[0]["session_id"], "model", mode == "pty", 125)
    shell_sid = rows("-p", "shell test", "--json")[0]["session_id"]
    shell = Terminal(opts, "resume", shell_sid, "--command-timeout-ms", "175")
    try:
        shell.wait(b"Resumed session")
        shell.send(b"!sleep 3\r")
        shell.wait(b"timed out")
    finally:
        shell.close()
        env.pop("LACCOLITH_COMMAND_TIMEOUT_MS")
    check_timeout(shell_sid, "local", False, 175)
    progress("model and command deadlines, overrides, shell and PTY cleanup passed")

    # An explicit stop after command admission must wait for the native
    # process group result, stop the rest of the turn and preserve earlier effects.
    command_sid = rows("-p", "cancel commands", "--json")[0]["session_id"]
    before = len(requests)
    command_ui = Terminal(opts, "resume", command_sid)
    try:
        command_ui.wait(b"Resumed session")
        command_ui.send(b"!sleep 10\r")
        command_ui.wait(b"Running command")
        command_ui.resize(96, 28)
        command_ui.wait(b"Running command")
        command_ui.send(b"\x03")
        command_ui.wait(b"Command cancelled", timeout=2)
        command_ui.send(b"timeout-pty\r")
        command_ui.wait(b"[y] Allow once")
        command_ui.send(b"y")
        command_ui.wait(b"Running command")
        command_ui.send(b"\x1b")
        command_ui.wait(b"cancelled", timeout=2)
        command_ui.send(b"after-command-cancel\r")
        command_ui.wait(b"completed", timeout=4)
    finally:
        command_ui.close()
    assert len(requests) == before + 2 and "timeout-pty" not in json.dumps(requests[-1])
    command_rows = rows("replay", command_sid, "--json")
    admissions = [json.loads(r["payload"]) for r in command_rows if r.get("kind") == "process_admitted.v1"]
    stops = [json.loads(r["payload"]) for r in command_rows if r.get("kind") == "process_cancelled.v1"]
    assert [(a["origin"], a["pty"]) for a in admissions] == [("local", False), ("model", True)]
    assert [a["operation_id"] for a in admissions] == [r["operation_id"] for r in stops]
    assert all(r["cleanup_observed"] and not r["timed_out"] and r["exit_code"] == -1 for r in stops)
    assert json.loads(run("inspect", command_sid))["pending_effects"] == 0
    progress("approved PTY and local command cancellation, restart and no continuation passed")

    before = len(requests)
    with subprocess.Popen([cli, "-p", "timeout-pipe", "--json", "--review"],
                          stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                          text=True, **opts) as child:
        try:
            command_id = json.loads(child.stdout.readline())["session_id"]
            proposal = next(row for row in map(json.loads, child.stdout)
                            if row["event"] == "approval_required")
            child.stdin.write("approve " + proposal["digest"] + "\n")
            child.stdin.flush()
            limit = time.monotonic() + 2
            while time.monotonic() < limit:
                if any(r.get("kind") == "process_admitted.v1"
                       for r in rows("replay", command_id, "--json")):
                    break
                time.sleep(0.01)
            else:
                raise AssertionError("approved process did not start")
            child.send_signal(signal.SIGINT)
            output, error = child.communicate(timeout=3)
            assert child.returncode == 5, (output, error)
            result = json.loads(output.splitlines()[-1])
            assert result["status"] == "cancelled" and "provider_outcome" not in result
        finally:
            if child.poll() is None:
                child.kill()
                child.wait()
    assert len(requests) == before + 1
    assert json.loads(run("inspect", command_id))["pending_effects"] == 0
    [stopped] = [json.loads(r["payload"]) for r in rows("replay", command_id, "--json")
                 if r.get("kind") == "process_cancelled.v1"]
    assert stopped["cleanup_observed"] and not stopped["timed_out"]
    progress("headless SIGINT after command admission, cleanup and stopped turn passed")

    seen = review("repeat", ["always"], 0)
    assert "Command timeout 600000 ms" in proposals(seen)[0]["preview"]
    assert len(proposals(seen)) == 1 and sum(e["event"] == "tool_executed" for e in seen) == 2
    assert any(e["event"] == "approval_reused" for e in seen)
    repeat_sid = seen[0]["session_id"]
    assert "approval_reused.v1" in run("replay", repeat_sid, "--json")
    rows("resume", repeat_sid, "-p", "repeat", "--json", code=3)
    resumed = review("repeat", ["approve", "approve"], 0, resume=repeat_sid)
    assert len(proposals(resumed)) == 2 and sum(e["event"] == "tool_executed" for e in resumed) == 2
    assert any(e["event"] == "turn_completed" for e in resumed)
    assert json.loads(run("inspect", repeat_sid))["phase"] == "completed"
    assert len(proposals(review("repeat", ["approve", "approve"], 0))) == 2
    for prompt in ("change-command", "repeat-pty", "shell-syntax", "cross-file"):
        (cwd / "file.txt").write_text("start")
        (cwd / "other.txt").write_text("second")
        prompts = proposals(review(prompt, ["always", "wrong"], 3))
        assert len(prompts) == 2 and (cwd / "other.txt").read_text() == "second"
        if prompt == "shell-syntax":
            assert prompts[-1]["always_scope"] is None
    (cwd / "file.txt").write_text("start")
    assert len(proposals(review("edit-twice", ["always"], 0))) == 1
    assert (cwd / "file.txt").read_text() == "end"
    assert proposals(review("approval", ["wrong"], 3))[0]["always_scope"] is None

    # Same read-tool script through headless JSON and a real TUI. Compare
    # ordered journal kinds, terminal state and admitted tool outcomes.
    headless_sid = rows("-p", "begin-parity", "--json")[0]["session_id"]
    rows("resume", headless_sid, "-p", "read-parity", "--json")
    headless_entries = rows("replay", headless_sid, "--json")
    headless_kinds = [row["kind"] for row in headless_entries if row["event"] == "replay_entry"]
    headless_effects = [json.loads(row["payload"]) for row in headless_entries
                        if row.get("kind") == "effect_admitted.v1"]
    assert len(headless_effects) == 1
    progress("headless parity completed")
    parity_sid = rows("-p", "begin-parity", "--json")[0]["session_id"]
    parity_tui = Terminal(opts, "resume", parity_sid, size=(40, 12))
    try:
        parity_tui.wait(b"Resumed session")
        parity_tui.wait(b"ctx ?/32k")
        parity_tui.send(b"read-parity\r")
        parity_tui.wait(b"completed")
    finally:
        parity_tui.close()
    progress("TUI parity completed")
    tui_entries = rows("replay", parity_sid, "--json")
    tui_kinds = [row["kind"] for row in tui_entries if row["event"] == "replay_entry"]
    [tui_state] = rows("inspect", parity_sid)
    tui_effects = [json.loads(row["payload"]) for row in tui_entries
                   if row.get("kind") == "effect_admitted.v1"]
    exchanges = [json.loads(row["payload"]) for row in tui_entries
                 if row.get("kind") == "tool_exchange"]
    assert headless_kinds == tui_kinds, (headless_kinds, tui_kinds)
    assert tui_state["phase"] == "completed" and tui_state["pending_effects"] == 0
    assert len(tui_effects) == len(exchanges) == 1
    assert exchanges[0]["tool"] == "read_file" and "old-tool-result" in exchanges[0]["result"]
    progress("parity receipts completed")
    replay_before = len(requests)
    rows("replay", parity_sid, "--json")
    assert len(requests) == replay_before

    # Wait for a new synchronized write, then inspect the entire visible
    # screen, including retained rows from earlier writes consumed by wait().
    def next_frame(ui):
        ui.wait(BEGIN_FRAME)
        ui.wait(END_FRAME)
        return b"\r\n".join(ui.screen)

    ui = Terminal(opts, "resume", parity_sid)
    try:
        while b"\x1b[?2026h" not in ui.buf:
            assert select.select([ui.master], [], [], 5)[0]
            ui.buf += os.read(ui.master, 65536)
        assert b"\x1b[?1000h" in ui.buf and b"\x1b[?1006h" in ui.buf
        assert b"\x1b[?1003h" not in ui.buf and b"\x1b[?1002h" not in ui.buf
        initial = next_frame(ui)
        assert b"1 command" in initial
        assert ui.last_write.startswith(b"\x1b[H") and len(ui.screen) == 24
        ui.resize(30, 9)
        assert b"Resize to 34x10" in next_frame(ui)
        assert ui.last_write.startswith(b"\x1b[H\x1b[2J")
        for width, height in [(52, 12), (80, 12), (80, 24)]:
            ui.resize(width, height)
            resized = next_frame(ui)
            assert ui.last_write.startswith(b"\x1b[H") and len(ui.screen) == height
            assert b"1 command" in resized
        ui.send(b"\x1b[<35;20;2M")
        assert not select.select([ui.master], [], [], .18)[0], "idle pointer repainted the screen"
        ui.send(b"\x0f")
        recorded = next_frame(ui)
        assert b"Recorded result" in recorded and b"old-tool-result" in recorded
        ui.send(b"qplan-ui\r")
        ui.wait(b"completed")
        assert "update_plan" in offered_tools[-1] and "## Plan" not in requests[-1][0]["content"]
        ui.send(b"draft")
        draft = next_frame(ui)
        assert b"Fix renderer" in draft.split(b"\r\n")[1] and b"1/3" in draft
        assert ui.last_write.count(b"\x1b[2K") == 1 and b"draft_" in ui.last_write
        assert len(ui.last_write) < len(draft) // 2 and b"Fix renderer" not in ui.last_write
        progress(f"composer update wrote {len(ui.last_write)} bytes for a {len(draft) + 3}-byte frame")
        ui.send(b"\x1b[<0;5;2M")
        plan = next_frame(ui)
        assert b"Assistant checklist" in plan and b"Run tests" in plan
        ui.send(b"\x1b")
        assert b"draft_" in next_frame(ui)
        ui.send(b"\x7f"*5 + b"plan-done\r")
        ui.wait(b"completed")
        ui.send(b"\x14")
        assert b"3/3" in next_frame(ui)
        ui.send(b"q/rewind\r")
        ui.wait(b"Rewound")
        ui.send(b"\x14")
        assert b"1/3" in next_frame(ui)
        ui.send(b"qread-parity\r")
        ui.wait(b"completed")
        ui.send(b"\x0f")
        read = next_frame(ui)
        assert b"File contents" in read and b"1 | " in read and b"old-tool-result" in read
        ui.send(b"qattach @report.txt\r")
        ui.wait(b"completed")
        ui.send(b"\x0f")
        attachment = next_frame(ui)
        assert b"trusted-only" in attachment and b"[REDACTED]" in attachment
        assert b"PlantedMarker" not in attachment
        ui.send(b"q!cat report.txt; echo issue >&2; exit 7\r")
        ui.wait(b"Command failed")
        ui.send(b"\x0f")
        result = next_frame(ui)
        assert all(s in result for s in [b"exit=7", b"stdout", b"stderr", b"issue", b"[REDACTED]"])
        assert b"PlantedMarker" not in result
        ui.send(b"q!head -c 12000 /dev/zero | tr '\\0' a; echo END_OF_CAPTURE\r")
        ui.wait(b"Command finished")
        ui.send(b"\x0fG")
        assert b"END_OF_CAPTURE" in next_frame(ui)
        (cwd / "file.txt").write_text("start")
        ui.send(b"qupdate-file\r")
        ui.wait(b"[y] Allow once")
        ui.wait(END_FRAME)
        ui.send(b"\x0f")
        assert not ui.buf and not select.select([ui.master], [], [], .18)[0]
        assert b"Approval required" in b"\r\n".join(ui.screen)
        ui.send(b"y")
        ui.wait(b"completed")
        ui.send(b"\x0f")
        diff = next_frame(ui)
        assert b"Applied diff" in diff and b"- start" in diff and b"+ next start" in diff
        ui.send(b"qupdate-file\r")
        ui.wait(b"[y] Allow once")
        ui.send(b"nkeep current file\r")
        ui.wait(b"completed")
        ui.send(b"\x0f")
        denied = next_frame(ui)
        assert b"keep current file" in denied and b"Applied diff" not in denied
        assert (cwd / "file.txt").read_text() == "next start"
    finally:
        ui.close()
    progress("pinned plan, replay, local streams, spill, edit result and denial passed")

    # Retained command metadata must be useful after restart, even if the
    # separate spill artifact is no longer available. Never re-run the command.
    capture_sid = rows("-p", "capture-seed", "--json")[0]["session_id"]
    ui = Terminal(opts, "resume", capture_sid, size=(110, 30))
    try:
        ui.wait(b"Resumed session")
        for command in (b"laccolith-no-such-process", b"sh -c 'exit 127'"):
            ui.send(b"!" + command + b"\r")
            ui.wait(b"Command failed")
        ui.send(b"!printf '%070000d' 0; printf 'API_TOKEN=PlantedMarker1234' >&2\r")
        ui.wait(b"Command finished")
    finally:
        ui.close()
    before = len(requests)

    def retained():
        [report] = rows("inspect", capture_sid)
        assert "PlantedMarker" not in json.dumps(report)
        return report["command_outputs"]

    missing, exited, clipped = retained()
    assert missing["launch"] == "missing" and exited["launch"] == "executed" and exited["exit_code"] == 127
    assert exited["redacted_cas"] is None and not exited["truncated"]
    assert clipped["status"] == "retained" and clipped["spill_status"] == "available" and clipped["truncated"]
    ref = clipped["redacted_cas"]
    assert len(ref) == 64 and clipped["stdout_omitted"] == 4464 and clipped["stderr_omitted"] == 0
    assert clipped["preview_stdout_omitted"] == 61440 and clipped["preview_stderr_omitted"] == 0
    ui = Terminal(opts, "resume", capture_sid, size=(110, 30))
    try:
        ui.wait(b"Resumed session")
        ui.send(b"\x0f\r")
        result = next_frame(ui)
        for item in (b"launch=executed", b"4464 stdout bytes omitted", b"61440 stdout bytes omitted", ref.encode()):
            assert item in result, (item, result)
        assert b"PlantedMarker" not in result
        ui.send(b"q\x1b[A")
        assert b"launch=executed" in next_frame(ui)
        ui.send(b"\x1b[A")
        assert b"launch=missing" in next_frame(ui)
    finally:
        ui.close()
    [capture_db] = Path(home, ".local", "state", "laccolith").glob("*/journal.db")
    with sqlite3.connect(capture_db) as conn:
        [body] = conn.execute("SELECT content FROM cas_artifacts WHERE digest=?", (ref,)).fetchone()
        assert "PlantedMarker" not in body and "[REDACTED]" in body
        conn.execute("UPDATE cas_artifacts SET content='damaged' WHERE digest=?", (ref,))
        conn.commit()
        assert retained()[-1]["spill_status"] == "unavailable"
        conn.execute("DELETE FROM cas_artifacts WHERE digest=?", (ref,))
        conn.commit()
        assert retained()[-1]["spill_status"] == "unavailable"
        conn.execute("DELETE FROM inspection_pins WHERE id=?", (clipped["id"],))
        conn.commit()
        assert retained()[-1] == {"id": clipped["id"], "status": "unavailable"}
    assert len(requests) == before
    progress("restored command launch, native and preview loss, redacted spill and missing output passed")

    native_sid = rows("-p", "plan-seed", "--json")[0]["session_id"]
    (cwd / "file.txt").write_text("start")
    ui = Terminal(opts, "resume", native_sid)
    try:
        ui.wait(b"Resumed session")
        for prompt in (b"native-plan", b"read-parity", b"stale-plan", b"advance-plan"):
            ui.send(prompt + b"\r")
            ui.wait(b"completed")
            if prompt == b"stale-plan":
                assert "Stale plan revision" in requests[-1][-1]["content"]
        ui.send(b"\x14")
        plan = next_frame(ui)
        assert b"1/2 done" in plan and b"1 result" in plan and b"r2" in plan, plan
        ui.send(b"r")
        ui.wait(b"Review active")
        ui.send(b"q/verify\r")
        ui.wait(b"Execution paused")
    finally:
        ui.close()
    run("reexecute", native_sid, "--confirm", "--json", code=2)
    ui = Terminal(opts, "resume", native_sid)
    try:
        ui.wait(b"Resumed session")
        ui.send(b"\x0b/verify\r")
        ui.wait(b"Execution paused")
        assert not any(e.get("kind", "").startswith("verification_")
                       for e in rows("replay", native_sid, "--json"))
        ui.send(b"!touch review-leak\r")
        ui.wait(b"Execution paused")
        ui.send(b"update-file\r")
        ui.wait(b"completed")
        assert "Plan review active" in requests[-1][-1]["content"]
        assert not (cwd / "review-leak").exists() and (cwd / "file.txt").read_text() == "start"
        ui.send(b"\x14A")
        ui.wait(b"Review ended")
        ui.send(b"qupdate-file\r")
        ui.wait(b"[y] Allow once")
        ui.send(b"y")
        ui.wait(b"completed")
        ui.send(b"!cat report.txt; echo task-err >&2\r")
        ui.wait(b"Command finished")
        ui.send(b"/verify\r")
        # Progress and the final badge share a prefix. Wait for the actual
        # outcome before opening the inspector.
        ui.wait(b"(exit=", timeout=30)
        ui.send(b"\x14")
        plan = next_frame(ui)
        assert b"4 results" in plan and b"1 check" in plan, plan
        ui.send(b"aReview documentation\r")
        ui.wait(b"r5")
        ui.send(b"K")
        ui.wait(b"r6")
        ui.send(b"x")
        ui.wait(b"r7")
    finally:
        ui.close()
    before = len(requests)
    ui = Terminal(opts, "resume", native_sid)
    try:
        ui.wait(b"Resumed session")
        ui.send(b"\x14")
        plan = next_frame(ui)
        assert plan.index(b"#1") < plan.index(b"#3") < plan.index(b"#2") and b"Skipped" in plan
        ui.send(b"\r")
        check = next_frame(ui)
        assert b"Task #2" in check and b"Receipt " in check and b"replay consistent" in check, check
        ui.send(b"\x1b[A")
        proc = next_frame(ui)
        assert b"stderr" in proc and b"task-err" in proc and b"[REDACTED]" in proc
        assert b"PlantedMarker" not in proc
        ui.send(b"\x1b[A")
        assert b"Applied diff" in next_frame(ui)
        ui.send(b"\x1b[A")
        denial = next_frame(ui)
        assert b"Plan review active" in denial and b"Applied diff" not in denial
        ui.send(b"q\x1b[A\x1b[A\r")
        read = next_frame(ui)
        assert b"Task #1" in read and b"old-tool-result" in read, read
        assert len(requests) == before
    finally:
        ui.close()
    progress("native plan, review boundary, stable task links and verification replay passed")

    # Technical data belongs in the opened record. Both the journal and
    # command browser can be explored without executing any new operation.
    ui = Terminal(opts, "resume", native_sid)
    try:
        ui.wait(b"Resumed session")
        ui.send(b"draft\x02")
        activity = next_frame(ui)
        assert b"[Activity]" in activity and b"Plan" in activity and b"Enter open" in activity
        assert all(s not in activity for s in (b"observation.v1", b"run_event.v1", b"plan_change.v1",
                                               b'"digest"', b"PlantedMarker", b"receipt edit-"))
        ui.send(b"\x1b[C")
        changes = next_frame(ui)
        assert b"[Changes]" in changes and b"file.txt" in changes and b"Receipt" not in changes
        ui.send(b"\r")
        detail = next_frame(ui)
        assert b"Receipt" in detail and b"Before" in detail and b"After" in detail
        ui.send(b"\x1b")
        assert b"[Changes]" in next_frame(ui)
        ui.send(b"\t")
        checks = next_frame(ui)
        assert b"[Checks]" in checks and b"Receipt " not in checks
        ui.send(b"\r")
        detail = next_frame(ui)
        assert b"Receipt " in detail and b"replay consistent" in detail
        ui.send(b"q\t")
        workspace = next_frame(ui)
        assert b"[Workspace]" in workspace and b"Folder" in workspace and b"Access" in workspace
        assert native_sid.encode() not in workspace
        ui.send(b"q")
        assert b"draft_" in next_frame(ui)
        ui.send(b"\x7f"*5 + b"/history\r")
        ui.wait(b"/ Search")
        ui.send(b"/edit file.txt\r")
        preview = next_frame(ui)
        assert b"Applied diff" in preview and b"Basis" not in preview and b"receipt edit-" not in preview
        ui.send(b"\r")
        detail = next_frame(ui)
        assert b"Basis" in detail and b"Result" in detail and b"receipt " in detail
        ui.send(b"q")
        assert b"Find" in next_frame(ui)
        ui.send(b"q/journal\r")
        ui.wait(b"[Workspace]")
        assert len(requests) == before
    finally:
        ui.close()
    progress("journal sections, command preview, reader, search and return navigation passed")

    [projection] = rows("inspect", native_sid)
    assert projection["plan"]["revision"] == "7" and not projection["plan"]["review"]
    assert [t["id"] for t in projection["plan"]["tasks"]] == ["1", "3", "2"]
    audit = rows("replay", native_sid, "--json")
    assert audit[-1]["plan"] == projection["plan"]
    observations = [json.loads(e["payload"]) for e in audit if e.get("kind") == "observation.v1"]
    assert [o["task"] for o in observations] == [1, 2, 2, 2, 2]
    assert "PlantedMarker" not in json.dumps(audit)
    [db] = Path(home, ".local", "state", "laccolith").glob("*/journal.db")
    with sqlite3.connect(db) as conn:
        assert all("PlantedMarker" not in row[0] for row in conn.execute("SELECT content FROM inspection_cas"))
        conn.execute("UPDATE journal_events SET payload='bad' WHERE session_id=? AND kind='verification_bundle.v1'",
                     (native_sid,))
        conn.execute("UPDATE inspection_cas SET content=replace(content,'task-err','fake-err') WHERE digest=?",
                     (observations[-2]["digest"],))
    ui = Terminal(opts, "resume", native_sid)
    try:
        ui.wait(b"Resumed session")
        ui.send(b"\x0f")
        broken = next_frame(ui)
        assert b"Incomplete check record" in broken and b"replay consistent" not in broken
        ui.send(b"\x1b[A")
        broken = next_frame(ui)
        assert b"Output unavailable" in broken and b"fake-err" not in broken
    finally:
        ui.close()
    no_history = dict(opts, env=dict(env, LACCOLITH_HISTORY_ENTRIES="0"))
    ui = Terminal(no_history, "resume", native_sid)
    try:
        ui.wait(b"Resumed session")
        ui.send(b"\x0f/read_file\r")
        assert b"No matching commands" in next_frame(ui)
        ui.send(b"\x1b")
        next_frame(ui)
        ui.send(b"/read foo\r")
        missing = next_frame(ui)
        assert b"Output unavailable" in missing and b"old-tool-result" not in missing, missing
    finally:
        ui.close()
    assert len(requests) == before
    progress("corrupt captures, incomplete verification, disabled history and filtered lookup passed")
    ui = Terminal(opts, "resume", native_sid)
    try:
        ui.wait(b"Resumed session")
        ui.send(b"/model other\r")
        ui.wait(b"Switched model to other")
        ui.send(b"\x14")
        assert b"Local only" in next_frame(ui)
        ui.send(b"qseparate-context\r")
        ui.wait(b"completed")
        assert "Inspect module" not in json.dumps(requests[-1])
        ui.send(b"/plan clear\r")
        ui.wait(b"No assistant checklist")
        ui.send(b"q/plan add New task\r")
        ui.wait(b"#4")
        ui.send(b"q/plan review\r")
        ui.wait(b"Review active")
    finally:
        ui.close()
    [projection] = rows("inspect", native_sid)
    assert projection["plan"]["review"] and projection["plan"]["tasks"] == [
        {"id": "4", "title": "New task", "status": "pending"}]
    progress("plan disclosure boundary, explicit reset and user-created tasks passed")

    # A provider-reported cache hit updates the TUI HUD and durable usage row.
    usage_sid = rows("-p", "usage-seed", "--json")[0]["session_id"]
    progress("usage session seeded")
    usage_tui = Terminal(opts, "resume", usage_sid, size=(40, 12))
    try:
        usage_tui.wait(b"Resumed session")
        usage_tui.send(b"show-usage\r")
        usage_tui.wait(b"ctx 25/32k (71% cached)")
    finally:
        usage_tui.close()
    progress("usage HUD terminal closed")
    usage_receipts = [json.loads(e["payload"]) for e in rows("replay", usage_sid, "--json")
                      if e.get("kind") == "usage.v1"]
    assert usage_receipts[-1]["input"] == 21 and usage_receipts[-1]["output"] == 4
    assert usage_receipts[-1]["cache_read"] == 15
    progress("usage journal replayed")

    ui = Terminal(opts, "resume", usage_sid)
    try:
        ui.wait(b"Resumed session")
        ui.wait(END_FRAME)
        start = len(ui.trace)
        ui.send(b"stream-preview\r")
        ui.wait(b"Safe preview", timeout=4)
        ui.wait(END_FRAME)
        assert b"Streaming" in b"\r\n".join(ui.screen)
        release_preview.set()
        ui.wait(b"completed")
        ui.wait(END_FRAME)
        wire = ui.trace[start:]
        assert b"AKIAPLANTED" not in wire and b"PlantedMarker" not in wire, wire
        assert b"Streaming" in wire and wire.count(BEGIN_FRAME) < 30
        visible = b"\r\n".join(ui.screen)
        assert visible.count(b"[REDACTED]") >= 2 and b"stream-end" in visible and visible.count(b"word") == 100
        progress(f"104 text deltas produced {wire.count(BEGIN_FRAME)} synchronized writes ({len(wire)} bytes)")
    finally:
        release_preview.set()
        ui.close()
    progress("coalesced streaming redraws and split credential redaction passed")

    # Cancel twice in one terminal read. A short-lived check can otherwise
    # finish before the second key reaches the UI on hosts without a sandbox.
    verify_input = cwd / "verification-input.txt"
    verify_input.write_bytes(b"x" * (2 * 1024 * 1024))
    ui = Terminal(opts, "resume", usage_sid)
    try:
        ui.wait(b"Resumed session")
        ui.send(b"/verify\r\x03\x03")
        ui.wait(b"Esc or Ctrl+C cancels")
        ui.wait(b"cancelled", timeout=10)
        ui.wait(b"(exit=130)")
        ui.send(b"after-verification\r")
        ui.wait(b"completed")
        assert requests[-1][-1]["content"].startswith("after-verification")
    finally:
        verify_input.unlink()
        ui.close()
    [check] = [json.loads(e["payload"]) for e in rows("replay", usage_sid, "--json")
               if e.get("kind") == "verification_execution.v1"]
    assert check["decision"] == "cancelled" and check["exit_code"] == 130 and not check["timed_out"]
    progress("repeated verification cancellation, receipt and follow-up prompt passed")

    # Narrow and wide PTYs both complete and retain the same selected context.
    for width, height in ((40, 12), (160, 48)):
        ui_sid = rows("-p", f"geometry-{width}", "--json")[0]["session_id"]
        ui = Terminal(opts, "resume", ui_sid, size=(width, height))
        try:
            ui.wait(b"Resumed session")
            ui.wait(b"ctx ?/32k")
            ui.send(b"geometry check\r")
            ui.wait(b"completed")
        finally:
            ui.close()
        progress(f"geometry {width}x{height} completed")

    # Real TUI: review full proposal, approve once per command, then revoke.
    # Use a previously opened session so journal events can be asserted by ID.
    # Use a separate line for the last section whose preconditions depend on
    # a completely idle fixture server/session store.
    progress("starting main TUI seed")
    live_id = rows("-p", "begin", "--json")[0]["session_id"]
    def session_line(sid):
        return next(line for line in run("sessions").splitlines() if sid in line)

    assert "[completed] [unowned]" in session_line(live_id)
    progress("main TUI session seeded")
    tui = Terminal(opts, "resume", live_id)
    try:
        tui.wait(b"Resumed session")
        assert "[completed] [owned]" in session_line(live_id)
        progress("main TUI resumed")
        progress("main TUI entered")
        tui.send(b"/untrust\r")
        tui.wait(b"Workspace trust revoked; tools disabled")
        assert "trusted=false" in run("trust", "inspect")
        tui.send(b"untrusted-plan-fallback\r")
        tui.wait(b"completed")
        assert requests[-1][-1]["content"].startswith("untrusted-plan-fallback")
        assert not offered_tools[-1] and "## Plan" in requests[-1][0]["content"]
        tui.send(b"/trust\r")
        tui.wait(b"Grant workspace trust")
        tui.wait(b"Policy digest:")
        assert "trusted=false" in run("trust", "inspect")
        tui.send(b"\x1b")
        tui.wait(b"[y] Allow once")
        tui.send(b"\x1b")
        tui.wait(b"Workspace trust unchanged")
        assert "trusted=false" in run("trust", "inspect")
        tui.send(b"/trust\r")
        tui.wait(b"Policy digest:")
        tui.send(b"\x1b")
        tui.wait(b"[y] Allow once")
        tui.send(b"y")
        tui.wait(b"Workspace trusted; tools enabled")
        assert "trusted=true" in run("trust", "inspect")
        progress("main TUI trust review passed")
        progress("trust flow passed")
        pasted = "  paste-exact\n" + ("line contents\n" * 1400) + " end  "
        tui.send(b"\x1b[20")
        time.sleep(0.1)
        tui.send(b"0~" + pasted.encode() + b"\x1b[20")
        time.sleep(0.1)
        tui.send(b"1~")
        tui.wait(b"[Pasted 1402 lines]")
        tui.send(b"\r")
        tui.wait(b"completed")
        assert requests[-1][-1]["content"].startswith(pasted)
        progress("large paste completed")
        progress("large paste sent")
        tui.send(b"repeat\r")
        tui.wait(b"[a] Always")
        tui.send(b"d")
        tui.wait(b"echo exact")
        tui.wait(b"Esc back")
        tui.send(b"\x1b")
        tui.wait(b"[a] Always")
        tui.send(b"a")
        tui.wait(b"completed")
        tui.send(b"repeat\r")
        tui.wait(b"completed")
        assert run("replay", live_id, "--json").count('"kind":"approval_reused.v1"') == 3
        progress("main TUI approval reuse passed")
        tui.send(b"/model other\r")
        tui.wait(b"Switched model to other")
        tui.wait(b"input ?/64k")
        tui.send(b"show-usage\r")
        tui.wait(b"input 21/64k")
        progress("model switch and usage completed")
        tui.send(b"/model local\r")
        tui.wait(b"Switched model to local")
        tui.wait(b"ctx ?/32k")
        tui.send(b"show-usage\r")
        tui.wait(b"ctx 25/32k")
        tui.send(b"repeat\r")
        tui.wait(b"[a] Always")
        tui.send(b"a")
        tui.wait(b"completed")
        tui.send(b"/revoke\r")
        tui.wait(b"Cleared all Always approvals")
        tui.send(b"repeat\r")
        tui.wait(b"[a] Always")
        tui.send(b"a")
        tui.wait(b"completed")
        run("trust", "revoke")
        run("trust", "grant", run("trust").strip().split("policy_digest=")[1])
        tui.send(b"repeat\r")
        tui.wait(b"[a] Always")
        tui.send(b"\x1b")
        tui.wait(b"cancelled")
        (cwd / "file.txt").write_text("start")
        tui.send(b"update-file\r")
        tui.wait(b"[a] Always")
        tui.send(b"a")
        tui.wait(b"completed")
        tui.send(b"update-file\r")
        tui.wait(b"completed")
        assert (cwd / "file.txt").read_text() == "next next start"
        (cwd / "file.txt").write_text("external start")
        tui.send(b"update-file\r")
        tui.wait(b"[a] Always")
        tui.send(b"\x1b")
        tui.wait(b"cancelled")
        assert (cwd / "file.txt").read_text() == "external start"
        progress("TUI edit approval flow completed")
    finally:
        tui.close()

    # Kill only the CLI after the child proves it started. It may still run;
    # acknowledging uncertainty never asserts cleanup or re-dispatches it.
    def interrupt(child, session, origin):
        until = time.monotonic() + 5
        marker = cwd / "marker"
        while not marker.exists():
            assert time.monotonic() < until and child.poll() is None
            time.sleep(0.01)
        child.kill()
        child.wait(timeout=5)
        before = len(requests)
        state = json.loads(run("inspect", session))
        assert state["pending_effects"] == 1, state
        [op] = state["pending"]
        assert op["kind"] == "process" and op["origin"] == origin and op["resolvable"]
        assert op["cleanup_observed"] is None
        assert json.loads(run("recover", session, "--confirm", "--json", code=6))["pending"] == [op]
        run("resume", session, "-p", "do not retry", "--json", code=6)
        run("resolve", session, op["operation_id"], "--json", code=2)
        run("resolve", session, "wrong", "--acknowledge-unknown", "--json", code=2)
        run("resolve", protected, op["operation_id"], "--acknowledge-unknown", "--json", code=2)
        resolve = ("resolve", session, op["operation_id"], "--acknowledge-unknown", "--json")
        assert json.loads(run(*resolve))["outcome"] == "unknown"
        run(*resolve, code=2)
        assert json.loads(run("inspect", session))["pending_effects"] == 0
        assert len(requests) == before and marker.read_text() == "ran\n"
        marker.unlink()
        rows("resume", session, "-p", "new request", "--json")
        assert len(requests) == before + 1 and not marker.exists()
        assert "interrupt-command" not in json.dumps(requests[-1])

    with subprocess.Popen([cli, "-p", "interrupt-command", "--json", "--review"],
                          stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                          text=True, **opts) as child:
        current = json.loads(child.stdout.readline())["session_id"]
        proposal = next(r for r in map(json.loads, child.stdout) if r["event"] == "approval_required")
        child.stdin.write("approve " + proposal["digest"] + "\n")
        child.stdin.flush()
        interrupt(child, current, "model")
    shell = Terminal(opts, "resume", current)
    try:
        shell.wait(b"Resumed session")
        progress("interrupted shell reopened")
        shell.send(b"!echo ran >> marker; sleep 1\r")
        interrupt(shell.process, current, "local")
    finally:
        if shell.process.poll() is None:
            shell.process.kill()
            shell.process.wait()
        os.close(shell.master)

    # Publication and discard are always separate confirmations. An ignored
    # file must keep the checkout live even when cleanup was requested.
    def git(*args):
        return subprocess.run(["git", *args], **opts, capture_output=True, text=True, check=True).stdout

    git("init", "-q")
    (cwd / ".gitignore").write_text("*.private\n")
    (cwd / "file.txt").write_text("original")
    git("add", ".")
    git("-c", "user.name=Test", "-c", "user.email=test@local", "commit", "-qm", "base")
    wt_sid = rows("-p", "isolated-test", "--json")[0]["session_id"]
    worktree = None
    tui = Terminal(opts, "resume", wt_sid)
    try:
        tui.wait(b"Resumed session")
        tui.send(b"/worktree\r")
        tui.wait(b"Entered isolated worktree")
        worktree = next(Path(line[9:]) for line in git("worktree", "list", "--porcelain").splitlines()
                        if line.startswith("worktree ") and Path(line[9:]) != cwd)
        assert worktree != cwd and (worktree / "file.txt").read_text() == "original"
        tui.send(b"/verify --implementation ../bad\r")
        tui.wait(b"Use /verify")
        tui.send(b"/verify --implementation main.ml\r")
        tui.wait(b"Compare:", timeout=60)
        isolated = dict(opts, cwd=worktree)
        trace = subprocess.run([cli, "replay", "--json"], **isolated, text=True,
                               check=True, capture_output=True).stdout
        trace = [json.loads(line) for line in trace.splitlines()]
        sides = [json.loads(e["payload"]) for e in trace if e.get("kind")=="verification_admitted.v1"]
        assert [e["side"] for e in sides] == ["baseline", "candidate"], sides
        assert all(e["implementation_paths"]==["main.ml"] for e in sides)
        assert len({e["comparison_id"] for e in sides}) == 1
        assert len({e["operation_id"] for e in sides}) == len(trace[-1]["evidence"]) == 2
        (worktree / "file.txt").write_text("changed")
        (worktree / "retain.private").write_text("retained")
        tui.send(b"/discard\r")
        tui.wait(b"Discard blocked")
        assert (worktree / "retain.private").read_text() == "retained"
        (worktree / "retain.private").unlink()
        tui.send(b"/publish\r")
        tui.wait(b"[y] Allow once")
        tui.wait(END_FRAME)
        tui.send(b"a")  # never auto-approve a publication
        assert not tui.buf and not select.select([tui.master], [], [], .18)[0]
        assert b"[y] Allow once" in b"\r\n".join(tui.screen)
        assert (cwd / "file.txt").read_text() == "original"
        tui.send(b"y")
        tui.wait(b"Published 1 file")
        assert (cwd / "file.txt").read_text() == "changed" and worktree.exists()
        replay = run("replay", wt_sid, "--json")
        assert "worktree_published" in replay and "publication_admitted.v1" in replay
        assert "publication_settled.v1" in replay
        assert json.loads(run("inspect", wt_sid))["pending_effects"] == 0
    finally:
        tui.close()
        if worktree is not None:
            git("worktree", "remove", "--force", str(worktree))

    assert json.loads(run("recover", wt_sid, "--confirm", "--json"))["pending_effects"] == 0
    # A cancellation before approval is a settled outcome and can be resumed.
    reviewed = subprocess.run([cli, "-p", "approval", "--json", "--review"],
                              text=True, input="cancel\n", capture_output=True, timeout=10, **opts)
    assert reviewed.returncode == 5, reviewed
    events = [json.loads(line) for line in reviewed.stdout.splitlines()]
    cancelled = events[0]["session_id"]
    assert events[-1]["status"] == "cancelled"
    assert "[cancelled] [unowned]" in session_line(cancelled)
    state = json.loads(run("inspect", cancelled))
    assert state["phase"] == "cancelled" and state["pending_effects"] == 0, state
    rows("resume", cancelled, "-p", "new-prompt", "--json")
    assert (cwd / "foo").exists()

    # A kill after a proposal but before a grant must not resurrect it.
    with subprocess.Popen([cli, "-p", "approval", "--json", "--review"],
                          stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                          text=True, **opts) as waiting:
        try:
            interrupted = json.loads(waiting.stdout.readline())["session_id"]
            for line in waiting.stdout:
                if json.loads(line)["event"] == "approval_required":
                    break
            assert waiting.poll() is None
        finally:
            waiting.kill()
            waiting.communicate(timeout=5)
    assert json.loads(run("inspect", interrupted))["phase"] == "waiting_for_approval"
    assert "[waiting_for_approval] [unowned]" in session_line(interrupted)
    before = len(requests)
    rows("resume", interrupted, "-p", "new-prompt", "--json")
    assert len(requests) == before + 1 and (cwd / "foo").exists()
    assert "effect_admitted" not in run("replay", interrupted, "--json")
    sid = rows("-p", "keep-me", "--json")[0]["session_id"]
    rows("resume", sid, "-p", "discard-this-turn", "--json")
    assert "old-tool-result" in json.dumps(requests[-1])
    tui = Terminal(opts, "resume", sid)
    try:
        tui.wait(b"Resumed session")
        before = len(requests)
        run("resume", sid, "-p", "second-writer", "--json", code=6)
        run("reexecute", sid, "--confirm", "--json", code=6)
        assert len(requests) == before
        assert json.loads(run("inspect", sid))["turn"] == 2
        tui.send(b"/rewind\r")
        tui.wait(b"Rewound")
    finally:
        tui.close()
    rows("reexecute", sid, "--confirm", "--json")
    assert requests[-1][-1]["content"].startswith("keep-me")
    rows("resume", sid, "-p", "after-rewind", "--json")
    request = json.dumps(requests[-1])
    assert "keep-me" in request and "discard-this-turn" not in request and "old-tool-result" not in request, request
    assert "old-tool-result" in run("replay", sid, "--json")  # audit history survives rewind
    # The first provider sends no headers or body. Do not unblock it until
    # after a second request succeeds on the same session and model.
    tui = Terminal(opts, "resume", sid)
    try:
        tui.wait(b"Resumed session")
        before = len(requests)
        tui.send(b"never-send\r\x1b[99;5uqueued-prompt\r")
        tui.wait(b"cancelled")
        tui.wait(b"completed")
        assert len(requests) == before + 1 and "never-send" not in json.dumps(requests[-1])
        assert "queued-prompt" in requests[-1][-1]["content"]
        before = len(requests)
        tui.send(b"silent-request\r")
        assert silent.wait(5)
        tui.send(b"\x1b")
        tui.wait(b"cancelled", timeout=3)
        state = json.loads(run("inspect", sid))
        assert state["phase"] == "cancelled" and state["pending_effects"] == 0, state
        tui.send(b"same-model\r")
        tui.wait(b"completed")
        assert len(requests) == before + 2 and models[-1] == "local"
        assert "same-model" in requests[-1][-1]["content"]
        assert "keep-me" in json.dumps(requests[-1]) and "silent-request" not in json.dumps(requests[-1])
        release_silent.set()
        # Partial text and usage received before Ctrl+C must never admit
        # tools or leave a pending attempt. Try the picker before resuming.
        tui.send(b"cancel-me\r")
        assert started.wait(8)
        tui.wait(b"waiting")
        tui.send(b"\x0f")
        tui.wait(b"Esc back", timeout=3)
        tui.send(b"\x1b")
        tui.wait(b"Streaming", timeout=3)
        tui.send(b"\x03/models\r")
        tui.wait(b"cancelled", timeout=3)
        tui.wait(b"Select a model")
        tui.send(b"other\r")
        tui.wait(b"Switched model to other")
        tui.send(b"new-model\r")
        tui.wait(b"completed")
        assert models[-1] == "other" and "new-model" in requests[-1][-1]["content"]
        assert len(requests) == before + 4 and "keep-me" not in json.dumps(requests[-1])
        assert "cancel-me" not in json.dumps(requests[-1])
    finally:
        release_silent.set()
        release.set()
        tui.close()
    status = json.loads(run("inspect", sid))
    assert status["phase"] == "completed" and status["pending_effects"] == 0, status
    journal = rows("replay", sid, "--json")
    assert sum(r.get("kind") == "attempt_cancelled_local.v1" for r in journal) == 2
    assert not any(r.get("kind") == "attempt_uncertain" for r in journal)
    assert not any(r.get("kind") == "approval_requested.v1" for r in journal)
    assert (cwd / "foo").read_text() == "old-tool-result"
    usage = [json.loads(r["payload"]) for r in journal if r.get("kind") == "usage.v1"
             and json.loads(r["payload"])["input"] is not None]
    assert len(usage) == 1 and usage[0]["input"] == 21, usage
    progress("silent and mid-stream cancellation, follow-up prompts and model switch passed")

    # SIGINT while the server has sent no bytes must leave a resumable
    # session even when the next prompt comes from a new CLI process.
    silent.clear()
    release_silent.clear()
    before = len(requests)
    with subprocess.Popen([cli, "-p", "silent-request", "--json"], text=True,
                          stdout=subprocess.PIPE, stderr=subprocess.PIPE, **opts) as child:
        try:
            assert silent.wait(5)
            child.send_signal(signal.SIGINT)
            stdout, stderr = child.communicate(timeout=5)
            assert child.returncode == 5, (child.returncode, stdout, stderr)
            ended = json.loads(stdout.splitlines()[-1])
            assert ended["status"] == "cancelled" and ended["provider_outcome"] == "unknown", ended
            stopped = ended["session_id"]
            assert json.loads(run("inspect", stopped))["pending_effects"] == 0
            run("reexecute", stopped, "--confirm", "--json", code=3)
            rows("resume", stopped, "-p", "new-process", "--json")
            assert len(requests) == before + 2 and "silent-request" not in json.dumps(requests[-1])
        finally:
            release_silent.set()
            if child.poll() is None:
                child.kill()
    progress("headless SIGINT before response and fresh-process resume passed")

    # The supervised provider can be silent even after closing both pipes.
    # Verify cancellation reaps the child and discards its partial response.
    bridge = Path(home, "bridge.py")
    bridge.write_text("""#!/usr/bin/env python3
import json, os, pathlib, sys, time
path = pathlib.Path(sys.argv[2])
messages = json.loads(path.read_text())["messages"]
if messages[-1]["content"].startswith("stalled-bridge"):
    print(json.dumps({"type": "usage", "prompt_tokens": 7}), flush=True)
    print(json.dumps({"type": "usage", "completion_tokens": 3}), flush=True)
    os.close(1)
    os.close(2)
    pathlib.Path("bridge-started").write_text(json.dumps([os.getpid(), str(path)]))
    time.sleep(15)
else:
    assert "stalled-bridge" not in json.dumps(messages)
    print(json.dumps({"type": "text_delta", "text": "bridge-ok"}))
    print(json.dumps({"type": "completed", "stop_reason": "stop"}))
""")
    bridge.chmod(0o700)
    run("provider", "add", "bridge", "--dialect", "supervised_cli", "--model", "fixture",
        "--base-url", f"cli://{bridge}", "--credential-ref", "none")
    run("provider", "set-default", "bridge")
    bridge_sid = rows("-p", "bridge-seed", "--json")[0]["session_id"]
    bridge_tui = Terminal(opts, "resume", bridge_sid)
    marker = cwd / "bridge-started"
    try:
        bridge_tui.wait(b"Resumed session")
        bridge_tui.send(b"stalled-bridge\r")
        until = time.monotonic() + 5
        while not marker.exists():
            assert time.monotonic() < until and bridge_tui.process.poll() is None
            time.sleep(0.01)
        bridge_tui.send(b"\x1bbridge-next\r")
        bridge_tui.wait(b"cancelled", timeout=3)
        bridge_tui.wait(b"completed")
        pid, filename = json.loads(marker.read_text())
        assert not Path(filename).exists()
        try:
            os.kill(pid, 0)
            raise AssertionError("interrupted bridge is still alive")
        except ProcessLookupError:
            pass
    finally:
        bridge_tui.close()
    assert json.loads(run("inspect", bridge_sid))["pending_effects"] == 0
    journal = rows("replay", bridge_sid, "--json")
    assert sum(r.get("kind") == "attempt_cancelled_local.v1" for r in journal) == 1
    [usage] = [json.loads(r["payload"]) for r in journal if r.get("kind") == "usage.v1"]
    assert usage["input"] == 7 and usage["output"] == 3, usage
    bridge_timeout = rows("-p", "stalled-bridge", "--json", "--model-timeout-ms", "250", code=6)
    assert any(e["event"] == "uncertain_disconnect" and "timed out after 250 ms" in e["message"]
               for e in bridge_timeout)
    assert json.loads(run("inspect", bridge_timeout[0]["session_id"]))["pending_effects"] == 1
    run("provider", "set-default", "local")
    progress("supervised provider cancellation, cleanup, follow-up and timeout passed")

    # A lost connection without an explicit user cancellation still requires
    # inspection and acknowledgement, including when selecting another model.
    rows("resume", sid, "-p", "unexpected-disconnect", "--json", code=6)
    status = json.loads(run("inspect", sid))
    assert status["status"] == "uncertain" and status["pending_effects"] == 1, status
    assert any(r.get("kind") == "attempt_uncertain" for r in rows("replay", sid, "--json"))
    before = len(requests)
    env["LACCOLITH_MODEL"] = "other"
    assert rows("resume", sid, "-p", "retry", "--json", code=6)[-1]["status"] == "uncertain"
    env.pop("LACCOLITH_MODEL")
    assert len(requests) == before
    [attempt] = status["pending"]
    assert attempt["kind"] == "provider" and attempt["resolvable"]
    run("resolve", sid, attempt["operation_id"], "--acknowledge-unknown", "--json")
    assert len(requests) == before and json.loads(run("inspect", sid))["pending_effects"] == 0
    rows("resume", sid, "-p", "fresh context", "--json")
    assert len(requests) == before + 1 and "unexpected-disconnect" not in json.dumps(requests[-1])
    server.shutdown()
print("session fixtures: scoped Always, revocation, ownership, rewind, reexecution and cancellation passed")
