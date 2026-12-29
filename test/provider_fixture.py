"""Exercise the real CLI, journal and curl boundary with loopback-only routes."""
from concurrent.futures import ThreadPoolExecutor
import hashlib
import hmac
import http.server
import json
import os
from pathlib import Path
import pty
import select
import signal
import socket
import sqlite3
import struct
import zlib
from urllib.parse import quote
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
BEDROCK = "bedrock_converse"
bedrock_pending = threading.Event()
bedrock_release = threading.Event()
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
        if dialect == BEDROCK:
            assert set(tool) == {"toolSpec"}
            fn = tool["toolSpec"]
        name = fn["name"]
        seen.add(name)
        assert fn["description"]
        if name == "edit_files_transaction":
            assert all(word in fn["description"] for word in ("ordered", "visible", "conditional rollback"))
            assert "atomic" not in fn["description"]
        if dialect == BEDROCK:
            assert set(fn) == {"name", "description", "inputSchema"}
            schema = fn["inputSchema"]["json"]
        else:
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
    if fault == "early_done":
        return s + DONE
    if fault == "duplicate_done":
        return s + terminal + DONE + DONE
    if fault == "data_after_done":
        return s + terminal + DONE + frame({"delta": "unexpected"}, "response.output_text.delta")
    return s + terminal * (2 if fault == "duplicate" else 1)


def native_stream(text="OK", finish=True):
    # LM Studio 0.4.0 REST v1. The final envelope repeats the generated output.
    model = {"model_instance_id": "fixture"}
    rendered = (anthropic("chat.start", **model) + anthropic("prompt_processing.start") +
                anthropic("prompt_processing.end") + anthropic("message.start") +
                anthropic("message.delta", content=text) + anthropic("message.end"))
    if not finish:
        return rendered
    return rendered + anthropic("chat.end", result=dict(**model,
        output=[dict(type="message", content=text)], stats=dict(input_tokens=20, total_output_tokens=1)))


# Bedrock Runtime 2023-09-30, REST/JSON ConverseStream. The event name
# travels in the headers. Only the member's value is serialized as JSON.
# https://docs.aws.amazon.com/bedrock/latest/APIReference/API_runtime_ConverseStream.html
# https://smithy.io/2.0/aws/amazon-eventstream.html
def event_header(key, value):
    data = value.encode()
    return bytes([len(key)]) + key.encode() + struct.pack(">BH", 7, len(data)) + data


def add_crc(data):
    return data + struct.pack(">I", zlib.crc32(data))


def event_message(headers, body):
    prelude = struct.pack(">II", 16 + len(headers) + len(body), len(headers))
    return add_crc(add_crc(prelude) + headers + body)


def bedrock_frame(event, payload, *, kind="event", content="application/json", extra=b""):
    tag = ":exception-type" if kind == "exception" else ":event-type"
    headers = event_header(tag, event) + event_header(":content-type", content)
    headers += event_header(":message-type", kind) + extra
    return event_message(headers, json.dumps(payload, ensure_ascii=False).encode())


