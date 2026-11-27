#!/usr/bin/env python3
"""Verify the assembled historical logs route against disposable PostgreSQL and ClickHouse."""

from contextlib import contextmanager, nullcontext
from datetime import datetime, timezone
import json
import os
from pathlib import Path
import secrets
import subprocess
import sys
from tempfile import TemporaryDirectory

from verify_auth import (
    CLIENT_HEADER, CONFIRM, EMAIL, EMAIL_ROUTE, ORIGIN, ROOT, SESSION, TEMPLATE,
    USER_ID, VISIBLE_ORG, api_process, call, cors, database, mail_token, mock_email,
    open_port, provision, status,
)

STORAGE = ROOT / "evals/storage"
sys.path.insert(0, str(STORAGE))
from ch_http import CHClient  # noqa: E402

PROJECT = "4294967290"
RESTRICTED = "4294967291"
FOREIGN = "4294967292"
EMPTY = "4294967293"
U64_MAX = "18446744073709551615"
U64_BEFORE_MAX = "18446744073709551614"
LITERAL = "' OR 1=1 -- \\N\t\n&SQL_bind_project=4294967292# café\x00"


def provision_logs_authority(sql):
    sql("-c", "CREATE ROLE bind_worker LOGIN NOBYPASSRLS; CREATE ROLE bind_loader LOGIN NOBYPASSRLS")
    for name in ("loader_metadata", "load_plan", "load_write_authority", "load_finish", "install_progress",
                 "load_policy", "load_install_sample", "registry", "registry_parser_spec_source",
                 "event_visibility", "deletion_journal"):
        migration, = (ROOT / "db/migrations/postgres").glob(f"*_{name}.up.sql")
        sql("-1", "-f", migration)


def append_deletion(sql, request, kind, records=(), *, project=PROJECT, **selector):
    payload = json.dumps(dict(kind=kind, **selector))
    identities = ",".join(map(str, records))
    return sql("-c", f"""
      BEGIN;
      SET LOCAL ROLE bind_worker;
      SET LOCAL bind.org_id = '{VISIBLE_ORG}';
      SET LOCAL bind.project_id = '{project}';
      SELECT public.deletion_append_request({project}, '00000000-0000-0000-0000-{request:012d}',
        $selector${payload}$selector$, ARRAY[{identities}]::public.event_rec_seq[]);
      COMMIT;
    """)


@contextmanager
def clickhouse():
    env = {**os.environ, "COMPOSE_PROJECT": f"bind-logs-{secrets.token_hex(5)}",
           "COMPOSE_FILE": str(STORAGE / "docker-compose.yml"),
           "MIGRATIONS_DIR": str(ROOT / "db/migrations/clickhouse"),
           "CLICKHOUSE_DATABASE": "bind", "CLICKHOUSE_USER": "default", "CLICKHOUSE_PASSWORD": ""}
    compose = ["docker", "compose", "-p", env["COMPOSE_PROJECT"], "-f", env["COMPOSE_FILE"]]
    try:
        subprocess.run([*compose, "up", "--detach", "--wait", "--wait-timeout", "70"], check=True)
        subprocess.run(["bash", STORAGE / "apply_migrations.sh"], env=env, check=True)
        address = subprocess.check_output([*compose, "port", "clickhouse", "8123"], text=True).strip()
        yield CHClient(f"http://{address}", user="default", password="")
    finally:
        subprocess.run([*compose, "down", "--volumes"], check=True)


def seed(ch, password):
    ch.execute(f"CREATE USER bind_dash IDENTIFIED WITH sha256_password BY '{password}' "
               "DEFAULT ROLE bind_dash_role SETTINGS log_query_settings = 1")
    ch.execute("CREATE USER logs_seed IDENTIFIED WITH no_password DEFAULT ROLE bind_admin_role")
    second = int(ch.execute("SELECT toUnixTimestamp(now()) - 60"))
    timestamp = datetime.fromtimestamp(second, timezone.utc).strftime("%Y-%m-%d %H:%M:%S")

    def row(project, offset, seq, body, **fields):
        return dict(project_id=int(project), ts=f"{timestamp}.{offset:09}",
                    rec_seq=str(seq), event_id=U64_BEFORE_MAX, body=body, retention_days=30,
                    **({"env": "prod", "service": "api", "release": "v1",
                        "severity": 17, "template_id": U64_MAX} | fields))

    rows = [
        row(PROJECT, 0, 1, "before"),
        row(PROJECT, 1, 2, "first", template_id="0", severity=9),
        row(PROJECT, 2, U64_BEFORE_MAX, "worker restart, TIMEOUT", service="worker"),
        row(PROJECT, 2, U64_MAX, LITERAL + " restart timeout", env=LITERAL),
        row(PROJECT, 3, 3, "excluded upper bound"),
        row(RESTRICTED, 2, 4, "restricted canary"),
        row(FOREIGN, 2, 5, "foreign canary"),
    ] + [row(PROJECT, 4, seq, "page cap") for seq in range(1000, 1201)]
    ch.execute("INSERT INTO bind.logs FORMAT JSONEachRow\n" +
               "\n".join(json.dumps(value, ensure_ascii=False) for value in rows), user="logs_seed")
    return second * 1_000_000_000


