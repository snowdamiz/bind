#!/usr/bin/env python3
"""Check project deletion through the assembled API and disposable PostgreSQL."""

from concurrent.futures import ThreadPoolExecutor
from hashlib import sha256
import hmac
from http.client import HTTPConnection
import json
import os
from pathlib import Path
import runpy
import secrets
import subprocess
from tempfile import TemporaryDirectory

from verify_auth import CLIENT_HEADER, ORIGIN, ROOT, TEMPLATE, api_process, call, cors, open_port, status

GATE = runpy.run_path(str(ROOT / "db/tests/migrations/deletion_journal/verify.py"))
ORG = GATE["org_id"](1)
OTHER = GATE["org_id"](2)
OWNER = "00000000-0000-0000-0001-000000000001"
ADMIN = "00000000-0000-0000-0001-000000000002"
MEMBER = "00000000-0000-0000-0001-000000000003"
REQUEST = "00000000-0000-0000-0002-000000000001"
SECOND = "00000000-0000-0000-0002-000000000002"
KEYS = "SELECT string_agg(key_id, ',' ORDER BY key_id) FROM public.ingest_keys"
MIGRATION = ROOT / "db/migrations/postgres/20261127030948_project_deletion_requests"


def prepare(db):
    GATE["BOOTSTRAP"](db)
    for suffix in (".down.sql", ".up.sql"):
        db.query(MIGRATION.with_suffix(suffix).read_text(), role="bind_migrator")
    db.query(f"""
        GRANT SELECT ON public.projects, public.memberships, public.sessions TO bind_api;
        GRANT UPDATE (role) ON public.memberships TO bind_api;
        GRANT UPDATE (last_seen_at) ON public.sessions TO bind_api;
        GRANT SELECT ON public.ingest_keys TO bind_gateway;
        INSERT INTO public.users (id) VALUES ('{OWNER}'), ('{ADMIN}'), ('{MEMBER}');
        INSERT INTO public.memberships (org_id, user_id, role)
        VALUES ('{ORG}', '{OWNER}', 'owner'), ('{ORG}', '{ADMIN}', 'admin'), ('{ORG}', '{MEMBER}', 'member');
        INSERT INTO public.ingest_keys (key_id, key_hash, project_id, key_type, slot)
        VALUES ('project1', sha256('project1'::bytea), 1, 'server', 1),
               ('project2', sha256('project2'::bytea), 2, 'server', 1);
        CREATE FUNCTION public.fail_deletion_audit() RETURNS trigger LANGUAGE plpgsql AS $$
        BEGIN
            RAISE EXCEPTION 'fixture failed before audit commit';
        END;
        $$;
        CREATE CONSTRAINT TRIGGER fail_deletion_audit AFTER INSERT ON public.audit_log
        DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION public.fail_deletion_audit();
    """)
    assert db.query(KEYS, role="bind_gateway") == "project1,project2"
    assert GATE["snapshot"](db) == (0, "exclude_records", [])
    db.query("SELECT * FROM public.deletion_requests", role="bind_gateway", error="42501")
    db.query("SELECT * FROM public.deletion_submit_project(1, NULL, NULL, NULL, NULL, NULL)",
             role="bind_worker", error="42501")


def session(db, user, *, age="0 seconds"):
    raw = secrets.token_bytes(32)
    db.query(f"""
        INSERT INTO public.sessions (token_hash, user_id, authenticated_at, created_at, last_seen_at)
        SELECT decode('{sha256(raw).hexdigest()}', 'hex'), '{user}',
               now() - interval '{age}', now() - interval '{age}', now()
    """)
    return {"cookie": "__Host-bind_session=" + raw.hex(),
            "csrf": hmac.digest(raw, b"bind:session:csrf:v1", "sha256").hex()}


def route(org=ORG, project=1):
    return f"/v1/orgs/{org}/projects/{project}/deletion-requests"


def raw_post(port, body, credentials):
    headers = {"Origin": ORIGIN, "Content-Type": "application/json",
               "Cookie": credentials["cookie"], "X-CSRF-Token": credentials["csrf"]}
    conn = HTTPConnection("127.0.0.1", port, timeout=5)
    try:
        conn.request("POST", route(), body, headers)
        response = conn.getresponse()
        return response.status, response.getheaders(), json.loads(response.read())
    finally:
        conn.close()


