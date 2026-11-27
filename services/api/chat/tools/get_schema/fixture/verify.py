#!/usr/bin/env python3
"""Run the Mesh schema tool as bind_api against a disposable PostgreSQL database."""

from contextlib import contextmanager
import json
import os
from pathlib import Path
import secrets
import shutil
import subprocess
from tempfile import TemporaryDirectory
import time


HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[5]
MIGRATIONS = ROOT / "db/migrations/postgres"
PG_IMAGE = "postgres@sha256:64c8b0d31e4ab6ea665e8426ea406a94bf52de3c05b3a4a8bf713704eefa9328"
STATS_MIGRATION = "20261127090600_chat_schema_stats"
TENANT_A = dict(FIXTURE_PROJECT="1", FIXTURE_ORG="10000000-0000-4000-8000-000000000001",
                FIXTURE_USER="20000000-0000-4000-8000-000000000001",
                FIXTURE_THREAD="30000000-0000-4000-8000-000000000001")
TENANT_B = dict(FIXTURE_PROJECT="2", FIXTURE_ORG="10000000-0000-4000-8000-000000000002",
                FIXTURE_USER="20000000-0000-4000-8000-000000000002",
                FIXTURE_THREAD="30000000-0000-4000-8000-000000000002")
EMPTY_THREAD = "30000000-0000-4000-8000-000000000003"
CUTOFF = "1700000000000000000"
STATS_CUTOFF = "1699999999999999999"
DENIED = {"error": "chat_scope_denied"}
ARGS = {"event_id": "evt_OrderPaid"}


@contextmanager
def database():
    name = "bind-get-schema-" + secrets.token_hex(5)
    psql = Path(os.environ["PG_BINDIR"]) / "psql" if "PG_BINDIR" in os.environ else "psql"
    try:
        subprocess.run(["docker", "run", "--pull=never", "--rm", "-d", "--name", name,
                        "--tmpfs", "/var/lib/postgresql:rw,size=128m", "-p", "127.0.0.1::5432",
                        "-e", "POSTGRES_HOST_AUTH_METHOD=trust", PG_IMAGE],
                       stdout=subprocess.DEVNULL, check=True, timeout=30)
        address = subprocess.check_output(["docker", "port", name, "5432/tcp"], text=True, timeout=5).strip()
        url = f"postgresql://postgres@{address}/postgres?sslmode=disable"
        for _ in range(60):
            ready = subprocess.run([psql, "-XqAtw", url, "-c", "SELECT 1"],
                                   stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=3)
            if ready.returncode == 0:
                break
            time.sleep(0.25)
        else:
            raise RuntimeError("fixture PostgreSQL did not start")

        def sql(*args, dsn=url):
            return subprocess.check_output([psql, "-XqAtw", "-v", "ON_ERROR_STOP=1", dsn, *args],
                                           text=True, timeout=10).strip()

        yield url, sql
    finally:
        subprocess.run(["docker", "rm", "-f", "-v", name], stdout=subprocess.DEVNULL,
                       stderr=subprocess.DEVNULL, timeout=20)


