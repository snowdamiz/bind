#!/usr/bin/env python3
"""Compile the publish entry point and exercise it on disposable Postgres and ClickHouse.

--postgres-only checks the actual migration pairs (not the native publish gate).
"""
import argparse
from concurrent.futures import ThreadPoolExecutor
from contextlib import contextmanager
import json
import hashlib
import os
from pathlib import Path
import re
import runpy
import subprocess
import tempfile
import time

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[2]
POSTGRES = runpy.run_path(str(ROOT / "lib/registry/snapshot/tests/verify.py"))["Postgres"]
MIGRATIONS = ROOT / "db/migrations/postgres"
SOURCE = "20261126223000_registry_parser_spec_source"
PUBLICATION_TIME = "20261127065424_registry_parser_publication_time"
EVENT = "evt_Publish"
RELEASE = "9f3c2ab"
DOCKER = ("docker", "--host", "unix:///var/run/docker.sock")
CLICKHOUSE_IMAGE = "clickhouse/clickhouse-server:26.3.72.6@sha256:19e2bfe7b6509662a1e92d53d6e5bd818525dab1211cb9717f1fd822134d96b7"
HISTORICAL_DIGESTS = {
    SOURCE: (
        "51feb9f6e982d4fb5942b5822976a782f08c718a49c9472b78c73be9f26ac896",
        "8e0875d6f50a0365f79ab6f6b89e7a1dd7e9c37ae2750f6132f731da416f1757",
    ),
    PUBLICATION_TIME: (
        "7e6af8124c4b977e5e7d60bb7801650fa68ea78fddbeb48fd0fddfed59b08a5b",
        "5731dacb1136a1843d8f96ccc89767033c9f94a58c9ab132fa25c7e23ba91d11",
    ),
}


def command(*args, **kwargs):
    return subprocess.run(args, text=True, check=True, capture_output=True, timeout=120, **kwargs).stdout.strip()


@contextmanager
def clickhouse(work):
    config = work / "scope.xml"
    config.write_text("<clickhouse><custom_settings_prefixes>SQL_</custom_settings_prefixes></clickhouse>")
    config.chmod(0o644)
    container = command(
        *DOCKER, "run", "--pull=never", "--detach", "--rm", "--publish", "127.0.0.1::8123",
        "-e", "CLICKHOUSE_SKIP_USER_SETUP=1", "-v", f"{config}:/etc/clickhouse-server/config.d/scope.xml:ro",
        CLICKHOUSE_IMAGE,
    )
    try:
        def query(sql):
            return command(*DOCKER, "exec", "-i", container, "clickhouse-client", "--multiquery", input=sql)

        for _ in range(80):
            try:
                if query("SELECT 1") == "1":
                    break
            except subprocess.CalledProcessError:
                time.sleep(0.25)
        else:
            raise AssertionError("disposable ClickHouse did not start")
        version = query("SELECT version()")
        assert version == "26.3.72.6", version
        print(f"ClickHouse {version}", flush=True)
        migrations = ROOT / "db/migrations/clickhouse"
        for name in ("20261126000010_create_bind_backfill_profile.sql", "20261126000014_create_bind_backfill_role.sql"):
            query((migrations / name).read_text())
        query("""
            CREATE USER fixture_backfill IDENTIFIED WITH no_password;
            GRANT bind_backfill_role TO fixture_backfill;
            SET DEFAULT ROLE bind_backfill_role TO fixture_backfill;
        """)
        bound = command(*DOCKER, "port", container, "8123/tcp")
        assert re.fullmatch(r"127\.0\.0\.1:[0-9]+", bound), bound
        yield "http://" + bound + "/"
    finally:
        command(*DOCKER, "stop", container)


