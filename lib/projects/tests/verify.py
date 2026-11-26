#!/usr/bin/env python3
"""Exercise the Mesh project routes against a disposable PostgreSQL database."""

from concurrent.futures import ThreadPoolExecutor
from hashlib import sha256
from hmac import digest
from http.client import HTTPConnection
import json
import os
from pathlib import Path
import re
import socket
import subprocess
import tempfile
import time

TESTS = Path(__file__).resolve().parent
MIGRATIONS = TESTS.parents[2] / "db/migrations/postgres"
DISCOVERY = "20261126201947_membership_discovery"
ORIGIN = "https://app.bind.test"
OWNER = "10000000-0000-0000-0000-000000000001"
OUTSIDER = "10000000-0000-0000-0000-000000000002"
MEMBER = "10000000-0000-0000-0000-000000000003"
ADMIN = "10000000-0000-0000-0000-000000000004"
FOREIGN_ORG = "20000000-0000-0000-0000-000000000001"
TOKENS = [bytes([index]) * 32 for index in range(1, 6)]


def available_port():
    with socket.socket() as listener:
        listener.bind(("127.0.0.1", 0))
        return listener.getsockname()[1]


def check_discovery(sql):
    sql("""
        BEGIN;
        SET LOCAL ROLE bind_api;
        DO $$
        BEGIN
            IF EXISTS (SELECT FROM public.memberships) THEN
                RAISE EXCEPTION 'membership visible with missing scope';
            END IF;
        END $$;
        ROLLBACK;
    """)
    sql(f"""
        BEGIN;
        SET LOCAL ROLE bind_api;
        SET LOCAL bind.user_id = '{OUTSIDER}';
        DO $$
        BEGIN
            IF (SELECT count(*) FROM public.memberships) <> 1
                OR EXISTS (SELECT FROM public.memberships WHERE user_id <> '{OUTSIDER}') THEN
                RAISE EXCEPTION 'membership discovery escaped the session user';
            END IF;
            UPDATE public.memberships SET role = 'viewer';
            IF FOUND THEN RAISE EXCEPTION 'discovery allowed membership updates'; END IF;
            DELETE FROM public.memberships;
            IF FOUND THEN RAISE EXCEPTION 'discovery allowed membership deletes'; END IF;
            BEGIN
                INSERT INTO public.memberships(org_id, user_id, role)
                VALUES ('{FOREIGN_ORG}', '{OWNER}', 'owner');
                RAISE EXCEPTION 'discovery allowed membership inserts';
            EXCEPTION WHEN insufficient_privilege THEN
                NULL;
            END;
        END $$;
        ROLLBACK;
    """)
    print("PASS: discovery is own-user SELECT only and denies unscoped access")


def check_secret(body, kind):
    assert set(body) == {"id", "key"}
    prefix = "bsk" if kind == "server" else "bpk"
    assert re.fullmatch(rf"{prefix}_[0-9A-Za-z]{{8}}_[0-9A-Za-z]{{43}}", body["key"])
    assert body["id"] == body["key"].split("_")[1]
    alphabet = "0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz"
    number = 0
    for char in body["key"].split("_")[2]:
        number = number * 62 + alphabet.index(char)
    assert number < 2**256


