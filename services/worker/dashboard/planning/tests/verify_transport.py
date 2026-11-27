#!/usr/bin/env python3
"""Run the production planner, guard, and meter against a loopback provider."""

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


HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[4]
TRANSPORT = runpy.run_path(str(ROOT / "lib/llm/transport/tests/verify.py"))
METER = TRANSPORT["METER"]
MODEL = TRANSPORT["MODEL"]
PATH = TRANSPORT["PATH"]
KEY = TRANSPORT["KEY"]
PURPOSE = "dashboard.plan"
MODEL_OPS = [
    {"op": "add_page", "ref": "p1", "title": "Model page", "icon": "overview"},
    {"op": "add_section", "page": "p1", "ref": "s1", "title": "Overview"},
    {"op": "add_item", "section": "s1", "candidate": "c01", "title": "Model item", "size": "s"},
]


class Provider(BaseHTTPRequestHandler):
    def log_message(self, *_):
        pass

    def do_POST(self):
        wire = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        run = wire["session_id"]
        status_at_dispatch = self.server.db.query(
            f"SELECT status FROM llm_calls WHERE project_id = 1 AND run_id = '{run}' AND turn = 0"
        )
        self.server.requests.append((self.path, self.headers["Authorization"], wire, status_at_dispatch))
        scenario = self.server.scenarios[run]
        schema = wire["response_format"]["json_schema"]["schema"]
        run_ref, = schema["properties"]["run"]["enum"]
        content = json.dumps({"run": run_ref, "base_revision": None, "ops": MODEL_OPS})
        status = 200
        if scenario == "misshapen":
            content = json.dumps({"run": run_ref, "base_revision": None, "ops": {}})
        elif scenario == "duplicate-root":
            content = '{"run":"wrong",' + content[1:]
        elif scenario == "duplicate-operation":
            content = content.replace('"candidate": "c01"', '"candidate": "c99", "candidate": "c01"')
        elif scenario == "guessed-id":
            content = content.replace('"candidate": "c01"', '"candidate": "c99"')
        elif scenario == "wrong-revision":
            content = content.replace('"base_revision": null', '"base_revision": "wrong"')
        elif scenario == "wrong-run":
            content = content.replace(run_ref, run)
        elif scenario == "rate-limit":
            status = 429
        response = {
            "id": "synthetic-planner", "model": MODEL, "provider": "fixture/us",
            "choices": [{"finish_reason": "stop", "message": {"role": "assistant", "content": content}}],
            "usage": {"prompt_tokens": 18, "completion_tokens": 6, "cost": 0.000000004},
        }
        body = json.dumps(response).encode()
        self.send_response(status)
        if status == 429:
            self.send_header("Retry-After", "30")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)


class Loopback(ThreadingHTTPServer):
    def __init__(self, db):
        super().__init__(("127.0.0.1", 0), Provider)
        self.db = db
        self.connections = 0
        self.requests = []
        self.scenarios = {}

    def get_request(self):
        conn = super().get_request()
        self.connections += 1
        return conn


def build(work, port):
    lib = work / "lib"
    lib.mkdir()
    for name in ("record", "redact", "github_app"):
        (lib / name).symlink_to(ROOT / "lib" / name, target_is_directory=True)
    shutil.copytree(ROOT / "lib/llm", lib / "llm")
    client = lib / "llm/client/llm_client.mpl"
    TRANSPORT["substitute"](client, '"https://us.openrouter.ai/api/v1/chat/completions"',
                            f'"http://127.0.0.1:{port}{PATH}"')
    dashboard = work / "services/worker/dashboard"
    shutil.copytree(HERE.parent.parent, dashboard)
    driver = dashboard / "planning/tests/transport"
    (driver / "mesh.toml").write_text(
        '[package]\nname = "bind-dashboard-planner-transport-fixture"\nversion = "0.1.0"\n'
        '[dependencies]\nbind-dashboard-planning = { path = "../.." }\n'
    )
    binary = work / "planner-gate"
    subprocess.run([os.environ.get("MESHC_BIN", "meshc"), "build", driver, "-o", binary], check=True, timeout=180)
    return binary