def prepare(db):
    for name, digests in HISTORICAL_DIGESTS.items():
        assert tuple(hashlib.sha256((MIGRATIONS / f"{name}.{direction}.sql").read_bytes()).hexdigest()
                     for direction in ("up", "down")) == digests

    db.query("CREATE ROLE bind_worker LOGIN NOBYPASSRLS", database="postgres")
    db.query("CREATE ROLE bind_loader LOGIN NOBYPASSRLS", database="postgres")
    db.query("CREATE DATABASE bind_test", database="postgres")
    for name in ("20261126193942_accounts", "20261126193943_projects_and_ingest",
                 "20261126193944_audit_log", "20261126204539_registry", SOURCE,
                 "20261126223857_registry_snapshot_read", PUBLICATION_TIME):
        command(*db.psql("bind_test_admin", "bind_test"), "-1", "-f", MIGRATIONS / f"{name}.up.sql")
    for name in (PUBLICATION_TIME, SOURCE):
        command(*db.psql("bind_test_admin", "bind_test"), "-1", "-f", MIGRATIONS / f"{name}.down.sql")
    for name in (SOURCE, PUBLICATION_TIME):
        command(*db.psql("bind_test_admin", "bind_test"), "-1", "-f", MIGRATIONS / f"{name}.up.sql")
    db.query(f"""
        INSERT INTO organizations (slug, name) VALUES ('one', 'One'), ('two', 'Two');
        INSERT INTO projects (org_id, slug, name)
            SELECT id, slug, name FROM organizations ORDER BY slug;
        ALTER SEQUENCE registry_templates_storage_id_seq RESTART WITH 9007199254740993;
        ALTER SEQUENCE registry_event_types_storage_id_seq RESTART WITH 9223372036854775806;
        INSERT INTO registry_event_types (project_id, id, name)
           VALUES (1, '{EVENT}', 'fixture.publish'), (2, '{EVENT}', 'fixture.publish');
        INSERT INTO registry_entities (project_id, id, name)
           VALUES (1, 'ent_User', 'user'), (1, 'ent_Account', 'account');
    """)
    print("PASS exact historical publication migration pairs, rollback and reapply", flush=True)


def encode(value):
    return json.dumps(value, ensure_ascii=False, separators=(",", ":"))


def literal(value):
    return "$fixture$" + encode(value) + "$fixture$"


def field(name, kind, source, *transforms):
    return {"id": "fld_" + name.replace("_", ""), "name": name, "type": kind, "semantic": "unknown",
            "from": source, "transforms": transforms}


def spec(template, match, fields, tests, *, version=1, source=None):
    return {"spec_version": 1, "template": template, "event": "fixture.publish", "version": version,
            "origin": "agent", "status": "active", "source": source or {"kind": "mined"},
            "match": match, "fields": fields, "tests": tests}


def storage_parser(draft, template_storage_id, event_type_storage_id, slots):
    return {"template_id": draft["template"], "event_type_id": EVENT, "parser_version": draft["version"],
            "template_storage_id": template_storage_id, "event_type_storage_id": event_type_storage_id,
            "fields": [{"field_id": entry["id"], "slot": slots[entry["id"]], "type": entry["type"],
                        "pii": entry.get("pii", "none")} for entry in draft["fields"]]}


