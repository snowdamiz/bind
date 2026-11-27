#!/usr/bin/env python3
"""Verify the compiled loader projection through the canonical ClickHouse tables."""

from contextlib import contextmanager
from copy import deepcopy
import hmac
import json
import os
from pathlib import Path
import runpy
import subprocess
from tempfile import TemporaryDirectory
import time


ROOT = Path(__file__).resolve().parents[3]
MIGRATIONS = ROOT / "db/migrations/clickhouse"
VERSION = 4294967295
PROJECT = 4294967295
TEMPLATE = 9007199254740993
EVENT = 9223372036854775806
SEQUENCE = 18446744073692774400
PIN = 713


def compact(value):
    return json.dumps(value, ensure_ascii=False, separators=(",", ":"))


def fixture():
    body = {"kind": "purchase"}
    fields = []
    storage = []
    expect = {}

    def field(name, kind, slot, value, *, transforms=(), saved=True, missing=False):
        field_id = f"fld_{name.replace('_', '')}"
        field = {"id": field_id, "name": name, "type": kind, "semantic": "unknown",
                 "from": {"path": name}, "transforms": list(transforms)}
        if slot in ("actor", "account"):
            field.update(semantic=f"id.{slot}", entity=slot)
        fields.append(field)
        storage.append({"field_id": field_id, "slot": slot, "type": kind, "pii": "none"})
        if not missing:
            body[name] = value
        if saved:
            expect[name] = value

    field("user_id", "string", "actor", "buyer_雪")
    field("org_id", "string", "account", "account-42")
    field("label", "string", "s01", "new\nlabel")
    field("state", "enum", "s24", "paid")
    field("count", "int", "i01", 9223372036854775807)
    field("ratio", "float", "f01", 1.2345678901234567)
    field("zero", "float", "f02", -0.0)
    field("flag", "bool", "b01", False)
    field("when_ms", "timestamp", "t01", 1795706400123)
    field("before_epoch", "timestamp", "t02", -1)
    field("last_date", "timestamp", "t03", 10413791999999)
    field("too_late", "timestamp", "t04", 10413792000000, saved=False)
    field("oversized", "int", "i12", 9223372036854775808, saved=False)
    field("no_value", "int", "i11", None, saved=False, missing=True)
    field("discard", "bool", "b04", True, saved=False, transforms=({"op": "drop"},))
    field("masked", "string", "s02", "<card>", saved=False)
    field("context", "json", "extra", {"label": "雪", "exact": 9007199254740993})
    field("overflow", "int", "extra", -9223372036854775808)
    field("extra_missing", "json", "extra", None, saved=False)
    spec = {
        "spec_version": 1, "template": "tpl_Purchase", "version": VERSION,
        "event": "order.paid", "status": "active", "origin": "user",
        "source": {"kind": "mined"}, "match": {"kind": "object", "shape": ["kind"]},
        "fields": fields, "tests": [{"object": body, "expect": expect}],
    }
    label = deepcopy(fields[2])
    label["name"] = "old_label"
    label["transforms"] = [{"op": "lower"}]
    old = dict(spec, version=1, fields=[label], tests=[
        {"object": {"kind": "purchase", "label": "NEW"}, "expect": {"old_label": "new"}},
    ])
    parser = {
        "template_id": "tpl_Purchase", "event_type_id": "evt_Purchase",
        "template_storage_id": str(TEMPLATE), "event_type_storage_id": str(EVENT),
    }
    bundle = {
        "specs": [json.dumps(old, ensure_ascii=False), json.dumps(spec, ensure_ascii=False)],
        "storage": {"version": 1, "parsers": [
            dict(parser, parser_version=1, fields=[storage[2]]),
            dict(parser, parser_version=VERSION, fields=storage),
        ]},
    }
    now = time.time_ns() // 1_000_000_000 * 1_000_000_000
    record = {
        "project_id": PROJECT, "ts": now + 123456789, "observed_ts": now + 987654321,
        "env": "prod", "service": "checkout", "release": "r2", "severity": 9,
        "attrs": {"fixture": "event projection"}, "body": body,
    }
    return bundle, record


def run(*command, **kwargs):
    return subprocess.run(command, text=True, capture_output=True, timeout=60, **kwargs)


def checked(result):
    assert result.returncode == 0, f"{result.args}\n{result.stdout}\n{result.stderr}"
    return result.stdout


