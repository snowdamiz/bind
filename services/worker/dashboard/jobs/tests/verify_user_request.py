#!/usr/bin/env python3
"""Exercise browser admission and trusted Arrange handoff on disposable stores."""

from concurrent.futures import ThreadPoolExecutor
from contextlib import closing
from datetime import datetime, timedelta, timezone
from hashlib import sha256
from http.client import HTTPConnection
import json
import os
from pathlib import Path
import runpy
import secrets
import shutil
import subprocess
import sys
from tempfile import TemporaryDirectory

HERE = Path(__file__).resolve().parent
JOBS = runpy.run_path(str(HERE / "verify.py"))
ROOT, COORDINATOR, run_id = (JOBS[key] for key in ("ROOT", "COORDINATOR", "run_id"))
sys.path.insert(0, str(ROOT / "services/api/tests"))
from verify_auth import CLIENT_HEADER, ORIGIN, SESSION, TEMPLATE, api_process, call, cors, open_port, status


OWNER = COORDINATOR["OWNER"]
MEMBER, VIEWER = run_id(101), run_id(102)
LIVE, OFF, RESTRICTED = 11, 12, 14


def build(work):
    for tree in ("lib", "services/worker", "services/api"):
        shutil.copytree(ROOT / tree, work / tree, ignore=shutil.ignore_patterns(".mesh", "build", "__pycache__"))
    server = work / "services/api/server.mpl"
    source = server.read_text()
    point = "    |> register_dashboard_read_routes(config.pool, config.app_origin)"
    assert source.count(point) == 1
    server.write_text("from Dashboard.RunRoute import register_dashboard_run_routes\n" +
                      source.replace(point, point + "\n    |> register_dashboard_run_routes(config.pool, config.app_origin)"))
    worker, producer, api = (work / name for name in ("worker", "producer", "api"))
    for package, binary in (
        ("services/worker", worker), ("services/worker/dashboard/jobs/tests/mesh", producer), ("services/api", api),
    ):
        subprocess.run([os.environ.get("MESHC", "meshc"), "build", work / package, "-o", binary],
                       check=True, timeout=180)
    return worker, producer, api


def create_sessions(gate):
    db = gate.db
    org = gate.publication.orgs[LIVE]
    db.query(f"""
        INSERT INTO users (id) VALUES ('{MEMBER}'), ('{VIEWER}');
        INSERT INTO identities (provider, subject, user_id, email, email_verified) VALUES
            ('email', 'request-owner', '{OWNER}', 'owner@bind.example', true),
            ('email', 'request-member', '{MEMBER}', 'member@bind.example', true),
            ('email', 'request-viewer', '{VIEWER}', 'viewer@bind.example', true);
        INSERT INTO memberships (org_id, user_id, role) VALUES
            ('{org}', '{MEMBER}', 'member'), ('{org}', '{VIEWER}', 'viewer'),
            ('{gate.publication.orgs[OFF]}', '{MEMBER}', 'member');
        INSERT INTO projects (id, org_id, slug, name, access) OVERRIDING SYSTEM VALUE
            VALUES ({RESTRICTED}, '{org}', 'private', 'Private project', 'restricted');
        GRANT SELECT ON users, identities, organizations, memberships, projects TO bind_api;
        GRANT SELECT, UPDATE ON sessions TO bind_api;
    """)
    cookies = {}
    for name, actor in (("owner", OWNER), ("member", MEMBER), ("viewer", VIEWER)):
        token = secrets.token_hex(32)
        digest = sha256(bytes.fromhex(token)).hexdigest()
        db.query(f"""
            INSERT INTO sessions (token_hash, user_id, authenticated_at, created_at, last_seen_at)
            VALUES (decode('{digest}', 'hex'), '{actor}', now(), now(), now())
        """)
        cookies[name] = f"__Host-bind_session={token}"
    return cookies