def verify_postgres_source(db):
    """Check the production SQL under the real worker grants, not Mesh/CH execution.

    A legacy live version is seeded deliberately; the new source receipt
    writes and bundle aggregation are the statements from publish.mpl.
    """
    source = (HERE.parent / "publish.mpl").read_text()
    statements = re.findall(r'"""(.*?)"""', source, re.DOTALL)

    def statement(marker):
        matches = [sql.strip() for sql in statements if sql.strip().startswith(marker)]
        assert len(matches) == 1, marker
        return matches[0]

    authority = statement("SELECT coalesce(l.published_snapshot_version")
    authority = authority.replace("#{field_lock}", "FOR SHARE OF r").replace(
        "#{authority_lock}", "FOR UPDATE OF t FOR SHARE OF e")
    attach = statement("UPDATE public.registry_templates")
    store = statement("INSERT INTO public.registry_parser_specs")
    bundle = statement("WITH live_specs AS")
    membership = statement("INSERT INTO public.registry_live_versions")
    template = "tpl_PgSource"
    old = spec(template, {"kind": "args", "strings": ["", ""]},
               [field("wide_value", "int", {"arg": 0})],
               [{"args": [9223372036854775807], "expect": {"wide_value": "9223372036854775807"}}])
    new = {**old, "version": 2}
    raw = " " + encode(new) + "\n"
    raw_sql = "$fixture$" + raw + "$fixture$"
    db.query(f"""
        BEGIN;
        SET LOCAL bind.project_id = '1';
        INSERT INTO registry_templates (project_id, id, event_type_id, status, source, match_pattern)
        VALUES (1, '{template}', '{EVENT}', 'active', {literal(old["source"])}, {literal(old["match"])});
        INSERT INTO registry_fields (project_id, id, event_type_id, name, field_type, slot)
        VALUES (1, 'fld_widevalue', '{EVENT}', 'wide_value', 'int', 'i12');
        INSERT INTO registry_parser_specs (project_id, template_id, event_type_id, version, spec)
        VALUES (1, '{template}', '{EVENT}', 1, {literal(old)});
        WITH previous AS (
          INSERT INTO registry_project_snapshots (project_id, bundle) VALUES (1, '{{"specs":[]}}')
          RETURNING snapshot_version
        )
        INSERT INTO registry_live_versions (project_id, template_id, parser_version, published_snapshot_version)
        SELECT 1, '{template}', 1, snapshot_version FROM previous;
        COMMIT;
    """, "bind_worker")
    legacy_source = db.query("SELECT spec::text FROM registry_parser_specs WHERE version = 1")
    db.query(f"""
        BEGIN;
        SET LOCAL bind.project_id = '1';
        SELECT pg_advisory_xact_lock(4708387100000000 + 1::bigint);
        PREPARE authority(bigint,text,text,text,text,bigint) AS {authority};
        PREPARE attach(bigint,text,text,text) AS {attach};
        PREPARE store(bigint,text,text,bigint,text) AS {store};
        PREPARE bundle(bigint,text,bigint) AS {bundle};
        PREPARE membership(bigint,text,bigint,bigint) AS {membership};
        EXECUTE authority(1,'{template}','{EVENT}','fixture.publish',{raw_sql},2);
        EXECUTE attach(1,'{template}','{EVENT}','active');
        EXECUTE store(1,'{template}','{EVENT}',2,{raw_sql});
        EXECUTE bundle(1,'{template}',2);
        EXECUTE membership(1,'{template}',2,3);
        COMMIT;
        EXECUTE authority(1,'{template}','{EVENT}','fixture.publish',{raw_sql},2);
    """, "bind_worker")
    # Check exact source via equality, since psql output is stripped.
    assert db.query(f"""
        SELECT version, spec_source IS NULL, published_at IS NULL,
               coalesce(spec_source COLLATE "C" = {raw_sql}, false)
        FROM registry_parser_specs ORDER BY version
    """) == "1|t|t|f\n2|f|f|t"
    assert db.query(f"""
        BEGIN;
        SET LOCAL bind.project_id = '1';
        PREPARE authority(bigint,text,text,text,text,bigint) AS {authority};
        EXECUTE authority(1,'{template}','{EVENT}','fixture.publish',{raw_sql},2);
        COMMIT;
    """, "bind_worker") == "3"
    body = db.query("SELECT bundle::text FROM registry_project_snapshots WHERE snapshot_version = 3")
    assert json.loads(body) == {
        "specs": [legacy_source, raw],
        "storage": {"version": 1, "parsers": [
            storage_parser(draft, "9007199254740993", "9223372036854775806", {"fld_widevalue": "i12"})
            for draft in (old, new)
        ]},
    }
    db.query(f"""
        SET bind.project_id = '1';
        INSERT INTO registry_parser_specs (project_id, template_id, event_type_id, version, spec, spec_source)
        VALUES (1, '{template}', '{EVENT}', 3, {literal({**new, "version": 3})}, {raw_sql})
    """, "bind_worker", error="23514")
    assert db.query("SET bind.project_id = '2'; SELECT count(*) FROM registry_parser_specs", "bind_worker") == "0"
    print("PASS actual publication SQL, worker grants, legacy/live bundle, exact source, time and RLS", flush=True)

    rollback = spec("tpl_PgRollback", {"kind": "text", "segments": [{"lit": "fixture"}]},
                    [], [{"line": "fixture", "expect": {}}])
    db.query(f"""
        INSERT INTO registry_templates (project_id, id, source, match_pattern)
        VALUES (1, '{rollback["template"]}', {literal(rollback["source"])}, {literal(rollback["match"])});
    """)
    # Force a late database error on the membership statement after preceding
    # production statements have written an attachment, spec and snapshot.
    # This checks SQL transaction semantics, not Repo.transaction handling.
    db.query(f"""
        BEGIN;
        SET LOCAL bind.project_id = '1';
        PREPARE attach(bigint,text,text,text) AS {attach};
        PREPARE store(bigint,text,text,bigint,text) AS {store};
        PREPARE bundle(bigint,text,bigint) AS {bundle};
        PREPARE membership(bigint,text,bigint,bigint) AS {membership};
        EXECUTE attach(1,'{rollback["template"]}','{EVENT}','active');
        EXECUTE store(1,'{rollback["template"]}','{EVENT}',1,{literal(rollback)});
        EXECUTE bundle(1,'{rollback["template"]}',1);
        EXECUTE membership(1,'{rollback["template"]}',1,999999);
        COMMIT;
    """, "bind_worker", error="23503")
    assert db.query(f"""
        SELECT status, event_type_id IS NULL, (SELECT version FROM registry_snapshot_clock),
               (SELECT count(*) FROM registry_parser_specs),
               (SELECT count(*) FROM registry_live_versions),
               (SELECT count(*) FROM registry_project_snapshots),
               (SELECT count(*) FROM registry_snapshots)
        FROM registry_templates WHERE id = '{rollback["template"]}'
    """) == "dormant|t|3|2|2|2|3"
    print("PASS production write statements roll back under a late SQL membership error", flush=True)


