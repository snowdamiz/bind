#!/usr/bin/env python3
"""Exercise the worker's planner policy, production planner, and reservation gate."""

import json
import os
from pathlib import Path
import runpy
import select
import shutil
import subprocess
from tempfile import TemporaryDirectory
from threading import Thread
from uuid import UUID


HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[4]
PLANNER = runpy.run_path(str(HERE.parent.parent / "planning/tests/verify_transport.py"))
METER = PLANNER["METER"]
ORG, OWNER, WORKER, API = (METER[key] for key in ("ORG", "OWNER", "WORKER", "API"))
FOREIGN_ORG = UUID(int=2)
MIGRATION = "20261127110922_dashboard_planner_policy"
MODE = "BIND_DASHBOARD_RUNS_PLANNER_MODE"
ENDPOINTS = "BIND_DASHBOARD_RUNS_FAST_ENDPOINTS"
RESERVATION = "BIND_DASHBOARD_RUNS_RESERVED_NUSD"


def build(work, port):
    for tree in ("lib", "services/worker/dashboard"):
        shutil.copytree(ROOT / tree, work / tree, ignore=shutil.ignore_patterns(".mesh", "build", "__pycache__"))
    client = work / "lib/llm/client/llm_client.mpl"
    PLANNER["TRANSPORT"]["substitute"](client, '"https://us.openrouter.ai/api/v1/chat/completions"',
                                       f'"http://127.0.0.1:{port}{PLANNER["PATH"]}"')
    package = work / "services/worker/dashboard/jobs/tests/planner_policy"
    binary = work / "planner-policy"
    compiler = os.environ.get("MESHC", os.environ.get("MESHC_BIN", "meshc"))
    subprocess.run([compiler, "build", package, "-o", binary], check=True, timeout=180)
    return binary


