#!/usr/bin/env python3
"""Compile the publish entry point and exercise it on disposable Postgres and ClickHouse."""
from concurrent.futures import ThreadPoolExecutor
from contextlib import contextmanager
import json
import os
from pathlib import Path
import runpy
import subprocess
import tempfile
import time

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[2]
POSTGRES = runpy.run_path(str(ROOT / "db/tests/migrations/loader_metadata/verify.py"))["Postgres"]
MIGRATIONS = ROOT / "db/migrations/postgres"
SOURCE = "20261126223000_registry_parser_spec_source"
EVENT = "evt_Publish"
RELEASE = "9f3c2ab"


def command(*args, **kwargs):
    return subprocess.run(args, text=True, check=True, capture_output=True, timeout=120, **kwargs).stdout.strip()


@contextmanager
def clickhouse(work):
    config = work / "scope.xml"
    config.write_text("<clickhouse><custom_settings_prefixes>SQL_</custom_settings_prefixes></clickhouse>")
    config.chmod(0o644)
    container = command(
        "docker", "run", "--detach", "--rm", "--publish", "127.0.0.1::8123",
        "-e", "CLICKHOUSE_SKIP_USER_SETUP=1", "-v", f"{config}:/etc/clickhouse-server/config.d/scope.xml:ro",
        "clickhouse/clickhouse-server:26.3.72.6",
    )
    try:
        def query(sql):
            return command("docker", "exec", "-i", container, "clickhouse-client", "--multiquery", input=sql)

        for _ in range(80):
            try:
                if query("SELECT 1") == "1":
                    break
            except subprocess.CalledProcessError:
                time.sleep(0.25)
        else:
            raise AssertionError("disposable ClickHouse did not start")
        migrations = ROOT / "db/migrations/clickhouse"
        for name in ("20261126000010_create_bind_backfill_profile.sql", "20261126000014_create_bind_backfill_role.sql"):
            query((migrations / name).read_text())
        query("""
            CREATE USER fixture_backfill IDENTIFIED WITH no_password;
            GRANT bind_backfill_role TO fixture_backfill;
            SET DEFAULT ROLE bind_backfill_role TO fixture_backfill;
        """)
        yield "http://" + command("docker", "port", container, "8123/tcp") + "/"
    finally:
        command("docker", "stop", container)


def prepare(db):
    db.query("CREATE ROLE bind_worker LOGIN NOBYPASSRLS", database="postgres")
    db.query("CREATE DATABASE bind_test", database="postgres")
    for name in ("20261126193942_accounts", "20261126193943_projects_and_ingest",
                 "20261126204539_registry", SOURCE):
        command(*db.psql("bind_test_admin", "bind_test"), "-1", "-f", MIGRATIONS / f"{name}.up.sql")
    command(*db.psql("bind_test_admin", "bind_test"), "-1", "-f", MIGRATIONS / f"{SOURCE}.down.sql")
    command(*db.psql("bind_test_admin", "bind_test"), "-1", "-f", MIGRATIONS / f"{SOURCE}.up.sql")
    db.query(f"""
        INSERT INTO organizations (slug, name) VALUES ('one', 'One'), ('two', 'Two');
        INSERT INTO projects (org_id, slug, name)
            SELECT id, slug, name FROM organizations ORDER BY slug;
        INSERT INTO registry_event_types (project_id, id, name)
           VALUES (1, '{EVENT}', 'fixture.publish'), (2, '{EVENT}', 'fixture.publish');
    """)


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