class Fixture:
    def __init__(self, db, work, clickhouse_url):
        self.db = db
        self.work = work
        self.binary = work / "publish"
        meshc = os.getenv("MESHC_BIN", "meshc")
        subprocess.run([meshc, "build", HERE / "publish", "--output", self.binary], check=True, timeout=120)
        self.env = {**os.environ, "BIND_REGISTRY_TEST_PG": db.url("bind_worker", "bind_test"),
                    "BIND_REGISTRY_TEST_LOADER_PG": db.url("bind_loader", "bind_test"),
                    "BIND_REGISTRY_TEST_CH": clickhouse_url}

    def register(self, draft, project=1, *, slots=None, entity_ids=None):
        self.db.query(f"""
            INSERT INTO registry_templates (project_id, id, source, match_pattern)
            VALUES ({project}, '{draft['template']}', {literal(draft['source'])}, {literal(draft['match'])});
        """)
        slots = slots or {}
        entity_ids = entity_ids or {}
        for entry in draft["fields"]:
            slot = slots.get(entry["id"], "extra")
            pii = entry.get("pii", "none")
            unit = literal(entry.get("unit"))
            entity = literal(entity_ids.get(entry["id"]))
            self.db.query(f"""
                INSERT INTO registry_fields (project_id, id, event_type_id, name, field_type, slot, pii_class,
                                             semantic, unit, entity_id)
                VALUES ({project}, '{entry['id']}', '{EVENT}', '{entry['name']}', '{entry['type']}', '{slot}', '{pii}',
                        '{entry['semantic']}', {unit}::jsonb #>> '{{}}', {entity}::jsonb #>> '{{}}')
                ON CONFLICT (project_id, id) DO NOTHING;
            """)

    def state(self):
        result = self.db.query("""
            SELECT version, (SELECT count(*) FROM registry_parser_specs),
                (SELECT count(*) FROM registry_live_versions),
                (SELECT count(*) FROM registry_project_snapshots),
                (SELECT count(*) FROM registry_snapshots),
                (SELECT count(*) FROM registry_templates WHERE status <> 'dormant')
            FROM registry_snapshot_clock
        """)
        return tuple(map(int, result.split("|")))

    def stored_state(self):
        # Compare complete durable rows as well as counts: an in-place field,
        # receipt, timestamp, or template change must not hide behind them.
        tables = ("registry_event_types", "registry_entities", "registry_fields",
                  "registry_templates", "registry_parser_specs", "registry_live_versions",
                  "registry_project_snapshots", "registry_snapshots", "registry_snapshot_clock")
        return tuple(self.db.query(f"""
            SELECT coalesce(jsonb_agg(to_jsonb(r) ORDER BY to_jsonb(r)), '[]'::jsonb)::text
            FROM public.{table} AS r
        """) for table in tables)

    def run(self, draft, *, project=1, template=None, event=EVENT, release="", offline=False, raw=None):
        with tempfile.NamedTemporaryFile(mode="w", dir=self.work, encoding="utf-8") as data:
            data.write(encode(draft) if raw is None else raw)
            data.flush()
            env = self.env if not offline else {**self.env, "BIND_REGISTRY_TEST_CH": "http://127.0.0.1:1/"}
            return subprocess.run(
                [self.binary, data.name, str(project), template or draft["template"], event, release],
                env=env, text=True, capture_output=True, timeout=45 + 20 * len(draft["tests"]),
            )

    def publish(self, draft, **options):
        result = self.run(draft, **options)
        assert result.returncode == 0 and result.stdout.startswith("published "), result
        return int(result.stdout.split()[1])

    def read(self, project, pin, *, bundle_version=None):
        output = command(self.binary, "read", str(project), str(pin), env=self.env)
        version, body = output.split("\n", 1)
        assert int(version) == (pin if bundle_version is None else bundle_version), output
        return body

    def refuse(self, draft, message, **options):
        before = self.stored_state()
        result = self.run(draft, **options)
        assert result.returncode == 1 and message in result.stdout, result
        assert self.stored_state() == before, "refused publish changed durable registry rows"