def exercise(sql, psql, port):
    def request(method, path, status, *, token=TOKENS[0], body=None, headers=None, code=None):
        supplied = {"User-Agent": "bind-projects-fixture"}
        if token is not None:
            supplied["Cookie"] = "__Host-bind_session=" + token.hex()
            supplied["X-CSRF-Token"] = digest(token, b"bind:session:csrf:v1", "sha256").hex()
        if method != "GET":
            supplied |= {"Origin": ORIGIN, "Content-Type": "application/json"}
            body = json.dumps(body if body is not None else {})
        supplied.update(headers or {})
        connection = HTTPConnection("127.0.0.1", port, timeout=10)
        try:
            connection.request(method, path, body=body, headers=supplied)
            response = connection.getresponse()
            raw = response.read()
            data = json.loads(raw) if raw else None
            accepted = status if isinstance(status, tuple) else (status,)
            assert response.status in accepted, (method, path, response.status, accepted)
            if path != "/v1/session":
                assert response.getheader("Cache-Control") == "no-store"
            if code:
                assert set(data["error"]) == {"code", "message", "fix"}
                assert data["error"]["code"] == code, data
            return (response.status, data) if isinstance(status, tuple) else data
        finally:
            connection.close()

    session = request("GET", "/v1/session", 200)
    assert session == {
        "user": {"id": OWNER, "name": None, "email": "fixture@example.test"},
        "orgs": [],
        "csrf_token": digest(TOKENS[0], b"bind:session:csrf:v1", "sha256").hex(),
    }
    onboarding = {
        "org": {"slug": "acme", "name": 'Acme "Widget" Co.'},
        "project": {"slug": "api", "name": "Acme API"},
        "env": "prod",
        "service": "ios",
    }
    route = "/v1/onboarding"
    request("POST", route, 401, token=None, body=onboarding)
    request("POST", route, 401, token=bytes(32), body=onboarding)
    request("POST", route, 403, body=onboarding, headers={"X-CSRF-Token": "wrong"})
    request("POST", route, 403, body=onboarding, headers={"Origin": "https://untrusted.test"})
    request("POST", route, 403, body=onboarding, headers={"Content-Type": "text/plain"})
    request("POST", route, 400, body={**onboarding, "org": {"slug": "account", "name": "Reserved"}})

    request("POST", route, 503, body=onboarding, headers={"User-Agent": "fail-audit"})
    assert sql("SELECT count(*) FROM public.organizations WHERE slug = 'acme'") == "0"
    assert sql("SELECT count(*) FROM public.projects") == "0"
    assert sql("SELECT count(*) FROM public.environments") == "0"
    assert sql("SELECT count(*) FROM public.ingest_keys") == "0"
    assert sql("SELECT count(*) FROM public.audit_log") == "0"

    onboarded = request("POST", route, 201, body=onboarding)
    org, project = onboarded["org"], onboarded["project"]
    assert org == {"id": org["id"], **onboarding["org"]}
    assert project == {"id": project["id"], **onboarding["project"]}
    assert isinstance(org["id"], str) and isinstance(project["id"], str)
    org_id, project_id = org["id"], project["id"]
    assert onboarded["env"] == "prod"
    keys = onboarded["keys"]
    for kind, key in keys.items():
        check_secret(key, kind)
    assert set(keys) == {"server", "public"}
    assert sql(f"""
        SELECT string_agg(action, ',' ORDER BY action) FROM public.audit_log
        WHERE org_id = '{org_id}' AND actor_type = 'user' AND actor_id = '{OWNER}'
            AND client_address = '198.51.100.9' AND user_agent = 'bind-projects-fixture'
    """) == "environment.create,ingest_key.issue,ingest_key.issue,organization.create,project.create"
    for kind, key in keys.items():
        expected = sha256(key["key"].encode()).hexdigest()
        assert sql(f"SELECT encode(key_hash, 'hex') FROM public.ingest_keys WHERE key_id = '{key['id']}'") == expected
    assert sql("SELECT env || '/' || service || '/' || daily_byte_cap FROM public.ingest_keys WHERE key_type = 'public'") == "prod/ios/1048576"
    request("POST", route, 409, body=onboarding, code="slug_taken")
    request("POST", route, 409, token=TOKENS[1], body=onboarding, code="slug_taken")
    assert sql("SELECT count(*) FROM public.audit_log") == "5"
    print("PASS: atomic onboarding, CSRF/session gates, pinned key encoding, hash storage, and replay")

    projects = f"/v1/orgs/{org_id}/projects"
    target = f"{projects}/{project_id}"
    envs = f"{target}/environments"
    key_path = f"{target}/ingest-keys"
    sql(f"""
        INSERT INTO public.memberships(org_id, user_id, role)
        VALUES ('{org_id}', '{MEMBER}', 'member'), ('{org_id}', '{ADMIN}', 'admin');
        UPDATE public.projects SET access = 'restricted' WHERE id = {project_id};
    """)
    member = request("GET", "/v1/session", 200, token=TOKENS[2])
    assert member["orgs"] == [{**org, "role": "member", "projects": []}]
    owner = request("GET", "/v1/session", 200)
    assert owner["orgs"] == [{**org, "role": "owner", "projects": [project]}]
    outsider = request("GET", "/v1/session", 200, token=TOKENS[1])
    assert [tenant["id"] for tenant in outsider["orgs"]] == [FOREIGN_ORG]
    assert outsider["orgs"][0]["projects"] == []

    request("GET", envs, 403, token=TOKENS[2], code="project_access_denied")
    request("POST", projects, 403, token=TOKENS[2], body=onboarding["project"])
    request("GET", key_path, 404, token=TOKENS[1], code="resource_not_found")
    request("GET", f"/v1/orgs/{FOREIGN_ORG}/projects/{project_id}/ingest-keys", 404, token=TOKENS[1])
    request("GET", f"{projects}/4294967296/ingest-keys", 400, code="invalid_project_id")
    request("GET", f"{projects}/0/environments", 400, code="invalid_project_id")
    request("POST", projects, 400, body={"slug": "settings", "name": "Reserved"})
    spare_org = request("POST", "/v1/orgs", 201, body={"slug": "spare", "name": "Spare"})
    request("POST", "/v1/orgs", 409, body={"slug": "spare", "name": "Spare"})
    sql("ALTER TABLE public.projects ALTER COLUMN id RESTART WITH 4294967295")
    max_project = request("POST", projects, 201, token=TOKENS[3], body={"slug": "max", "name": "Last available"})
    assert max_project["id"] == "4294967295"
    member = request("GET", "/v1/session", 200, token=TOKENS[2])
    assert member["orgs"][0]["projects"] == [max_project]
    assert {item["id"] for item in request("GET", "/v1/session", 200)["orgs"]} == {org_id, spare_org["id"]}
    assert request("GET", f"{projects}/4294967295/environments", 200) == {"environments": []}
    assert sql(f"SELECT count(*) FROM public.audit_log WHERE org_id = '{spare_org['id']}' AND action = 'organization.create'") == "1"
    assert sql(f"SELECT count(*) FROM public.audit_log WHERE project_id = 4294967295 AND action = 'project.create' AND actor_id = '{ADMIN}'") == "1"
    print("PASS: session DTO, restricted projects, cross-tenant access, scoped admin role, and UInt32 IDs")

    assert request("GET", envs, 200) == {"environments": [{"name": "prod"}]}
    assert request("POST", envs, 201, body={"name": "staging"}) == {"name": "staging"}
    request("POST", envs, 409, body={"name": "staging"}, code="environment_exists")
    request("DELETE", envs + "/prod", 409, code="environment_has_keys")
    request("DELETE", envs + "/staging", 204)
    request("DELETE", envs + "/staging", 404)
    request("POST", key_path, 409, body={"kind": "server", "request_id": "normal-issue"}, code="key_already_active")

    max_keys = f"{projects}/4294967295/ingest-keys"
    request("POST", max_keys, 400, body={
        "kind": "public", "request_id": "unknown-env", "env": "prod", "service": "ios"
    }, code="environment_unknown")
    issue = {"kind": "server", "request_id": "first-issue"}
    issued = request("POST", max_keys, 201, body=issue)
    check_secret(issued, "server")
    request("DELETE", f"{max_keys}/{issued['id']}", 204)
    request("POST", max_keys, 409, body=issue, code="key_request_already_applied")
    assert sql("SELECT count(*) FROM public.audit_log WHERE project_id = 4294967295 AND action = 'ingest_key.issue'") == "1"

    prior = keys["public"]["id"]
    rotate = f"{key_path}/{prior}/rotate"
    sql(f"UPDATE public.sessions SET authenticated_at = now() - interval '10 minutes' WHERE token_hash = decode('{sha256(TOKENS[0]).hexdigest()}', 'hex')")
    request("POST", rotate, 403, body={"request_id": "stale"}, code="step_up_required")

    def rotate_once(index, token):
        nonce = f"rotate-{index}"
        status, payload = request("POST", rotate, (201, 409), token=token, body={"request_id": nonce})
        if status == 409:
            assert payload["error"]["code"] == "key_request_already_applied"
            return None
        return nonce, payload

    # Hold the same lock as the service until PostgreSQL sees both requests queued.
    with ThreadPoolExecutor(max_workers=2) as clients, subprocess.Popen(
        [*psql, "-qAt"], stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True,
    ) as lock:
        lock.stdin.write(f"SELECT pg_advisory_lock(4708386200000000 + {project_id}); SELECT 'locked';\n")
        lock.stdin.flush()
        assert lock.stdout.readline().strip() == ""
        assert lock.stdout.readline().strip() == "locked"
        try:
            attempts = [
                clients.submit(rotate_once, index, token)
                for index, token in enumerate((TOKENS[3], TOKENS[4]))
            ]
            deadline = time.monotonic() + 5
            while time.monotonic() < deadline:
                if sql("SELECT count(*) FROM pg_stat_activity WHERE usename = 'bind_api' AND wait_event = 'advisory'") == "2":
                    break
                time.sleep(0.05)
            else:
                raise AssertionError("both rotation transactions must overlap at the project lock")
        finally:
            lock.stdin.close()
            lock.wait(timeout=3)
        successors = [key for attempt in attempts if (key := attempt.result()) is not None]
    assert len(successors) == 1
    nonce, replacement = successors[0]
    request("POST", rotate, 409, token=TOKENS[4], body={"request_id": nonce},
            code="key_request_already_applied")
    check_secret(replacement, "public")
    assert sql(f"""
        SELECT string_agg(slot::text || ':' || env || '/' || service || '/' || daily_byte_cap, ',' ORDER BY slot)
        FROM public.ingest_keys WHERE project_id = {project_id} AND key_type = 'public' AND revoked_at IS NULL
    """) == "1:prod/ios/1048576,2:prod/ios/1048576"
    request("POST", f"{key_path}/{replacement['id']}/rotate", 409, token=TOKENS[4],
            body={"request_id": "try-third"}, code="key_slots_full")
    request("DELETE", f"{key_path}/{replacement['id']}", 204)
    request("POST", rotate, 409, token=TOKENS[4], body={"request_id": "after-revoking-successor"},
            code="key_request_already_applied")
    request("DELETE", f"{key_path}/{prior}", 204)
    request("DELETE", f"{key_path}/{prior}", 204)
    request("DELETE", envs + "/prod", 409, code="environment_has_keys")
    request("DELETE", f"{key_path}/{issued['id']}", 404)
    listing = request("GET", key_path, 200)["keys"]
    assert len(listing) == 3 and sum(key["revoked_at"] is None for key in listing) == 1
    audit = sql(f"SELECT jsonb_agg(to_jsonb(a)) FROM public.audit_log a WHERE project_id = {project_id}")
    actions = [event["action"] for event in json.loads(audit)]
    assert sorted(actions) == sorted([
        "project.create", "environment.create", "environment.create", "environment.delete",
        "ingest_key.issue", "ingest_key.issue", "ingest_key.rotate", "ingest_key.revoke", "ingest_key.revoke",
    ])
    for secret in [*keys.values(), replacement, issued]:
        assert secret["key"] not in audit and secret["key"] not in json.dumps(listing)
    assert sql("""
        SELECT count(*) FROM public.audit_log a WHERE a.previous_hash IS NOT NULL
          AND NOT EXISTS (SELECT 1 FROM public.audit_log b WHERE a.scope_id = b.scope_id AND a.previous_hash = b.hash)
    """) == "0"
    assert sql("SELECT count(*) FROM public.audit_log WHERE previous_hash IS NULL") == "2"
    print("PASS: environment and key routes, per-route audit, role and step-up, concurrent overlap, durable replay, idempotent revoke")


