#!/usr/bin/env python3
import json
import os
from pathlib import Path
import random
import shutil
import subprocess
import tempfile
import threading
from http.server import BaseHTTPRequestHandler, HTTPServer


GUARD = Path(__file__).resolve().parents[1]
GATE = GUARD / "tests" / "driver"


class Observer(BaseHTTPRequestHandler):
    def log_message(self, *_):
        pass

    def do_POST(self):
        assert self.path == "/v1/chat/completions"
        assert self.headers["Content-Type"] == "application/json"
        self.server.received.append(self.rfile.read(int(self.headers["Content-Length"])))
        body = b'{"choices":[{"message":{"content":"fixture"}}]}'
        self.send_response(200)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)


def seeded_corpus():
    cases = [
        ("-----BEGIN " + "PRIVATE KEY-----\nfixture-only\n-----END PRIVATE KEY-----", "<secret:private_key>"),
        ("e30.e30.c3ludGhldGlj", "<secret:jwt>"),
        ("Authorization: Bearer fixture only", "Authorization: <secret:auth_header>"),
        ("Cookie: session=fixture-only", "Cookie: <secret:auth_header>"),
        ("Set-Cookie: session=fixture-only; Secure", "Set-Cookie: <secret:auth_header>"),
        ("api_key='fixture with spaces'", "api_key='<secret:kv_secret>'"),
        ('{"password":"fixture with spaces"}', '{"password":"<secret:kv_secret>"}'),
        ("https://fixture:demo@example.test/x", "https://<secret:url_credentials>@example.test/x"),
        ("4111 1111 1111 1111", "<card>"),
        ("900-12-0000", "<us_ssn>"),
        ("(202) 555-0100", "<phone>"),
        ("+442079460958", "<phone>"),
        ("192.0.2.17", "<ip>"),
        ("2001:db8::17", "<ip>"),
        ("ABCDEFGHIJKLMNOPQRSTUVWXYZ012345", "<secret:high_entropy>"),
        ("123456789", "<long_digits>"),
        ("literal \\x67hp_SYNTHETIC_X_ESCAPE", "<secret:vendor_token>"),
        ("literal \\147hp_SYNTHETIC_OCTAL", "<secret:vendor_token>"),
        ("literal synthetic\\u0040example.test", "<email>"),
    ]
    rng = random.Random(414)
    prefixes = (
        "ghp_", "github_pat_", "gho_", "ghu_", "ghs_", "ghr_",
        "bpk_", "bsk_", "bpat_", "bprj_", "fixture-provider-",
    )
    for _ in range(16):
        label = f"synthetic{rng.randrange(100_000):05}"
        cases.extend((prefix + label, "<secret:vendor_token>") for prefix in prefixes)
        cases.append((f"{label}@example.test", "<email>"))
    return cases


def compiler():
    pin_build = GUARD.parents[2] / ".build" / "toolchain" / "bin" / "meshc"
    return os.environ.get("MESHC") or (str(pin_build) if pin_build.is_file() else "meshc")


def build(meshc, project, executable, *, error=None):
    result = subprocess.run(
        [meshc, "build", str(project), "-o", str(executable)],
        capture_output=True, text=True, timeout=30,
    )
    if error:
        assert result.returncode != 0 and error in result.stderr, result.stderr
    else:
        assert result.returncode == 0, result.stderr


def verify_opaque_input(meshc, temporary):
    project = temporary / "consumer"
    project.mkdir()
    (project / "mesh.toml").write_text(
        '[package]\nname = "guard-consumer"\nversion = "0.1.0"\n\n[dependencies]\n'
        f'bind-llm-guard = {{ path = {json.dumps(str(GUARD))} }}\n'
    )
    scenarios = (
        ("", 'request_body("raw")', "E0001"),
        ("", 'request_body(GuardedInput { checked: "raw" })', "E0059"),
        ("", 'request_body(CheckedModelBody("raw"))', "E0004"),
        (
            "type SealedModelRequest<n :: Nat> do\n"
            "  CheckedModelBody(String) -> SealedModelRequest<1>\nend\n"
            "struct ModelRequestEnvelope do\n  checked :: SealedModelRequest<1>\nend\n",
            'request_body(ModelRequestEnvelope { checked: CheckedModelBody("raw") })',
            "E0102",
        ),
    )
    for declaration, expression, error in scenarios:
        (project / "main.mpl").write_text(
            f"from Guard import GuardedInput, request_body\n{declaration}\n"
            f"fn main() do\n  println({expression})\nend\n"
        )
        build(meshc, project, temporary / "forged", error=error)
    print("PASS consumer compilation rejects raw text, private construction, and redeclared seal")


def send(executable, server, fixture, case, size=0, previous=-1, *, expected):
    count = len(server.received)
    environment = {key: value for key, value in os.environ.items() if not key.lower().endswith("_proxy")}
    result = subprocess.run(
        [str(executable), case, str(server.server_port), str(fixture), str(size), str(previous)],
        capture_output=True, text=True, env=environment,
        timeout=12,
    )
    if expected == "panic":
        assert result.returncode == 101 and "fixture detector panic" in result.stderr
    else:
        assert result.returncode == 0 and result.stdout.strip() == expected, (
            case, result.stdout, result.stderr,
        )
    assert len(server.received) - count == (1 if expected == "sent" else 0), case