def provision(url, sql):
    sql("-c", """
        CREATE ROLE bind_migrator LOGIN NOSUPERUSER NOBYPASSRLS;
        CREATE ROLE bind_api LOGIN NOSUPERUSER NOBYPASSRLS;
        CREATE ROLE bind_worker LOGIN NOSUPERUSER NOBYPASSRLS;
        CREATE ROLE bind_loader LOGIN NOSUPERUSER NOBYPASSRLS;
    """)
    sql("-c", "CREATE DATABASE bind_test OWNER bind_migrator")
    database_url = url.replace("/postgres?", "/bind_test?")
    migrator_url = database_url.replace("//postgres@", "//bind_migrator@")
    api_url = database_url.replace("//postgres@", "//bind_api@")
    for name in ("accounts", "projects_and_ingest", "loader_metadata", "load_plan", "load_write_authority",
                 "load_finish", "install_progress", "load_policy", "load_install_sample", "registry",
                 "registry_parser_spec_source", "event_visibility", "deletion_journal", "field_stats", "chat_threads"):
        migration, = MIGRATIONS.glob(f"*_{name}.up.sql")
        sql("-1", "-f", migration, dsn=migrator_url)
    sql("-1", "-f", MIGRATIONS / (STATS_MIGRATION + ".up.sql"), dsn=migrator_url)
    sql("-c", "GRANT SELECT ON memberships, projects TO bind_api", dsn=migrator_url)

    org_a, org_b = TENANT_A["FIXTURE_ORG"], TENANT_B["FIXTURE_ORG"]
    user_a, user_b = TENANT_A["FIXTURE_USER"], TENANT_B["FIXTURE_USER"]
    thread_a, thread_b = TENANT_A["FIXTURE_THREAD"], TENANT_B["FIXTURE_THREAD"]
    sql("-c", f"""
        INSERT INTO users (id) VALUES ('{user_a}'), ('{user_b}');
        INSERT INTO organizations (id, slug, name) VALUES ('{org_a}', 'tenant-a', 'Tenant A'), ('{org_b}', 'tenant-b', 'Tenant B');
        INSERT INTO memberships (org_id, user_id, role) VALUES ('{org_a}', '{user_a}', 'member'), ('{org_b}', '{user_b}', 'member');
        INSERT INTO projects (org_id, slug, name, access) VALUES
            ('{org_a}', 'catalog', 'Catalog A', 'org'), ('{org_b}', 'catalog', 'Catalog B', 'org'),
            ('{org_a}', 'empty', 'Empty', 'org');
        INSERT INTO chat_threads (project_id, user_id, id, first_request_id) VALUES
            (1, '{user_a}', '{thread_a}', gen_random_uuid()), (2, '{user_b}', '{thread_b}', gen_random_uuid()),
            (3, '{user_a}', '{EMPTY_THREAD}', gen_random_uuid());
        INSERT INTO registry_event_types (project_id, id, name, description) VALUES
            (1, 'evt_OrderPaid', 'Order Paid', 'Payment accepted'), (1, 'evt_OrderRetry', 'Order-Paid', NULL),
            (1, 'evt_Logs', 'Logs', NULL), (1, 'evt_NoStats', 'No stats', NULL),
            (1, 'evt_Fields', 'Many fields', NULL), (1, 'evt_Bulky', 'Kİ' || repeat('界', 110), repeat('🌍', 180)),
            (1, 'evt_Zero', 'No events counted', NULL), (2, 'evt_OrderPaid', 'Foreign Event', 'foreign-canary'),
            (2, 'evt_ForeignOnly', 'Foreign Only', NULL);
        INSERT INTO registry_event_types (project_id, id, name)
            SELECT 1, 'evt_Xx' || to_char(i, 'FM00'), 'X' || to_char(i, 'FM00') FROM generate_series(1, 25) AS i;
        INSERT INTO registry_entities (project_id, id, name) VALUES
            (1, 'ent_customer', 'Customer'), (2, 'ent_customer', 'Foreign Customer');
        INSERT INTO registry_fields (project_id, id, event_type_id, name, field_type, slot, retired_at) VALUES
            (1, 'fld_retired', 'evt_OrderPaid', 'amount', 'int', 'i01', now()),
            (1, 'fld_retiredCanary', 'evt_OrderPaid', 'retired-canary', 'string', 's01', now());
        INSERT INTO registry_fields (project_id, id, event_type_id, name, field_type, semantic, unit, slot, replaces_field_id) VALUES
            (1, 'fld_amount', 'evt_OrderPaid', 'amount', 'int', 'money', 'cents', 'i02', 'fld_retired'),
            (1, 'fld_status', 'evt_OrderPaid', 'status', 'bool', 'flag', NULL, 'b01', NULL);
        INSERT INTO registry_fields (project_id, id, event_type_id, name, field_type, semantic, pii_class, slot, entity_id) VALUES
            (1, 'fld_customer', 'evt_OrderPaid', 'customer', 'string', 'id.customer', 'pseudonymous_id', 'actor', 'ent_customer'),
            (2, 'fld_customer', 'evt_OrderPaid', 'foreign-customer', 'string', 'id.customer', 'pseudonymous_id', 'actor', 'ent_customer');
        INSERT INTO registry_fields (project_id, id, event_type_id, name, field_type, semantic, slot)
            SELECT 1, 'fld_f' || to_char(i, 'FM00'), 'evt_Fields', 'f' || to_char(i, 'FM00'), 'bool', 'flag', 'extra'
            FROM generate_series(1, 42) AS i;
        INSERT INTO registry_fields (project_id, id, event_type_id, name, field_type, unit, slot)
            SELECT 1, 'fld_big' || i, 'evt_Bulky', repeat('🙃', 94) || i, 'float', repeat('界', 95), 'extra'
            FROM generate_series(1, 20) AS i;
        INSERT INTO field_stats_heads (project_id, event_type_id, cutoff_ns, source_revision, deletion_epoch, event_count, last_seen_ms)
            SELECT project_id, id, {STATS_CUTOFF}, source.revision, 0,
                CASE WHEN id = 'evt_OrderPaid' THEN 10000 + project_id WHEN id = 'evt_Zero' THEN 0
                     ELSE substr(id, 7)::bigint END,
                CASE WHEN id <> 'evt_Zero' THEN 1699999999000 END
            FROM registry_event_types JOIN field_stats_sources AS source USING (project_id)
            WHERE id IN ('evt_OrderPaid', 'evt_Zero') OR id LIKE 'evt_X%';
        INSERT INTO field_stats (project_id, event_type_id, field_id, null_rate, distinct_count, top_values) VALUES
            (1, 'evt_OrderPaid', 'fld_amount', 0.125, 1, '["cached-value-canary"]'),
            (1, 'evt_OrderPaid', 'fld_customer', 0.50, 1, '["private-value-canary@example.org"]'),
            (1, 'evt_OrderPaid', 'fld_retired', 0.90, 1, NULL),
            (2, 'evt_OrderPaid', 'fld_customer', 0.75, 1, NULL);
    """, dsn=database_url)
    return database_url, migrator_url, api_url