def bedrock_stream(calls=(), text="bedrock-ok", fault=None):
    start = bedrock_frame("messageStart", {"role": "assistant"})
    blocks = b""
    if text:
        blocks = bedrock_frame("contentBlockDelta", {"contentBlockIndex": 0, "delta": {"text": text}})
        blocks += bedrock_frame("contentBlockStop", {"contentBlockIndex": 0})
    for index, (cid, name, args) in enumerate(calls, int(bool(text))):
        identity = {"toolUseId": cid, "name": name}
        if fault == "server_tool":
            identity["type"] = "server_tool_use"
        if fault != "missing_start":
            blocks += bedrock_frame("contentBlockStart", {
                "contentBlockIndex": index, "start": {"toolUse": identity}})
        data = json.dumps(args, ensure_ascii=False)
        if fault == "invalid_input":
            data = data[:-1]
        if fault == "duplicate_key":
            data = '{"path":"source.txt","path":"other"}'
        for piece in (data[:8], data[8:]):
            blocks += bedrock_frame("contentBlockDelta", {
                "contentBlockIndex": index + int(fault == "wrong_index"),
                "delta": {"toolUse": {"input": piece}}})
        if fault != "missing_stop":
            blocks += bedrock_frame("contentBlockStop", {"contentBlockIndex": index})
    reason = "tool_use" if calls else "end_turn"
    if fault == "wrong_reason":
        reason = "end_turn"
    if fault == "incomplete":
        reason = "max_tokens"
    stop = bedrock_frame("messageStop", {"stopReason": reason})
    metadata = bedrock_frame("metadata", {
        "usage": {"inputTokens": 20, "outputTokens": -1 if fault == "bad_usage" else 7,
                  "totalTokens": 27, "cacheReadInputTokens": 12, "cacheWriteInputTokens": 0},
        "metrics": {"latencyMs": 8}})
    exception = bedrock_frame("throttlingException", {"message": "fixture-private-error"}, kind="exception")
    if fault == "early_metadata":
        return start + blocks + metadata + stop
    if fault == "exception":
        return start + blocks + exception
    if fault == "duplicate_stop":
        stop += stop
    if fault == "missing_metadata":
        return start + blocks + stop
    complete = start + blocks + stop + metadata
    if fault == "late_exception":
        return complete + exception
    if fault == "unmodeled_error":
        return complete + event_message(event_header(":message-type", "error") +
            event_header(":error-code", "error") + event_header(":error-message", "fixture-private-error"), b"")
    if fault == "truncated":
        return complete[:-1]
    if fault == "partial_exception":
        return complete + exception[:15]
    if fault == "duplicate_metadata":
        return complete + metadata
    if fault == "frame_crc":
        return complete[:-1] + bytes([complete[-1] ^ 1])
    if fault == "prelude_crc":
        broken = start[:8] + bytes([start[8] ^ 1]) + start[9:-4]
        return add_crc(broken) + blocks + stop + metadata
    if fault == "oversized":
        return add_crc(struct.pack(">II", 8 * 1024 * 1024 + 1, 30))
    if fault == "bad_lengths":
        return add_crc(struct.pack(">II", 16, 4))
    if fault == "wrong_member":
        start = bedrock_frame("chunk", {"messageStart": {"role": "assistant"}})
    if fault == "duplicate_header":
        start = bedrock_frame("messageStart", {"role": "assistant"}, extra=event_header(":event-type", "x"))
    if fault == "bad_header":
        start = bedrock_frame("messageStart", {"role": "assistant"}, extra=b"\x03bad\x07\xff\xff")
    if fault == "wrong_media":
        start = bedrock_frame("messageStart", {"role": "assistant"}, content="text/plain")
    return start + blocks + stop + metadata


def check_bedrock_request(handler, data):
    headers = handler.headers
    assert headers["Accept"] == "application/vnd.amazon.eventstream"
    assert headers["Content-Type"] == "application/json"
    assert headers["x-amz-date"] == "20260101T120000Z"
    assert headers["x-amz-security-token"] == "fixture-session"
    payload = hashlib.sha256(data).hexdigest()
    assert headers["x-amz-content-sha256"] == payload
    signed = "host;x-amz-content-sha256;x-amz-date;x-amz-security-token"
    canonical = "".join(f"{name}:{headers[name]}\n" for name in signed.split(";"))
    request = "\n".join(["POST", quote(handler.path), "", canonical, signed, payload])
    scope = "20260101/us-east-1/bedrock/aws4_request"
    to_sign = "\n".join(["AWS4-HMAC-SHA256", headers["x-amz-date"], scope,
                          hashlib.sha256(request.encode()).hexdigest()])
    key = b"AWS4fixture-secret"
    for field in scope.split("/"):
        key = hmac.digest(key, field.encode(), "sha256")
    signature = hmac.new(key, to_sign.encode(), "sha256").hexdigest()
    assert headers["Authorization"] == (f"AWS4-HMAC-SHA256 Credential=fixture-access/{scope}, "
                                        f"SignedHeaders={signed}, Signature={signature}")