def login(port, mail):
    headers, _ = status(call(port, "POST", EMAIL_ROUTE, {"email": EMAIL}), 202)
    nonce = headers["set-cookie"].split(";", 1)[0]
    headers, _ = status(call(port, "POST", CONFIRM, {"token": mail_token(mail)}, cookie=nonce), 200)
    cookie = headers["set-cookie"].split(";", 1)[0]
    assert "Secure; HttpOnly; SameSite=Lax" in headers["set-cookie"]
    headers, session = status(call(port, "GET", SESSION, cookie=cookie), 200)
    cors(headers)
    return cookie, session["csrf_token"]


def verify(port, mail, sql, ch, base):
    def route(project=PROJECT):
        return f"/v1/projects/{project}/logs/query"

    query = {"kind": "logs", "from_ns": str(base + 1), "until_ns": str(base + 3)}
    status(call(port, "GET", "/healthz"), 200)
    headers, _ = status(call(port, "OPTIONS", route(), headers={
        "Access-Control-Request-Method": "POST", "Access-Control-Request-Headers": "Content-Type, X-CSRF-Token",
    }), 204)
    cors(headers)
    assert "POST" in headers["access-control-allow-methods"]
    status(call(port, "POST", route(), query, headers={"Authorization": "Bearer fixture"}), 401, "unauthenticated")
    cookie, csrf = login(port, mail)

    def post(body=query, path=None, **options):
        return call(port, "POST", path or route(), body, **({"cookie": cookie, "csrf": csrf} | options))

    headers, _ = status(post(origin="https://evil.example"), 403, "origin_mismatch")
    assert "access-control-allow-origin" not in headers
    status(post(content_type="text/plain"), 415, "json_required")
    for value in (None, "0" * 64):
        status(post(csrf=value), 403, "csrf_mismatch")
    status(post(cookie=cookie + "; " + cookie), 401, "unauthenticated")
    for project in (RESTRICTED, FOREIGN, "4294967294"):
        status(post(path=route(project)), 404, "project_not_found")
    status(post(path=route("4294967296")), 400, "invalid_logs_query")
    status(call(port, "GET", route(), cookie=cookie), 404, "not_found")
    status(post("not an object"), 400, "invalid_logs_query")
    for bad in (
        {"kind": "rows"}, {"from_ns": base + 1}, {"from_ns": str(base + 3)},
        {"source": {"scope": "project"}, "time": {"range": "1h"}},
        {"from_ns": "-9223372036854775808", "until_ns": "9223372036854775807"},
        {"until_ns": str(base + 2 + 30 * 86_400 * 10**9)}, {"limit": 201}, {"limit": 0}, {"limit": 1.5},
        {"page_after": {"ts_ns": str(base + 3), "rec_seq": U64_MAX}},
        {"page_after": {"ts_ns": str(base + 2), "rec_seq": str(2**64)}},
        {"page_after": {"ts_ns": str(base + 2), "rec_seq": 1}},
        {"text": "é" * 129}, {"filters": [{"field": "env", "op": "in", "value": []}]},
        {"filters": [{"field": "env", "op": "eq", "value": "a" * 256}] * 16},
        {"filters": [{"field": "service", "op": "in", "value": ["api"] * 17}]},
        {"filters": [{"field": "project_id", "op": "eq", "value": FOREIGN}]},
        {"filters": [{"field": "severity", "op": "eq", "value": 256}]},
        {"filters": [{"field": "template_id", "op": "eq", "value": 1}]},
    ):
        status(post(query | bad), 400, "invalid_logs_query")
    status(post(query | {"text": "a" * 65536}), 413, "logs_query_too_large")
    ch.execute("SYSTEM FLUSH LOGS")
    query_log = "FROM system.query_log WHERE initial_user = 'bind_dash' AND query_kind = 'Select'"
    assert ch.execute("SELECT count() " + query_log) == "0"
    print("PASS browser boundary and rejected requests issue zero ClickHouse SELECTs")

    headers, first = status(post(query | {"limit": 1, "project_id": FOREIGN},
                                path=route() + f"?SQL_bind_project={FOREIGN}&readonly=0"), 200)
    cors(headers)
    assert first == {"rows": [{
        "ts_ns": str(base + 2), "rec_seq": U64_MAX, "env": LITERAL, "service": "api", "release": "v1",
        "severity": 17, "template_id": U64_MAX, "event_id": U64_BEFORE_MAX, "body": LITERAL + " restart timeout",
    }], "next_cursor": {"ts_ns": str(base + 2), "rec_seq": U64_MAX}}, first
    _, second = status(post(query | {"page_after": first["next_cursor"]}), 200)
    assert [row["rec_seq"] for row in second["rows"]] == [U64_BEFORE_MAX, "2"], second
    assert second["rows"][-1]["ts_ns"] == query["from_ns"] and second["next_cursor"] is None
    assert status(post(path=route(EMPTY)), 200)[1] == {"rows": [], "next_cursor": None}

    iso_second = datetime.fromtimestamp(base // 10**9, timezone.utc).strftime("%Y-%m-%dT%H:%M:%S")
    ir = {"kind": "logs", "source": {"scope": "project"},
          "time": {"from": iso_second + ".000000001Z", "until": iso_second + ".000000003Z"}}
    assert status(post(ir | {"limit": 1}), 200)[1] == first
    assert status(post(ir | {"time": {"from_ns": query["from_ns"], "until_ns": query["until_ns"]},
                            "limit": 1}), 200)[1] == first
    relative = ir | {"time": {"range": "1h"}, "filters": [{"field": "severity", "op": "eq", "value": 9}]}
    assert [row["body"] for row in status(post(relative), 200)[1]["rows"]] == ["first"]
    status(post(ir | {"source": {"event": "evt_not_a_log_scope"}}), 400, "invalid_logs_query")
    status(post(ir | {"time": {"range": "31d"}}), 400, "invalid_logs_query")
    status(post(ir | {"page_after": first["next_cursor"]}), 400, "invalid_logs_query")
    status(post(ir | {"time": {"range": "1h", "interval": "auto"}}), 400, "invalid_logs_query")
    print("PASS persisted logs query IR uses the same authorized, exact half-open time bounds")

    filters = [{"field": "env", "op": "eq", "value": LITERAL},
               {"field": "service", "op": "contains", "value": "pi"},
               {"field": "release", "op": "ne", "value": "v2"},
               {"field": "severity", "op": "in", "value": [17, 18]},
               {"field": "template_id", "op": "in", "value": [U64_MAX]},
               {"field": "template_id", "op": "exists"}]
    _, filtered = status(post(query | {"filters": filters, "text": "TIMEOUT restart", "page_after": None}), 200)
    assert filtered == {"rows": first["rows"], "next_cursor": None}, filtered
    for filter_, sequences in (
        ({"field": "template_id", "op": "exists"}, [U64_MAX, U64_BEFORE_MAX]),
        ({"field": "template_id", "op": "eq", "value": "0"}, ["2"]),
    ):
        _, filtered = status(post(query | {"filters": [filter_]}), 200)
        assert [row["rec_seq"] for row in filtered["rows"]] == sequences, filtered
    large = query | {"from_ns": str(base + 4), "until_ns": str(base + 5)}
    assert len(status(post(large), 200)[1]["rows"]) == 100
    _, capped = status(post(large | {"limit": 200}), 200)
    assert len(capped["rows"]) == 200 and capped["next_cursor"]["rec_seq"] == "1001"
    _, tail = status(post(large | {"limit": 200, "page_after": capped["next_cursor"]}), 200)
    assert [r["rec_seq"] for r in tail["rows"]] == ["1000"] and tail["next_cursor"] is None
    print("PASS exact row DTO, tenant isolation, typed filters, half-open bounds and tied UInt64 cursors")

    membership = f"WHERE org_id = '{VISIBLE_ORG}' AND user_id = '{USER_ID}'"
    sql("-c", "UPDATE memberships SET role = 'viewer' " + membership)
    status(post(), 200)
    status(post(path=route(RESTRICTED)), 404, "project_not_found")
    sql("-c", "UPDATE memberships SET role = 'admin' " + membership)
    assert [r["body"] for r in status(post(path=route(RESTRICTED)), 200)[1]["rows"]] == ["restricted canary"]
    sql("-c", "DELETE FROM memberships " + membership)
    status(post(), 404, "project_not_found")
    sql("-c", "DELETE FROM sessions")
    status(post(), 401, "unauthenticated")
    ch.execute("SYSTEM FLUSH LOGS")
    assert ch.execute("SELECT DISTINCT Settings['readonly'] " + query_log + " AND type = 'QueryFinish'") == "1"
    quota_keys = ch.execute("SELECT DISTINCT quota_key FROM system.quotas_usage "
                            "WHERE quota_name = 'bind_project_quota' AND queries > 0")
    assert set(quota_keys.splitlines()) == {PROJECT, RESTRICTED, EMPTY}, quota_keys
    print("PASS current role and revoked membership/session, ClickHouse readonly=1 and only authorized quota keys")


@contextmanager
def logs_api(*, live=False, reader_proxy=None, seed_clickhouse=seed):
    with TemporaryDirectory(prefix="bind-logs-api-") as tmp:
        directory = Path(tmp)
        binary = directory / "api"
        subprocess.run([os.environ.get("MESHC", "meshc"), "build", ROOT / "services/api",
                        "--output", binary], cwd=ROOT, check=True)
        if os.environ.get("CLICKHOUSE_BIN"):
            from native_clickhouse import native_clickhouse
            engine = native_clickhouse(directory)
        else:
            engine = clickhouse()
        with database(directory) as (url, sql), mock_email() as mail, engine as ch:
            print(f"PostgreSQL {sql('-c', 'SHOW server_version')} / ClickHouse {ch.execute('SELECT version()')}")
            provision(sql)
            sql("-c", f"INSERT INTO projects (org_id, slug, name) VALUES ('{VISIBLE_ORG}', 'empty', 'Empty')")
            provision_logs_authority(sql)
            auth_url = directory / "auth-database-url"
            auth_url.write_text(url.replace("//postgres@", "//bind_api@") + "\n")
            (directory / "email_api_key").write_text("fixture-server-token\n")
            password = secrets.token_hex(24)
            (directory / "clickhouse_password").write_text(password + "\n")
            base = seed_clickhouse(ch, password)
            mail.release.set()
            env = {key: value for key, value in os.environ.items() if not key.startswith("BIND_")}
            env.update({
                "CREDENTIALS_DIRECTORY": str(directory),
                "BIND_AUTH_DATABASE_URL_FILE": str(auth_url),
                "BIND_AUTH_EMAIL_TEMPLATE": str(TEMPLATE),
                "BIND_AUTH_EMAIL_SENDER": "login@bind.example",
                "BIND_AUTH_SUPPORT_EMAIL": "support@bind.example",
                "BIND_AUTH_POSTMARK_ENDPOINT": f"http://127.0.0.1:{mail.server_port}/email",
                "BIND_AUTH_CLIENT_IP_HEADER": CLIENT_HEADER,
                "BIND_APP_ORIGIN": ORIGIN,
                "BIND_PUBLIC_DAILY_BYTE_CAP": "1048576",
                "BIND_CLICKHOUSE_URL": ch.url,
            })
            port = open_port()
            ws_port = None
            if live:
                ws_port = open_port()
                while ws_port == port:
                    ws_port = open_port()
                env["BIND_LOGS_WS_PORT"] = str(ws_port)
                stock = directory / "stock-api"
                stock_env = {key: value for key, value in os.environ.items() if key != "MESH_RT_LIB_PATH"}
                if stock_archive := os.environ.get("MESH_STOCK_RT_LIB_PATH"):
                    stock_env["MESH_RT_LIB_PATH"] = stock_archive
                subprocess.run([os.environ.get("MESHC", "meshc"), "build", ROOT / "services/api",
                                "--output", stock], cwd=ROOT, env=stock_env, check=True)
                result = subprocess.run([stock], env={**env, "HTTP_PORT": str(port)}, timeout=8,
                                        capture_output=True, text=True)
                assert result.returncode == 1 and "requires the strict Mesh WebSocket runtime" in result.stderr, result
                print("PASS stock runtime fails closed with the live listener enabled")
            endpoint = reader_proxy(ch) if reader_proxy else nullcontext(ch.url)
            with endpoint as url:
                env["BIND_CLICKHOUSE_URL"] = url
                with api_process(binary, env, port):
                    yield port, ws_port, mail, sql, ch, base


def main():
    with logs_api() as (port, _, mail, sql, ch, base):
        verify(port, mail, sql, ch, base)


if __name__ == "__main__":
    main()