def project(binary, directory, bundle, record, name, *, version=VERSION, pin=PIN, hash_keys=False,
            error=None, loader_url="", release_authority=None):
    bundle_path = directory / "bundle.json"
    record_path = directory / "record.json"
    if bundle is not None:
        bundle_path.write_text(compact(bundle))
    record_path.write_text(compact(record))
    prefix = directory / name
    result = run(binary, bundle_path, record_path, prefix, str(version), str(pin),
                 "hash-keys" if hash_keys else "default",
                 env={**os.environ, "BIND_REGISTRY_TEST_LOADER_PG": loader_url,
                      "BIND_REGISTRY_TEST_RELEASE_AUTHORITY": compact(release_authority) if release_authority else ""})
    logs = prefix.with_suffix(".logs")
    events = prefix.with_suffix(".events")
    if error:
        assert result.returncode == 1 and result.stderr.strip().endswith(error), result
        assert not logs.exists() and not events.exists()
        return
    checked(result)
    return logs.read_text(), events.read_text() if events.exists() else None


def verify_projection(binary, directory, bundle, record):
    started = time.monotonic()
    logs, events = project(binary, directory, bundle, record, "matched")
    assert (logs, events) == project(binary, directory, bundle, record, "replay")
    log, event = json.loads(logs), json.loads(events)
    assert logs.endswith("\n") and events.endswith("\n") and len(events.splitlines()) == 1
    assert (log["template_id"], log["event_id"], log["parser_version"]) == (TEMPLATE, EVENT, VERSION)
    assert log["rec_seq"] == event["rec_seq"] == SEQUENCE
    assert json.loads(log["body"]) == record["body"] and log["attrs"] == record["attrs"]
    assert not {"i12", "i11", "s02", "b04", "t04"}.intersection(event)
    assert "fld_extramissing" not in event["extra"]

    old_record = dict(record, body={"kind": "purchase", "label": "NEW"})
    _, older = project(binary, directory, bundle, old_record, "older", version=1)
    old_result = json.loads(older)
    assert old_result["s01"] == "new" and old_result["parser_version"] == 1
    assert old_result["event_id"] == EVENT and old_result["template_id"] == TEMPLATE

    args_bundle = deepcopy(bundle)
    args_spec = json.loads(args_bundle["specs"][0])
    parts = ["label=", " received"]
    args_spec.update(source={"kind": "sdk_template"}, match={"kind": "args", "strings": parts},
                     tests=[{"args": ["NEW"], "expect": {"old_label": "new"}}])
    args_spec["fields"][0]["from"] = {"arg": 0}
    args_bundle["specs"] = [compact(args_spec)]
    args_bundle["storage"]["parsers"] = args_bundle["storage"]["parsers"][:1]
    args_record = {key: value for key, value in record.items() if key != "body"}
    args_record["tpl"] = {"strings": parts, "args": ["NEW"]}
    args_log, args_event = project(binary, directory, args_bundle, args_record, "args", version=1)
    rendered = json.loads(args_log)
    assert (rendered["body"], json.loads(rendered["args"]), rendered["src"]) == ("label=NEW received", ["NEW"], 1)
    assert json.loads(args_event)["s01"] == "new"

    raw, no_event = project(binary, directory, bundle, dict(record, body="no match"), "miss")
    assert no_event is None and json.loads(raw)["body"] == "no match"
    project(binary, directory, bundle, record, "wrong_pin", pin=PIN - 1,
            error="registry bundle differs from the pinned projection scope")
    project(binary, directory, bundle, dict(record, project_id=1), "wrong_project",
            error="registry bundle differs from the pinned projection scope")
    project(binary, directory, bundle, record, "wrong_version", version=2,
            error="selected parser is absent from the pinned bundle")
    project(binary, directory, {"specs": bundle["specs"]}, record, "legacy",
            error="legacy specs-only registry bundle lacks pinned storage authority")
    edge = {"template": "tpl_Purchase", "parser_version": 1, "fields": {"label": "edge"}}
    project(binary, directory, bundle, dict(record, edge=edge), "edge",
            error="edge record requires a separate projection route")

    metadata_errors = {
        "parser_version": (2, "storage parser template or version differs from parser declaration"),
        "template_storage_id": ("9223372036854775808", "out of range template_storage_id decimal ID"),
        "event_type_storage_id": (EVENT, "expected string"),
        "template_id": ("tpl_Unrelated", "storage parser template or version differs from parser declaration"),
    }
    for key, (value, error) in metadata_errors.items():
        invalid = deepcopy(bundle)
        invalid["storage"]["parsers"][1][key] = value
        project(binary, directory, invalid, record, key, error=error)
    for key, value, error in (
        ("type", "int", "ordered storage field ID or type differs from parser declaration"),
        ("field_id", "fld_Unrelated", "ordered storage field ID or type differs from parser declaration"),
        ("slot", "s09", "invalid slot for storage field fld_ratio"),
        ("slot", "f13", "invalid slot for storage field fld_ratio"),
        ("slot", "f02", "conflicting field IDs for slot f02"),
        ("slot", "rec_seq", "invalid slot for storage field fld_ratio"),
        ("pii", "unknown", "invalid publication PII class for storage field fld_ratio"),
    ):
        invalid = deepcopy(bundle)
        invalid["storage"]["parsers"][1]["fields"][5][key] = value
        project(binary, directory, invalid, record, f"reject_{key}_{value}", error=error)

    current_pii = deepcopy(bundle)
    current_pii["storage"]["parsers"][1]["fields"][0]["pii"] = "email"
    project(binary, directory, current_pii, record, "protected_metadata", error="requires stage 3")
    project(binary, directory, current_pii, dict(record, body="raw sentinel"), "protected_miss",
            error="requires stage 3")
    args_bundle["storage"]["parsers"][0]["fields"][0]["pii"] = "secret"
    project(binary, directory, args_bundle, args_record, "protected_args", version=1, error="requires stage 3")
    historical_pii = deepcopy(bundle)
    old_spec = json.loads(historical_pii["specs"][0])
    old_spec["fields"][0]["pii"] = "email"
    historical_pii["specs"][0] = compact(old_spec)
    assert project(binary, directory, historical_pii, old_record, "historical_class", version=1)[1] == older

    inner = hmac.digest(b"fixture-edge", b"new", "sha256")
    tag = hmac.digest(b"fixture-server", inner, "sha256").hex()[:16]
    expected_hash = f"<email:{tag}>"
    old_spec["fields"][0]["transforms"].append({"op": "hash"})
    old_spec["tests"][0]["expect"]["old_label"] = expected_hash
    historical_pii["specs"][0] = compact(old_spec)
    project(binary, directory, historical_pii, old_record, "historical_hash_without_keys", version=1,
            error="published parser requires project hash keys")
    _, hashed = project(binary, directory, historical_pii, old_record, "historical_hash", version=1, hash_keys=True)
    assert json.loads(hashed)["s01"] == expected_hash
    historical_pii["storage"]["parsers"][0]["fields"][0]["pii"] = "phone"
    project(binary, directory, historical_pii, old_record, "historical_hash_protected", version=1,
            hash_keys=True, error="requires stage 3")
    print(f"PASS compiled Mesh projection, replay, omission and rejection cases ({time.monotonic() - started:.2f}s)")
    return logs, events