def verify(work, db, provider):
    meter = METER["Gate"](db)
    meter.initialize()
    meter.configure()
    db.query(f"INSERT INTO llm_purpose_limits VALUES ('{PURPOSE}', 50000)", METER["OWNER"])
    binary = build(work, provider.server_port)
    credentials = work / "credentials"
    credentials.mkdir(mode=0o700)
    key_file = credentials / "openrouter_api_key"
    key_file.touch(mode=0o600)
    key_file.write_text(KEY + "\n")
    env = {"BIND_PLANNER_TEST_DB": db.url(METER["WORKER"], "bind_test"), "CREDENTIALS_DIRECTORY": str(credentials)}

    def run(index, scenario, mode="normal", *, sent=True, status="ok"):
        run_id = f"405514a1-11e5-4e5a-8236-{index:012x}"
        provider.scenarios[run_id] = scenario
        count = len(provider.requests)
        connections = provider.connections
        proc = subprocess.run([binary, mode, run_id], env=env, text=True, capture_output=True, timeout=12)
        row = db.query(
            "SELECT turn, purpose, tier, model, status, reserved_nusd, cost_nusd, prompt_tokens, completion_tokens "
            f"FROM llm_calls WHERE project_id = 1 AND run_id = '{run_id}'"
        )
        assert proc.returncode == 0, (mode, scenario, proc.stdout, proc.stderr, row)
        assert len(provider.requests) == count + sent, (mode, scenario, proc.stdout, proc.stderr, row)
        assert provider.connections == connections + sent, (mode, scenario)
        if status is None:
            assert row == "", row
        else:
            receipt = {
                "guard_blocked": "0|0|0|0",
                "provider_error": "100||0|0",
            }.get(status, "100|4|18|6")
            assert row == f"0|{PURPOSE}|fast|{MODEL}|{status}|{receipt}", row
        plan = json.loads(proc.stdout)
        if "ops" in plan:
            assert plan["run"] == run_id, plan
            assert plan["base_revision"] == ("revision-a" if mode == "existing" else None), plan
        return plan

    accepted = run(1, "accepted")
    assert accepted["source"] == "model"
    assert [op["title"] for op in accepted["ops"]] == ["Model page", "Overview", "Model item"]
    path, key, wire, status = provider.requests[0]
    assert (path, key, status) == (PATH, f"Bearer {KEY}", "reserved")
    assert wire["model"] == MODEL and wire["max_tokens"] == 4_000
    assert wire["reasoning"] == {"effort": "low"} and wire["stream"] is False
    assert wire["provider"] == {"only": ["wafer/us"], "allow_fallbacks": False,
                                "data_collection": "deny", "zdr": True, "require_parameters": True}
    assert [message["role"] for message in wire["messages"]] == ["system", "user"]
    prompt = json.loads(wire["messages"][1]["content"])
    assert set(prompt) == {"profile", "candidates", "layout", "budget"}
    assert prompt["profile"]["primary_entities"] == ["order"]
    assert prompt["profile"]["summary"].startswith("Checkout for stores.")
    assert "fixture@example.test" not in json.dumps(wire)
    assert "private-evidence-fixture" not in json.dumps(wire)
    assert "private-catalog-id" not in json.dumps(wire)
    assert KEY not in json.dumps(wire)
    assert all(set(row) == {"id", "archetype", "default_page", "title", "primitive", "fields", "options"}
               for row in prompt["candidates"])
    fmt = wire["response_format"]
    assert fmt["type"] == "json_schema"
    assert fmt["json_schema"]["name"] == "dashboard_plan" and fmt["json_schema"]["strict"] is True
    schema = fmt["json_schema"]["schema"]
    raw_hex = accepted["run"].replace("-", "")
    assert schema["properties"]["run"]["enum"] == [".".join("r" + raw_hex[i:i + 8] for i in range(0, 32, 8))]
    assert wire["session_id"] == accepted["run"]
    assert schema["properties"]["base_revision"]["enum"] == [None]
    assert schema["$defs"]["candidate"]["enum"] == [row["id"] for row in prompt["candidates"]]
    assert len(prompt["candidates"]) == 40
    assert run(1, "accepted", sent=False) == {"error": "duplicate-attempt"}
    print("PASS redacted 40-candidate fast-tier request, closed schema, prior reservation and duplicate-attempt fence")

    rejected = ("misshapen", "duplicate-root", "duplicate-operation", "guessed-id", "wrong-revision")
    fallbacks = [run(index, scenario, status="invalid_json") for index, scenario in enumerate(rejected, 2)]
    fallbacks.append(run(16, "wrong-run", status="invalid_json"))
    fallback = fallbacks[0]["ops"]
    assert all(plan["source"] == "invalid-content" and plan["ops"] == fallback for plan in fallbacks)
    assert run(7, "misshapen", "existing", status="invalid_json")["ops"] == []
    limited = run(8, "rate-limit", status="provider_error")
    assert limited["source"] == "rate-limited" and limited["ops"] == fallback
    print("PASS misshapen and duplicate content, unauthorized ID, run and revision mismatch, and rate limit settled once")

    pages = [op for op in fallback if op["op"] == "page"]
    sections = {op["id"]: op["page"] for op in fallback if op["op"] == "section"}
    items = [op for op in fallback if op["op"] == "item"]
    assert len(pages) == len(sections) == 4 and len(items) == 24, (pages, items)
    assert len({item["id"] for item in items}) == 24
    tiles = Counter(item["section"] for item in items if item["primitive"] == "metric_tile")
    assert max(tiles.values()) == 4
    by_id = {row["id"]: row for row in prompt["candidates"]}
    for page in pages:
        selected = [item for item in items if sections[item["section"]] == page["id"]]
        assert [item["id"] for item in selected] == sorted(item["id"] for item in selected)
        assert all(by_id[item["id"]]["default_page"] == page["title"] for item in selected)
        assert all(by_id[item["id"]]["title"] == item["title"] for item in selected)
    tight = run(9, "misshapen", "tight", status="invalid_json")
    assert Counter(op["op"] for op in tight["ops"]) == {"page": 1, "section": 1, "item": 3}
    print("PASS deterministic grouped fallback, rank order, title templates, tile caps and smaller run budgets")

    assert run(10, "guard", "blocked", sent=False, status="guard_blocked") == {"error": "guard-blocked"}
    assert run(11, "consent", "opted-out", sent=False, status=None) == {"error": "opted-out"}
    assert run(12, "scope", "wrong-profile", sent=False, status=None) == {"error": "profile-scope"}
    empty = run(13, "empty", "empty", sent=False, status=None)
    assert empty["source"] == "empty" and empty["ops"] == []
    db.query(f"UPDATE llm_purpose_limits SET daily_limit_nusd = 1 WHERE purpose = '{PURPOSE}'", METER["OWNER"])
    denied = run(14, "budget", sent=False, status=None)
    assert denied["source"] == "purpose-budget" and denied["ops"] == fallback
    assert run(15, "guard", "unsafe-id", sent=False, status="guard_blocked") == {"error": "guard-invalid"}
    print("PASS real guard, schema mutation, consent, cross-project profile, empty workload and meter denial made zero connections")


def main():
    with TemporaryDirectory(prefix="bind-dashboard-planner-transport-") as directory:
        work = Path(directory)
        with METER["POSTGRES"](work) as db, Loopback(db) as provider:
            thread = Thread(target=provider.serve_forever)
            thread.start()
            try:
                verify(work, db, provider)
            finally:
                provider.shutdown()
                thread.join()


if __name__ == "__main__":
    main()