def verify(db, port):
    owner = session(db, OWNER)
    request = {"request_id": REQUEST}
    status(call(port, "POST", route(), request), 401, "authentication_required")
    status(call(port, "POST", route(), request, **session(db, ADMIN)), 403, "deletion_owner_required")
    status(call(port, "POST", route(), request, **session(db, MEMBER)), 403, "project_access_denied")
    status(call(port, "POST", route(), request, **session(db, OWNER, age="10 minutes")),
           403, "deletion_step_up_required")
    status(call(port, "POST", route(OTHER, 2), request, **owner), 404, "resource_not_found")
    status(call(port, "POST", route(ORG, 2), request, **owner), 404, "resource_not_found")
    status(call(port, "POST", route(), request, **owner, origin="https://other.example"), 403, "csrf_rejected")
    status(call(port, "POST", route(), request, cookie=owner["cookie"], csrf="0" * 64), 403, "csrf_rejected")
    status(call(port, "POST", route(), request, **owner, content_type="text/plain"), 403, "csrf_rejected")
    for body in ({"request_id": REQUEST, "scope": "anything"}, {"request_id": "bad"}, [],
                 {"request_id": "00000000-0000-0000-0000-000000000000"}, {"request_id": None}, {"pad": "x" * 2048}):
        status(call(port, "POST", route(), body, **owner), 400, "invalid_deletion_request")
    for body in ('{', f'{{"request_id":"{REQUEST}","request_id":"{SECOND}"}}',
                 '{"request_id":"\\u0000"}'):
        status(raw_post(port, body, owner), 400, "invalid_deletion_request")
    assert GATE["snapshot"](db) == (0, "exclude_records", [])
    assert db.query("SELECT count(*) FROM public.audit_log") == "0"
    print("Owner, step-up, browser request, scope, and closed JSON checks passed", flush=True)

    status(call(port, "POST", route(), request, **owner), 503)
    assert GATE["snapshot"](db) == (0, "exclude_records", [])
    assert db.query("SELECT count(*) FROM public.audit_log") == "0"
    assert db.query(KEYS, role="bind_gateway") == "project1,project2"
    db.query("DROP TRIGGER fail_deletion_audit ON public.audit_log")
    conflict = GATE["append"](1, 7, "record_ids", [47])
    assert db.query(GATE["scoped"](1, conflict), role="bind_worker") == "1"
    status(call(port, "POST", route(), {"request_id": "20000000-0000-0000-0000-000000000007"}, **owner),
           409, "deletion_request_conflict")

    def submit(job):
        request_id, credentials = job
        headers, receipt = status(call(port, "POST", route(), {"request_id": request_id}, **credentials,
                                       headers={"User-Agent": "project-deletion-gate"}), 202)
        cors(headers)
        return receipt

    jobs = [(key, session(db, OWNER)) for key in [REQUEST, SECOND] * 4]
    with ThreadPoolExecutor(max_workers=8) as workers:
        receipts = list(workers.map(submit, jobs))
    winner = receipts[0]["request_id"]
    assert winner in (REQUEST, SECOND)
    assert all(receipt == {"request_id": winner, "deletion_epoch": "2", "status": "accepted"}
               for receipt in receipts), receipts
    assert submit((winner, owner)) == receipts[0]
    assert GATE["snapshot"](db) == (2, "project_deleted", [])
    assert GATE["snapshot"](db, project=2) == (0, "exclude_records", [])
    assert db.query(KEYS, role="bind_gateway") == "project2"
    db.query(MIGRATION.with_suffix(".down.sql").read_text(), role="bind_migrator", error="55000")
    assert db.query(KEYS, role="bind_gateway") == "project2"
    assert db.query("SELECT deleted FROM public.loader_raw_project_states WHERE project_id = 1") == "t"
    assert db.query("""
        SELECT project_id, actor_id, target_id, host(client_address), user_agent, metadata->>'epoch'
        FROM public.audit_log WHERE action = 'deletion.request'
    """) == f"1|{OWNER}|{winner}|198.51.100.1|project-deletion-gate|2"
    status(call(port, "GET", "/v1/projects/1/dashboard", cookie=owner["cookie"]), 404, "project_not_found")
    print("A commit failure left no changes. Eight concurrent requests committed one journal and audit entry.", flush=True)
    print("The tombstone blocked dashboard reads and the gateway key refresh for only the deleted project.", flush=True)


def main():
    with TemporaryDirectory(prefix="bind-project-deletion-") as scratch:
        directory = Path(scratch)
        binary = directory / "api"
        meshc = os.environ.get("MESHC", str(ROOT / ".build/toolchain/bin/meshc"))
        subprocess.run([meshc, "build", ROOT / "services/api", "-o", binary], check=True, timeout=120)
        token = directory / "postmark_token"
        token.write_text("unused-synthetic-test-token\n")
        with GATE["POSTGRES"](directory) as db:
            prepare(db)
            env = {key: value for key, value in os.environ.items() if not key.startswith("BIND_")}
            env.update(BIND_AUTH_DATABASE_URL=db.url("bind_api", "bind_test"),
                       BIND_APP_ORIGIN=ORIGIN, BIND_AUTH_EMAIL_TEMPLATE=str(TEMPLATE),
                       BIND_AUTH_EMAIL_SENDER="no-reply@bind.example",
                       BIND_AUTH_SUPPORT_EMAIL="support@bind.example",
                       BIND_AUTH_POSTMARK_ENDPOINT="http://127.0.0.1:1/email",
                       BIND_AUTH_POSTMARK_TOKEN_FILE=str(token), BIND_AUTH_CLIENT_IP_HEADER=CLIENT_HEADER,
                       BIND_PUBLIC_DAILY_BYTE_CAP="1048576")
            port = open_port()
            with api_process(binary, env, port):
                verify(db, port)


if __name__ == "__main__":
    main()