@contextmanager
def clickhouse_rows(logs, events):
    config = ROOT / "infra/local/clickhouse/config.d/bind-local.xml"
    container = checked(run("docker", "run", "--rm", "--detach", "--network", "none",
                            "--mount", f"type=bind,source={config},target=/etc/clickhouse-server/config.d/bind.xml,readonly",
                            "clickhouse/clickhouse-server:26.3.72.6")).strip()

    def client(sql, data=None):
        return run("docker", "exec", "-i", container, "clickhouse-client", "--query", sql, input=data)

    try:
        deadline = time.monotonic() + 60
        ready = client("SELECT version()")
        while ready.returncode and time.monotonic() < deadline:
            time.sleep(0.25)
            ready = client("SELECT version()")
        assert checked(ready).strip() == "26.3.72.6"
        for table, number, rows in (("logs", 1, logs), ("events", 3, events)):
            checked(client((MIGRATIONS / f"2026112600000{number}_create_{table}.sql").read_text()))
            checked(client(f"INSERT INTO {table} SETTINGS input_format_skip_unknown_fields = 0, "
                           "input_format_allow_errors_num = 0 FORMAT JSONEachRow", rows))
        yield client
    finally:
        checked(run("docker", "rm", "--force", container))


def verify_clickhouse(bundle, record, logs, events):
    started = time.monotonic()
    with clickhouse_rows(logs, events) as client:
        selected = checked(client("""
            SELECT e.project_id, e.event_id, e.template_id, e.parser_version,
                   e.rec_seq, e.gen, e.edge, e.retention_days, e.env, e.service, e.release, e.severity,
                   e.actor AS user_id, e.account AS org_id, e.s01 AS label, e.s24 AS state,
                   e.i01 AS count, e.f01 AS ratio, e.f02 AS zero,
                   reinterpretAsUInt64(assumeNotNull(e.f02)) AS zero_bits, e.b01 AS flag,
                   toUnixTimestamp64Milli(e.t01) AS when_ms, toUnixTimestamp64Milli(e.t02) AS before_epoch,
                   toUnixTimestamp64Milli(e.t03) AS last_date, e.extra,
                   e.i11, e.i12, e.b04, e.s02, e.t04,
                   toUnixTimestamp64Milli(e.ts) AS event_ms, toUnixTimestamp64Nano(l.ts) AS log_ns,
                   toUnixTimestamp64Milli(e.ingest_ts) AS ingest_ms,
                   toUnixTimestamp64Milli(l.ingest_ts) AS log_ingest_ms, l.body AS log_body,
                   toTypeName(e.t01) AS time_type, toTypeName(e.actor) AS actor_type,
                   toTypeName(e.i01) AS int_type, toTypeName(e.f01) AS float_type,
                   toTypeName(e.b01) AS bool_type, toTypeName(e.extra) AS extra_type
            FROM events AS e INNER JOIN logs AS l
              ON (e.project_id, e.rec_seq, e.template_id, e.event_id, e.parser_version)
               = (l.project_id, l.rec_seq, l.template_id, l.event_id, l.parser_version)
            SETTINGS output_format_json_quote_64bit_integers = 0 FORMAT JSONEachRow
        """))
        actual = json.loads(selected)
        expected = json.loads(bundle["specs"][1])["tests"][0]["expect"]
        for name in ("user_id", "org_id", "label", "state", "ratio", "zero",
                     "flag", "when_ms", "before_epoch", "last_date"):
            assert actual[name] == expected[name], (name, actual[name], expected[name])
        assert actual["count"] == expected["count"]
        assert actual["extra"] == {"fld_context": compact(expected["context"]), "fld_overflow": str(expected["overflow"])}
        assert {key: actual[key] for key in ("i11", "i12", "b04", "s02", "t04")} == {
            "i11": None, "i12": None, "b04": None, "s02": "", "t04": None,
        }
        assert (actual["project_id"], actual["event_id"], actual["template_id"], actual["parser_version"],
                actual["rec_seq"], actual["gen"], actual["edge"], actual["retention_days"]) == (
            PROJECT, EVENT, TEMPLATE, VERSION, SEQUENCE, 0, 0, 30,
        )
        assert (actual["env"], actual["service"], actual["release"], actual["severity"]) == ("prod", "checkout", "r2", 9)
        assert (actual["event_ms"], actual["log_ns"], actual["ingest_ms"], actual["log_ingest_ms"]) == (
            record["ts"] // 1_000_000, record["ts"], record["observed_ts"] // 1_000_000,
            record["observed_ts"] // 1_000_000,
        )
        assert actual["zero_bits"] == 1 << 63
        assert json.loads(actual["log_body"]) == record["body"]
        assert (actual["time_type"], actual["actor_type"], actual["int_type"], actual["float_type"],
                actual["bool_type"], actual["extra_type"]) == (
            "Nullable(DateTime64(3, 'UTC'))", "String", "Nullable(Int64)", "Nullable(Float64)",
            "Nullable(Bool)", "Map(LowCardinality(String), String)",
        )
    print(f"PASS canonical ClickHouse DDL, inserts and typed SELECT ({time.monotonic() - started:.2f}s including startup)")