def api_credentials(gate, work):
    (work / "email_api_key").write_text("synthetic-email-credential\n")
    return {
        "CREDENTIALS_DIRECTORY": str(work), "BIND_AUTH_DATABASE_URL": gate.db.url("bind_api", "bind_test"),
        "BIND_APP_ORIGIN": ORIGIN, "BIND_AUTH_EMAIL_TEMPLATE": str(TEMPLATE),
        "BIND_AUTH_EMAIL_SENDER": "login@bind.example", "BIND_AUTH_SUPPORT_EMAIL": "support@bind.example",
        "BIND_AUTH_CLIENT_IP_HEADER": CLIENT_HEADER, "BIND_PUBLIC_DAILY_BYTE_CAP": "1048576",
        "BIND_AUTH_POSTMARK_ENDPOINT": "http://127.0.0.1:1/email",
    }


def worker_credentials(gate, work):
    directory = work / "request-credentials"
    directory.mkdir(mode=0o700)
    (directory / "dashboard_runs_database_url").write_text(gate.db.url("bind_worker", "bind_test") + "\n")
    (directory / "openrouter_api_key").write_text(COORDINATOR["KEY"] + "\n")
    ch = gate.gate.clickhouse()
    for user, role in (("bind_dash", "bind_dash_role"), ("bind_dash_long", "bind_dash_long_range_role"),
                       ("bind_field_stats", "bind_field_stats_role")):
        password = f"synthetic-{user}"
        ch.execute(f"CREATE USER {user} IDENTIFIED WITH sha256_password BY '{password}' DEFAULT ROLE {role}")
        (directory / f"clickhouse_{user.removeprefix('bind_')}_password").write_text(password + "\n")
    return {
        "CREDENTIALS_DIRECTORY": str(directory), "BIND_DASHBOARD_RUNS_CLICKHOUSE_URL": gate.gate.endpoint,
        "BIND_DASHBOARD_RUNS_PLANNER_MODE": "enabled", "BIND_DASHBOARD_RUNS_FAST_ENDPOINTS": "wafer/us",
        "BIND_DASHBOARD_RUNS_RESERVED_NUSD": "100",
        "HTTPS_PROXY": f"http://127.0.0.1:{gate.gate.model.server_port}", "NO_PROXY": "127.0.0.1",
    }


def path(project):
    return f"/v1/projects/{project}/dashboards/runs"