def cache_stream():
    return (chat({"content": "OK"}) + chat({}, "stop") +
            frame({"choices": [], "usage": {"prompt_tokens": 20,
                  "completion_tokens": 1,
                  "prompt_tokens_details": {"cached_tokens": 10}}}) + DONE)


class Fixture(http.server.BaseHTTPRequestHandler):
    catalog_available = True
    catalog_type = "Application/JSON; charset=utf-8"
    stream_type = "text/event-stream; charset=utf-8"
    catalog_status = 200

    def log_message(self, *args):
        pass

    def do_GET(self):
        if self.path == "/proxy/v1/models":
            if self.headers.get("Authorization") != "Bearer fixture-token":
                self.send_error(401)
                return
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.end_headers()
            self.wfile.write(b'{"data":[{"id":"other"},{"id":"gateway/fixture"}]}')
            return
        if self.path.endswith("/api/v1/models"):
            if not self.catalog_available:
                self.send_error(503)
                return
            self.send_response(200)
            self.send_header("Content-Type", self.catalog_type)
            self.end_headers()
            self.wfile.write(b'{"models":[{"type":"llm","key":"fixture","max_context_length":8192,"capabilities":{"trained_for_tool_use":true}}]}')
            return
        if self.path == "/azure/v1/models":
            assert self.headers["Authorization"] == "Bearer fixture-key" and "api-key" not in self.headers
        elif self.path.startswith("/v1/projects/"):
            assert self.headers["Authorization"] == "Bearer fixture-token"
            self.send_response(200)
            self.send_header("Content-Type", self.catalog_type)
            self.end_headers()
            self.wfile.write(b'{"data":[{"id":"fixture","context_length":8192,"max_output_tokens":2048}]}')
            return
        elif self.path.startswith("/bedrock/"):
            requests.append("unexpected Bedrock discovery request")
            self.send_error(404)
            return
        else:
            assert self.path == "/v1/models"
        assert self.headers["Accept"] == "application/json"
        if dialect == ANTHROPIC:
            assert self.headers["anthropic-version"] == "2023-06-01"
        if not self.catalog_available:
            self.send_error(503)
            return
        self.send_response(self.catalog_status)
        self.send_header("Content-Type", self.catalog_type)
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
            {"id": "gpt-6.1-sol", "object": "model", "owned_by": "gateway"},
            {"id": "large-output", "max_output_tokens": 8192},
            {"id": "small-window", "context_length": 4096},
            {"id": "tight", "input_token_limit": 512},
            {"id": "too-small", "input_token_limit": 1}]}).encode())

    def do_POST(self):
        if self.path.endswith("/api/v1/chat"):
            route = "lmstudio_native"
        elif "/projects/" in self.path:
            route = "vertex_gemini"
        elif self.path.startswith("/bedrock/"):
            route = "bedrock_converse"
        else:
            route = dialect
        routes = {ANTHROPIC: "/v1/messages", RESPONSES: "/v1/responses", CHAT: "/v1/chat/completions",
                  GEMINI: "/v1/models/fixture:streamGenerateContent?alt=sse",
                  "vertex_gemini": "/v1/projects/proj/locations/us-central1/publishers/google/models/fixture:streamGenerateContent?alt=sse",
                  BEDROCK: "/bedrock/model/fixture%3A0/converse-stream",
                  "lmstudio_native": "/api/v1/chat"}
        if self.path == "/proxy/v1/responses":
            assert self.headers.get("Authorization") == "Bearer fixture-token"
        else:
            assert self.path == routes[route], (self.path, routes[route], route)
        if route == BEDROCK:
            data = self.rfile.read(int(self.headers["Content-Length"]))
            check_bedrock_request(self, data)
            requests.append(json.loads(data))
            status, frames = responses.pop(0)
            self.send_response(status)
            self.send_header("Content-Type", "application/vnd.amazon.eventstream")
            self.end_headers()
            if frames is None:
                # Wait after a valid messageStop with an incomplete metadata
                # frame. An early terminal would make the call executable.
                self.wfile.write(bedrock_stream(first)[:-1])
                self.wfile.flush()
                bedrock_pending.set()
                bedrock_release.wait(10)
                return
            # Split the prelude and headers, then divide UTF-8 and CRC fields.
            self.wfile.write(frames[:5])
            self.wfile.flush()
            time.sleep(0.005)
            self.wfile.write(frames[5:15])
            self.wfile.flush()
            time.sleep(0.005)
            for i in range(15, len(frames), 7):
                self.wfile.write(frames[i:i+7])
            return
        assert self.headers["Accept"] == "text/event-stream"
        if route == "lmstudio_native":
            body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
            requests.append(body)
            if not responses:
                self.send_error(500, "unexpected extra request")
                return
            status, response = responses.pop(0)
            self.send_response(status)
            self.send_header("Content-Type", self.stream_type)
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
        self.send_header("Content-Type", self.stream_type)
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
        elif dialect == BEDROCK:
            invoke.append(dict(toolUse=dict(toolUseId=cid, name=name, input=args)))
            results.append(dict(toolResult=dict(toolUseId=cid, content=[dict(text=output)])))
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
    if dialect == BEDROCK:
        if text:
            invoke.insert(0, dict(text=text))
        return [dict(role="assistant", content=invoke), dict(role="user", content=results)]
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

    def run(*args, code=0, error=None):
        p = subprocess.run([cli, *args], timeout=12, **opts)
        assert p.returncode == code, (args, p.returncode, p.stdout, p.stderr)
        assert "fixture-private-error" not in p.stdout + p.stderr
        if error is not None:
            assert error in p.stderr, (args, p.stderr)
        return p.stdout

    def rows(*args, code=0):
        return [json.loads(line) for line in run(*args, "--json", code=code).splitlines()]

    def journal(sid, kind):
        return [json.loads(e["payload"]) for e in rows("replay", sid) if e.get("kind") == kind]

    def check_transport(events, steps=1, media='text/event-stream'):
        sid = events[0]['session_id']
        observed = journal(sid, 'transport.v1')
        expected = [dict(attempt=f'{sid}/1/{step}', transport='http' if media else 'bridge',
                         http_status=200 if media else None, http_version='HTTP/1.0' if media else None,
                         content_type=media, curl_code=0 if media else None) for step in range(1, steps + 1)]
        assert observed == expected, (observed, expected)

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
              RESPONSES: ["missing_item_stop", "missing_final_call", "mismatch", "changed_args", "incomplete",
                          "early_done", "duplicate_done", "data_after_done"],
              GEMINI: ["blocked", "bad_part"], CHAT: ["missing_finish", "premature_finish", "incomplete"]}
    counts = {ANTHROPIC: (20, 7, 12, 3), RESPONSES: (20, None, 0, None),
              GEMINI: (20, 7, None, None), CHAT: (20, None, None, None)}
    # A stopped listener, a missing local key and an upstream quota refusal
    # require different fixes. No automatic retry or change of model.
    dialect = RESPONSES
    # Probing a bind-only socket can time out on macOS instead of getting ECONNREFUSED.
    # A connected client's local port stays reserved without a listener.
    with socket.create_connection(server.server_address, timeout=5) as client:
        add("stopped", RESPONSES, f"http://127.0.0.1:{client.getsockname()[1]}/v1")
        diagnostic = run("doctor", "provider", "stopped")
        assert "transport_error(curl=7)" in diagnostic and "service is running" in diagnostic, diagnostic
        run("provider", "remove", "stopped")
    run("provider", "add", "gateway", "--dialect", RESPONSES,
        "--base-url", url.replace("/v1", "/proxy/v1"), "--model", "gateway/fixture",
        "--credential-ref", "none")
    assert "No credential sent" in run("doctor", "provider", "gateway")
    run("provider", "probe", "gateway", "--allow-billable", code=1, error="No credential sent")
    assert not requests
    run("provider", "rotate", "gateway", "--credential-ref", "env:VERTEX_TOKEN")
    env["LACCOLITH_MODEL"] = "auto"
    assert "first listed model (other)" in run("provider", "probe", "gateway")
    assert not requests
    env.pop("LACCOLITH_MODEL")
    expect(stream(RESPONSES, text="OK"))
    run("provider", "probe", "gateway", "--allow-billable")
    assert len(requests) == 1 and requests[0]["model"] == "gateway/fixture"
    assert requests[0]["input"] == [{"role": "user", "content": "Reply with exactly OK and nothing else."}]
    expect(stream(RESPONSES, text="fixture-private-error"))
    run("provider", "probe", "gateway", "--allow-billable", code=1, error="reply did not match OK")
    expect(json.dumps({"error": {"code": "insufficient_user_quota",
                                 "message": "fixture-private-error"}}), status=403)
    rejected = rows("-p", "limited", code=1)
    assert len(requests) == 1 and "HTTP 403 · insufficient quota" in rejected[-1]["status"]
    assert not any(e["event"] == "tool_executed" for e in rejected)
    expect(json.dumps({"error": {"code": "content-blocked", "type": "agent_router_api_error",
                                 "message": "fixture-private-error"}}), status=400)
    rejected = rows("-p", "Hello!", code=1)
    assert len(requests) == 1 and requests[0]["input"] == [{"role": "user", "content": "Hello!"}]
    assert "[INDEX]" in requests[0]["instructions"]
    assert "HTTP 400 · provider blocked the request (content-blocked)" in rejected[-1]["status"]
    assert not any(e["event"] == "tool_executed" for e in rejected)
    run("provider", "remove", "gateway")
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
        if dialect in (CHAT, RESPONSES):
            named = run("provider", "models", dialect)
            assert "gpt-6.1-sol · context=~1050000" in named
            assert "id-only · context=unknown" in named and not requests
            env["LACCOLITH_MODEL"] = "gpt-6.1-sol"
            expect(answer)
            start = rows("-p", "sparse catalog")[0]
            assert start["metadata_status"] == "estimated" and start["input_budget_tokens"] == 829800
            assert start["context_window_tokens"] == 1050000 and start["max_output_tokens"] == 128000
            assert start["tool_calling"] is None
            assert len(requests) == 1 and requests[0]["model"] == "gpt-6.1-sol"
            assert not {"max_tokens", "max_completion_tokens", "max_output_tokens"} & requests[0].keys()
            env.pop("LACCOLITH_MODEL")
            expect(json.dumps({"error": {"code": "upstream_error", "message": "fixture-private-error"}}), status=429)
            failure = rows("-p", "limited", code=1)
            assert len(requests) == 1 and "HTTP 429 · upstream error" in failure[-1]["status"]
            assert not any(e["event"] == "tool_executed" for e in failure)
            expect(frame({"error": {"code": "upstream_error", "message": "fixture-private-error"}}) + DONE)
            failure = rows("-p", "gateway error inside SSE", code=1)
            assert len(requests) == 1 and "upstream error" in failure[-1]["status"]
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
        first_input, offset = {GEMINI: ("contents", 0), RESPONSES: ("input", 0),
                               CHAT: ("messages", 1), ANTHROPIC: ("messages", 0)}[dialect]
        assert all(body[first_input][offset] == requests[0][first_input][offset] for body in requests)
        costs = journal(events[0]["session_id"], "request_budget.v1")
        check_transport(events, steps=3)
        assert len(costs) == 3 and costs[0]["estimated_tokens"] == events[0]["estimated_tokens"]
        for cost, body in zip(costs, requests):
            actual = len(json.dumps(body, ensure_ascii=False, separators=(",", ":")).encode())
            assert cost["bytes"] == actual and cost["estimated_tokens"] == (actual + 3) // 4
            assert cost["prefix"] == events[0]["prefix_digest"]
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

        env["LACCOLITH_MODEL"] = "tight"
        expect()
        tight = rows("-p", "ping", code=1)
        assert tight[0]["input_budget_tokens"] == 460 < tight[0]["estimated_tokens"]
        assert not requests and "input budget exceeded" in tight[-1]["status"]
        env.pop("LACCOLITH_MODEL")
        if dialect == CHAT:
            Fixture.catalog_type = "text/html"
            run("provider", "probe", CHAT, code=1)
            assert "media_type" in run("doctor", "provider", CHAT) and not requests
            Fixture.catalog_type = "application/json; charset=UTF-8"
            Fixture.catalog_status = 401
            assert "Authentication failed" in run("doctor", "provider", CHAT) and not requests
            Fixture.catalog_status = 200
            assert "HTTP/1.0" in run("provider", "probe", CHAT)
            Fixture.stream_type = "text/html"
            expect(stream(dialect, first, text="wrong media type"))
            bad = rows("-p", "wrong media", code=1)
            assert "media_type" in bad[-1]["status"] and not any(
                e["event"] in ("text_delta", "tool_executed") for e in bad)
            Fixture.stream_type = "text/event-stream"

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
        if dialect == RESPONSES:
            # A gateway may append one untyped marker after the validated
            # Responses terminal, with or without a final blank line.
            for marker in (DONE, DONE.rstrip()):
                expect(stream(dialect, text="OK") + marker)
                run("provider", "probe", dialect, "--allow-billable")
                assert len(requests) == 1
        if dialect == CHAT:
            trailer = frame({"object": "chat.completion.chunk", "id": "gateway", "created": 1,
                             "model": "fixture", "choices": [{"index": 0, "finish_reason": None,
                             "delta": {"content": "fixture-private-error"}}]})
            expect(stream(CHAT, text="OK") + trailer)
            run("provider", "probe", dialect, "--allow-billable")
            assert len(requests) == 1
            for bad in (answer + trailer * 2, answer + chat({"tool_calls": []}),
                        stream(CHAT, first) + trailer, answer + frame({"error": {}})):
                expect(bad)
                rejected = rows("-p", "reject invalid trailer", code=1)
                assert len(requests) == 1
                assert not any(e["event"] in ("approval_required", "tool_executed") for e in rejected)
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
    check_transport(native_events)
    assert native_events[-1]["status"] == "completed" and len(requests) == 1
    assert native_events[0]["tool_calling"] is False and native_events[0]["context_window_tokens"] == 8192
    assert requests[0]["model"] == "fixture" and requests[0]["input"] == "native lm studio"
    assert "tools" not in requests[0] and requests[0]["store"] is False and "integrations" not in requests[0]
    assert "Custom tools" in run("provider", "capabilities", "lmstudio-native")
    expect()
    run("resume", native_events[0]["session_id"], "-p", "again", "--json", code=2)
    assert not requests
    expect(native_stream(finish=False))
    assert rows("-p", "incomplete", code=6)[-1]["status"] == "uncertain"
    expect(native_stream() + anthropic("message.start"))
    assert "invalid stream" in rows("-p", "late", code=1)[-1]["status"]
    run("provider", "set-default", CHAT)
    run("provider", "remove", "lmstudio-native")

    # Vertex reuses Gemini wire parts but binds project/location and Bearer auth.
    vertex_base = f"http://127.0.0.1:{server.server_port}/v1/projects/proj/locations/us-central1/publishers/google"
    add("vertex", "vertex_gemini", vertex_base, "env:VERTEX_TOKEN")
    run("provider", "set-default", "vertex")
    expect(stream(GEMINI, text="vertex-ok"))
    vertex_events = rows("-p", "vertex request")
    check_transport(vertex_events)
    assert vertex_events[-1]["status"] == "completed" and requests[0]["contents"]
    check_tools(GEMINI, requests[0]["tools"])
    run("provider", "set-default", CHAT)
    run("provider", "remove", "vertex")

    # The runtime has no OpenAI-style catalog. A model must be explicit.
    env.update(AWS_ACCESS_KEY_ID="fixture-access", AWS_SESSION_TOKEN="fixture-session",
               LACCOLITH_AWS_DATE="20260101T120000Z", LACCOLITH_MODEL="fixture:0")
    bedrock_base = f"http://127.0.0.1:{server.server_port}/bedrock"
    add("bedrock", BEDROCK, bedrock_base, "env:AWS_ACCESS_KEY_ID")
    run("provider", "set-default", "bedrock")
    expect()
    assert rows("-p", "missing AWS secret", code=2)[-1]["status"] == "unconfigured"
    env["AWS_SECRET_ACCESS_KEY"] = "fixture-secret"
    run("provider", "probe", "bedrock", code=1)
    assert not requests
    expect(bedrock_stream(text="OK"))
    run("provider", "probe", "bedrock", "--allow-billable")
    assert len(requests) == 1 and set(requests[0]) == {"messages", "system"}
    bedrock_following = [("read:next.3", "read_file", {"path": source.name})]
    expect(bedrock_stream(first, "Reading λ"), bedrock_stream(bedrock_following, ""), bedrock_stream())
    bedrock_events = rows("-p", "bedrock converse")
    check_transport(bedrock_events, steps=3, media='application/vnd.amazon.eventstream')
    assert bedrock_events[-1]["status"] == "completed" and "bedrock-ok" in json.dumps(bedrock_events)
    assert bedrock_events[0]["metadata_status"] == "bedrock_catalog_unavailable"
    assert len(requests) == 3
    for body in requests:
        assert set(body) == {"system", "messages", "toolConfig"}
        assert set(body["system"][0]) == {"text"}
        assert body["messages"][0]["role"] == "user"
        assert "bedrock converse" in body["messages"][0]["content"][0]["text"]
        check_tools(BEDROCK, body["toolConfig"]["tools"])
    expected = continuation(BEDROCK, first, read_outputs, "Reading λ")
    assert history(BEDROCK, requests[1]) == expected, requests[1]
    expected += continuation(BEDROCK, bedrock_following, read_outputs[:1])
    assert history(BEDROCK, requests[2]) == expected, requests[2]
    usage = journal(bedrock_events[0]["session_id"], "usage.v1")
    assert [tuple(u[k] for k in keys) for u in usage] == [(20, 7, 12, 0)] * 3, usage

    for fault in ("wrong_member", "wrong_media", "bad_header", "duplicate_header", "oversized", "bad_lengths",
                  "prelude_crc", "frame_crc", "server_tool", "missing_start", "missing_stop", "wrong_index", "duplicate_id",
                  "invalid_input", "duplicate_key", "bad_usage", "wrong_reason", "incomplete", "early_metadata",
                  "missing_metadata", "duplicate_stop", "duplicate_metadata", "truncated", "partial_exception",
                  "exception", "late_exception", "unmodeled_error", "http_error"):
        calls = first if fault != "duplicate_id" else first + first
        expect(bedrock_stream(calls, fault=fault), status=403 if fault == "http_error" else 200)
        uncertain = fault in ("missing_metadata", "truncated", "partial_exception")
        bad = rows("-p", fault, code=6 if uncertain else 1)
        bad_sid = bad[0]["session_id"]
        assert len(requests) == 1 and not journal(bad_sid, "effect_admitted.v1")
        [usage] = journal(bad_sid, "usage.v1")
        if fault in ("late_exception", "duplicate_metadata", "partial_exception", "http_error", "incomplete"):
            assert usage["input"] == 20
        if fault in ("exception", "late_exception", "unmodeled_error"):
            assert "Bedrock stream error" in bad[-1]["status"]
        if uncertain:
            assert json.loads(run("inspect", bad_sid))["status"] == "uncertain"
        assert not any(e["event"] in ("approval_required", "tool_executed", "text_delta") for e in bad)

    expect(None)
    with subprocess.Popen([cli, "-p", "cancel partial frame", "--json"], **opts) as child:
        try:
            assert bedrock_pending.wait(5)
            child.send_signal(signal.SIGINT)
            stdout, stderr = child.communicate(timeout=5)
            assert child.returncode == 5, (stdout, stderr)
            cancelled = json.loads(stdout.splitlines()[-1])
            assert cancelled["status"] == "cancelled" and cancelled["provider_outcome"] == "unknown"
            assert not journal(cancelled["session_id"], "effect_admitted.v1")
            assert len(requests) == 1
        finally:
            bedrock_release.set()
    env.pop("LACCOLITH_MODEL")
    run("provider", "set-default", CHAT)
    run("provider", "remove", "bedrock")

    # Supervised bridge receives a private request file and emits strict JSONL.
    bridge = workspace / "bridge.py"
    bridge.write_text("""#!/usr/bin/env python3
import json, pathlib, sys
request = json.loads(pathlib.Path(sys.argv[2]).read_text())
print(json.dumps({\"type\":\"started\",\"response_id\":\"bridge-1\",\"model\":request[\"model\"]}))
pathlib.Path("bridge-ran").touch()
reply = "OK" if request["messages"][-1]["content"] == "Reply with exactly OK and nothing else." else "bridge-ok"
print(json.dumps({"type":"text_delta","text":reply}))
print(json.dumps({\"type\":\"completed\",\"stop_reason\":\"stop\"}))
""")
    bridge.chmod(0o700)
    add("bridge", "supervised_cli", f"cli://{bridge}")
    run("provider", "set-default", "bridge")
    assert "catalog" in run("provider", "probe", "bridge").lower()
    assert not (workspace / "bridge-ran").exists()
    assert "succeeded" in run("provider", "probe", "bridge", "--allow-billable")
    assert (workspace / "bridge-ran").exists()
    add("missing-bridge", "supervised_cli", f"cli://{workspace}/absent-bridge")
    run("provider", "probe", "missing-bridge", "--allow-billable", code=1)
    run("provider", "remove", "missing-bridge")
    bridge_events = rows("-p", "supervised bridge")
    check_transport(bridge_events, media=None)
    assert bridge_events[-1]["status"] == "completed"
    # The first 8 MiB form a complete-looking response. A discarded suffix
    # must invalidate completion even with exit 0 and observed process cleanup.
    with bridge.open("a") as script:
        script.write('sys.stdout.write(" " * (8 * 1024 * 1024) + "discarded")\n')
    truncated = rows("-p", "overflowing bridge", code=6)
    assert truncated[-1]["status"] == "uncertain", truncated
    assert not any(row.get("event") == "text_delta" for row in truncated)
    assert not journal(truncated[0]["session_id"], "effect_admitted.v1")
    run("provider", "set-default", CHAT)
    run("provider", "remove", "bridge")

    # Exercise the same outline through model dispatch, host reads,
    # disclosure filtering and the next request, including an unavailable file.
    module_file = workspace / "structural.ml"
    module_file.write_text("module Nested = struct\n  let visible x =\n    let local = x in local\nend\n")
    def outline_result():
        expect(stream(CHAT, [("outline-call", "outline", {"path": module_file.name})]),
               stream(CHAT, text="observed"))
        report = rows("-p", "outline module")
        assert report[-1]["status"] == "completed" and len(requests) == 2
        [exchange] = [m for m in requests[-1]["messages"] if m.get("role") == "tool"]
        [tool] = [r for r in report if r["event"] == "tool_executed"]
        return tool["ok"], exchange["content"]
    ok, outline = outline_result()
    assert ok and "laccolith-ocaml-parsetree-v1" in outline and "OCaml " in outline
    assert "Nested.visible" in outline and "2-3" in outline and "Nested.local" not in outline
    assert hashlib.blake2b(module_file.read_bytes(), digest_size=32).hexdigest() in outline
    module_file.write_text("let visible = 1\nlet incomplete = (\n")
    ok, outline = outline_result()
    assert ok and "partial" in outline and "parse failed" in outline and "visible" in outline
    module_file.unlink()
    ok, outline = outline_result()
    assert not ok and "not_found" in outline and "Nested.visible" not in outline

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
        assert exit_code == 6 and seen[-1]["event"] == "storage_unavailable" and seen[-1]["exit_code"] == 6, seen
        assert source.read_text() == "transaction-value" \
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
            assert events[0]["metadata_status"] == "limits_unknown"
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