def verify_published(binary, work, record):
    publisher = runpy.run_path(str(ROOT / "lib/registry/tests/verify.py"))
    field = publisher["field"]
    spec = publisher["spec"]
    strings = ["buyer=", " account=", " count=", ""]
    values = ["buyer_雪", "account-42", 17]
    expected = dict(zip(("user_id", "org_id", "count"), values))
    draft = spec("tpl_Purchase", {"kind": "args", "strings": strings}, [
        {**field("user_id", "string", {"arg": 0}), "semantic": "id.actor", "entity": "actor"},
        {**field("org_id", "string", {"arg": 1}), "semantic": "id.account", "entity": "account"},
        field("count", "int", {"arg": 2}),
    ], [{"args": values, "expect": expected}], source={"kind": "sdk_template"})
    raw = json.dumps(draft, ensure_ascii=False, indent=2) + "\n"
    other = spec("tpl_Other", {"kind": "text", "segments": [{"lit": "other event"}]}, [],
                 [{"line": "other event", "expect": {}}])
    hosted = {key: value for key, value in record.items() if key != "body"}
    hosted.update(project_id=1, tpl={"strings": strings, "args": values})

    with publisher["POSTGRES"](work) as db, publisher["clickhouse"](work) as url:
        publisher["prepare"](db)
        fixture = publisher["Fixture"](db, work, url)
        fixture.register({**draft, "fields": draft["fields"][2:]}, slots={"fld_count": "i01"})
        event_id = publisher["EVENT"]
        db.query(f"""
            INSERT INTO registry_entities (project_id, id, name)
                VALUES (1, 'ent_Actor', 'actor'), (1, 'ent_Account', 'account');
            INSERT INTO registry_fields (project_id, id, event_type_id, name, field_type, semantic, entity_id, slot)
                VALUES (1, 'fld_userid', '{event_id}', 'user_id', 'string', 'id.actor', 'ent_Actor', 'actor'),
                       (1, 'fld_orgid', '{event_id}', 'org_id', 'string', 'id.account', 'ent_Account', 'account');
        """)
        published = fixture.publish(draft, raw=raw)
        fixture.register(other, project=2)
        global_pin = fixture.publish(other, project=2)
        assert global_pin > published
        persisted = fixture.read(1, global_pin, bundle_version=published)
        assert persisted == db.query("SELECT bundle::text FROM registry_project_snapshots WHERE project_id = 1")
        assert json.loads(persisted)["specs"] == [raw]
        options = {"version": 1, "loader_url": fixture.env["BIND_REGISTRY_TEST_LOADER_PG"]}
        logs, events = project(binary, work, None, hosted, "published", pin=global_pin, **options)

        db.query("UPDATE registry_fields SET pii_class = 'pseudonymous_id' "
                 "WHERE project_id = 1 AND id = 'fld_userid'")
        fixture.register(other)
        protected_pin = fixture.publish(other)
        project(binary, work, None, hosted, "protected_publish", pin=protected_pin,
                error="requires stage 3", **options)
        assert (logs, events) == project(binary, work, None, hosted, "published_replay", pin=global_pin, **options)

    with clickhouse_rows(logs, events) as client:
        selected = checked(client("""
            SELECT e.project_id, e.template_id, e.event_id, e.parser_version, e.edge, e.rec_seq,
                   e.actor AS user_id, e.account AS org_id, e.i01 AS count, toTypeName(e.i01) AS count_type,
                   l.body, l.args, l.src
            FROM events AS e INNER JOIN logs AS l
              ON (e.project_id, e.rec_seq, e.template_id, e.event_id, e.parser_version)
               = (l.project_id, l.rec_seq, l.template_id, l.event_id, l.parser_version)
            SETTINGS output_format_json_quote_64bit_integers = 0 FORMAT JSONEachRow
        """))
        assert json.loads(selected) == {
            "project_id": 1, "template_id": TEMPLATE, "event_id": EVENT, "parser_version": 1,
            "edge": 0, "rec_seq": SEQUENCE, **expected, "count_type": "Nullable(Int64)",
            "body": "buyer=buyer_雪 account=account-42 count=17", "args": compact(values), "src": 1,
        }
    print("PASS immutable Publisher/read_at body, published SDK route, typed rows, protected publication and replay")


if __name__ == "__main__":
    bundle, record = fixture()
    with TemporaryDirectory(prefix="bind-event-projection-") as path:
        directory = Path(path)
        binary = directory / "projection"
        start = time.monotonic()
        checked(run(os.environ.get("MESHC_BIN", "meshc"), "build", ROOT / "lib/loadrun/tests/projection",
                    "--opt-level", "0", "--output", binary))
        print(f"PASS fixture compile ({time.monotonic() - start:.2f}s)")
        logs, events = verify_projection(binary, directory, bundle, record)
        verify_clickhouse(bundle, record, logs, events)
        verify_published(binary, directory, record)