def verify_browser(gate, port, cookies):
    csrf = {role: status(call(port, "GET", SESSION, cookie=cookie), 200)[1]["csrf_token"]
            for role, cookie in cookies.items()}

    def request(number, role="owner", project=LIVE, **options):
        body = options.pop("body", {"request_id": run_id(number)})
        return call(port, "POST", path(project), body, **({"cookie": cookies[role], "csrf": csrf[role]} | options))

    def read(project, suffix="", role="owner"):
        return status(call(port, "GET", f"/v1/projects/{project}/dashboard{suffix}", cookie=cookies[role]), 200)[1]

    status(request(1, cookie=None), 401, "unauthenticated")
    status(request(1, csrf=csrf["member"]), 403, "csrf_mismatch")
    status(request(1, origin="https://foreign.example"), 403, "origin_mismatch")
    status(request(1, content_type="text/plain"), 415, "json_required")
    status(request(1, role="viewer"), 403, "dashboard_edit_denied")
    for project in (RESTRICTED, 1, "011", "4294967296"):
        status(request(1, role="member", project=project), 404, "project_not_found")
    for bad in (run_id(1).upper(), "00000000-0000-0000-0000-000000000000", run_id(1).replace("-", ""),
                run_id(1) + "\n", 1, "x" * 257):
        status(request(1, body={"request_id": bad}), 400, "invalid_dashboard_run_request")
    status(request(1, body={"request_id": run_id(1), "actor_id": OWNER}), 400, "invalid_dashboard_run_request")
    with closing(HTTPConnection("127.0.0.1", port, timeout=5)) as conn:
        conn.request("POST", path(LIVE), f'{{"request_id":"{run_id(1)}","request_id":"{run_id(1)}"}}',
                     {"Origin": ORIGIN, "Cookie": cookies["owner"], "X-CSRF-Token": csrf["owner"],
                      "Content-Type": "application/json"})
        assert conn.getresponse().status == 400
    assert gate.db.query("SELECT count(*) FROM dashboard_runs") == "0"

    cors(status(call(port, "OPTIONS", path(LIVE), headers={"Access-Control-Request-Method": "POST"}), 204)[0])
    with ThreadPoolExecutor(max_workers=2) as pool:
        replies = list(pool.map(lambda args: request(*args), ((1, "owner"), (2, "member"))))
    assert sorted(reply[0] for reply in replies) == [202, 409], replies
    winner = 0 if replies[0][0] == 202 else 1
    number, role = ((1, "owner"), (2, "member"))[winner]
    other = ("member", "owner")[winner]
    headers, receipt = status(replies[winner], 202)
    cors(headers)
    assert headers["content-type"].startswith("application/json")
    assert receipt == {"admission": "admitted", "run_id": run_id(number), "run_status": "active",
                       "dispatch": "pending", "arrange_job_id": None, "suggested": None,
                       "cutoff_ns": receipt["cutoff_ns"], "base_revision": "1"}, receipt
    assert int(receipt["cutoff_ns"]) > 0
    assert gate.db.query(f"SELECT requested_by FROM dashboard_runs WHERE project_id = {LIVE}") == (
        OWNER if role == "owner" else MEMBER)
    status(replies[1 - winner], 409, "dashboard_run_active")
    status(request(number, other), 409, "dashboard_run_request_conflict")
    status(request(number, "viewer"), 403, "dashboard_edit_denied")
    assert status(request(number, role), 200)[1] == receipt | {"admission": "replay"}
    off = status(request(3, "member", OFF), 202)[1]
    assert off["run_status"] == "active" and off["dispatch"] == "pending" and off["base_revision"] is None
    print("PASS session, Origin, CSRF, closed UUID input, editor scope, concurrent admission and exact replay", flush=True)
    return request, read, (number, role), receipt


