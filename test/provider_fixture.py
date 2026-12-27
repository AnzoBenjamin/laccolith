"""Exercise the real CLI, journal and curl boundary with loopback-only routes."""
from concurrent.futures import ThreadPoolExecutor
import hashlib
import http.server
import json
import os
from pathlib import Path
import pty
import select
import sqlite3
import struct
import zlib
import subprocess
import sys
import tempfile
import threading
import time

cli = Path(sys.argv[1]).resolve()
requests = []
responses = []
received = threading.Event()
release = threading.Event()
CHAT = "openai_chat_completions"
RESPONSES = "openai_responses"
ANTHROPIC = "anthropic_messages"
GEMINI = "google_gemini"
DONE = "data: [DONE]\n\n"
READS = {"update_plan", "read_file", "list_dir", "glob", "grep", "outline"}
TOOLS = {
    "update_plan": dict(revision="0", tasks=[dict(id="new", title="Read", status="in_progress")]),
    "read_file": dict(path="source.txt"), "list_dir": dict(path="."),
    "glob": dict(pattern="*.txt"), "grep": dict(query="fixture-value"),
    "outline": dict(path="source.txt"),
    "edit_file": dict(path="source.txt", old_text="fixture-value", new_text="new"),
    "create_file": dict(path="fresh", content="value"), "delete_file": dict(path="source.txt"),
    "move_file": dict(src="source.txt", dst="fresh"),
    "edit_files_transaction": dict(edits=[dict(path="source.txt", old_text="fixture-value", new_text="new")]),
    "run_command": dict(command="pwd", mode="pty"),
}
OPTIONAL = {("list_dir", "path"), ("glob", "pattern"), ("run_command", "mode")}


def check_tools(dialect, tools):
    if dialect == GEMINI:
        [group] = tools
        tools = group["functionDeclarations"]
    assert len(tools) == len(TOOLS)
    seen = set()
    for tool in tools:
        if dialect in (RESPONSES, CHAT):
            assert tool["type"] == "function"
        fn = tool["function"] if dialect == CHAT else tool
        name = fn["name"]
        seen.add(name)
        assert fn["description"]
        schema = fn["input_schema" if dialect == ANTHROPIC else "parameters"]
        assert schema["type"] == "object"
        if dialect != GEMINI:
            assert schema["additionalProperties"] is False
        assert schema.get("required", []) == [k for k in TOOLS[name] if (name, k) not in OPTIONAL]
        properties = {k: {"type": "string"} for k in TOOLS[name] if k != "edits"}
        if name == "update_plan":
            item = {"type": "object", "properties": {
                key: {"type": "string"} for key in ("id", "title", "status")},
                "required": ["id", "title", "status"]}
            item["properties"]["status"]["enum"] = ["pending", "in_progress", "completed", "blocked", "skipped"]
            if dialect != GEMINI:
                item["additionalProperties"] = False
            properties["tasks"] = {"type": "array", "items": item}
        if name == "edit_files_transaction":
            item = {"type": "object", "properties": {
                key: {"type": "string"} for key in ("path", "old_text", "new_text")},
                "required": ["path", "old_text", "new_text"]}
            if dialect != GEMINI:
                item["additionalProperties"] = False
            properties["edits"] = {"type": "array", "items": item}
        if name == "run_command":
            properties["mode"]["enum"] = ["pipe", "pty"]
        assert schema["properties"] == properties, fn
    assert seen == set(TOOLS)


def rejected_calls():
    for name, args in TOOLS.items():
        yield name, dict(args, unexpected="ignore"), "unexpected field"
        for key in args:
            if (name, key) not in OPTIONAL:
                yield name, {k: v for k, v in args.items() if k != key}, "missing field " + key
            for wrong in (None, False, 7, ["value"], {"value": "text"}):
                reason = "each transaction edit must have exactly path, old_text, and new_text" \
                    if name == "edit_files_transaction" and key == "edits" and wrong == ["value"] \
                    else "invalid field " + key
                yield name, {**args, key: wrong}, reason
    yield "run_command", dict(command="pwd", mode="auto"), "invalid command mode"
    yield "unknown_tool", {}, "unknown tool"


def frame(data, event=None):
    prefix = f"event: {event}\n" if event else ""
    return prefix + "data: " + json.dumps(data, ensure_ascii=False) + "\n\n"


def chat(delta, reason=None):
    return frame({"choices": [{"index": 0, "delta": delta, "finish_reason": reason}]})


def anthropic(event, **fields):
    return frame(dict(type=event, **fields), event)


