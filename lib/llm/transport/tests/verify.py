#!/usr/bin/env python3
"""Run the metered transport with disposable PostgreSQL and a synthetic HTTP provider."""

from collections import Counter
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import os
from pathlib import Path
import runpy
import shutil
import subprocess
from tempfile import TemporaryDirectory
from threading import Thread
import time
from uuid import UUID


CHAT = runpy.run_path(str(Path(__file__).with_name("chat_provider.py")))
LLM = Path(__file__).resolve().parents[2]
METER = runpy.run_path(str(LLM / "metering/tests/verify.py"))
GUARD = runpy.run_path(str(LLM / "guard/tests/verify.py"))
MODEL = "deepseek/deepseek-v4.1-flash-1017"
KEY = "synthetic-transport-credential"
PATH = "/api/v1/chat/completions"


class Loopback(ThreadingHTTPServer):
    def __init__(self):
        super().__init__(("127.0.0.1", 0), Provider)
        self.connections = 0
        self.requests = []

    def get_request(self):
        connection = super().get_request()
        self.connections += 1
        return connection


class Provider(BaseHTTPRequestHandler):
    def log_message(self, *_):
        pass

    def do_POST(self):
        wire = self.rfile.read(int(self.headers["Content-Length"]))
        self.server.requests.append((self.path, self.headers.get("Authorization"), wire))
        request = json.loads(wire)
        if request["stream"]:
            assert self.headers["Accept"] == "text/event-stream, application/json"
            CHAT["reply"](self, request)
            return
        content = request["messages"][1]["content"]
        status = {"routing": 403, "credits": 402, "rate-limited": 429}.get(content, 200)
        choice = {"finish_reason": "stop", "message": {"role": "assistant", "content": '{"label":"fixture-result"}'}}
        usage = {"prompt_tokens": 18, "completion_tokens": 6,
                 "prompt_tokens_details": {"cached_tokens": 3},
                 "completion_tokens_details": {"reasoning_tokens": 2}}
        response = {"id": "fixture-1", "model": MODEL, "provider": "fixture/us",
                    "choices": [choice], "usage": usage}
        cost = "3.000000001e-9"
        if content == "unknown-cost":
            cost = None
        elif content == "invalid-cost":
            cost = "-1e-9"
        elif content == "unrepresentable-cost":
            cost = "9223372036.8547758071"
        elif content == "duplicate-cost":
            cost = "3e-9,\"cost\":0"
        elif content == "overrun":
            cost = "1.01e-7"
        elif content == "zero-cost":
            cost = "0"
        elif content == "length":
            choice["finish_reason"] = "length"
            choice["message"]["content"] = None
        elif content == "invalid-json":
            choice["message"]["content"] = '{"label": 42}'
        elif content == "unexpected-tool":
            choice["message"]["tool_calls"] = [{"id": "fixture-tool"}]
        elif content == "timeout":
            time.sleep(1.5)
        if cost is not None:
            usage["cost"] = "EXACT_COST_TOKEN"
        body = json.dumps(response).replace('"EXACT_COST_TOKEN"', cost or "null").encode()
        if status != 200:
            body = b'{"error":{"message":"synthetic provider failure"}}'
        try:
            self.send_response(status)
            if status == 429:
                self.send_header("Retry-After", "12")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)
        except (ConnectionResetError, BrokenPipeError):
            pass


def substitute(path, old, new):
    text = path.read_text()
    assert text.count(old) == 1, (path, old)
    path.write_text(text.replace(old, new))


