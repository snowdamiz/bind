"""Hosted load receipts through the native publisher, gateway, loader and dispatcher."""

from pathlib import Path
import json
import runpy
import subprocess
import time

from psycopg import sql
from psycopg.errors import RaiseException
from psycopg.types.json import Jsonb


STRINGS = ["buyer=", " account=", " count=", ""]
VALUES = ["buyer-fixture", "account-fixture", 17]
TEMPLATE = "tpl_Purchase"


def verify_hosted(args, fixture, loader_env, gateway_env, aws, gateway, write, migration):
    root = Path(__file__).resolve().parents[3]
    publisher = runpy.run_path(str(root / "lib/registry/tests/verify.py"))
    ingest, fence, launch = gateway["ingest"], gateway["fence"], gateway["launch"]
    eventually = write["eventually"]
    fixture.execute(sql.SQL("CREATE ROLE bind_worker LOGIN PASSWORD {}").format(sql.Literal(fixture.password)))
    for name in ("20261126204539_registry", "20261126223000_registry_parser_spec_source",
                 "20261126223857_registry_snapshot_read"):
        fixture.execute((write["MIGRATIONS"] / f"{name}.up.sql").read_text())
    for prefix in ("20261126000010", "20261126000014"):
        (ddl,) = args.ddl_root.glob(f"{prefix}*.sql")
        fixture.writer.sql(ddl.read_text())
    for statement in ("CREATE USER fixture_backfill IDENTIFIED WITH no_password",
                      "GRANT bind_backfill_role TO fixture_backfill",
                      "SET DEFAULT ROLE bind_backfill_role TO fixture_backfill"):
        fixture.writer.sql(statement)

    field, spec, event = publisher["field"], publisher["spec"], publisher["EVENT"]
    fields = [
        {**field("user_id", "string", {"arg": 0}), "semantic": "id.actor", "entity": "actor"},
        {**field("org_id", "string", {"arg": 1}), "semantic": "id.account", "entity": "account"},
        field("count", "int", {"arg": 2}),
    ]
    expected = dict(zip(("user_id", "org_id", "count"), VALUES))
    pattern = {"kind": "args", "strings": STRINGS}
    source = {"kind": "sdk_template"}
    fixture.execute("INSERT INTO registry_event_types (project_id, id, name) VALUES (1, %s, 'fixture.publish')", (event,))
    fixture.execute("""
        INSERT INTO registry_entities (project_id, id, name)
            VALUES (1, 'ent_Actor', 'actor'), (1, 'ent_Account', 'account')
    """)
    fixture.execute("""
        INSERT INTO registry_fields (project_id, id, event_type_id, name, field_type, semantic, entity_id, slot)
            VALUES (1, 'fld_userid', %s, 'user_id', 'string', 'id.actor', 'ent_Actor', 'actor'),
                   (1, 'fld_orgid', %s, 'org_id', 'string', 'id.account', 'ent_Account', 'account'),
                   (1, 'fld_count', %s, 'count', 'int', 'unknown', NULL, 'i01')
    """, (event, event, event))
    fixture.execute("INSERT INTO registry_templates (project_id, id, source, match_pattern) VALUES (1, %s, %s, %s)",
                    (TEMPLATE, Jsonb(source), Jsonb(pattern)))
    def publish(version, published_fields):
        draft = spec(TEMPLATE, pattern, published_fields, [{"args": VALUES, "expect": expected}],
                     version=version, source=source)
        path = fixture.scratch / f"spec-{version}.json"
        path.write_text(json.dumps(draft))
        result = subprocess.run([args.hosted_publisher, path, "1", TEMPLATE, event, ""],
                                env={**loader_env,
                                     "BIND_REGISTRY_TEST_PG": (
                                         f"postgres://bind_worker:{fixture.password}@127.0.0.1:"
                                         f"{fixture.pg_port}/postgres?sslmode=disable"
                                     ),
                                     "BIND_REGISTRY_TEST_CH": f"http://127.0.0.1:{fixture.writer.port}/"},
                                text=True, capture_output=True, timeout=45)
        assert result.returncode == 0 and result.stdout.startswith("published "), result
        return int(result.stdout.split()[1])

    assert publish(1, fields) == 2
    pin = publish(2, fields)
    assert pin == 3
    fixture.execute("""
        INSERT INTO loader_raw_snapshots VALUES (%s, '{"1":{"registry_empty":true,"logs_retention_days":5}}')
    """, (pin,))
    fixture.open_target()

    hosted_env = {**loader_env, "BIND_LOADER_HOSTED_FIXTURE": "true"}
    refused = subprocess.run([args.loader], env={**hosted_env, "CREDENTIALS_DIRECTORY": str(fixture.scratch)},
                             capture_output=True, text=True, timeout=10)
    assert refused.returncode != 0 and "explicit disposable write launcher" in refused.stderr, refused

    def expire_lease():
        fixture.execute("UPDATE loader_shards SET lease_until=clock_timestamp() WHERE lease_epoch > 0")

    def loader(hosted):
        return launch(args.loader, hosted_env if hosted else loader_env, fixture.scratch)

    gateway_port = ingest.port()
    gateway_env = {**gateway_env, "HTTP_PORT": str(gateway_port), "BIND_GATEWAY_ID": "hosted-process-check"}

    def send(release):
        row = {"ts": str(time.time_ns()), "severity": 9, "body": "buyer=buyer-fixture account=account-fixture count=17",
               "tpl": {"strings": STRINGS, "args": VALUES},
               "callsite": {"file": "Orders.swift", "line": 13}}
        batch = ingest.payload(release=release, records=[row])
        ingest.assert_status(ingest.request(gateway_port, batch), 200)
        ((ordinal,),) = eventually(f"batch {release} selected", lambda: fixture.select(
            "SELECT ordinal FROM batches_seen WHERE project_id=1 AND batch_id=%s", (batch["batch_id"],)))
        return ordinal

    def receipt(first):
        return fixture.select("""
            SELECT snapshot_kind, snapshot_version, retention, hosted_authority, log_rows, event_rows, settled_at IS NOT NULL
            FROM loader_units WHERE first_ordinal=%s
        """, (first,))[0]

    def parts(first):
        return fixture.select("""
            SELECT table_name, rec_seqs, payloads FROM loader_unit_parts
            WHERE first_ordinal=%s ORDER BY table_name
        """, (first,))

    def prepared(first):
        return fixture.select(
            "SELECT 1 FROM loader_write_requests WHERE first_ordinal=%s", (first,)
        ) and parts(first)

    def forget_preparation(first):
        # Roll the disposable fixture back to the boundary after the committed
        # claim and batch selection, before any dispatcher can run.
        assert fixture.select("SELECT count(*) FROM loader_unit_marks WHERE first_ordinal=%s", (first,)) == [(0,)]
        with fixture.connection() as conn:
            conn.execute("DELETE FROM loader_write_requests WHERE first_ordinal=%s", (first,))
            conn.execute("DELETE FROM loader_unit_parts WHERE first_ordinal=%s", (first,))
            conn.execute("""
                UPDATE loader_units SET manifest_hash=NULL, drop_counts=NULL
                WHERE first_ordinal=%s AND settled_at IS NULL
            """, (first,))

    def verify_slot(first):
        ((boot, number, checksum),) = fixture.select("""
            SELECT boot_id, segment_no, wire_sha256 FROM loader_unit_segments JOIN loader_segments USING (ordinal)
            WHERE ordinal=%s
        """, (first,))
        path = fixture.scratch / f"{first}.slot"
        aws("get-object", "--key", fence.slot(f"segments/0/hosted-process-check/{boot}/", number), str(path))
        assert gateway["sha256"](path.read_bytes()).hexdigest() == checksum

    with launch(args.gateway, gateway_env, fixture.scratch):
        eventually("gateway key snapshot", lambda: ingest.request(gateway_port, {}, key="unknown")[0] == 401)
        with loader(False):
            raw = send("raw-legacy")
            raw_parts = eventually("raw manifest", lambda: prepared(raw))
            raw_snapshot, raw_retention = receipt(raw)[1:3]
            assert raw_snapshot > pin
            assert [table for table, *_ in raw_parts] == ["logs"]
        # Recreate the upgrade with the receipt in the old schema.
        fixture.execute(Path(f"{migration}.down.sql").read_text())
        fixture.execute(Path(f"{migration}.up.sql").read_text())
        fixture.execute("""
            INSERT INTO loader_hosted_project_policy VALUES (1, true, true);
            INSERT INTO loader_hosted_release_authority VALUES (1, 'mobile', 'known', '{"tpl_Purchase":1}');
        """)
        forget_preparation(raw)
        expire_lease()

        with loader(True):
            assert eventually("legacy raw manifest under hosted launcher", lambda: prepared(raw)) == raw_parts
            assert receipt(raw)[:4] == ("raw_only", raw_snapshot, raw_retention, None)
            with fixture.dispatcher(args.dispatcher):
                eventually("raw replay settles", lambda: receipt(raw)[-1])
                unknown = send("unknown")
                assert receipt(unknown)[:4] == ("registry", pin, raw_retention, {
                    "1": {"default_field_policy": True, "no_repo": True, "releases": []},
                }), receipt(unknown)
                eventually("explicit no-repo unknown release settles", lambda: receipt(unknown)[-1])
                assert receipt(unknown)[4:6] == (1, 1)
            known = send("known")
            saved_parts = eventually("known release prepared manifest", lambda: prepared(known))
            saved_receipt = receipt(known)
            assert saved_receipt[:3] == ("registry", pin, raw_retention)
            assert saved_receipt[3]["1"]["releases"] == [["mobile", "known", {TEMPLATE: 1}]]
            assert fixture.ids(fixture.writer, "events", known, 1) == []
            verify_slot(known)

        forget_preparation(known)
        fixture.execute("UPDATE registry_fields SET pii_class='pseudonymous_id' WHERE id='fld_userid'")
        protected_fields = [{**fields[0], "pii": "pseudonymous_id"}, *fields[1:]]
        next_pin = publish(3, protected_fields)
        assert next_pin > pin
        fixture.execute("""
            INSERT INTO loader_raw_snapshots VALUES (%s, '{"1":{"registry_empty":false,"logs_retention_days":19}}')
        """, (raw_snapshot + 1,))
        fixture.execute("""UPDATE loader_hosted_release_authority SET parser_versions='{"tpl_Purchase":3}'""")
        expire_lease()
        with loader(False):
            eventually("unqualified launcher rejects a saved registry receipt", lambda:
                       "registry receipt requires the qualified hosted loader" in
                       (fixture.scratch / f"{args.loader.name}.log").read_text())
            assert parts(known) == []
        expire_lease()

        with loader(True), fixture.dispatcher(args.dispatcher):
            eventually("historical registry receipt settles after publication", lambda: receipt(known)[-1])
            assert receipt(known)[:4] == saved_receipt[:4]
            assert parts(known) == saved_parts
            typed = fixture.writer.sql("""
                SELECT rec_seq, parser_version, actor, account, i01, toTypeName(i01), gen
                FROM events ORDER BY rec_seq
            """).splitlines()
            expected_slots = "buyer-fixture\taccount-fixture\t17\tNullable(Int64)\t0"
            assert typed == [f"{unknown << 24}\t2\t{expected_slots}", f"{known << 24}\t1\t{expected_slots}"], typed
            assert fixture.writer.sql("SELECT count(), uniqExact(rec_seq) FROM logs") == "3\t3"
            assert fixture.select("SELECT count(*) FROM usage_ledger") == [(3,)]
            assert fixture.select("SELECT table_name FROM loader_unit_marks WHERE first_ordinal=%s ORDER BY table_name",
                                  (known,)) == [("events",), ("logs",)]
            assert fixture.select("SELECT count(*) FROM project_install_progress") == [(1,)]
            print("PASS real Publish -> Gateway/MinIO -> native loader/dispatcher -> typed ClickHouse", flush=True)
            print("PASS stored version 1, explicit unknown version 2, byte-identical historical parts, legacy raw replay",
                  flush=True)

            protected = send("known")
            eventually("protected route refused", lambda:
                       "requires stage 3 before either row can be prepared" in
                       (fixture.scratch / f"{args.loader.name}.log").read_text())
            assert receipt(protected)[:3] == ("registry", next_pin, {"1": 19})
            assert parts(protected) == [] and not prepared(protected)
            assert fixture.ids(fixture.writer, "logs", protected, 1) == []
            assert fixture.ids(fixture.writer, "events", protected, 1) == []
            assert fixture.select("SELECT count(*) FROM usage_ledger WHERE segment_id=%s", (protected,)) == [(0,)]
            try:
                fixture.execute(Path(f"{migration}.down.sql").read_text())
            except RaiseException as error:
                assert "require their saved snapshot source" in str(error), error
            else:
                raise AssertionError("downgrade removed registry receipt authority")
            print("PASS Stage 3 blocks both rows, handoff and billing. Downgrade preserves registry receipts.", flush=True)