def verify(fixture):
    db = fixture.db
    values = {
        "large_id": 9223372036854775807,
        "amount": 19.99,
        "signed_zero": -0.0,
        "enabled": False,
        "timestamp_ms": 1700000000789,
        "tier": "gold",
        "masked": None,
        "discarded": None,
        "absent": None,
        "user_id": "usr_fixture",
        "account_id": "acct_fixture",
        "user_number": 7,
    }
    obj = spec("tpl_Objects", {"kind": "object", "shape": ["id"]}, [
        field("large_id", "int", {"path": "id"}),
        {**field("amount", "float", {"path": "cents"}, {"op": "scale", "div": 100}), "unit": "USD"},
        field("signed_zero", "float", {"path": "zero"}),
        field("enabled", "bool", {"path": "flag"}),
        field("timestamp_ms", "timestamp", {"path": "stamp"}),
        field("tier", "enum", {"path": "priority"}, {"op": "enum_map", "map": {"raw": "gold"}}),
        field("masked", "string", {"path": "masked"}),
        field("discarded", "string", {"path": "drop_value"}, {"op": "drop"}),
        field("absent", "string", {"path": "absent"}),
        field("payload", "json", {"path": "payload"}),
        {**field("user_id", "string", {"path": "user"}), "semantic": "id.user", "entity": "user"},
        {**field("account_id", "string", {"path": "account"}), "semantic": "id.account", "entity": "account"},
        {**field("user_number", "int", {"path": "user_number"}), "semantic": "id.user", "entity": "user"},
        # Even unasserted fields participate in full SQL parity, including
        # field-level failure diagnostics.
        field("invalid_int", "int", {"path": "invalid"}),
    ], [{
        "object": {"id": values["large_id"], "cents": 1999, "zero": -0.0, "flag": False,
                   "stamp": values["timestamp_ms"], "priority": "raw", "masked": "<secret:jwt>",
                   "drop_value": "synthetic", "user": values["user_id"], "account": values["account_id"],
                   "user_number": 7, "invalid": "not-an-integer",
                   "payload": {"small": "SMALL_NUMBER", "wide": 9223372036854775809,
                                                           "items": [False, "", {"demo": 1}]}},
        "expect": {**values, "payload": {"items": [False, "", {"demo": 1.0}], "wide": 9223372036854775809,
                                         "small": "EXPECTED_NUMBER"}},
    }], source={"kind": "callsite", "repo": "github.com/fixture/example", "path": "tests/example.ts",
                "line": 7, "valid_from_commit": RELEASE})
    slots = {"fld_largeid": "i01", "fld_amount": "f01", "fld_signedzero": "f02", "fld_enabled": "b01",
             "fld_timestampms": "t01", "fld_tier": "s01", "fld_masked": "s02", "fld_discarded": "s03",
             "fld_absent": "s04", "fld_payload": "extra", "fld_userid": "actor",
             "fld_accountid": "account", "fld_usernumber": "i02", "fld_invalidint": "i03"}
    entities = {"fld_userid": "ent_User", "fld_accountid": "ent_Account", "fld_usernumber": "ent_User"}
    fixture.register(obj, slots=slots, entity_ids=entities)
    allocated_fields = db.query("""
        SELECT jsonb_agg(to_jsonb(f) ORDER BY f.id)::text FROM registry_fields f WHERE project_id = 1
    """)
    fixture.refuse(obj, "invalid registry project", project=0, release=RELEASE, offline=True)
    fixture.refuse({**obj, "origin": "user"}, "authorized publish target", release=RELEASE, offline=True)
    fixture.refuse({**obj, "status": "provisional"}, "authorized publish target", release=RELEASE, offline=True)
    fixture.refuse(obj, "authorized publish target")
    fixture.refuse(obj, "registered template", project=2, release=RELEASE, offline=True)
    fixture.refuse({**obj, "source": {**obj["source"], "path": "different.ts"}}, "registered template",
                   release=RELEASE, offline=True)
    fixture.refuse({**obj, "match": {"kind": "object", "shape": ["cents"]}}, "registered template",
                   release=RELEASE, offline=True)
    fixture.refuse({**obj, "fields": [{**obj["fields"][0], "type": "float"}]}, "registered template",
                   release=RELEASE, offline=True)
    fixture.refuse({**obj, "fields": [{**obj["fields"][1], "unit": "EUR"}]}, "registered template",
                   release=RELEASE, offline=True)
    fixture.refuse(obj, "duplicate JSON member", release=RELEASE,
                   raw=encode(obj).replace('"line":7', '"line":8,"line":7'))
    raw = encode(obj).replace('"SMALL_NUMBER"', "1.0e-400").replace('"EXPECTED_NUMBER"', "10e-401")
    fixture.refuse(obj, "ClickHouse parser test request failed", raw=raw, release=RELEASE, offline=True)
    bad_case = {**obj["tests"][0], "expect": {"large_id": 9223372036854775806}}
    # The second test alone is enough to reject a candidate.
    failing = raw[:-2] + "," + encode(bad_case) + "]}"
    fixture.refuse(obj, "parser test 2: Mesh expectation differs for large_id", raw=failing,
                   release=RELEASE, offline=True)
    fixture.refuse(obj, "Mesh expectation differs for large_id",
                   raw=raw.replace('"large_id":9223372036854775807', '"large_id":9223372036854775807.00001'),
                   release=RELEASE, offline=True)
    fixture.refuse(obj, "Mesh expectation differs for large_id",
                   raw=raw.replace('"large_id":9223372036854775807', '"large_id":"9223372036854775806"'),
                   release=RELEASE, offline=True)
    fixture.refuse(obj, "Mesh expectation differs for signed_zero",
                   raw=raw.replace('"signed_zero":-0.0', '"signed_zero":0.0'), release=RELEASE)
    fixture.refuse(obj, "Mesh expectation differs for enabled",
                   raw=raw.replace('"enabled":false', '"enabled":0'), release=RELEASE)
    fixture.refuse(obj, "Mesh expectation differs for payload",
                   raw=raw.replace("10e-401", "11e-401"), release=RELEASE)

    first = fixture.publish(obj, raw=raw, release=RELEASE)
    assert first == 2
    first_body = fixture.read(1, first)
    original_storage = storage_parser(obj, "9007199254740993", "9223372036854775806", slots)
    assert json.loads(first_body) == {"specs": [raw], "storage": {"version": 1, "parsers": [original_storage]}}
    assert db.query("""
        SELECT jsonb_agg(to_jsonb(f) ORDER BY f.id)::text FROM registry_fields f WHERE project_id = 1
    """) == allocated_fields
    published_at = db.query("SELECT published_at FROM registry_parser_specs WHERE template_id = 'tpl_Objects'")
    assert published_at
    assert fixture.publish(obj, raw=raw, release=RELEASE, offline=True) == first
    assert db.query("SELECT published_at FROM registry_parser_specs WHERE template_id = 'tpl_Objects'") == published_at
    fixture.refuse(obj, "parser version must advance", raw=" " + raw, release=RELEASE)
    source = db.query("SELECT spec_source FROM registry_parser_specs WHERE template_id = 'tpl_Objects'")
    assert source == raw
    assert fixture.state() == (2, 1, 1, 1, 2, 1)
    db.query(f"""
        BEGIN;
        SET LOCAL bind.project_id = '1';
        UPDATE registry_fields SET name = 'legacy_absent', retired_at = now() WHERE id = 'fld_absent';
        INSERT INTO registry_fields (project_id, id, event_type_id, name, field_type, slot, replaces_field_id)
        VALUES (1, 'fld_absentV2', '{EVENT}', 'absent', 'string', 's05', 'fld_absent');
        COMMIT;
    """, "bind_worker")
    replacement = {**obj, "version": 2, "source": {**obj["source"], "valid_from_commit": "f3a2c1b"}, "fields": [
        {**entry, "id": "fld_absentV2"} if entry["id"] == "fld_absent" else entry for entry in obj["fields"]
    ]}
    second = encode(replacement).replace('"SMALL_NUMBER"', "1.0e-400").replace('"EXPECTED_NUMBER"', "10e-401")
    assert fixture.publish(replacement, raw=second, release="f3a2c1b") == 3
    replacement_storage = storage_parser(replacement, "9007199254740993", "9223372036854775806",
                                         {**slots, "fld_absentV2": "s05"})
    assert json.loads(fixture.read(1, 3)) == {
        "specs": [raw, second], "storage": {"version": 1, "parsers": [original_storage, replacement_storage]}
    }
    assert db.query("""
        SELECT id, slot, field_type, entity_id FROM registry_fields
        WHERE project_id = 1 AND entity_id IS NOT NULL ORDER BY id
    """) == "fld_accountid|account|string|ent_Account\nfld_userid|actor|string|ent_User\nfld_usernumber|i02|int|ent_User"
    assert fixture.publish(obj, raw=raw, release=RELEASE) == first
    db.query("SET bind.project_id = '1'; UPDATE registry_fields SET pii_class = 'email' WHERE id = 'fld_absent'",
             "bind_worker")
    assert fixture.publish(obj, raw=raw, release=RELEASE, offline=True) == first
    assert fixture.read(1, first) == first_body
    fixture.refuse(obj, "registered template", raw=raw, event="evt_Unrelated", release=RELEASE, offline=True)
    fixture.refuse(obj, "registered template", raw=" " + raw, release=RELEASE, offline=True)
    fixture.refuse({**obj, "version": 3}, "registered template",
                   raw=raw.replace('"version":1,', '"version":3,', 1), release=RELEASE, offline=True)
    print("PASS exact live receipt survives PII reclassification and current authority still gates new drafts", flush=True)
    print("PASS typed parity, exact source replay, prior release retry, reserved roles, and failing second test", flush=True)

    args = spec("tpl_Arguments", {"kind": "args", "strings": ["", " count ", ""]}, [
        field("snippet", "string", {"arg": 0}),
        field("arg_count", "int", {"arg": 1}),
        field("synthetic_hash", "string", {"arg": 0}, {"op": "hash", "kind": "user"}),
    ], [{"args": ["é \\ ' ; --", -9223372036854775808],
          "expect": {"snippet": "é \\ ' ; --", "arg_count": -9223372036854775808,
                     "synthetic_hash": "<user:3ac6bc46a6f145a6>"}},
         {"args": ["é \\ ' ; --", 9223372036854775807],
          "expect": {"snippet": "é \\ ' ; --", "arg_count": "9223372036854775807",
                     "synthetic_hash": "<user:3ac6bc46a6f145a6>"}}])
    fixture.register(args)
    invalid_args = {**args, "tests": [args["tests"][0], {**args["tests"][1],
        "expect": {"arg_count": "09223372036854775807"}}]}
    fixture.refuse(invalid_args, "parser test 2: Mesh expectation differs for arg_count", offline=True)

    json_text = spec("tpl_JsonText", {"kind": "text", "segments": [
        {"lit": "payload "}, {"hole": "data", "class": "json"},
    ]}, [field("data_json", "json", {"hole": "data"})],
        [{"line": 'payload {"n":9223372036854775809}', "expect": {"data_json": {"n": 9223372036854775809}}}])
    fixture.register(json_text)
    fixture.refuse({**json_text, "tests": []}, "needs at least one test", offline=True)
    fixture.refuse({**json_text, "fields": [{**json_text["fields"][0],
        "transforms": [{"op": "lower", "extra": "ignored"}]}]}, "unknown parser spec property", offline=True)
    fixture.refuse({**json_text, "tests": [{"line": "payload {broken", "expect": {}}]},
                   "Mesh did not match", offline=True)
    fixture.publish(json_text, offline=True)

    json_message = spec("tpl_JsonMessage", {"kind": "object", "shape": ["msg"],
        "message": {"path": "msg", "segments": [{"hole": "data", "class": "json"}]}},
        [field("message_json", "json", {"hole": "data"})],
        [{"object": {"msg": "[{}]"}, "expect": {"message_json": [{}]}}])
    fixture.register(json_message)

    # Separate transactions for separate templates must produce a complete later bundle.
    with ThreadPoolExecutor(max_workers=2) as workers:
        argument_result = workers.submit(fixture.publish, args)
        message_result = workers.submit(fixture.publish, json_message, offline=True)
        assert {argument_result.result(), message_result.result()} == {5, 6}
    latest_body = fixture.read(1, 6)
    latest = json.loads(latest_body)
    assert latest["specs"] == [encode(args), encode(json_message), encode(json_text), raw, second]
    latest_parsers = latest["storage"]["parsers"]
    assert [(entry["template_id"], entry["parser_version"]) for entry in latest_parsers] == [
        (doc["template"], doc["version"]) for doc in map(json.loads, latest["specs"])
    ]
    original_storage["fields"] = [
        {**entry, "pii": "email"} if entry["field_id"] == "fld_absent" else entry
        for entry in original_storage["fields"]
    ]
    assert latest_parsers[-2:] == [original_storage, replacement_storage]
    assert fixture.read(1, first) == first_body
    print("PASS args, explicit text and object-message JSON-hole refusal, and concurrent snapshots", flush=True)
    print("PASS exact per-version slot metadata, retired field PII, and immutable prior pin through bind_loader", flush=True)

    div = spec("tpl_Divergence", {"kind": "text", "segments": [{"hole": "number", "class": "float"}]}, [
        field("decimal_text", "string", {"hole": "number"},
              {"op": "cast", "to": "float"}, {"op": "cast", "to": "string"}),
    ], [{"line": "2", "expect": {"decimal_text": "2"}},
         {"line": "1e21", "expect": {"decimal_text": "1e+21"}}])
    fixture.register(div)
    fixture.refuse(div, "parser test 2: ClickHouse typed value differs for decimal_text")
    print("PASS actual Mesh/ClickHouse disagreement on the second test refuses publication", flush=True)

    failing_template = spec("tpl_LateError", {"kind": "text", "segments": [{"lit": "fixture"}]}, [],
                            [{"line": "fixture", "expect": {}}])
    fixture.register(failing_template)
    db.query("""
        CREATE FUNCTION fixture_reject_live() RETURNS trigger LANGUAGE plpgsql AS $$
        BEGIN
          RETURN NULL;
        END;
        $$;
        CREATE TRIGGER fixture_reject_live BEFORE INSERT ON registry_live_versions
            FOR EACH ROW WHEN (NEW.template_id = 'tpl_LateError') EXECUTE FUNCTION fixture_reject_live();
    """)
    fixture.refuse(failing_template, "registry did not insert live membership")
    assert fixture.state() == (6, 5, 5, 5, 6, 4)
    assert fixture.read(1, 6) == latest_body
    assert fixture.read(1, first) == first_body
    print("PASS a late registry write error rolls back template, spec, membership, and snapshot clock", flush=True)

    foreign = spec("tpl_Objects", obj["match"], [obj["fields"][0]],
                   [{"object": {"id": 7}, "expect": {"large_id": 7}}])
    foreign_slots = {"fld_largeid": "i12"}
    fixture.register(foreign, project=2, slots=foreign_slots)
    legacy = {**foreign, "version": 2}
    db.query(f"""
        BEGIN;
        SET LOCAL bind.project_id = '2';
        UPDATE registry_templates SET event_type_id = '{EVENT}', status = 'active' WHERE id = 'tpl_Objects';
        INSERT INTO registry_parser_specs (project_id, template_id, event_type_id, version, spec, spec_source)
        VALUES (2, 'tpl_Objects', '{EVENT}', 1, {literal(foreign)}, {literal(foreign)}),
               (2, 'tpl_Objects', '{EVENT}', 2, {literal(legacy)}, NULL);
        WITH snapshot AS (
          INSERT INTO registry_project_snapshots (project_id, bundle)
          SELECT 2, jsonb_build_object('specs', jsonb_agg(coalesce(spec_source, spec::text) ORDER BY version))
          FROM registry_parser_specs WHERE project_id = 2
          RETURNING snapshot_version
        )
        INSERT INTO registry_live_versions (project_id, template_id, parser_version, published_snapshot_version)
        SELECT p.project_id, p.template_id, p.version, s.snapshot_version
        FROM registry_parser_specs AS p CROSS JOIN snapshot AS s WHERE p.project_id = 2;
        COMMIT;
    """, "bind_worker")
    legacy_body = fixture.read(2, 7)
    legacy_source = db.query("SELECT spec::text FROM registry_parser_specs WHERE project_id = 2 AND version = 2")
    assert json.loads(legacy_body) == {"specs": [encode(foreign), legacy_source]}
    assert db.query("SELECT count(*) FROM registry_parser_specs WHERE project_id = 2 AND published_at IS NULL") == "2"
    assert fixture.publish(foreign, project=2, offline=True) == 7

    foreign_next = {**foreign, "version": 3, "fields": [], "tests": [{"object": {"id": 8}, "expect": {}}]}
    assert fixture.publish(foreign_next, project=2) == 8
    assert json.loads(fixture.read(2, 8)) == {
        "specs": [encode(foreign), legacy_source, encode(foreign_next)],
        "storage": {"version": 1, "parsers": [
            storage_parser(draft, "9007199254740999", "9223372036854775807", foreign_slots)
            for draft in (foreign, legacy, foreign_next)
        ]},
    }
    assert fixture.read(2, 7) == legacy_body
    assert fixture.read(1, 8, bundle_version=6) == latest_body
    print("PASS same text IDs across projects, legacy source fallback, and original replay receipt", flush=True)

    db.query("SET bind.project_id = '1'; DELETE FROM registry_live_versions "
             "WHERE template_id = 'tpl_Objects' AND parser_version = 1", "bind_worker")
    fixture.refuse(obj, "registered template", raw=raw, release=RELEASE, offline=True)
    db.query("""
        DROP TRIGGER fixture_reject_live ON registry_live_versions;
        INSERT INTO registry_event_types (project_id, id, name, storage_id) OVERRIDING SYSTEM VALUE
        VALUES (1, 'evt_Unrelated', 'fixture.unrelated', 29);
        UPDATE registry_fields SET event_type_id = 'evt_Unrelated' WHERE project_id = 1 AND id = 'fld_largeid';
    """)
    fixture.refuse(failing_template, "registry snapshot is missing storage metadata for a live parser field")
    assert fixture.read(1, 8, bundle_version=6) == latest_body
    assert fixture.read(1, first) == first_body
    print("PASS a missing event-scoped field rolls back publication despite identical field IDs elsewhere", flush=True)
    db.query("SET bind.project_id = '2'; DELETE FROM registry_live_versions "
             "WHERE template_id = 'tpl_Objects' AND parser_version = 1", "bind_worker")
    fixture.refuse(foreign, "parser version is no longer live", project=2)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--postgres-only", action="store_true",
                        help="check migrations and SQL source; does not qualify Mesh/ClickHouse gate")
    parser.add_argument("--allow-local-run", action="store_true",
                        help="explicitly authorize disposable loopback Docker qualification")
    options = parser.parse_args()
    if not options.postgres_only and not options.allow_local_run:
        parser.error("native disposable integration requires --allow-local-run")
    with tempfile.TemporaryDirectory(prefix="bind-publish-") as directory:
        work = Path(directory)
        work.chmod(0o755)
        with POSTGRES(work) as db:
            print(db.run("postgres", "--version").strip(), flush=True)
            prepare(db)
            if options.postgres_only:
                verify_postgres_source(db)
            else:
                with clickhouse(work) as endpoint:
                    verify(Fixture(db, work, endpoint))