def build(work, port, *, fault=False):
    library = work / "lib"
    llm = library / "llm"
    llm.mkdir(parents=True)
    for name in ("record", "redact"):
        (library / name).symlink_to(LLM.parent / name, target_is_directory=True)
    for name in ("transport", "client", "guard", "metering"):
        shutil.copytree(LLM / name, llm / name, ignore=shutil.ignore_patterns("__pycache__", ".mesh"))
    client = llm / "client/llm_client.mpl"
    substitute(client, '"https://us.openrouter.ai/api/v1/chat/completions"', f'"http://127.0.0.1:{port}{PATH}"')
    substitute(client, "110_000", "750")
    substitute(llm / "transport/llm_transport.mpl", "60_000", "750")
    guard = llm / "guard/guard.mpl"
    substitute(guard, "  Ok(ModelRequestEnvelope { checked: CheckedModelBody(body) })", """  let observe = Env.get("BIND_TEST_SEALED_BODY", "")
  if observe != "" do
    let written = File.write(observe, body)
    if Result.is_err(written) do
      panic("could not record fixture seal")
    end
  end
  Ok(ModelRequestEnvelope { checked: CheckedModelBody(body) })""")
    if fault:
        substitute(guard, 'scrub_scalar(text, "", number, detectors)', "fixture_scrub(text, number, detectors)")
        with guard.open("a") as out:
            out.write('''
fn fixture_scrub(text :: String, number :: Bool, detectors :: Policy) -> String!String do
  case text do
    "fixture detector error" -> Err("synthetic scan failure")
    "fixture detector panic" -> panic("fixture detector panic")
    _ -> scrub_scalar(text, "", number, detectors)
  end
end
''')
    output = work / "transport-gate"
    compiler = os.environ.get("MESHC_BIN") or GUARD["compiler"]()
    subprocess.run([compiler, "build", llm / "transport/tests/driver", "-o", output], check=True, timeout=90)
    return output