def stream(dialect, calls=(), text="", fault=None):
    """Generate indexed fragments. Planted faults leave all other events valid."""
    arguments = [json.dumps(args, ensure_ascii=False) for _, _, args in calls]
    if fault == "non_json":
        arguments[-1] = '{path:"source.txt"}'
    if fault == "duplicate_key":
        arguments[-1] = '{"path":"source.txt","path":"other"}'
    if fault == "comment":
        arguments[-1] += " /* trailing */"
    if dialect == RESPONSES:
        s = frame({"response": {"id": "resp1"}}, "response.created")
        if text:
            s += frame({"delta": text}, "response.output_text.delta")
        output = []
        for i, (cid, name, _) in enumerate(calls):
            item = dict(type="function_call", name=name, id=f"item{i}", call_id=cid)
            s += frame({"item": dict(item, arguments="", status="in_progress"),
                        "output_index": i}, "response.output_item.added")
            ref = {"item_id": item["id"], "output_index": i}
            args = arguments[i]
            for part in [args[:8], args[8:]]:
                s += frame(dict(ref, delta=part), "response.function_call_arguments.delta")
            args = "{}" if fault == "changed_args" else args
            s += frame(dict(ref, arguments=args), "response.function_call_arguments.done")
            item.update(arguments=args, status="completed")
            if fault == "mismatch":
                item["call_id"] = "unrelated"
            if fault != "missing_item_stop":
                s += frame({"item": item, "output_index": i}, "response.output_item.done")
            output.append(item)
        response = dict(id="resp1", status="completed", usage={"input_tokens": 20,
                        "input_tokens_details": {"cached_tokens": 0}})
        if calls:
            response["output"] = [] if fault == "missing_final_call" else output
        if fault == "incomplete":
            response["status"] = "incomplete"
        terminal = frame({"response": response}, "response.completed")
    elif dialect == ANTHROPIC:
        usage = dict(input_tokens=20, output_tokens=1, cache_read_input_tokens=12,
                     cache_creation_input_tokens=3, future_count=987)
        s = anthropic("message_start", message={"id": "msg1", "usage": usage})
        s += anthropic("ping")
        if text:
            s += anthropic("content_block_start", index=0, content_block={"type": "text", "text": ""})
            s += anthropic("content_block_delta", index=0, delta={"type": "text_delta", "text": text})
            s += anthropic("content_block_stop", index=0)
        for i, (cid, name, _) in enumerate(calls, int(bool(text))):
            block = dict(type="tool_use", id=cid, name=name, input={})
            if fault == "missing_tool_input":
                del block["input"]
            s += anthropic("content_block_start", index=i, content_block=block)
            args = arguments[i - int(bool(text))]
            if fault == "invalid_args":
                args = args[:-1]
            if fault != "missing_tool_input":
                for part in [args[:8], args[8:]]:
                    s += anthropic("content_block_delta", index=i,
                                   delta={"type": "input_json_delta", "partial_json": part})
            if fault != "missing_block_stop":
                s += anthropic("content_block_stop", index=i + int(fault == "wrong_index"))
            if fault == "duplicate_block_stop":
                s += anthropic("content_block_stop", index=i)
        reason = "tool_use" if calls else "end_turn"
        s += anthropic("message_delta", delta={"stop_reason": "max_tokens" if fault == "incomplete" else reason},
                       usage={"output_tokens": 7})
        terminal = anthropic("message_stop")
    elif dialect == GEMINI:
        parts = [{"text": text}] if text else []
        for cid, name, args in calls:
            fn = dict(name=name, args=args)
            if cid is not None:
                fn["id"] = cid
            parts.append({"functionCall": fn})
        if fault == "bad_part":
            parts.append({"text": 45})
        s = frame({"candidates": [{"index": 0, "content": {"role": "model", "parts": parts}}],
                   "usageMetadata": {"promptTokenCount": 20}})
        terminal = frame({"candidates": [{"finishReason": "SAFETY" if fault == "blocked" else "STOP"}],
                          "usageMetadata": {"candidatesTokenCount": 7}})
    else:
        s = chat({"content": text}) if text else ""
        for i, (cid, name, _) in enumerate(calls):
            s += chat({"tool_calls": [{"id": cid, "type": "function", "index": i,
                       "function": {"name": name, "arguments": arguments[i][:8]}}]})
        if fault == "premature_finish":
            s += chat({}, "tool_calls")
        for i in reversed(range(len(calls))):
            s += chat({"tool_calls": [{"index": i, "function": {"arguments": arguments[i][8:]}}]})
        if fault != "missing_finish":
            reason = "tool_calls" if calls else "stop"
            s += chat({}, "length" if fault == "incomplete" else reason)
        s += frame({"choices": [], "usage": {"prompt_tokens": 20, "future_count": 45}})
        terminal = DONE
    if fault == "disconnect":
        return s
    if fault == "truncated":
        return s + terminal[:len(terminal) // 2]
    if fault == "trailing_field":
        return s + terminal + "dat"
    if fault == "trailing_data":
        return s + terminal + 'data: {"partial":'
    if fault == "error":
        return s + frame({"error": {"message": "fixture-private-error"}})
    return s + terminal * (2 if fault == "duplicate" else 1)


def native_stream(text="OK"):
    return (frame({"response_id": "lm-resp", "model": "fixture"}, "message.start") +
            frame({"content": text}, "message.delta") +
            frame({"usage": {"prompt_tokens": 20, "completion_tokens": 1},
                   "stop_reason": "stop"}, "message.end"))


def bedrock_frame(payload):
    body = json.dumps(payload, separators=(",", ":")).encode()
    headers = (bytes([len(":message-type")]) + b":message-type" + b"\x07" +
               struct.pack(">H", 5) + b"event" + bytes([len(":event-type")]) + b":event-type" +
               b"\x07" + struct.pack(">H", 5) + b"chunk")
    total = 16 + len(headers) + len(body)
    return struct.pack(">II", total, len(headers)) + b"\0\0\0\0" + headers + body + b"\0\0\0\0"


def bedrock_stream():
    return b"".join([bedrock_frame({"messageStart": {"role": "assistant"}}),
                      bedrock_frame({"contentBlockDelta": {"delta": {"text": "bedrock-ok"}}}),
                      bedrock_frame({"metadata": {"usage": {"inputTokens": 20, "outputTokens": 1}}}),
                      bedrock_frame({"messageStop": {"stopReason": "end_turn"}})])


def cache_stream():
    return (chat({"content": "OK"}) + chat({}, "stop") +
            frame({"choices": [], "usage": {"prompt_tokens": 20,
                  "completion_tokens": 1,
                  "prompt_tokens_details": {"cached_tokens": 10}}}) + DONE)


class Fixture(http.server.BaseHTTPRequestHandler):
    catalog_available = True

    def log_message(self, *args):
        pass

    def do_GET(self):
        if self.path.endswith("/api/v1/models"):
            if not self.catalog_available:
                self.send_error(503)
                return
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.end_headers()
            self.wfile.write(b'{"data":[{"id":"fixture","context_length":8192}]}')
            return
        if self.path == "/azure/v1/models":
            assert self.headers["Authorization"] == "Bearer fixture-key" and "api-key" not in self.headers
        elif self.path.startswith("/v1/projects/"):
            assert self.headers["Authorization"] == "Bearer fixture-token"
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.end_headers()
            self.wfile.write(b'{"data":[{"id":"fixture","context_length":8192,"max_output_tokens":2048}]}')
            return
        elif self.path.startswith("/bedrock/"):
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.end_headers()
            self.wfile.write(b'{"data":[{"id":"fixture","context_length":8192,"max_output_tokens":2048}]}')
            return
        else:
            assert self.path == "/v1/models"
        assert self.headers["Accept"] == "application/json"
        if dialect == ANTHROPIC:
            assert self.headers["anthropic-version"] == "2023-06-01"
        if not self.catalog_available:
            self.send_error(503)
            return
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.end_headers()
        if dialect == GEMINI:
            model = {"name": "models/fixture", "inputTokenLimit": 8192, "outputTokenLimit": 2048}
            envelope = "models"
        else:
            model = {"id": "fixture", "context_length": 8192, "max_output_tokens": 2048}
            envelope = "data"
        model.update(pricing={"prompt": "0.000001", "completion": "0.000002"},
                     architecture={"input_modalities": ["text"], "output_modalities": ["text"]},
                     supported_parameters=["tools"])
        self.wfile.write(json.dumps({envelope: [model, {"id": "chat-only", "supports_tools": False},
            {"id": "id-only"}, {"id": "models/fixture", "context_length": 32768},
            {"id": "large-output", "max_output_tokens": 8192},
            {"id": "small-window", "context_length": 4096},
            {"id": "too-small", "input_token_limit": 1}]}).encode())

    def do_POST(self):
        if self.path.endswith("/api/v1/chat"):
            route = "lmstudio_native"
        elif "/projects/" in self.path:
            route = "vertex_gemini"
        elif "/model/" in self.path and self.path.endswith("/converse"):
            route = "bedrock_converse"
        else:
            route = dialect
        routes = {ANTHROPIC: "/v1/messages", RESPONSES: "/v1/responses", CHAT: "/v1/chat/completions",
                  GEMINI: "/v1/models/fixture:streamGenerateContent?alt=sse",
                  "vertex_gemini": "/v1/projects/proj/locations/us-central1/publishers/google/models/fixture:streamGenerateContent?alt=sse",
                  "bedrock_converse": "/bedrock/model/fixture/converse",
                  "lmstudio_native": "/api/v1/chat"}
        assert self.path == routes[route], (self.path, routes[route], route)
        assert self.headers["Accept"] == "text/event-stream"
        if route == "bedrock_converse":
            assert self.headers["Authorization"].startswith("AWS4-HMAC-SHA256 ")
            assert "x-amz-content-sha256" in {h.split(":", 1)[0] for h in self.headers}
            body_bytes = self.rfile.read(int(self.headers["Content-Length"]))
            body = json.loads(body_bytes)
            requests.append(body)
            assert self.headers["x-amz-content-sha256"] == hashlib.sha256(body_bytes).hexdigest()
            status, frames = responses.pop(0)
            self.send_response(status)
            self.send_header("Content-Type", "application/vnd.amazon.eventstream")
            self.end_headers()
            # A complete prelude with an incomplete payload must return to
            # curl to receive the rest of the frame and handle cancellation.
            self.wfile.write(frames[:15])
            self.wfile.flush()
            time.sleep(0.05)
            self.wfile.write(frames[15:])
            return
        if route == "lmstudio_native":
            body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
            requests.append(body)
            if not responses:
                self.send_error(500, "unexpected extra request")
                return
            status, response = responses.pop(0)
            self.send_response(status)
            self.send_header("Content-Type", "text/event-stream")
            self.end_headers()
            data = response.encode()
            for i in range(0, len(data), 7):
                self.wfile.write(data[i:i+7])
            return
        if dialect == ANTHROPIC:
            assert self.headers["anthropic-version"] == "2023-06-01"
        body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        requests.append(body)
        if not responses:
            self.send_error(500, "unexpected extra request")
            return
        status, response = responses.pop(0)
        if response is None:
            received.set()
            release.wait(10)
            return
        self.send_response(status)
        self.send_header("Content-Type", "text/event-stream")
        self.end_headers()
        data = response.encode()
        for i in range(0, len(data), 7):
            self.wfile.write(data[i:i+7])


def expect(*streams, status=200):
    assert not responses, responses
    responses.extend((status, data) for data in streams)
    requests.clear()


def history(dialect, body):
    if dialect == GEMINI:
        return body["contents"][1:]
    if dialect == RESPONSES:
        return body["input"][1:]
    return body["messages"][2 if dialect == CHAT else 1:]


def continuation(dialect, calls, outputs, text=None):
    """Exactly one assistant batch and one correlated result per call, in original order."""
    invoke, results = [], []
    for (cid, name, args), output in zip(calls, outputs, strict=True):
        arguments = json.dumps(args, ensure_ascii=False)
        if dialect == RESPONSES:
            invoke.append(dict(type="function_call", call_id=cid, name=name, arguments=arguments))
            results.append(dict(type="function_call_output", call_id=cid, output=output))
        elif dialect == CHAT:
            invoke.append(dict(id=cid, type="function", function=dict(name=name, arguments=arguments)))
            results.append(dict(role="tool", tool_call_id=cid, content=output))
        elif dialect == ANTHROPIC:
            invoke.append(dict(type="tool_use", id=cid, name=name, input=args))
            results.append(dict(type="tool_result", tool_use_id=cid, content=output))
        else:
            invoke.append(dict(functionCall=dict(id=cid, name=name, args=args)))
            results.append(dict(functionResponse=dict(id=cid, name=name, response={"result": output})))
    if dialect == CHAT:
        message = dict(role="assistant", tool_calls=invoke)
        if text:
            message["content"] = text
        return [message] + results
    if dialect == ANTHROPIC:
        if text:
            invoke.insert(0, dict(type="text", text=text))
        return [dict(role="assistant", content=invoke), dict(role="user", content=results)]
    if dialect == GEMINI:
        if text:
            invoke.insert(0, dict(text=text))
        return [dict(role="model", parts=invoke), dict(role="user", parts=results)]
    if text:
        invoke.insert(0, dict(role="assistant", content=text))
    return invoke + results


with tempfile.TemporaryDirectory() as tmp, http.server.ThreadingHTTPServer(("127.0.0.1", 0), Fixture) as server:
    threading.Thread(target=server.serve_forever, daemon=True).start()
    workspace = Path(tmp, "repo")
    workspace.mkdir()
    source = workspace / "source.txt"
    source.write_text("fixture-value")
    second = workspace / 'quoted-"λ.txt'
    second.write_text("second-value")
    env = {"HOME": tmp, "TMPDIR": tmp, "PATH": os.environ["PATH"], "NO_PROXY": "*"}
    env["VERTEX_TOKEN"] = "fixture-token"
    opts = dict(env=env, cwd=workspace, text=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE)

    def run(*args, code=0):
        p = subprocess.run([cli, *args], timeout=12, **opts)
        assert p.returncode == code, (args, p.returncode, p.stdout, p.stderr)
        assert "fixture-private-error" not in p.stdout + p.stderr
        return p.stdout

    def rows(*args, code=0):
        return [json.loads(line) for line in run(*args, "--json", code=code).splitlines()]

    def journal(sid, kind):
        return [json.loads(e["payload"]) for e in rows("replay", sid) if e.get("kind") == kind]

    url = f"http://127.0.0.1:{server.server_port}/v1"

    def add(name, dialect=CHAT, base=None, credential_ref="none"):
        run("provider", "add", name, "--dialect", dialect, "--base-url", base or url,
            "--model", "fixture", "--credential-ref", credential_ref)

    # Interactive setup accepts custom endpoints through the same validator.
    master, slave = pty.openpty()
    wizard = subprocess.Popen([cli, "init"], cwd=workspace, env=env, stdin=slave, stdout=slave, stderr=slave)
    os.close(slave)
    wizard_output = bytearray()
    def wait_prompt(needle):
        deadline = time.monotonic() + 5
        while needle not in wizard_output:
            remaining = deadline - time.monotonic()
            assert remaining > 0 and select.select([master], [], [], remaining)[0], (needle, wizard_output)
            wizard_output.extend(os.read(master, 16384))
    try:
        wait_prompt(b"Category [1-4]")
        os.write(master, b"4\r")
        wait_prompt(b"Route name:")
        for value in ("custom-fixture", CHAT, url, "fixture", "none"):
            os.write(master, value.encode() + b"\r")
        wait_prompt(b"Saved custom route")
        assert wizard.wait(timeout=5) == 0, wizard_output
        assert "custom-fixture" in run("provider", "list")
        assert not requests
        run("provider", "remove", "custom-fixture")
    finally:
        if wizard.poll() is None:
            wizard.kill(); wizard.wait()
        os.close(master)

    digest = run("trust").strip().split("policy_digest=")[1]
    run("trust", "grant", digest)
    first = [("one", "read_file", {"path": source.name}), ("two", "read_file", {"path": second.name})]
    following = [("three", "read_file", {"path": source.name})]
    read_outputs = ["   1 | fixture-value", "   1 | second-value"]
    denial = ("denied", "delete_file", {"path": "../outside"})
    faults = {ANTHROPIC: ["missing_block_stop", "wrong_index", "duplicate_block_stop", "invalid_args",
                          "missing_tool_input", "incomplete"],
              RESPONSES: ["missing_item_stop", "missing_final_call", "mismatch", "changed_args", "incomplete"],
              GEMINI: ["blocked", "bad_part"], CHAT: ["missing_finish", "premature_finish", "incomplete"]}
    counts = {ANTHROPIC: (20, 7, 12, 3), RESPONSES: (20, None, 0, None),
              GEMINI: (20, 7, None, None), CHAT: (20, None, None, None)}
    for dialect in (RESPONSES, ANTHROPIC, GEMINI, CHAT):
        add(dialect, dialect)
        run("provider", "set-default", dialect)
        catalog = run("provider", "models")
        model_row = next(line for line in catalog.splitlines() if "· fixture ·" in line)
        if dialect == GEMINI:
            assert "context=unknown" in model_row and "max_input=8192 tokens" in model_row
        else:
            assert "context=8192 tokens" in model_row
        assert "max_output=2048 tokens" in model_row and "input_price=0.000001" in model_row
        requests.clear()
        assert "Provider discovery available" in run("doctor", "provider", dialect)
        assert not requests, "doctor must not send a generation request"
        answer = stream(dialect, text="done")
        expect(stream(dialect, first), stream(dialect, following), answer)
        events = rows("-p", "read")
        assert len(requests) == 3 and all("tools" in r for r in requests)
        check_tools(dialect, requests[0]["tools"])
        if dialect == ANTHROPIC:
            assert [r["max_tokens"] for r in requests] == [2048] * 3
        elif dialect == RESPONSES:
            assert [r["max_output_tokens"] for r in requests] == [2048] * 3
        elif dialect == CHAT:
            assert [r["max_completion_tokens"] for r in requests] == [2048] * 3
        elif dialect == GEMINI:
            assert [r["generationConfig"]["maxOutputTokens"] for r in requests] == [2048] * 3
        assert events[0]["input_budget_tokens"] == (7372 if dialect == GEMINI else 5529)
        assert events[0]["max_output_tokens"] == 2048
        assert events[-1]["status"] == "completed"
        expected = continuation(dialect, first, read_outputs)
        assert history(dialect, requests[1]) == expected, requests[1]
        expected += continuation(dialect, following, read_outputs[:1])
        assert history(dialect, requests[2]) == expected, requests[2]
        sid = events[0]["session_id"]
        assert json.loads(run("inspect", sid))["phase"] == "completed"
        keys = ("input", "output", "cache_read", "cache_write")
        usage = journal(sid, "usage.v1")
        assert len(usage) == 3 and len({u["attempt"] for u in usage}) == 3, usage
        assert [tuple(u[k] for k in keys) for u in usage] == [counts[dialect]] * 3, usage
        live = [e for e in events if e["event"] == "usage"]
        assert [tuple(u[k + "_tokens"] for k in keys) for u in live] == [counts[dialect]] * 3, live
        assert len(requests) == 3
        expect(answer)
        rows("resume", sid, "-p", "next")
        assert history(dialect, requests[0])[:-2] == expected, requests[0]
        assert json.loads(run("inspect", sid))["turn"] == 2

        # The model can request more than eight successive tool batches in one
        # turn. Check the actual wire transcript, attempt IDs and replay state.
        batches = [[(f"read-{i}", "read_file", {"path": source.name})] for i in range(12)]
        expect(*(stream(dialect, batch) for batch in batches), answer)
        long_turn = rows("-p", "follow all reads")
        long_sid = long_turn[0]["session_id"]
        assert long_turn[-1]["status"] == "completed" and len(requests) == 13
        assert history(dialect, requests[-1]) == [item for batch in batches
            for item in continuation(dialect, batch, read_outputs[:1])]
        assert [r["attempt"] for r in journal(long_sid, "usage.v1")] == [
            f"{long_sid}/1/{step}" for step in range(1, 14)]
        state = json.loads(run("inspect", long_sid))
        assert (state["phase"], state["step"], state["pending_effects"]) == ("completed", 13, 0)

        # Syntactically valid objects with invalid fields must return correlated
        # failures, not trigger approval, run a command or touch a target.
        rejected = list(rejected_calls())
        for start in range(0, len(rejected), 32):
            batch = rejected[start:start + 32]
            calls = [(f"bad-{i}", name, args) for i, (name, args, _) in enumerate(batch)]
            errors = [(name + " failed: " if name in READS else "Denied: ") + reason
                      for name, _, reason in batch]
            expect(stream(dialect, calls), answer)
            events = rows("-p", "reject invalid fields")
            assert not any(e["event"] == "approval_required" or e.get("ok") for e in events), events
            assert history(dialect, requests[1]) == continuation(dialect, calls, errors), requests[1]
            assert source.read_text() == "fixture-value" and not (workspace / "fresh").exists()
        expect(stream(dialect, [("dir", "list_dir", {}), ("all", "glob", {})]), answer)
        events = rows("-p", "optional fields")
        assert [e["ok"] for e in events if e["event"] == "tool_executed"] == [True, True]

        # Preparation refuses the invalid path; the host executes reads first.
        mixed = [denial, first[0]]
        expect(stream(dialect, mixed, text="Reading"), answer)
        rows("-p", "deny")
        denied = continuation(dialect, mixed, ["Denied: invalid or protected path", read_outputs[0]], "Reading")
        assert history(dialect, requests[1]) == denied, requests[1]
        write = [("write", "delete_file", {"path": source.name})]
        expect(stream(dialect, write))
        rows("-p", "write", code=3)
        assert len(requests) == 1 and source.exists()
        for decision, code in [("deny keep", 0), ("cancel", 5)]:
            expect(stream(dialect, write), *([answer] if code == 0 else []))
            proc = subprocess.run([cli, "-p", "delete", "--json", "--review"], input=decision + "\n",
                                  timeout=12, **opts)
            assert proc.returncode == code and source.exists(), (proc.stdout, proc.stderr)
            review_sid = json.loads(proc.stdout.splitlines()[0])["session_id"]
            review = json.loads(run("inspect", review_sid))
            assert review["pending_effects"] == 0 and not journal(review_sid, "effect_admitted.v1")
            if code == 0:
                assert history(dialect, requests[1]) == continuation(dialect, write, ["Denied: keep"])
            else:
                assert len(requests) == 1 and len(journal(review_sid, "usage.v1")) == 1
                assert json.loads(proc.stdout.splitlines()[-1])["status"] == "cancelled"
                expect(answer)
                rows("resume", review_sid, "-p", "continue")
                assert len(requests) == 1 and "delete_file" not in json.dumps(history(dialect, requests[0]))

        if dialect != GEMINI:
            faults[dialect].extend(["non_json", "comment", "duplicate_key"])
        for bad in faults[dialect] + ["malformed", "duplicate", "duplicate_id", "error", "http_error", "rate_limited",
                                      "disconnect", "truncated", "trailing_data", "trailing_field"]:
            calls = first if bad != "duplicate_id" else [first[0], first[0]]
            data = "data: {oops}\n\n" if bad == "malformed" else stream(dialect, calls, fault=bad)
            status = 403 if bad == "http_error" else 429 if bad == "rate_limited" else 200
            expect(data, status=status)
            code = 6 if bad in ("disconnect", "truncated", "trailing_data", "trailing_field") else 1
            events = rows("-p", bad, code=code)
            bad_sid = events[0]["session_id"]
            assert not any(e["event"] in ("approval_required", "tool_executed") for e in events), (dialect, bad, events)
            assert not journal(bad_sid, "effect_admitted.v1")
            assert len(requests) == 1 and source.read_text() == "fixture-value"
            if bad == "disconnect":
                state = json.loads(run("inspect", bad_sid))
                assert state["status"] == "uncertain" and state["pending_effects"] == 1
                assert len(journal(bad_sid, "usage.v1")) == 1
                rows("resume", bad_sid, "-p", "continue", code=6)
                assert len(requests) == 1

        # Provider setup discovery is non-billable and must never POST.
        expect()
        run("provider", "probe", dialect)
        assert not requests
        assert "Provider discovery available" in run("doctor", "provider", dialect)
        assert not requests
        for response, code in [(answer, 1), (stream(dialect, first, text="OK"), 1),
                               (stream(dialect, text="OK"), 0)]:
            expect(response)
            run("provider", "probe", dialect, "--allow-billable", code=code)
            assert len(requests) == 1 and "tools" not in requests[0]
            if dialect == RESPONSES:
                assert requests[0]["max_output_tokens"] == 2048
            elif dialect == CHAT:
                assert requests[0]["max_completion_tokens"] == 2048
            elif dialect == GEMINI:
                assert requests[0]["generationConfig"]["maxOutputTokens"] == 2048

        if dialect == ANTHROPIC:
            for model in ("id-only", "large-output"):
                env["LACCOLITH_MODEL"] = model
                expect(answer)
                rows("-p", "retain existing request default")
                assert requests[0]["max_tokens"] == 4096
            env["LACCOLITH_MODEL"] = "small-window"
            expect(answer)
            small = rows("-p", "bounded combined context")[0]
            assert requests[0]["max_tokens"] == 2048 and small["input_budget_tokens"] == 1843
            assert small["max_output_tokens"] is None  # a local cap is not catalog metadata
            env["LACCOLITH_MODEL"] = "too-small"
            expect()
            run("provider", "probe", dialect, "--allow-billable", code=1)
            assert not requests
            env.pop("LACCOLITH_MODEL")
        elif dialect == GEMINI:
            # Fits the input limit with headroom, but not if output is deducted again.
            expect(answer)
            start = rows("-p", "g" * 24000)[0]
            assert start["context_window_tokens"] is None and start["max_input_tokens"] == 8192
            assert start["input_budget_tokens"] == 7372 and len(requests) == 1
            expect()
            over = rows("-p", "g" * 30000, code=1)
            assert not requests and "input budget exceeded" in over[-1]["status"]

    # The explicit cache probe uses a bounded, identical synthetic prefix and
    # accepts a hit only when the provider reports cached input tokens.
    add("cache", CHAT)
    run("provider", "set-default", "cache")
    expect(cache_stream(), cache_stream())
    cache_rows = [json.loads(line) for line in run(
        "provider", "cache-probe", "cache", "--model", "fixture", "--allow-billable", "--json").splitlines()]
    cache_results = [row for row in cache_rows if row["event"] == "cache_probe_result.v1"]
    assert len(cache_results) == 2 and not cache_results[0]["repeat_hit"] and cache_results[1]["repeat_hit"]
    assert cache_results[1]["usage"]["cache_read"] == 10
    assert len(requests) == 2 and all(r["max_completion_tokens"] == 128 for r in requests)
    run("provider", "set-default", CHAT)
    run("provider", "remove", "cache")

    # Native LM Studio uses its own endpoint and stream event names. The
    # fixture refuses a compatibility path masquerading as native.
    add("lmstudio-native", "lmstudio_native", f"http://127.0.0.1:{server.server_port}")
    run("provider", "set-default", "lmstudio-native")
    expect(native_stream())
    native_events = rows("-p", "native lm studio")
    assert native_events[-1]["status"] == "completed" and len(requests) == 1
    assert requests[0]["model"] == "fixture" and "input" in requests[0]
    run("provider", "set-default", CHAT)
    run("provider", "remove", "lmstudio-native")

    # Vertex reuses Gemini wire parts but binds project/location and Bearer auth.
    vertex_base = f"http://127.0.0.1:{server.server_port}/v1/projects/proj/locations/us-central1/publishers/google"
    add("vertex", "vertex_gemini", vertex_base, "env:VERTEX_TOKEN")
    run("provider", "set-default", "vertex")
    expect(stream(GEMINI, text="vertex-ok"))
    vertex_events = rows("-p", "vertex request")
    assert vertex_events[-1]["status"] == "completed" and requests[0]["contents"]
    run("provider", "set-default", CHAT)
    run("provider", "remove", "vertex")

    # Bedrock Converse loopback checks deterministic SigV4 headers and
    # incremental EventStream frame decoding.
    env["AWS_SECRET_ACCESS_KEY"] = "fixture-secret"
    env["AWS_ACCESS_KEY_ID"] = "fixture-access"
    bedrock_base = f"http://127.0.0.1:{server.server_port}/bedrock"
    add("bedrock", "bedrock_converse", bedrock_base, "env:AWS_ACCESS_KEY_ID")
    run("provider", "set-default", "bedrock")
    expect(bedrock_stream())
    bedrock_events = rows("-p", "bedrock converse")
    assert bedrock_events[-1]["status"] == "completed" and "bedrock-ok" in json.dumps(bedrock_events)
    run("provider", "set-default", CHAT)
    run("provider", "remove", "bedrock")

    # Supervised bridge receives a private request file and emits strict JSONL.
    bridge = workspace / "bridge.py"
    bridge.write_text("""#!/usr/bin/env python3
import json, pathlib, sys
request = json.loads(pathlib.Path(sys.argv[2]).read_text())
print(json.dumps({\"type\":\"started\",\"response_id\":\"bridge-1\",\"model\":request[\"model\"]}))
print(json.dumps({\"type\":\"text_delta\",\"text\":\"bridge-ok\"}))
print(json.dumps({\"type\":\"completed\",\"stop_reason\":\"stop\"}))
""")
    bridge.chmod(0o700)
    add("bridge", "supervised_cli", f"cli://{bridge}")
    run("provider", "set-default", "bridge")
    bridge_events = rows("-p", "supervised bridge")
    assert bridge_events[-1]["status"] == "completed"
    run("provider", "set-default", CHAT)
    run("provider", "remove", "bridge")

    transaction_args = {"edits": [
        {"path": source.name, "old_text": "fixture-value", "new_text": "transaction-value"},
        {"path": second.name, "old_text": "second-value", "new_text": "transaction-second"}]}
    transaction_call = [("transaction", "edit_files_transaction", transaction_args)]
    # Compute independently from the actual files, then compare with both
    # the review shown to the user and the durable preflight.
    def image_manifest(side):
        images = [[index, path.name, path.stat().st_mode & 0o777,
                   hashlib.blake2b(path.read_bytes(), digest_size=32).hexdigest()]
                  for index, path in enumerate((source, second))]
        data = json.dumps(["transaction-images-v1", side, images],
                          ensure_ascii=False, separators=(",", ":")).encode()
        return hashlib.blake2b(data, digest_size=32).hexdigest()

    basis = image_manifest("preimage")
    expect(stream(CHAT, transaction_call), answer)
    with subprocess.Popen([cli, "-p", "multi-file transaction", "--json", "--review"],
                          **{**opts, "stdin": subprocess.PIPE}) as proc:
        seen = []
        approval = None
        for line in proc.stdout:
            row = json.loads(line); seen.append(row)
            if row["event"] == "approval_required":
                approval = row
                break
        assert approval is not None and len(approval["preview"]) > 4
        assert source.name in json.dumps(approval["preview"]) and "quoted-" in json.dumps(approval["preview"]), approval
        proc.stdin.write("approve " + approval["digest"] + "\n"); proc.stdin.flush()
        tail = [json.loads(line) for line in proc.stdout]
        seen += tail
        assert proc.wait(timeout=10) == 0, (seen, proc.stderr.read())
    assert source.read_text() == "transaction-value" and second.read_text() == "transaction-second"
    result = image_manifest("postimage")
    assert approval["preview"][-2:] == ["basis " + basis, "result " + result], approval
    [sid] = [e["session_id"] for e in seen if e["event"] == "turn_started"]
    journal_rows = rows("replay", sid)
    tx_intents = [json.loads(e["payload"]) for e in journal_rows if e.get("kind") == "tx_intent.v1"]
    assert [e["path"] for e in tx_intents] == [source.name, second.name], tx_intents
    assert len({e["operation_id"] for e in tx_intents}) == 1
    [preflight] = [json.loads(e["payload"]) for e in journal_rows if e.get("kind") == "tx_preflight_ok.v1"]
    assert preflight["approval_digest"] == approval["digest"]
    assert preflight["basis_manifest"] == basis and preflight["result_manifest"] == result
    assert all(e["operation_id"] == preflight["operation_id"] and
               e["transaction_id"] == preflight["transaction_id"] for e in tx_intents)
    assert any(e.get("kind") == "tx_committed.v1" for e in journal_rows)
    assert json.loads(run("inspect", sid))["pending_effects"] == 0

    # Kill-like settlement failure after a committed transaction must reconcile
    # from the transaction journal, settle the provider tool effect once, and
    # resume without replaying the multi-file write.
    expect(answer)
    seed = rows("-p", "transaction-recovery-seed")[0]["session_id"]
    source.write_text("fixture-value"); second.write_text("second-value")
    state_db = next((Path(tmp) / ".local/state/laccolith").glob("*/journal.db"))
    with sqlite3.connect(state_db) as db:
        db.execute("CREATE TRIGGER interrupt_outer_settlement BEFORE INSERT ON journal_events "
                   "WHEN NEW.kind='effect_settled.v1' BEGIN SELECT RAISE(ABORT,'fixture interruption'); END")
    try:
        expect(stream(CHAT, transaction_call))
        proc = subprocess.Popen([cli, "-p", "multi-file transaction", "--json", "--review"],
                                stdin=subprocess.PIPE, **opts)
        seen = []
        try:
            for line in proc.stdout:
                row = json.loads(line); seen.append(row)
                if row["event"] == "approval_required":
                    proc.stdin.write("approve " + row["digest"] + "\n")
                    proc.stdin.flush()
            exit_code = proc.wait(timeout=12)
        finally:
            if proc.poll() is None:
                proc.kill(); proc.wait()
        assert exit_code != 0 and source.read_text() == "transaction-value" \
            and second.read_text() == "transaction-second", (exit_code, seen, proc.stderr.read())
    finally:
        with sqlite3.connect(state_db) as db:
            db.execute("DROP TRIGGER IF EXISTS interrupt_outer_settlement")
    interrupted_sid = seen[0]["session_id"]
    state_after_failure = run("inspect", interrupted_sid)
    assert json.loads(state_after_failure)["pending_effects"] == 1, (state_after_failure, run("replay", interrupted_sid, "--json"))
    expect(answer, answer)
    resumed = rows("resume", interrupted_sid, "-p", "continue after transaction recovery")
    assert len(requests) == 2 and resumed[-1]["event"] == "turn_completed"
    assert json.loads(run("inspect", interrupted_sid))["pending_effects"] == 0
    recovered_rows = rows("replay", interrupted_sid)
    assert sum(e.get("kind") == "effect_settled.v1" for e in recovered_rows) == 1
    assert sum(e.get("kind") == "tx_committed.v1" for e in recovered_rows) == 1

    # A stale second member refuses the whole preflight before approval/writes.
    source.write_text("fixture-value"); second.write_text("second-value")
    invalid_args = {"edits": [
        {"path": source.name, "old_text": "fixture-value", "new_text": "would-write"},
        {"path": second.name, "old_text": "not-present", "new_text": "stale"}]}
    expect(stream(CHAT, [("stale-tx", "edit_files_transaction", invalid_args)]), answer)
    events = rows("-p", "stale transaction")
    assert not any(e["event"] == "approval_required" for e in events)
    assert source.read_text() == "fixture-value" and second.read_text() == "second-value"

    # A URL path or arbitrary route label cannot select auth or feature losses.
    env["FIXTURE_KEY"] = "fixture-key"
    run("provider", "add", "anthropic-compat-fake", "--dialect", CHAT, "--base-url",
        url.replace("/v1", "/azure/v1"), "--model", "fixture", "--credential-ref", "env:FIXTURE_KEY")
    report = run("provider", "show", "--effective", "anthropic-compat-fake")
    assert "cache_control" not in report and "Local OpenAI-compatible" in report
    run("provider", "probe", "anthropic-compat-fake")
    run("provider", "remove", "anthropic-compat-fake")
    run("provider", "add", "remote", "--dialect", CHAT, "--base-url",
        "https://localhost.example.org/anthropic/v1", "--model", "fixture", "--credential-ref", "env:FIXTURE_KEY")
    report = run("provider", "show", "--effective", "remote")  # local metadata only
    assert "cache_control" not in report and "Local OpenAI-compatible" not in report
    run("provider", "remove", "remote")

    # Local admission uses catalog budgets but preserves the selected model.
    expect()
    refused = rows("-p", "x" * 24000, code=1)
    assert refused[0]["input_budget_tokens"] == 5529 and not requests
    assert "input budget exceeded" in refused[-1]["status"]
    expect(answer)
    prior = rows("-p", "prior-context-" + "x" * 16000)[0]["session_id"]
    expect(answer)
    rows("resume", prior, "-p", "new-context-" + "y" * 10000)
    assert len(requests) == 1 and "prior-context-" not in json.dumps(requests[0])
    try:
        for model, tools in [("chat-only", False), ("id-only", True)]:
            env["LACCOLITH_MODEL"] = model
            expect(answer)
            events = rows("-p", "explicit model with no context metadata")
            assert events[0]["context_window_tokens"] is None
            assert events[0]["input_budget_tokens"] is None
            assert len(requests) == 1 and requests[0]["model"] == model
            assert ("tools" in requests[0]) == tools

        # The prefix is part of this Chat Completions ID. The catalog also
        # contains the distinct ID "fixture", with a smaller context window.
        env["LACCOLITH_MODEL"] = "models/fixture"
        expect(answer)
        selected = rows("-p", "namespaced model")[0]
        assert selected["context_window_tokens"] == 32768, selected
        assert selected["model"] == requests[0]["model"] == "models/fixture"
        assert selected["metadata_status"] == "available"
        Fixture.catalog_available = False
        try:
            expect(answer)
            missing = rows("-p", "catalog offline")[0]
            assert missing["metadata_status"] == "http_503" and missing["model"] == "models/fixture"
            assert missing["input_budget_tokens"] is None and missing["max_input_tokens"] is None
            assert requests[0]["model"] == "models/fixture"
        finally:
            Fixture.catalog_available = True

        # A complete response can still violate the selected model's contract.
        # Reject the calls, not the settlement or the usage of the paid attempt.
        env["LACCOLITH_MODEL"] = "chat-only"
        expect(stream(CHAT, first))
        events = rows("-p", "unexpected tools", code=1)
        rejected_sid = events[0]["session_id"]
        assert events[-1]["status"] == "incomplete: selected_model_tool_calling_unavailable"
        assert len(requests) == 1 and "tools" not in requests[0]
        assert not any(e["event"] in ("approval_required", "tool_executed") for e in events)
        assert not journal(rejected_sid, "effect_admitted.v1")
        assert json.loads(run("inspect", rejected_sid))["pending_effects"] == 0
        [usage] = journal(rejected_sid, "usage.v1")
        assert usage["input"] == 20
        attempts = [(e["kind"], e["payload"]) for e in rows("replay", rejected_sid)
                    if e.get("kind", "").startswith("attempt_")]
        assert attempts == [("attempt_admitted", usage["attempt"]), ("attempt_settled", usage["attempt"])]
        expect(answer)
        rows("resume", rejected_sid, "-p", "continue without tools")
        assert len(requests) == 1 and "tool_calls" not in json.dumps(requests[0])
    finally:
        env.pop("LACCOLITH_MODEL", None)

    # Explicit zero and absent usage must not collapse to the same value.
    expect(chat({"content": "no usage"}, "stop") + DONE.rstrip())
    unknown = rows("-p", "unreported")
    [record] = journal(unknown[0]["session_id"], "usage.v1")
    assert all(record[key] is None for key in keys)
    [live] = [e for e in unknown if e["event"] == "usage"]
    assert all(live[key + "_tokens"] is None for key in keys)

    routes = run("provider", "list").splitlines()
    assert len(routes) == 4
    names = [f"worker-{n}" for n in range(16)]
    with ThreadPoolExecutor(max_workers=8) as pool:
        list(pool.map(add, names))
        route_list = run("provider", "list").splitlines()
        assert route_list[:4] == routes and sorted(route_list[4:]) == sorted(names), route_list
        list(pool.map(lambda name: run("provider", "remove", name), names))
    assert run("provider", "list").splitlines() == routes
    config = Path(tmp, ".config/laccolith/config.toml")
    assert config.stat().st_mode & 0o777 == 0o600
    assert not list(config.parent.glob(".laccolith-*.tmp"))
    with ThreadPoolExecutor(max_workers=6) as pool:
        racers = [pool.submit(subprocess.run, [cli, "provider", "add", "duplicate", "--base-url", url,
                                                "--credential-ref", "none"], timeout=12, **opts) for _ in range(6)]
        assert sorted(r.result().returncode for r in racers) == [0, 1, 1, 1, 1, 1]
    run("provider", "remove", "duplicate")
    assert run("provider", "list").splitlines() == routes

    expect(answer)
    run("reexecute", sid, "--confirm", "--json")
    for decision in ("wrong", "stale", "approve"):
        edits = [("edit", "edit_file", {"path": source.name, "old_text": "fixture-value",
                                         "new_text": "approved-value"})]
        expect(stream(CHAT, edits), *([] if decision == "wrong" else [answer]))
        source.write_text("fixture-value")
        with subprocess.Popen([cli, "-p", "edit", "--json", "--review"],
                              stdin=subprocess.PIPE, **opts) as proc:
            for line in proc.stdout:
                proposal = json.loads(line)
                if proposal["event"] == "approval_required":
                    break
            assert "approved-value" in str(proposal["preview"])
            if decision == "stale":
                source.write_text("external fixture-value")
            token = "wrong" if decision == "wrong" else proposal["digest"]
            stdout, stderr = proc.communicate("approve " + token + "\n", timeout=10)
            assert proc.returncode == (3 if decision == "wrong" else 0), (stdout, stderr)
            if decision == "stale":
                assert '"ok":false' in stdout
        assert source.read_text() == {"stale": "external fixture-value",
            "wrong": "fixture-value", "approve": "approved-value"}[decision]

    expect(None)
    proc = subprocess.Popen([cli, "-p", "kill", "--json"], **opts)
    try:
        assert received.wait(8)
    finally:
        proc.kill()
        stdout, _ = proc.communicate(timeout=5)
        release.set()
    interrupted = json.loads(stdout.splitlines()[0])["session_id"]
    assert json.loads(run("inspect", interrupted))["status"] == "uncertain"
    run("resume", interrupted, "-p", "continue", "--json", code=6)
    run("reexecute", interrupted, "--confirm", "--json", code=6)
    assert len(requests) == 1
    [op] = json.loads(run("inspect", interrupted))["pending"]
    assert op["kind"] == "provider" and op["resolvable"]
    run("resolve", interrupted, op["operation_id"], "--acknowledge-unknown", "--json")
    expect(answer)
    rows("resume", interrupted, "-p", "different prompt")
    assert len(requests) == 1 and "kill" not in json.dumps(requests[0]["messages"])
    (workspace / "AGENTS.md").write_text("changed instructions")
    assert "trusted=false" in run("trust")
    run("trust", "grant", digest, code=2)
    run("trust", "revoke")
    server.shutdown()
print("provider fixtures: four native dialects plus Vertex, LM Studio, Bedrock EventStream and supervised bridge routes passed")
