"""Exercise live provider selection against two independent loopback destinations."""
import fcntl
import http.server
import json
import os
from pathlib import Path
import pty
import select
import struct
import subprocess
import sys
import tempfile
import termios
import threading
import time

cli = Path(sys.argv[1]).resolve()
requests = []
catalogs = []
release = threading.Event()


class Provider(http.server.BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_GET(self):
        catalogs.append(self.path)
        if self.path == "/slow/models":
            release.wait(10)
            return
        if self.path == "/offline/models":
            self.send_error(503)
            return
        if self.path == "/denied/models":
            self.send_error(401)
            return
        assert self.path == "/v1/models"
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.end_headers()
        self.wfile.write(json.dumps({"data": [
            {"id": "shared", "context_length": self.server.limit},
            {"id": self.server.name + "-only"},
            {"id": "gpt-6.1-sol"},
        ]}).encode())

    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        requests.append((self.server.name, self.path, body))
        last = body["messages"][-1]
        if last["role"] == "user" and last["content"].startswith("ask-for-command"):
            delta = {"tool_calls": [{"index": 0, "id": f"request-{len(requests)}",
                     "type": "function", "function": {"name": "run_command",
                     "arguments": json.dumps({"command": "echo approved"})}}]}
            reason = "tool_calls"
        else:
            delta = {"content": "hello from " + self.server.name}
            reason = "stop"
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.end_headers()
        for event in [{"choices": [{"index": 0, "delta": delta}]},
                      {"choices": [{"index": 0, "delta": {}, "finish_reason": reason}]},
                      {"choices": [], "usage": {"prompt_tokens": 21, "completion_tokens": 4}}]:
            self.wfile.write(b"data: " + json.dumps(event).encode() + b"\n\n")
        self.wfile.write(b"data: [DONE]\n\n")


def start(server, name, limit):
    server.name = name
    server.limit = limit
    threading.Thread(target=server.serve_forever, daemon=True).start()
    return f"http://127.0.0.1:{server.server_port}"


with tempfile.TemporaryDirectory() as home, \
        http.server.ThreadingHTTPServer(("127.0.0.1", 0), Provider) as first, \
        http.server.ThreadingHTTPServer(("127.0.0.1", 0), Provider) as second:
    cwd = Path(home, "repo")
    cwd.mkdir()
    env = {"HOME": home, "TMPDIR": home, "PATH": os.environ["PATH"],
           "NO_PROXY": "*", "NO_COLOR": "1", "TERM": "xterm"}
    opts = dict(cwd=cwd, env=env)
    a = start(first, "commandcode", 32000)
    b = start(second, "CodexFree", 64000)

    def run(*args):
        return subprocess.check_output([cli, *args], text=True, timeout=10, **opts)

    def add(name, url, model="auto", credential="none"):
        run("provider", "add", name, "--base-url", url, "--model", model,
            "--credential-ref", credential)

    run("trust", "grant", run("trust").strip().split("policy_digest=")[1])

    def launch(*args):
        master, slave = pty.openpty()
        fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", 28, 110, 0, 0))
        process = subprocess.Popen([cli, *args], stdin=slave, stdout=slave, stderr=slave, **opts)
        os.close(slave)
        return master, process, b""

    def close():
        if process.poll() is None:
            process.kill()
            process.wait()
        os.close(master)

    def wait(text):
        global output
        needle = text.encode()
        deadline = time.monotonic() + 8
        while needle not in output:
            left = deadline - time.monotonic()
            assert left > 0 and select.select([master], [], [], left)[0], (text, output[-1800:])
            output += os.read(master, 16384)
        output = output.split(needle, 1)[1]

    def send(text):
        os.write(master, text.encode())

    def command(text, expected):
        send(text + "\r")
        wait(expected)

    def prompt(text, provider, forbidden):
        command(text, "completed")
        name, path, body = requests[-1]
        assert name == provider and path == "/v1/chat/completions", (name, path)
        assert body["model"] == "shared", body
        assert text in body["messages"][-1]["content"] and forbidden not in json.dumps(body), body

    master, process, output = launch("tui")
    try:
        wait("unconfigured · none")
        command("/providers", "No saved providers")
        assert not catalogs and not requests
        send("\x03")
        assert process.wait(timeout=5) == 0
    finally:
        close()

    add("commandcode", a + "/v1", "shared")
    add("CodexFree", b + "/v1")
    add("missing", b + "/missing", credential="env:MISSING_PROVIDER_KEY")
    add("offline", b + "/offline")
    add("pinned", b + "/offline", "fixed")
    add("slow", b + "/slow", "fixed")
    add("denied", b + "/denied", "fixed")
    config = Path(home, ".config", "laccolith", "config.toml")
    initial = config.read_bytes()

    master, process, output = launch("tui")
    try:
        wait("commandcode · shared")
        wait("ctx ?/32k")
        command("ask-for-command-private-a", "[a] Always")
        send("a")
        wait("completed")
        command("/providers", "Providers (7 matching)")
        wait("commandcode (active) · default")
        send("CODEX")
        wait("Providers (1 matching)")
        send("\r")
        wait("Switched provider to CodexFree · shared")
        wait("ctx ?/64k")
        assert len(catalogs) == 2
        send("\x02\t\t\t")
        wait("[Workspace]")
        wait("Provider")
        wait("CodexFree")
        wait("Model")
        wait("shared")
        send("q")
        wait("ctx ?/64k")
        command("/models", "CodexFree-only")
        wait("gpt-6.1-sol · ctx ~1050k · out ~128k · tools ~yes")
        send("6.1-sol\r")
        wait("ctx ?/~1050k")
        command("/model shared", "Switched model to shared")
        wait("ctx ?/64k")
        prompt("private-b", "CodexFree", "private-a")
        command("ask-for-command-private-b", "[a] Always")
        send("y")
        wait("completed")
        assert "private-a" not in json.dumps(requests[-1])
        # An immediate round trip with no intervening turn must also retire Always.
        command("ask-for-command-private-b", "[a] Always")
        send("a")
        wait("completed")
        command("/provider commandcode", "Switched provider to commandcode")
        command("/provider CodexFree", "Switched provider to CodexFree")
        command("ask-for-command-private-b", "[a] Always")
        send("y")
        wait("completed")
        before_errors = len(catalogs)
        command("/provider unknown", "Provider unchanged")
        command("/provider missing", "Credentials unavailable")
        assert len(catalogs) == before_errors
        command("/provider denied", "Access denied")
        command("/provider offline", "Model discovery failed")
        before_cancel = len(requests)
        command("/provider slow", "Loading models")
        send("draft\r\x03")
        wait("Provider switch cancelled")
        wait("draft_")
        assert len(requests) == before_cancel
        send("\x7f" * 5)
        release.set()
        command("/providers", "CodexFree (active)")
        send("\x1b")
        wait("ctx 25/64k")
        prompt("still-b", "CodexFree", "private-a")
        assert "private-b" in json.dumps(requests[-1])
        command("/provider commandcode", "Switched provider to commandcode · shared")
        wait("ctx ?/32k")
        prompt("back-on-a", "commandcode", "private-b")
        assert "private-a" not in json.dumps(requests[-1])
        command("/provider pinned", "metadata unavailable")
        wait("ctx ?/?")
        command("/provider codexfree", "Switched provider to CodexFree · shared")
        wait("ctx ?/64k")
        send("\x03")
        assert process.wait(timeout=5) == 0
    finally:
        release.set()
        close()

    master, process, output = launch("--provider", "codexfree")
    try:
        wait("CodexFree · shared")
        wait("ctx ?/64k")
        prompt("named-startup", "CodexFree", "private-b")
        send("\x03")
        assert process.wait(timeout=5) == 0
    finally:
        close()

    def reject(name, message):
        before = len(catalogs), len(requests)
        result = subprocess.run([cli, "--provider", name, "-p", "never-send"], text=True,
                                capture_output=True, timeout=10, **opts)
        assert result.returncode == 2 and message in result.stderr, result
        assert before == (len(catalogs), len(requests))

    reject("absent", "no matching saved route")
    run("-p", "headless-mixed", "--provider", "cOdExFrEe", "--json")
    assert requests[-1][0] == "CodexFree" and "headless-mixed" in json.dumps(requests[-1])
    run("-p", "--provider", "--json")
    assert requests[-1][0] == "commandcode" and "--provider" in requests[-1][2]["messages"][-1]["content"]
    assert config.read_bytes() == initial

    add("codexfree", a + "/v1", "shared")
    with_collision = config.read_bytes()
    reject("CODEXFREE", "ambiguous provider name")
    for name, target in [("CodexFree", "CodexFree"), ("codexfree", "commandcode")]:
        run("--provider", name, "-p", "exact-case", "--json")
        assert requests[-1][0] == target
    assert config.read_bytes() == with_collision
    assert "commandcode" in run("provider", "show")
    first.shutdown()
    second.shutdown()
    print("Provider switching, cancellation, disclosure and approval isolation passed")