class Fixture:
    def __init__(self, db, work, clickhouse_url):
        self.db = db
        self.work = work
        self.binary = work / "publish"
        meshc = os.getenv("MESHC_BIN", "meshc")
        subprocess.run([meshc, "build", HERE / "publish", "--output", self.binary], check=True, timeout=120)
        self.env = {**os.environ, "BIND_REGISTRY_TEST_PG": db.url("bind_worker", "bind_test"),
                    "BIND_REGISTRY_TEST_CH": clickhouse_url}

    def register(self, draft, project=1):
        self.db.query(f"""
            INSERT INTO registry_templates (project_id, id, source, match_pattern)
            VALUES ({project}, '{draft['template']}', {literal(draft['source'])}, {literal(draft['match'])});
        """)
        for entry in draft["fields"]:
            self.db.query(f"""
                INSERT INTO registry_fields (project_id, id, event_type_id, name, field_type, slot)
                VALUES ({project}, '{entry['id']}', '{EVENT}', '{entry['name']}', '{entry['type']}', 'extra')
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

    def run(self, draft, *, project=1, template=None, event=EVENT, release="", offline=False, raw=None):
        with tempfile.NamedTemporaryFile(mode="w", dir=self.work, encoding="utf-8") as data:
            data.write(encode(draft) if raw is None else raw)
            data.flush()
            env = self.env if not offline else {**self.env, "BIND_REGISTRY_TEST_CH": "http://127.0.0.1:1/"}
            return subprocess.run(
                [self.binary, data.name, str(project), template or draft["template"], event, release],
                env=env, text=True, capture_output=True, timeout=45,
            )

    def publish(self, draft, **options):
        result = self.run(draft, **options)
        assert result.returncode == 0 and result.stdout.startswith("published "), result
        return int(result.stdout.split()[1])

    def refuse(self, draft, message, **options):
        before = self.state()
        result = self.run(draft, **options)
        assert result.returncode == 1 and message in result.stdout, result
        assert self.state() == before, (before, self.state())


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
    }
    obj = spec("tpl_Objects", {"kind": "object", "shape": ["id"]}, [
        field("large_id", "int", {"path": "id"}),
        field("amount", "float", {"path": "cents"}, {"op": "scale", "div": 100}),
        field("signed_zero", "float", {"path": "zero"}),
        field("enabled", "bool", {"path": "flag"}),
        field("timestamp_ms", "timestamp", {"path": "stamp"}),
        field("tier", "enum", {"path": "priority"}, {"op": "enum_map", "map": {"raw": "gold"}}),
        field("masked", "string", {"path": "masked"}),
        field("discarded", "string", {"path": "drop_value"}, {"op": "drop"}),
        field("absent", "string", {"path": "absent"}),
        field("payload", "json", {"path": "payload"}),
    ], [{
        "object": {"id": values["large_id"], "cents": 1999, "zero": -0.0, "flag": False,
                   "stamp": values["timestamp_ms"], "priority": "raw", "masked": "<secret:jwt>",
                   "drop_value": "synthetic", "payload": {"small": "SMALL_NUMBER", "wide": 9223372036854775809,
                                                           "items": [False, "", {"demo": 1}]}},
        "expect": {**values, "payload": {"items": [False, "", {"demo": 1.0}], "wide": 9223372036854775809,
                                         "small": "EXPECTED_NUMBER"}},
    }], source={"kind": "callsite", "repo": "github.com/fixture/example", "path": "tests/example.ts",
                "line": 7, "valid_from_commit": RELEASE})
    fixture.register(obj)
    fixture.refuse(obj, "authorized publish target")
    fixture.refuse(obj, "registered template", project=2, release=RELEASE, offline=True)
    fixture.refuse({**obj, "source": {**obj["source"], "path": "different.ts"}}, "registered template",
                   release=RELEASE, offline=True)
    fixture.refuse({**obj, "match": {"kind": "object", "shape": ["cents"]}}, "registered template",
                   release=RELEASE, offline=True)
    fixture.refuse({**obj, "fields": [{**obj["fields"][0], "type": "float"}]}, "registered template",
                   release=RELEASE, offline=True)
    fixture.refuse(obj, "duplicate JSON member", release=RELEASE,
                   raw=encode(obj).replace('"line":7', '"line":8,"line":7'))
    raw = encode(obj).replace('"SMALL_NUMBER"', "1.0e-400").replace('"EXPECTED_NUMBER"', "10e-401")
    fixture.refuse(obj, "ClickHouse parser test request failed", raw=raw, release=RELEASE, offline=True)
    bad_case = {**obj["tests"][0], "expect": {"large_id": 9223372036854775806}}
    # The second test alone is enough to reject a candidate.
    failing = raw[:-2] + "," + encode(bad_case) + "]}"
    fixture.refuse(obj, "parser test 2: Mesh expectation differs for large_id", raw=failing, release=RELEASE)
    fixture.refuse(obj, "Mesh expectation differs for signed_zero",
                   raw=raw.replace('"signed_zero":-0.0', '"signed_zero":0.0'), release=RELEASE)
    fixture.refuse(obj, "Mesh expectation differs for enabled",
                   raw=raw.replace('"enabled":false', '"enabled":0'), release=RELEASE)
    fixture.refuse(obj, "Mesh expectation differs for payload",
                   raw=raw.replace("10e-401", "11e-401"), release=RELEASE)

    first = fixture.publish(obj, raw=raw, release=RELEASE)
    assert first == 2
    assert fixture.publish(obj, raw=raw, release=RELEASE, offline=True) == first
    fixture.refuse(obj, "parser version must advance", raw=" " + raw, release=RELEASE)
    source = db.query("SELECT spec_source FROM registry_parser_specs WHERE template_id = 'tpl_Objects'")
    assert source == raw
    assert fixture.state() == (2, 1, 1, 1, 2, 1)
    second = raw.replace('"version":1,', '"version":2,', 1).replace(RELEASE, "f3a2c1b")
    assert fixture.publish(obj, raw=second, release="f3a2c1b") == 3
    assert fixture.publish(obj, raw=raw, release=RELEASE) == first
    print("PASS typed parity, exact source replay, prior release retry, and failing second test", flush=True)

    args = spec("tpl_Arguments", {"kind": "args", "strings": ["", " count ", ""]}, [
        field("snippet", "string", {"arg": 0}),
        field("arg_count", "int", {"arg": 1}),
        field("synthetic_hash", "string", {"arg": 0}, {"op": "hash", "kind": "user"}),
    ], [{"args": ["é \\ ' ; --", -9223372036854775808],
          "expect": {"snippet": "é \\ ' ; --", "arg_count": -9223372036854775808,
                     "synthetic_hash": "<user:3ac6bc46a6f145a6>"}}])
    fixture.register(args)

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
    sources = json.loads(db.query("SELECT bundle->'specs' FROM registry_project_snapshots ORDER BY snapshot_version DESC LIMIT 1"))
    assert len(sources) == 5 and raw in sources
    print("PASS args, explicit text and object-message JSON-hole refusal, and concurrent snapshots", flush=True)

    div = spec("tpl_Divergence", {"kind": "text", "segments": [{"hole": "number", "class": "float"}]}, [
        field("decimal_text", "string", {"hole": "number"},
              {"op": "cast", "to": "float"}, {"op": "cast", "to": "string"}),
    ], [{"line": "2", "expect": {"decimal_text": "2.0"}}])
    fixture.register(div)
    fixture.refuse(div, "ClickHouse typed value differs for decimal_text")
    print("PASS actual Mesh/ClickHouse disagreement refuses publication", flush=True)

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
    print("PASS a late registry write error rolls back template, spec, membership, and snapshot clock", flush=True)


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(prefix="bind-publish-") as directory:
        work = Path(directory)
        work.chmod(0o755)
        with POSTGRES(work) as db, clickhouse(work) as endpoint:
            prepare(db)
            verify(Fixture(db, work, endpoint))