def verify_corpus(wire, cases):
    body = json.loads(wire)
    assert body["samples"] == [mask for _, mask in cases]
    assert body["question"] == "Who is <email>?"
    assert body["summary"] == "src=<ip>"
    assert body["snippet"] == 'const db = "https://<secret:url_credentials>@example.test/x"'
    assert body["escaped_snippet"] == body["escaped_swift"] == "<secret:vendor_token>"
    assert body["clean_snippet"] == 'console.log("line\\nend")'
    assert body["tagged"] == "<email> <phone>"
    assert body["classified"] == {
        "id": "<pseudonymous_id>", "email": "<email>", "recipient_phone": "<phone>",
        "remote_ip": "<ip>", "name": "<name>", "home": "<address>",
        "credential": "<secret:field>", "note": "<free_text>", "duration_ns": 123456789,
        "rate": 72.5, "count_text": "<long_digits>", "password": "<secret:kv_secret>",
    }
    for raw, _ in cases:
        if raw != "123456789":
            assert raw.encode() not in wire and json.dumps(raw)[1:-1].encode() not in wire
    for fragment in (b"SYNTHETIC_", b"fixture compound secret", b"fixture customer note",
                     b"fixture:demo", b"0123456789abcdef"):
        assert fragment not in wire
    print(f"PASS {len(cases)} seeded values masked in one observed Mesh request")


def verify_scan_errors(meshc, temporary, server, fixture):
    # Inject faults at the scan call in a disposable copy of the guard.
    library = temporary / "fault" / "lib"
    (library / "llm").mkdir(parents=True)
    for dependency in ("record", "redact"):
        (library / dependency).symlink_to(GUARD.parents[1] / dependency, target_is_directory=True)
    guard = library / "llm" / "guard"
    shutil.copytree(GUARD, guard)
    module = guard / "guard.mpl"
    source = module.read_text()
    call = 'scrub_scalar(text, "", number, detectors)'
    assert source.count(call) == 1
    module.write_text(source.replace(call, "fixture_scrub(text, number, detectors)") + '''
fn fixture_scrub(text :: String, number :: Bool, detectors :: Policy) -> String!String do
  case text do
    "fixture detector error" -> Err("synthetic scan failure")
    "fixture detector panic" -> panic("fixture detector panic")
    _ -> scrub_scalar(text, "", number, detectors)
  end
end
''')
    executable = temporary / "guard-fault-driver"
    build(meshc, guard / "tests" / "driver", executable)
    send(executable, server, fixture, "scan_error", expected="detector failed")
    send(executable, server, fixture, "scan_panic", expected="panic")
    print("PASS injected scalar detector error and panic sent zero requests")


def run(meshc, temporary, server):
    executable = temporary / "guard-driver"
    build(meshc, GATE, executable)
    cases = seeded_corpus()
    fixture = temporary / "corpus.json"
    fixture.write_text(json.dumps([raw for raw, _ in cases]))

    send(executable, server, fixture, "seeded", expected="sent")
    verify_corpus(server.received[-1], cases)
    send(executable, server, fixture, "chat", expected="sent")
    body = json.loads(server.received[-1])
    assert set(body) == {"model", "messages", "provider"}
    assert body["messages"][0]["role"] == "user"
    content = json.loads(body["messages"][0]["content"])
    assert content["name"] == "<name>" and content["duration_ns"] == 123456789
    assert content["snippet"].startswith("logger.info(")
    assert "<email>" in content["snippet"] and b"fixture@example.test" not in server.received[-1]
    print("PASS chat message JSON content retained sanitized code and typed sample values")
    for case, error in (
        ("detector_error", "detector failed"),
        ("timeout", "timed out"),
        ("expires", "timed out"),
        ("opt_out", "opt out"),
        ("wrong_host", "invalid target"),
        ("empty_allowlist", "invalid endpoints"),
        ("duplicate_provider", "invalid request"),
        ("residual", "residual auth_header"),
        ("unsafe_key", "invalid request"),
        ("denied_path", "denied path"),
        ("denied_directory", "denied path"),
        ("denied_key", "denied path"),
        ("denied_pem", "denied path"),
        ("denied_tfvars", "denied path"),
    ):
        size = 47_000 if case == "expires" else 0
        send(executable, server, fixture, case, size, expected=error)
    print("PASS rule failure, deadline expiry, final scan, opt-out, route, and path denials sent zero requests")

    send(executable, server, fixture, "cap", expected="sent")
    overhead = len(server.received[-1])
    for cap, previous in ((48_000, -1), (96_000, 0), (300, 119_900)):
        send(executable, server, fixture, "cap", cap - overhead, previous, expected="sent")
        assert len(server.received[-1]) == cap
        send(executable, server, fixture, "cap", cap - overhead + 1, previous, expected="context exceeded")
    send(executable, server, fixture, "cap", previous=120_000, expected="context exceeded")
    print("PASS exact UTF-8 enrich, investigate turn, and investigate run caps")
    verify_scan_errors(meshc, temporary, server, fixture)
    verify_opaque_input(meshc, temporary)


def main():
    meshc = compiler()
    with tempfile.TemporaryDirectory(prefix="bind-llm-guard-") as directory:
        with HTTPServer(("127.0.0.1", 0), Observer) as server:
            server.received = []
            thread = threading.Thread(target=server.serve_forever, daemon=True)
            thread.start()
            try:
                run(meshc, Path(directory), server)
            finally:
                server.shutdown()
                thread.join()


if __name__ == "__main__":
    main()