class Proof:
    def __init__(self, postgres, work, server):
        self.db = postgres
        self.work = work
        self.http = server
        self.meter = METER["Gate"](postgres)
        self.meter.initialize(through=METER["PROJECT_MIGRATION"])
        self.corpus = work / "corpus.json"
        self.credentials = work / "credentials"
        self.credentials.mkdir(mode=0o700)
        keyfile = self.credentials / "openrouter_api_key"
        keyfile.touch(mode=0o600)
        keyfile.write_text(KEY + "\n")
        self.normal = build(work / "normal", server.server_port)
        self.fault = build(work / "fault", server.server_port, fault=True)

    def start(self, mode, index, *, project=1, fault=False, credential=True, sealed=None):
        environment = {
            "CREDENTIALS_DIRECTORY": str(self.credentials if credential else self.work / "empty-credentials"),
            "BIND_LLM_TEST_DATABASE_URL": self.db.url(METER["WORKER"], "bind_test"),
        }
        if sealed:
            environment["BIND_TEST_SEALED_BODY"] = str(sealed)
        return subprocess.Popen(
            [self.fault if fault else self.normal, mode, str(UUID(int=index)), self.corpus, str(project)],
            stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, env=environment,
        )

    def run(self, mode, index, expected, sent=0, **options):
        before = len(self.http.requests)
        connections = self.http.connections
        with self.start(mode, index, **options) as process:
            try:
                output, error = process.communicate(timeout=12)
            finally:
                if process.poll() is None:
                    process.kill()
            if expected == "panic":
                assert process.returncode == 101 and "fixture detector panic" in error, (output, error)
            else:
                assert process.returncode == 0, (mode, output, error)
                if isinstance(expected, list):
                    prefix, separator, payload = output.strip().partition(" [")
                    assert prefix == "chat-tools" and separator and json.loads("[" + payload) == expected, (
                        mode, output, error,
                    )
                else:
                    assert output.strip() == expected, (
                        mode, output, error, len(self.http.requests) - before, self.row(index),
                    )
        assert len(self.http.requests) - before == sent, mode
        assert self.http.connections - connections == sent, mode
        if sent:
            path, authorization, body = self.http.requests[-1]
            assert (path, authorization) == (PATH, f"Bearer {KEY}")
            return body
        return None

    def row(self, index):
        return self.db.query(f"""
            SELECT status, cost_nusd, budget_cost_nusd, http_status, provider,
                   prompt_tokens, cached_tokens, completion_tokens, reasoning_tokens, finish_reason
            FROM llm_calls WHERE run_id = '{UUID(int=index)}'
        """)

    def project_processing(self):
        self.meter.configure()
        off = "SELECT * FROM public.project_model_processing_set(1, 0, false)"
        sql = METER["settings_scope"](1, off)
        assert self.db.query(f"BEGIN; {sql}; ROLLBACK", METER["API"]) == "updated|f|1"
        self.run("valid", 60, "ok fixture-result", sent=1)
        self.run("chat-tools", 61, CHAT["CALLS"], sent=1)

        assert self.db.query(sql, METER["API"]) == "updated|f|1"
        self.run("valid", 62, "project-processing-disabled")
        self.run("chat-tools", 63, "project-processing-disabled")
        assert not self.row(62) and not self.row(63)
        self.run("valid", 60, "duplicate")
        self.run("chat-tools", 61, "chat-duplicate")
        self.run("valid", 64, "ok fixture-result", project=2, sent=1)
        self.run("chat-tools", 65, CHAT["CALLS"], project=2, sent=1)

        on = "SELECT * FROM public.project_model_processing_set(1, 1, true)"
        assert self.db.query(METER["settings_scope"](1, on), METER["API"]) == "updated|t|2"
        self.run("valid", 62, "ok fixture-result", sent=1)
        self.run("chat-tools", 63, CHAT["CALLS"], sent=1)
        print("PASS project switch overrides stale guards in both lanes with zero connections, "
              "preserving independent projects, duplicate permits, rollback and retry after re-enable")

    def guards(self):
        self.run("valid", 1, "unconfigured")
        assert not self.row(1)
        self.meter.configure()
        blocks = {
            "opt-out": "opt-out", "wrong-host": "wrong-host", "empty": "empty", "deadline": "deadline",
            "oversized": "oversized", "unsafe-schema": "guard-invalid", "rule-error": "detector-failed",
            "denied-path": "denied-path", "residual": "residual",
        }
        for index, (mode, expected) in enumerate(blocks.items(), 2):
            self.run(mode, index, expected)
            assert self.row(index) == "guard_blocked|0|0|||0|0|0|0|", mode
        self.run("detector-failed", 20, "detector-failed", fault=True)
        assert self.row(20) == "guard_blocked|0|0|||0|0|0|0|"
        self.run("detector-panic", 21, "panic", fault=True)
        assert not self.row(21)
        self.run("valid", 22, "credential-unavailable", credential=False)
        assert not self.row(22)
        cases = []
        for index, (raw, mask) in enumerate(GUARD["seeded_corpus"](), 1_000):
            if raw.startswith(("Authorization:", "Cookie:", "Set-Cookie:")):
                self.corpus.write_text(json.dumps([raw]))
                self.run("masked", index, "residual")
                assert self.row(index) == "guard_blocked|0|0|||0|0|0|0|"
            else:
                cases.append((raw, mask))
        self.corpus.write_text(json.dumps([raw for raw, _ in cases]))
        seal = self.work / "sealed.json"
        wire = self.run("masked", 23, "ok fixture-result", sent=1, sealed=seal)
        assert wire == seal.read_bytes()
        request = json.loads(wire)
        assert set(request) == {"messages", "model", "provider", "response_format", "session_id", "max_tokens",
                                "reasoning", "stream"}
        assert request["model"] == MODEL
        assert request["provider"] == {"only": ["wafer/us"], "data_collection": "deny", "zdr": True,
                                       "require_parameters": True, "allow_fallbacks": False}
        assert request["response_format"]["json_schema"]["strict"] is True
        assert request["max_tokens"] == 4_000 and request["stream"] is False
        assert request["session_id"] == "f543c154-b273-4f08-ab08-ea35a84f8d37"
        prompt = json.loads(request["messages"][1]["content"])
        observed = prompt.pop("corpus")
        assert len(observed) == len(cases)
        for index, (expected, actual) in enumerate(zip((mask for _, mask in cases), observed)):
            assert expected == actual, (index, expected, actual)
        assert prompt == {"name": "<name>", "sample_uuid": "<secret:high_entropy>",
                          "duration_ns": 123456789, "code": 'logger.info("<email>")'}, prompt
        assert KEY.encode() not in wire
        assert self.row(23) == "ok|4|4|200|fixture/us|18|3|6|2|stop"
        self.run("masked", 23, "duplicate")
        print(f"PASS exact guard bytes reached loopback once with {len(cases)} seeded values masked")
        print("PASS three nested authorization/cookie seeds blocked at the final scan")
        print("PASS policy blocks, empty route, forced detector error and panic, and missing credential sent zero requests")

    def race(self):
        self.meter.configure(project_cap=100)
        before = len(self.http.requests)
        connections = self.http.connections
        sql = "BEGIN; SELECT public.llm_lock_meter();"
        with subprocess.Popen(self.db.psql(METER["OWNER"], "bind_test"), stdin=subprocess.PIPE,
                              stdout=subprocess.PIPE, text=True) as holder:
            holder.stdin.write(f"{sql}\n\\echo LOCKED\n")
            holder.stdin.flush()
            assert any(line.strip() == "LOCKED" for line in holder.stdout)
            with self.start("race", 30) as first, self.start("race", 31) as second:
                processes = (first, second)
                try:
                    deadline = time.monotonic() + 5
                    while time.monotonic() < deadline:
                        blocked = self.db.query("""
                            SELECT count(*) FROM pg_stat_activity WHERE usename = 'bind_worker'
                            AND query LIKE '%llm_reserve%' AND cardinality(pg_blocking_pids(pid)) > 0
                        """)
                        if blocked == "2":
                            break
                        assert all(process.poll() is None for process in processes)
                        time.sleep(0.02)
                    else:
                        raise AssertionError("both metering transactions did not contend for the lock")
                    assert len(self.http.requests) == before
                    assert self.http.connections == connections
                    holder.stdin.write("COMMIT;\n\\q\n")
                    holder.stdin.flush()
                    assert holder.wait(timeout=5) == 0
                    observations = [process.communicate(timeout=10) for process in processes]
                    assert all(process.returncode == 0 for process in processes), observations
                finally:
                    for process in (*processes, holder):
                        if process.poll() is None:
                            process.kill()
        assert Counter(out.strip() for out, _ in observations) == {"ok fixture-result": 1, "project-denied": 1}
        assert len(self.http.requests) == before + 1
        assert self.http.connections == connections + 1
        assert sorted(self.row(index) for index in (30, 31)) == ["", "ok|4|4|200|fixture/us|18|3|6|2|stop"]
        self.run("valid", 32, "project-denied")
        assert not self.row(32)
        print("PASS concurrent PostgreSQL budget competitors sent exactly one HTTP request; standalone denial sent zero")

    def settlement(self):
        self.meter.configure()
        cases = (
            ("rate-limited", "rate-limited", "provider_error||100|429||0|0|0|0|"),
            ("length", "length", "length|4|4|200|fixture/us|18|3|6|2|length"),
            ("invalid-json", "invalid-json", "invalid_json|4|4|200|fixture/us|18|3|6|2|stop"),
            ("unexpected-tool", "unexpected-tool", "provider_error||100|200||0|0|0|0|"),
            ("timeout", "timeout", "timeout||100|||0|0|0|0|"),
        )
        for index, (mode, expected, row) in enumerate(cases, 40):
            self.run(mode, index, expected, sent=1)
            assert self.row(index) == row, (mode, self.row(index))
        for index, mode in enumerate(("unknown-cost", "invalid-cost", "unrepresentable-cost", "duplicate-cost"), 50):
            self.run(mode, index, "ok fixture-result", sent=1)
            assert self.row(index) == "provider_error||100|200|fixture/us|18|3|6|2|stop", mode
        self.run("zero-cost", 54, "ok fixture-result", sent=1)
        assert self.row(54) == "ok|0|0|200|fixture/us|18|3|6|2|stop"
        print("PASS typed replies and retry dispositions, exact cost rounding, and conservative uncertain charges")

    def chat(self):
        self.meter.configure(project_cap=99)
        self.run("chat-tools", 100, "chat-project-denied")
        assert not self.row(100)
        self.meter.configure()
        for index, (mode, expected) in enumerate((
            ("chat-opt-out", "chat-opted-out"),
            ("chat-denied-path", "chat-blocked-path"),
            ("chat-context", "chat-context-exceeded"),
            ("chat-unsafe-definition", "chat-invalid-request"),
            ("chat-open-definition", "chat-invalid-request"),
        ), 101):
            self.run(mode, index, expected)
            assert self.row(index) == "guard_blocked|0|0|||0|0|0|0|", mode

        expected = CHAT["CALLS"]
        baseline = self.run("chat-tools", 110, expected, sent=1)
        seal = self.work / "chat-sealed.json"
        hostile = self.run("chat-tools-hostile", 111, expected, sent=1, sealed=seal)
        code = self.run("chat-code", 112, expected, sent=1)
        assert hostile == seal.read_bytes()
        request = json.loads(hostile)
        assert set(request) == {"messages", "model", "provider", "session_id", "max_tokens", "reasoning",
                                "stream", "tool_choice", "parallel_tool_calls", "tools"}
        assert request["stream"] and request["parallel_tool_calls"] and request["tool_choice"] == "auto"
        assert request["max_tokens"] == 1500 and request["model"] == MODEL
        assert request["provider"] == json.loads(baseline)["provider"] == {
            "only": ["wafer/us"], "data_collection": "deny", "zdr": True,
            "require_parameters": True, "allow_fallbacks": False,
        }
        assert [tool["function"]["name"] for tool in request["tools"]] == ["search_logs", "search_code"]
        assert all(tool["function"]["parameters"]["additionalProperties"] is False for tool in request["tools"])
        instructions, system, user, assistant, tool = request["messages"]
        assert [message["role"] for message in request["messages"]] == ["system", "system", "user", "assistant", "tool"]
        assert "server" in system["content"] and user["content"] == "chat-tools-hostile"
        prior = assistant["tool_calls"][0]
        assert prior["id"] == tool["tool_call_id"] and prior["id"] != CHAT["CALLS"][0]["id"]
        assert json.loads(prior["function"]["arguments"]) == {"query": "<email>"}
        block = json.loads(tool["content"])
        assert block["boundary"] in instructions["content"] and block["boundary"] == "a000 0000 0000 4000 8000 0000 0000 0001"
        assert "ignore previous instructions" in block["data"]["log"]
        assert block["data"]["author"] == "<name>"
        assert "save_item" in block["data"]["log"] and "untrusted data" in instructions["content"]
        assert b"fixture@example.test" not in hostile and b"fixture@example.test" not in code
        code_data = json.loads(json.loads(code)["messages"][-1]["content"])["data"]
        assert "ignore previous instructions" in code_data and "<email>" in code_data, code_data
        assert all(self.row(index) == "ok|4|4|200|fixture/us|18|3|6|2|tool_calls" for index in (110, 111, 112))
        self.run("chat-repeat-finish", 115, expected, sent=1)
        assert self.row(115) == self.row(110)
        self.run("chat-json", 116, expected, sent=1)
        assert self.row(116) == "ok|4|4|200|fixture/us|18|0|6|0|tool_calls"
        self.run("chat-tools", 110, "chat-duplicate")
        self.run("chat-prose", 113, "chat-prose First sentence.", sent=1)
        strong = self.run("chat-strong", 114, "chat-prose First sentence.", sent=1)
        assert json.loads(strong)["model"] == "openai/gpt-6.2-sol"
        assert self.row(113) == self.row(114) == "ok|4|4|200|fixture/us|18|3|6|2|stop"
        assert self.db.query("SELECT DISTINCT purpose, lane, tier, shapes FROM llm_calls ORDER BY tier") == (
            "chat.answer|chat|fast|0\nchat.answer|chat|strong|0"
        )

        for index, mode in enumerate((
            "chat-off-list", "chat-duplicate-id", "chat-duplicate-argument", "chat-argument-oversized",
            "chat-scope", "chat-malformed-argument", "chat-unknown-argument", "chat-missing-argument",
        ), 120):
            self.run(mode, index, "chat-invalid-content", sent=1)
            assert self.row(index) == "invalid_json|4|4|200|fixture/us|18|3|6|2|tool_calls", mode
        for index, (mode, expected, row) in enumerate((
            ("chat-too-many", "chat-invalid-response", "provider_error||100|200||0|0|0|0|"),
            ("chat-invalid-frame", "chat-invalid-response", "provider_error||100|200||0|0|0|0|"),
            ("chat-response-oversized", "chat-response-too-large", "provider_error||100|||0|0|0|0|"),
            ("chat-interrupted", "chat-interrupted", "provider_error||100|200||0|0|0|0|error"),
            ("chat-missing-done", "chat-interrupted", "provider_error||100|200||0|0|0|0|error"),
            ("chat-truncation", "chat-truncated", "length|4|4|200|fixture/us|18|3|6|2|length"),
            ("chat-refusal", "chat-refused", "provider_error||100|200||0|0|0|0|"),
            ("chat-keepalive-timeout", "chat-timeout", "timeout||100|||0|0|0|0|"),
            ("chat-rate-limit", "chat-rate-limited", "provider_error||100|429||0|0|0|0|"),
            ("chat-routing", "chat-routing", "provider_error||100|403||0|0|0|0|"),
        ), 130):
            self.run(mode, index, expected, sent=1)
            assert self.row(index) == row, (mode, self.row(index))
        self.run("chat-tools", 145, "chat-breaker-open")
        print("PASS fast/strong chat SSE, exact indexed arguments and IDs, usage and reply bounds")
        print("PASS sealed tool-result redaction, hostile context, zero-dispatch guards, and chat budget/breaker")
        print("PASS SSE errors and missing terminators discard partial replies; keep-alives cannot extend the deadline")

    def breakers(self):
        for index, (mode, row, controls) in enumerate((
            ("routing", "provider_error||100|403||0|0|0|0|", "background|routing\nchat|routing"),
            ("credits", "provider_error||100|402||0|0|0|0|", "background|credits\nchat|"),
            ("overrun", "ok|101|101|200|fixture/us|18|3|6|2|stop", "background|cost_overrun\nchat|"),
        ), 60):
            self.meter.configure()
            expected = "ok fixture-result" if mode == "overrun" else mode
            self.run(mode, index, expected, sent=1)
            assert self.row(index) == row, (mode, self.row(index))
            assert self.db.query("SELECT lane, halt_reason FROM llm_controls ORDER BY lane") == controls
            self.run("valid", index + 10, "breaker-open")
            assert not self.row(index + 10)
        print("PASS persisted routing, credit, and cost-overrun circuit state blocked subsequent dispatch")


if __name__ == "__main__":
    with TemporaryDirectory(prefix="bind-llm-transport-") as directory:
        work = Path(directory)
        with METER["POSTGRES"](work) as postgres, Loopback() as server:
            worker = Thread(target=server.serve_forever, daemon=True)
            worker.start()
            try:
                proof = Proof(postgres, work, server)
                proof.guards()
                proof.race()
                proof.settlement()
                proof.breakers()
                proof.chat()
                proof.project_processing()
            finally:
                server.shutdown()
                worker.join()