def verify_jobs(gate, native, work, request, read, admitted, receipt):
    db, worker, wait_for = gate.db, native["running_worker"], native["wait_for"]
    number, role = admitted
    orgs = gate.publication.orgs
    live_before, off_before = read(LIVE), read(OFF)
    placement = work / "request-placements.json"
    env = gate.env | worker_credentials(gate, work) | {"BIND_DASHBOARD_RUNS_PROJECTS_FILE": str(placement)}

    def assign(*entries):
        placement.write_text(json.dumps([dict(project_id=project, org_id=org) for project, org in entries]))

    db.query(f"""
        CREATE SEQUENCE fixture_user_request_enqueue_failures;
        CREATE FUNCTION fixture_fail_request_enqueue() RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER
        SET search_path = pg_catalog AS $$
        BEGIN
            PERFORM nextval('public.fixture_user_request_enqueue_failures');
            RAISE EXCEPTION 'fixture user request enqueue failure';
        END $$;
        CREATE CONSTRAINT TRIGGER fixture_fail_request_enqueue AFTER INSERT ON mesh_jobs.jobs
        DEFERRABLE INITIALLY DEFERRED FOR EACH ROW
        WHEN (NEW.args->>'run_id' = '{run_id(number)}' AND NEW.args->>'target' = 'arrange')
        EXECUTE FUNCTION fixture_fail_request_enqueue();
    """)
    assign((LIVE, orgs[LIVE]), (OFF, orgs[LIVE]))
    with worker(gate.native, env):
        wait_for(lambda: db.query("SELECT is_called FROM fixture_user_request_enqueue_failures"), lambda v: v == "t")
        assert gate.jobs(number) == [] and gate.jobs(3) == []
        assert status(request(number, role), 200)[1] == receipt | {"admission": "replay"}
        assert status(request(3, "member", OFF), 200)[1]["dispatch"] == "pending"
        status(request(4, role), 409, "dashboard_run_active")
    assign((LIVE, orgs[LIVE]), (OFF, orgs[OFF]))

    def verify_finished(project, n, actor, before, expect_offers):
        jobs = wait_for(lambda: gate.jobs(n), lambda rows: len(rows) == 3
                        and all(row.endswith("|completed|1") for row in rows), seconds=45)
        assert [row.split("|")[0] for row in jobs] == ["arrange", "fill", "publication"], jobs
        current = status(request(n, actor, project), 200)[1]
        assert current["run_status"] == "finished" and current["dispatch"] == "enqueued", current
        assert current["arrange_job_id"] == jobs[0].split("|")[1], (current, jobs)
        offers = read(project, "/suggestions", actor)["suggestions"]
        assert current["suggested"] == len(offers) and bool(offers) == expect_offers, (current, offers)
        assert all(offer["can_accept"] for offer in offers), offers
        assert read(project) == before and all(offer["expected_revision"] == before["revision"] for offer in offers)
        assert db.query(f"SELECT stages #>> '{{8,evidence,mode}}', stages #>> '{{8,evidence,applied_patches}}' "
                        f"FROM dashboard_runs WHERE project_id = {project} AND id = '{run_id(n)}'") == "suggest|[]"
        return jobs, current

    with worker(gate.native, env), worker(gate.native, env):
        db.query("DROP TRIGGER fixture_fail_request_enqueue ON mesh_jobs.jobs")
        # The existing deterministic planner offers a blank-slate layout. It leaves a populated layout alone.
        live = verify_finished(LIVE, number, role, live_before, expect_offers=False)
        off = verify_finished(OFF, 3, "member", off_before, expect_offers=True)
        assert live[1]["cutoff_ns"] == receipt["cutoff_ns"]
    with worker(gate.native, env):
        assert verify_finished(LIVE, number, role, live_before, expect_offers=False) == live
        assert verify_finished(OFF, 3, "member", off_before, expect_offers=True) == off
    assert not gate.gate.model.connections and not gate.gate.model.calls
    assert db.query("SELECT count(*) FROM llm_calls") == "0"
    print("PASS async enqueue rollback, placement fence, restart and replicas, one Arrange, reviewable offers without head or provider effects",
          flush=True)


def verify_limits(gate, request, admitted):
    db = gate.db
    for number in range(30, 35):
        status(request(number), 202)
        lease = gate.publication.step(LIVE, run_id(number), "claim")["lease"]
        assert gate.publication.step(LIVE, run_id(number), "abandon", lease)["status"] == "abandoned"
    status(request(35), 429, "dashboard_run_quota")
    assert status(request(*admitted), 200)[1]["run_status"] == "finished"
    assert db.query(f"SELECT count(*) FROM dashboard_runs WHERE project_id = {LIVE}") == "6"
    db.query(f"UPDATE dashboard_runs SET admitted_at = now() - interval '61 minutes' "
             f"WHERE project_id = {LIVE} AND id = '{run_id(admitted[0])}'")
    status(request(35), 202)
    status(request(36, project=RESTRICTED), 202)
    db.query(f"UPDATE dashboard_runs SET admitted_at = now() - interval '25 hours' WHERE project_id = {RESTRICTED}")
    expired = status(request(36, project=RESTRICTED), 200)[1]
    assert (expired["run_status"], expired["dispatch"], expired["arrange_job_id"]) == ("expired", "not_enqueued", None)
    status(request(37, project=RESTRICTED), 202)
    print("PASS rolling six per project includes abandoned admissions, replay is free, and unplaced runs expire", flush=True)


