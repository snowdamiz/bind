"""Synthetic chat completions, including indexed SSE deltas."""

import json
import time


CALLS = [
    {"id": "call_aZ7mT9Ux2PcK4rHd6Wn8LqE5", "name": "search_logs",
     "arguments": ' { "query" : "line\\u0020two", "filters": {"score":1.00e+1} } '},
    {"id": "call_code", "name": "search_code", "arguments": '{"query":"example"}'},
    {"id": "call_more", "name": "search_logs", "arguments": '{"query":"second"}'},
]


def event(data):
    if not isinstance(data, str):
        data = json.dumps(data).replace('"COST_LEXEME"', "3.000000001e-9")
    return ("data: " + data + "\r\n\r\n").encode()


def choice(delta, finish=None):
    return {"choices": [{"index": 0, "delta": delta, "finish_reason": finish}]}


def calls_sse(calls):
    def part(index, first):
        invocation = calls[index]
        arguments = invocation["arguments"]
        split = len(arguments) // 2
        if first:
            return {"index": index, "id": invocation["id"], "type": "function",
                    "function": {"name": invocation["name"], "arguments": arguments[:split]}}
        return {"index": index, "function": {"arguments": arguments[split:]}}

    return b"".join((
        event(choice({"tool_calls": [part(i, True) for i in reversed(range(len(calls)))]})),
        event(choice({"tool_calls": [part(i, False) for i in range(len(calls))]})),
        event(choice({}, "tool_calls")),
    ))


def stream(mode, model):
    first = b": fixture keep-alive\r\n\r\n" + event({
        "id": "fixture-chat", "model": model, "provider": "fixture/us", "usage": None,
        **choice({"role": "assistant", "content": ""}),
    })
    usage = {"prompt_tokens": 18, "completion_tokens": 6, "cost": "COST_LEXEME",
             "prompt_tokens_details": {"cached_tokens": 3}, "completion_tokens_details": {"reasoning_tokens": 2}}
    terminal = event({"choices": [], "usage": usage}) + event("[DONE]")
    if mode == "chat-interrupted":
        return first + event(choice({"content": "partial"})) + event({
            **choice({}, "error"), "error": {"code": 502, "message": "synthetic stream interruption"},
        }) + event("[DONE]")
    if mode == "chat-missing-done":
        terminal = event({"choices": [], "usage": usage})
    if mode == "chat-repeat-finish":
        terminal = event({**choice({}, "tool_calls"), "usage": usage}) + event("[DONE]")
    if mode == "chat-truncation":
        return first + event(choice({}, "length")) + terminal
    if mode == "chat-refusal":
        return first + event(choice({"refusal": "fixture refusal"})) + terminal
    if mode == "chat-invalid-frame":
        return first + event('{"choices":[],"choices":[]}') + terminal
    if mode in {"chat-prose", "chat-strong"}:
        return first + event(choice({"content": "First "})) + event(choice({"content": "sentence."}, "stop")) + terminal
    calls = [dict(invocation) for invocation in CALLS]
    if mode == "chat-off-list":
        calls[0]["name"] = "save_item"
    elif mode == "chat-duplicate-id":
        calls[2]["id"] = calls[0]["id"]
    elif mode == "chat-duplicate-argument":
        calls[0]["arguments"] = '{"query":"allowed","filters":{"a":1,"\\u0061":2}}'
    elif mode == "chat-argument-oversized":
        calls[0]["arguments"] = json.dumps({"query": "é" * 32769}, ensure_ascii=False)
    elif mode == "chat-scope":
        calls[0]["arguments"] = '{"query":"allowed","filters":{"project_id":2}}'
    elif mode == "chat-malformed-argument":
        calls[0]["arguments"] = '{"query":'
    elif mode == "chat-unknown-argument":
        calls[0]["arguments"] = '{"query":"allowed","extra":true}'
    elif mode == "chat-missing-argument":
        calls[0]["arguments"] = '{}'
    elif mode == "chat-too-many":
        calls.extend([{"id": "fourth", "name": "search_logs", "arguments": '{"query":"extra"}'}])
    if mode == "chat-response-oversized":
        return b": " + b"x" * 262_145
    return first + calls_sse(calls) + terminal


def reply(handler, wire):
    mode = next(message["content"] for message in wire["messages"] if message["role"] == "user")
    status = {"chat-routing": 403, "chat-rate-limit": 429}.get(mode, 200)
    timed = mode == "chat-keepalive-timeout"
    json_reply = mode == "chat-json"
    if json_reply:
        body = json.dumps({
            "id": "fixture-json", "model": wire["model"], "provider": "fixture/us",
            "choices": [{"finish_reason": "tool_calls", "message": {"role": "assistant", "content": None,
                         "tool_calls": [{"id": item["id"], "type": "function",
                                         "function": {"name": item["name"], "arguments": item["arguments"]}}
                                        for item in CALLS]}}],
            "usage": {"prompt_tokens": 18, "completion_tokens": 6, "cost": 0.000000004},
        }).encode()
    else:
        body = stream(mode, wire["model"]) if status == 200 else b'{"error":{"message":"fixture failure"}}'
    try:
        handler.send_response(status)
        media_type = "text/event-stream; charset=utf-8" if status == 200 and not json_reply else "application/json"
        handler.send_header("Content-Type", media_type)
        if status == 429:
            handler.send_header("Retry-After", "12")
        if not timed:
            handler.send_header("Content-Length", str(len(body)))
        handler.end_headers()
        if timed:
            for _ in range(12):
                handler.wfile.write(b": heartbeat\n\n")
                handler.wfile.flush()
                time.sleep(0.125)
        else:
            # HTTP read boundaries have no relation to the SSE event boundaries.
            for start in range(0, len(body), 8191):
                handler.wfile.write(body[start:start + 8191])
    except (ConnectionResetError, BrokenPipeError):
        pass