def run(binary, pg, directory):
    data = directory / "postgres"
    db_port = available_port()
    url = f"postgresql://fixture_owner@127.0.0.1:{db_port}/postgres?sslmode=disable"
    psql = [pg / "psql", "-X", "-w", "-v", "ON_ERROR_STOP=1", url]

    def sql(query):
        return subprocess.check_output([*psql, "-qAt", "-c", query], text=True).strip()

    subprocess.run([pg / "initdb", "-D", data, "-U", "fixture_owner", "-A", "trust",
                    "--no-locale", "--encoding=UTF8"], check=True, stdout=subprocess.DEVNULL)
    logfile = directory / "postgres.log"
    try:
        subprocess.run([pg / "pg_ctl", "-D", data, "-l", logfile, "-w", "-t", "15",
                        "-o", f"-h 127.0.0.1 -p {db_port} -c unix_socket_directories='' -c statement_timeout=12000",
                        "start"], check=True, stdout=subprocess.DEVNULL)
        print(f"Testing PostgreSQL {sql('SHOW server_version')}", flush=True)
        for migration in [
            "20261126193942_accounts", "20261126193943_projects_and_ingest",
            "20261126193944_audit_log", DISCOVERY,
        ]:
            subprocess.run([*psql, "-q", "-1", "-f", MIGRATIONS / f"{migration}.up.sql"], check=True)
        sql(f"""
            CREATE ROLE bind_api LOGIN NOSUPERUSER NOBYPASSRLS;
            GRANT SELECT, UPDATE ON public.sessions TO bind_api;
            GRANT SELECT, INSERT ON public.organizations, public.projects TO bind_api;
            GRANT SELECT, INSERT, UPDATE, DELETE ON public.memberships TO bind_api;
            GRANT SELECT, INSERT, DELETE ON public.environments TO bind_api;
            GRANT SELECT, INSERT, UPDATE(revoked_at) ON public.ingest_keys TO bind_api;
            GRANT SELECT, INSERT ON public.audit_log TO bind_api;
            INSERT INTO public.users(id) VALUES ('{OWNER}'), ('{OUTSIDER}'), ('{MEMBER}'), ('{ADMIN}');
            INSERT INTO public.organizations(id, slug, name) VALUES ('{FOREIGN_ORG}', 'foreign-org', 'Foreign Org');
            INSERT INTO public.memberships(org_id, user_id, role) VALUES ('{FOREIGN_ORG}', '{OUTSIDER}', 'owner');
            CREATE FUNCTION public.fail_audit_fixture() RETURNS trigger LANGUAGE plpgsql AS $$
            BEGIN
                IF NEW.user_agent = 'fail-audit' AND NEW.action = 'ingest_key.issue'
                    AND NEW.metadata->>'key_type' = 'public' THEN
                    RAISE EXCEPTION 'fixture rejected the final audit append';
                END IF;
                RETURN NEW;
            END $$;
            CREATE TRIGGER fail_audit_fixture BEFORE INSERT ON public.audit_log
              FOR EACH ROW EXECUTE FUNCTION public.fail_audit_fixture();
        """)
        for token, user in zip(TOKENS, [OWNER, OUTSIDER, MEMBER, ADMIN, OWNER], strict=True):
            sql(f"INSERT INTO public.sessions(token_hash, user_id) VALUES (decode('{sha256(token).hexdigest()}', 'hex'), '{user}')")
        check_discovery(sql)
        port = available_port()
        env = {
            **os.environ,
            "BIND_PROJECTS_TEST_DATABASE_URL": url.replace("fixture_owner", "bind_api"),
            "BIND_PROJECTS_TEST_HTTP_PORT": str(port),
        }
        with subprocess.Popen([binary], env=env) as process:
            try:
                for _ in range(200):
                    if process.poll() is not None:
                        raise RuntimeError("Mesh fixture exited before verification")
                    try:
                        probe = HTTPConnection("127.0.0.1", port, timeout=0.2)
                        try:
                            probe.request("GET", "/ready")
                            assert probe.getresponse().status == 404
                            break
                        finally:
                            probe.close()
                    except OSError:
                        time.sleep(0.05)
                else:
                    raise RuntimeError("Mesh fixture did not listen")
                exercise(sql, psql, port)
            finally:
                process.terminate()
                try:
                    process.wait(timeout=10)
                except subprocess.TimeoutExpired:
                    process.kill()
                    process.wait()
        down = MIGRATIONS / f"{DISCOVERY}.down.sql"
        subprocess.run([*psql, "-q", "-1", "-f", down], check=True)
        assert sql(f"SET ROLE bind_api; SET bind.user_id = '{OUTSIDER}'; SELECT count(*) FROM public.memberships") == "0"
        assert sql(f"SET ROLE bind_api; SET bind.org_id = '{FOREIGN_ORG}'; SELECT count(*) FROM public.memberships") == "1"
        print("PASS: discovery down migration retained original tenant policy")
    finally:
        if (data / "postmaster.pid").exists():
            subprocess.run([pg / "pg_ctl", "-D", data, "-m", "immediate", "-w", "-t", "10",
                            "stop"], check=True, stdout=subprocess.DEVNULL)


if __name__ == "__main__":
    pg = Path(os.environ.get("PG_BINDIR") or subprocess.check_output(
        ["pg_config", "--bindir"], text=True
    ).strip())
    meshc = os.environ.get("MESHC", "meshc")
    with tempfile.TemporaryDirectory(prefix="bind-projects-") as workspace:
        directory = Path(workspace)
        binary = directory / "fixture"
        subprocess.run([meshc, "build", TESTS / "http", "-o", binary], check=True)
        run(binary, pg, directory)