def verify(binary, url, sql):
    database_url, migrator_url, api_url = provision(url, sql)
    env = os.environ | dict(FIXTURE_DATABASE_URL=api_url, FIXTURE_CUTOFF=CUTOFF)

    def lookup(arguments, tenant=TENANT_A, **overrides):
        data = subprocess.check_output([binary], env=env | tenant | overrides | {"FIXTURE_ARGUMENTS": json.dumps(arguments)},
                                       text=True, timeout=8).rstrip("\n")
        assert len(data.encode("utf-8")) <= 2500, data
        for leak in ('"storage_id"', '"slot"', '"s01"', '"i02"', '"actor"', '"top_values"', 'value-canary', 'retired-canary'):
            assert leak not in data, (leak, data)
        return json.loads(data)

    def event(arguments, **overrides):
        result = lookup(arguments, **overrides)
        value, = result["events"]
        return value

    exact = lookup(ARGS)
    assert exact["match"] == "event_id" and not exact["truncated"], exact
    local, = exact["events"]
    assert local == dict(id="evt_OrderPaid", name="Order Paid", description="Payment accepted", view_name="order_paid_Paid",
                        volume_7d=10001, fields=[
                            ["fld_amount", "amount", "int", "money", "cents", 0.125, None],
                            ["fld_customer", "customer", "string", "id.customer", None, 0.5,
                             {"id": "ent_customer", "name": "Customer"}],
                            ["fld_status", "status", "bool", "flag", None, None, None],
                        ]), exact
    foreign = event(ARGS, tenant=TENANT_B)
    assert (foreign["name"], foreign["view_name"], foreign["volume_7d"]) == ("Foreign Event", "foreign_event", 10002), foreign
    assert foreign["fields"] == [["fld_customer", "foreign-customer", "string", "id.customer", None, 0.75,
                                  {"id": "ent_customer", "name": "Foreign Customer"}]], foreign
    assert lookup(ARGS, tenant=TENANT_B, FIXTURE_THREAD=TENANT_A["FIXTURE_THREAD"]) == DENIED
    assert lookup(ARGS, tenant=TENANT_B, FIXTURE_USER=TENANT_A["FIXTURE_USER"]) == DENIED
    assert lookup(ARGS, FIXTURE_ORG=TENANT_B["FIXTURE_ORG"]) == DENIED
    assert lookup({}, FIXTURE_TOOL="get_dashboard") == {"error": "invalid_schema_call"}
    injected_scope = lookup({"event_id": "evt_OrderPaid", "project_id": 2})
    assert injected_scope == {"error": "invalid_arguments"}, injected_scope
    assert event({"query": "CUSTOMER"}) == local
    assert event({"query": "order_paid_paid"}) == local
    assert event({"event_id": "evt_Logs"})["view_name"] == "logs_Logs"
    for miss in ("evt_OrderPai", "evt_OrderPaxd", "evt_OrderPaidd", "evt_OrderPiad"):
        nearest = lookup({"event_id": miss})
        assert nearest["match"] == "nearest" and nearest["events"] == [local], nearest

    for argument in ({"query": "' OR true --"}, {"query": "retired-canary"}, {"event_id": "evt_ForeignOnly"}):
        fallback = lookup(argument)
        assert fallback["match"] == "top_volume" and fallback["truncated"], fallback
        assert [row["id"] for row in fallback["events"]] == ["evt_OrderPaid", *[f"evt_Xx{i:02}" for i in range(25, 16, -1)]], fallback
    assert event({"event_id": "evt_NoStats"})["volume_7d"] is None
    assert event({"event_id": "evt_Zero"})["volume_7d"] == 0
    future = event(ARGS, FIXTURE_CUTOFF=str(int(STATS_CUTOFF) - 1))
    assert future["volume_7d"] is None and all(field[5] is None for field in future["fields"]), future

    many_events = lookup({"query": "x"})
    assert many_events["match"] == "query" and len(many_events["events"]) == 20 and many_events["truncated"], many_events
    many_fields = lookup({"event_id": "evt_Fields"})
    assert many_fields["truncated"] and [row[0] for row in many_fields["events"][0]["fields"]] == [f"fld_f{i:02}" for i in range(1, 41)], many_fields
    bulky = lookup({"event_id": "evt_Bulky"})
    assert bulky["match"] == "event_id", bulky
    big, = bulky["events"]
    assert bulky["truncated"] and big["name"].startswith("Kİ") and 0 < len(big["fields"]) < 20, bulky
    assert big["view_name"] == "ki" + "_" * 111, big
    empty = lookup({"query": "any"}, FIXTURE_PROJECT="3", FIXTURE_THREAD=EMPTY_THREAD)
    assert empty["match"] == "empty" and empty["events"] == [] and not empty["truncated"], empty

    assert sql("-c", "SELECT has_table_privilege('bind_api', 'field_stats', 'SELECT') "
               "OR has_function_privilege('bind_api', 'read_field_stats(bigint,text,bigint)', 'EXECUTE')", dsn=database_url) == "f"
    assert sql("-c", f"SELECT count(*) FROM read_chat_schema_stats(1, '{TENANT_A['FIXTURE_THREAD']}', 0, {CUTOFF})",
               dsn=api_url) == "0"
    sql("-c", "UPDATE registry_fields SET semantic = 'count' WHERE project_id = 1 AND id = 'fld_status'", dsn=database_url)
    stale = event(ARGS)
    assert stale["volume_7d"] is None and all(field[5] is None for field in stale["fields"]), stale
    sql("-c", f"""
        UPDATE field_stats_heads AS head SET source_revision = source.revision
        FROM field_stats_sources AS source WHERE head.project_id = source.project_id AND head.project_id = 1;
        BEGIN;
        SET LOCAL ROLE bind_worker;
        SET LOCAL bind.org_id = '{TENANT_A['FIXTURE_ORG']}';
        SET LOCAL bind.project_id = '1';
        SELECT deletion_append_request(1, gen_random_uuid(), '{{"kind":"record_ids"}}', ARRAY[100]::event_rec_seq[]);
        COMMIT;
    """, dsn=database_url)
    deleted = event(ARGS)
    assert deleted["volume_7d"] is None and all(field[5] is None for field in deleted["fields"]), deleted
    sql("-1", "-f", MIGRATIONS / (STATS_MIGRATION + ".down.sql"), dsn=migrator_url)
    assert lookup(ARGS) == {"error": "schema_unavailable"}
    sql("-1", "-f", MIGRATIONS / (STATS_MIGRATION + ".up.sql"), dsn=migrator_url)
    assert event(ARGS) == deleted
    print("PASS scoped schema, retired fields, safe stats, matching and limits on PostgreSQL "
          + sql("-c", "SHOW server_version"))


def main():
    with TemporaryDirectory(prefix="bind-get-schema-") as tmp:
        package = Path(tmp)
        shutil.copyfile(HERE / "main.mpl.fixture", package / "main.mpl")
        manifest = (HERE / "mesh.toml").read_text()
        manifest = manifest.replace('".."', json.dumps(str(HERE.parent)))
        manifest = manifest.replace('"../.."', json.dumps(str(HERE.parents[1])))
        (package / "mesh.toml").write_text(manifest)
        binary = package / "get-schema-fixture"
        subprocess.run([os.environ.get("MESHC", "meshc"), "build", package, "-o", binary], check=True, timeout=120)
        with database() as (url, sql):
            verify(binary, url, sql)


if __name__ == "__main__":
    main()