def verify(work, db, provider):
    meter = METER["Gate"](db)
    meter.initialize(through=MIGRATION)
    meter.configure()
    db.query("INSERT INTO llm_purpose_limits VALUES ('dashboard.plan', 50000)", OWNER)
    db.query(f"""
        UPDATE projects SET access = 'restricted' WHERE id = 2;
        INSERT INTO organizations (id, slug, name) VALUES ('{FOREIGN_ORG}', 'foreign', 'Foreign');
        INSERT INTO projects (org_id, slug, name) VALUES ('{FOREIGN_ORG}', 'foreign', 'Foreign');
    """)
    binary = build(work, provider.server_port)
    placements = work / "placements.json"
    placements.write_text(json.dumps([
        {"project_id": project, "org_id": str(ORG)} for project in range(1, 8)
    ]))
    credentials = work / "credentials"
    credentials.mkdir(mode=0o700)
    key = credentials / "openrouter_api_key"
    key.touch(mode=0o600)
    key.write_text(PLANNER["KEY"] + "\n")
    env = {
        "DB": db.url(WORKER, "bind_test"), "ORG": str(ORG), "PROJECT": "1",
        "PLACEMENTS": str(placements), "CREDENTIALS_DIRECTORY": str(credentials),
        MODE: "enabled", ENDPOINTS: "wafer/us,morph/fp8", RESERVATION: "100",
    }

    def run_id(number):
        return f"405514a1-11e5-4e5a-8236-{number:012x}"

    def meter_row(number):
        return db.query(f"""
            SELECT project_id, purpose, tier, model, status, reserved_nusd, cost_nusd
            FROM llm_calls WHERE run_id = '{run_id(number)}'
        """)

    def run(number, status, overrides=None, *, sent=False, error=None):
        provider.scenarios[run_id(number)] = "accepted"
        before = (provider.connections, len(provider.requests))
        proc = subprocess.run([binary], env=env | {"RUN": run_id(number)} | (overrides or {}),
                              text=True, capture_output=True, timeout=12)
        assert (provider.connections, len(provider.requests)) == tuple(count + sent for count in before), proc
        row = meter_row(number)
        assert row == (f"1|dashboard.plan|fast|{PLANNER['MODEL']}|ok|100|4" if sent else ""), row
        if error:
            assert proc.returncode and error in proc.stderr, proc
            return
        assert proc.returncode == 0, proc
        receipt = json.loads(proc.stdout)
        assert receipt["status"] == status, receipt
        return receipt

    def update(revision, enabled):
        sql = f"SELECT * FROM public.project_model_processing_set(1, {revision}, {enabled})"
        return db.query(METER["settings_scope"](1, sql), API)

    def deterministic(number, overrides=None):
        assert run(number, "deterministic", overrides) == {
            "status": "deterministic", "operations": 3, "enabled": False,
            "endpoints": [], "reserved_nusd": 0,
        }

    sql_read = "SELECT public.dashboard_planner_processing_enabled(1)"
    assert db.query(sql_read + " IS NULL", WORKER) == "t"
    assert db.query(METER["settings_scope"](2, sql_read + " IS NULL", user=""), WORKER) == "t"
    assert db.query(METER["settings_scope"](1, sql_read + " IS NULL", org=FOREIGN_ORG, user=""), WORKER) == "t"
    assert db.query(METER["settings_scope"](1, sql_read, user=""), WORKER) == "t"
    for role in (API, "bind_worker_sandbox", "bind_loader", "bind_gateway"):
        db.query(sql_read, role, error="42501")
    db.query("SELECT * FROM public.project_model_processing", WORKER, error="42501")
    db.query("SELECT * FROM public.deletion_project_epochs", WORKER, error="42501")
    db.query("SELECT * FROM public.loader_raw_project_states", WORKER, error="42501")

    assert run(1, "model", sent=True) == {
        "status": "model", "operations": 3, "enabled": True,
        "endpoints": ["wafer/us", "morph/fp8"], "reserved_nusd": 100,
    }
    path, auth, wire, at_dispatch = provider.requests[-1]
    assert (path, auth, at_dispatch) == (PLANNER["PATH"], f"Bearer {PLANNER['KEY']}", "reserved")
    assert wire["model"] == PLANNER["MODEL"]
    assert wire["provider"] == {"only": ["wafer/us", "morph/fp8"], "allow_fallbacks": False,
                                "data_collection": "deny", "zdr": True, "require_parameters": True}
    with subprocess.Popen([binary], env=env | {"RUN": run_id(2), "HOLD_POLICY": "1"}, stdin=subprocess.PIPE,
                          stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True) as held:
        try:
            assert select.select([held.stdout], [], [], 10)[0], "planner did not capture policy"
            assert held.stdout.readline().strip() == "policy captured"
            assert update(0, "false") == "updated|f|1"
            out, err = held.communicate("go\n", timeout=12)
            assert held.returncode == 0, (out, err)
        finally:
            if held.poll() is None:
                held.kill()
    assert json.loads(out) == {"status": "reservation_denied", "operations": 3, "enabled": True,
                               "endpoints": ["wafer/us", "morph/fp8"], "reserved_nusd": 100}
    assert provider.connections == len(provider.requests) == 1 and not meter_row(2)
    deterministic(3)
    assert db.query(METER["settings_scope"](2, sql_read.replace("(1)", "(2)"), user=""), WORKER) == "t"
    assert update(1, "true") == "updated|t|2"
    run(4, "model", sent=True)
    deterministic(5, {MODE: "disabled", ENDPOINTS: "", RESERVATION: ""})
    run(6, "credential_unavailable", {"CREDENTIALS_DIRECTORY": str(work / "absent")})
    print("PASS fresh worker policy, setting transitions, reservation-time recheck, and zero dispatch when disabled",
          flush=True)

    run(7, "scope_denied", {"ORG": str(FOREIGN_ORG)})
    run(8, "scope_denied", {"PROJECT": "6", "ORG": str(FOREIGN_ORG)})
    run(9, "scope_denied", {"PROJECT": "7"})
    run(10, "scope_denied", {"DB": db.url(API, "bind_test")})
    run(12, "scope_denied", {"PROJECT": "8"})
    run(16, "scope_denied", {"PROJECT": "6"})
    db.query("ALTER ROLE bind_worker BYPASSRLS")
    run(11, "scope_denied", {MODE: "disabled", ENDPOINTS: "", RESERVATION: ""})
    db.query("ALTER ROLE bind_worker NOBYPASSRLS")
    deletion = f"SELECT public.deletion_append_request(4, '{UUID(int=600)}', '{{\"kind\":\"project\"}}')"
    assert db.query(METER["settings_scope"](4, deletion, user=""), WORKER) == "1"
    db.query("DELETE FROM deletion_project_epochs WHERE project_id = 3; "
             "INSERT INTO loader_raw_project_states VALUES (5, true)")
    for project in (3, 4, 5):
        run(10 + project, "scope_denied", {"PROJECT": str(project)})
    print("PASS placement, tenant, runtime role, deletion authority, tombstone, and narrow SQL grants", flush=True)

    for number, endpoints in enumerate(("", "wafer", "wafer/eu", "unknown/us", "https://wafer/us",
                                        "wafer/us,", "wafer/us,wafer/us", " wafer/us"), 20):
        run(number, None, {ENDPOINTS: endpoints}, error="requires distinct approved US fast endpoints")
    for number, amount in enumerate(("", "0", "-1", "1.0", "9223372036854775808"), 30):
        run(number, None, {RESERVATION: amount}, error="requires a positive nanoUSD reservation")
    for number, mode in enumerate(("", "auto", "disabled"), 40):
        run(number, None, {MODE: mode}, error="requires an explicit enabled or disabled provider mode")

    migrations = ROOT / "db/migrations/postgres"
    for direction in ("down", "up"):
        subprocess.run([*db.psql(OWNER, "bind_test"), "-1", "-f", migrations / f"{MIGRATION}.{direction}.sql"],
                       check=True, timeout=30)
        if direction == "down":
            run(44, None, error="policy database unavailable")
    assert db.query(METER["settings_scope"](1, sql_read, user=""), WORKER) == "t"
    assert provider.connections == len(provider.requests) == 2
    print("PASS malformed config rejection and migration removal/reapply with zero additional dispatch", flush=True)


if __name__ == "__main__":
    with TemporaryDirectory(prefix="bind-dashboard-planner-policy-") as temp:
        work = Path(temp)
        with METER["POSTGRES"](work) as db, PLANNER["Loopback"](db) as provider:
            print(db.run("postgres", "--version").strip(), flush=True)
            thread = Thread(target=provider.serve_forever)
            thread.start()
            try:
                verify(work, db, provider)
            finally:
                provider.shutdown()
                thread.join()