def verify_deletion_receipt(gate, request, read):
    assert gate.publication.sql(OFF, f"""
        SELECT deletion_append_request({OFF}, '{run_id(201)}', '{{"kind":"record_ids"}}',
            ARRAY[1]::public.event_rec_seq[])
    """) == "1"
    replay = status(request(3, "member", OFF), 200)[1]
    assert replay["run_status"] == "deletion_changed" and replay["suggested"] is None, replay
    assert replay["dispatch"] == "enqueued" and replay["arrange_job_id"]
    assert read(OFF, "/suggestions", "member")["suggestions"] == []
    print("PASS deletion epoch fences replayed suggestion counts and the review inbox", flush=True)


def main():
    with TemporaryDirectory(prefix="bind-dashboard-user-request-") as scratch, COORDINATOR["provider"]() as model:
        model.RequestHandlerClass, model.connections = JOBS["Provider"], []
        work = Path(scratch)
        worker, producer, api = build(work)
        with (JOBS["DATABASE"]["PinnedPostgres"]() as db, JOBS["SAVE"]["clickhouse"](datetime.now(timezone.utc)) as endpoint,
              JOBS["native_gate_helpers"]() as native):
            print("PostgreSQL", db.query("SHOW server_version", database="postgres"), flush=True)
            COORDINATOR["seed"](db)
            migrations = ROOT / "db/migrations/postgres"
            down, = migrations.glob("*_dashboard_user_requests.down.sql")
            up, = migrations.glob("*_dashboard_user_requests.up.sql")
            subprocess.run([*db.psql("bind_migrator", "bind_test"), "-1", "-f", down, "-f", up],
                           check=True, timeout=15)
            gate = JOBS["Gate"](db, work, (worker, None, producer, None), endpoint, model)
            assert gate.command("migrate", DB=db.url("bind_test_admin", "bind_test")) == "migrated"
            mesh = Path(os.environ.get("BIND_MESH_SOURCE", ROOT / "vendor/mesh"))
            subprocess.run([*db.psql("bind_test_admin", "bind_test"),
                            "-v", "producer=bind_worker", "-v", "worker=bind_worker",
                            "-v", "operator=bind_test_admin", "-v", "inspector=bind_test_admin",
                            "-f", mesh / "scripts/fixtures/jobs-role-grants.sql"], check=True, timeout=15)
            db.query("SELECT * FROM dashboard_runs", role="bind_api", error="42501")
            db.query("SELECT * FROM mesh_jobs.jobs", role="bind_api", error="42501")
            db.query(f"SELECT dashboard_pending_user_request({LIVE})", role="bind_api", error="42501")
            db.query(f"SELECT dashboard_mark_user_request_enqueued({LIVE}, '{run_id(1)}', '{run_id(2)}')",
                     role="bind_api", error="42501")
            db.query(f"SELECT dashboard_request_run({LIVE}, '{run_id(1)}')", role="bind_worker", error="42501")
            anchor = datetime.now(timezone.utc).replace(second=0, microsecond=0) - timedelta(hours=2)
            gate.gate.clickhouse().execute("TRUNCATE TABLE bind.events")
            for project in (LIVE, OFF):
                JOBS["seed_production_project"](gate, project, project + 60, anchor)
                assert gate.publication.sql(project, f"SET LOCAL bind.user_id = '{OWNER}'; "
                                            f"SELECT outcome FROM project_model_processing_set({project}, 0, false)",
                                            role="bind_api") == "updated"
            # Keep automatic first-events outside its timer window while exercising manual autoplay.
            db.query(f"UPDATE loader_units SET first_finished_at = settled_at WHERE shard_id = {LIVE + 60}")
            gate.publication.policy(OFF, "off")
            assert gate.publication.save(LIVE) == "1"
            env = {key: value for key, value in os.environ.items() if not key.startswith("BIND_")}
            port = open_port()
            with api_process(api, env | api_credentials(gate, work), port):
                request, read, admitted, receipt = verify_browser(gate, port, create_sessions(gate))
                verify_jobs(gate, native, work, request, read, admitted, receipt)
                verify_limits(gate, request, admitted)
                verify_deletion_receipt(gate, request, read)


if __name__ == "__main__":
    main()
