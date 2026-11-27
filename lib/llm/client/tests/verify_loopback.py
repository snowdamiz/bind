"""Run the pinned Mesh client's tests against a disposable loopback endpoint."""

import hmac
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import os
from pathlib import Path
import secrets
import subprocess
from threading import Thread
import time


CLIENT = Path(__file__).resolve().parents[1]
PATH = "/api/v1/chat/completions"
FAST = "deepseek/deepseek-v4.1-flash-1017"
STRONG = "anthropic/claude-sonnet-5.5"
SCHEMA = {
    "type": "object",
    "properties": {"label": {"type": "string"}},
    "required": ["label"],
    "additionalProperties": False,
}

STATUSES = {
    "rate-limited": (429, {"Retry-After": "12"}),
    "credit": (402, {}),
    "region": (403, {}),
    "no-intersection": (404, {}),
    "unavailable": (503, {}),
    "retry-date": (502, {"Retry-After": "Sun, 06 Nov 1994 08:49:37 GMT"}),
    "redirect": (307, {"Location": "/unexpected"}),
}
SCENARIOS = [
    "valid", "strong", "schema-mismatch", "bad-json", "wrong-model",
    "refusal", "filtered", "truncated-empty", "truncated-partial", "tools", "interrupted",
    *STATUSES, "oversized-response", "timeout",
]


def reply_for(scenario):
    if scenario in STATUSES:
        status, headers = STATUSES[scenario]
        return status, headers, b'{"error":{"message":"synthetic provider error"}}'
    if scenario == "oversized-response":
        return 200, {}, b"x" * 262_145
    if scenario == "timeout":
        time.sleep(0.5)

    message = {"role": "assistant", "content": '{"label":"synthetic label"}', "refusal": None}
    choice = {"index": 0, "finish_reason": "stop", "message": message}
    if scenario == "schema-mismatch":
        message["content"] = '{"label":42}'
    elif scenario == "bad-json":
        message["content"] = '{"label":'
    elif scenario == "refusal":
        message["refusal"] = "synthetic refusal"
    elif scenario == "filtered":
        choice["finish_reason"] = "content_filter"
    elif scenario.startswith("truncated-"):
        choice["finish_reason"] = "length"
        if scenario == "truncated-empty":
            message["content"] = None
    elif scenario == "tools":
        message["tool_calls"] = [{"id": "synthetic-tool"}]
    elif scenario == "interrupted":
        choice["finish_reason"] = "error"
        choice["error"] = {"message": "synthetic interruption"}

    return 200, {}, json.dumps({
        "id": "fixture-1",
        "model": STRONG if scenario in {"strong", "wrong-model"} else FAST,
        "provider": "Fixture US",
        "choices": [choice],
        "usage": {"prompt_tokens": 18, "completion_tokens": 6},
    }).encode()


def expected_request(scenario):
    return {
        "model": STRONG if scenario == "strong" else FAST,
        "messages": [
            {"role": "system", "content": 'Return a synthetic "label".'},
            {"role": "user", "content": scenario},
        ],
        "provider": {
            "only": ["amazon-bedrock/test-us"] if scenario == "strong" else
                    ["wafer/us", "morph/fp8", "inference-net/us", "particle-ai/us"],
            "zdr": True,
            "data_collection": "deny",
            "require_parameters": True,
            "allow_fallbacks": False,
        },
        "response_format": {
            "type": "json_schema",
            "json_schema": {"name": "synthetic", "strict": True, "schema": SCHEMA},
        },
        "session_id": "f543c154-b273-4f08-ab08-ea35a84f8d37",
        "max_tokens": 4_000,
        "reasoning": {"effort": "low"},
        "stream": False,
    }


class Fixture(BaseHTTPRequestHandler):
    def setup(self):
        self.request.settimeout(2)
        super().setup()

    def log_message(self, *_args):
        pass

    def do_GET(self):
        self.server.seen.append("unexpected GET")
        self.send_error(405)

    def do_POST(self):
        self.server.seen.append(self.path)
        try:
            length = int(self.headers.get("Content-Length", "0"))
            if not 0 < length <= 96_000:
                raise ValueError
            payload = json.loads(self.rfile.read(length))
            scenario = payload["messages"][1]["content"]
            if (self.path != PATH
                    or not hmac.compare_digest(self.headers.get("Authorization", ""),
                                               f"Bearer {self.server.fixture_key}")
                    or self.headers.get("Content-Type") != "application/json"
                    or self.headers.get("Accept") != "application/json"
                    or scenario not in SCENARIOS
                    or payload != expected_request(scenario)):
                raise ValueError
        except (IndexError, KeyError, OSError, TypeError, ValueError):
            self.server.invalid.append("fixture rejected the outbound request")
            self.send_error(400)
            return
        self.server.scenarios.append(scenario)

        status, headers, body = reply_for(scenario)
        try:
            self.send_response(status)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(body)))
            for name, value in headers.items():
                self.send_header(name, value)
            self.end_headers()
            self.wfile.write(body)
        except OSError:
            if scenario not in {"timeout", "oversized-response"}:
                self.server.invalid.append("fixture response write failed")


def main():
    meshc = os.environ.get("MESHC", "meshc")
    with ThreadingHTTPServer(("127.0.0.1", 0), Fixture) as server:
        server.fixture_key = secrets.token_urlsafe(32)
        server.seen = []
        server.scenarios = []
        server.invalid = []
        serving = Thread(target=server.serve_forever)
        serving.start()
        try:
            env = {name: value for name, value in os.environ.items()
                   if name.lower() not in {"all_proxy", "http_proxy", "https_proxy"}}
            env["BIND_LLM_FIXTURE_PORT"] = str(server.server_port)
            env["BIND_LLM_FIXTURE_KEY"] = server.fixture_key
            subprocess.run([meshc, "test", "."], cwd=CLIENT, env=env, check=True, timeout=90)
        finally:
            server.shutdown()
            serving.join(timeout=2)
        if server.invalid or server.seen != [PATH] * len(SCENARIOS) or server.scenarios != SCENARIOS:
            raise SystemExit("loopback request or scenario census differed from the expected sequence")
    print(f"Verified {len(SCENARIOS)} single-attempt requests with the synthetic loopback endpoint.")


if __name__ == "__main__":
    main()
