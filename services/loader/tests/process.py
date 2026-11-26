#!/usr/bin/env python3
# /// script
# requires-python = ">=3.10"
# dependencies = ["psycopg[binary]==3.3.2", "websockets==16.0"]
# ///
"""Run the Mesh gateway, loader and dispatcher against disposable stores."""

from argparse import ArgumentParser
from contextlib import ExitStack, contextmanager
from hashlib import sha256
import os
from pathlib import Path
import runpy
import secrets
import time

from psycopg import sql
from psycopg.types.json import Jsonb

LOADER = Path(__file__).resolve().parents[1]
ROOT = LOADER.parents[1]
GATEWAY = runpy.run_path(str(ROOT / "services/gateway/tests/run.py"))
WRITE = runpy.run_path(str(ROOT / "lib/loadwrite/tests/verify.py"))
FENCE = GATEWAY["fence"]
INGEST = GATEWAY["ingest"]
SNAPSHOT = 43
RETENTION = 17
LAG = 'bind_loader_lag_seconds{shard="0"}'
COMPLETED_LOGS = 'bind_loader_completed_rows_per_second{shard="0",table="logs"}'
COMPLETED_EVENTS = 'bind_loader_completed_rows_per_second{shard="0",table="events"}'
UNCLAIMED = 'bind_loader_oldest_unclaimed_segment_age_seconds{shard="0"}'
SNAPSHOT_SOURCES = WRITE["MIGRATIONS"] / "20261126234336_loader_snapshot_sources"


def configure(fixture):
    fixture.execute(sql.SQL("CREATE ROLE bind_gateway LOGIN PASSWORD {}").format(sql.Literal(fixture.password)))
    fixture.execute("""
        GRANT SELECT (key_id, key_hash, project_id, env, service) ON public.ingest_keys TO bind_gateway;
        GRANT EXECUTE ON FUNCTION public.loader_register_stream(integer, text, text) TO bind_gateway;
        INSERT INTO public.loader_shards (shard_id) VALUES (0);
    """)
    fixture.execute("""
        INSERT INTO public.ingest_keys (key_id, key_hash, project_id, key_type, slot)
            VALUES ('server01', sha256(convert_to(%s, 'UTF8')), 1, 'server', 1);
    """, (INGEST.SERVER_KEY,))
    fixture.execute((WRITE["MIGRATIONS"] / "20261126202202_load_finish.up.sql").read_text())
    fixture.execute((WRITE["MIGRATIONS"] / "20261126214212_install_progress.up.sql").read_text())
    fixture.execute((WRITE["MIGRATIONS"] / "20261126215254_load_policy.up.sql").read_text())
    fixture.execute((WRITE["MIGRATIONS"] / "20261126220343_load_install_sample.up.sql").read_text())
    fixture.execute((WRITE["MIGRATIONS"] / "20261126230809_loader_segment_discovery.up.sql").read_text())
    fixture.execute((WRITE["MIGRATIONS"] / "20261126230810_loader_metrics.up.sql").read_text())
    fixture.execute((WRITE["MIGRATIONS"] / "20261126230811_loader_lease_confirmation.up.sql").read_text())
    fixture.execute(Path(f"{SNAPSHOT_SOURCES}.up.sql").read_text())
    fixture.execute("""
        INSERT INTO public.loader_raw_snapshots VALUES (%s, %s);
    """, (SNAPSHOT, Jsonb({"1": {"registry_empty": True, "logs_retention_days": RETENTION}})))
    fixture.execute("INSERT INTO public.loader_raw_project_states VALUES (1, false)")
    fixture.execute("INSERT INTO public.loader_write_shards VALUES (0, %s)", (WRITE["TARGET"],))


def run(args):
    eventually = WRITE["eventually"]
    with ExitStack() as stack:
        fixture = WRITE["WriteFixture"](stack)
        fixture.start(args.ddl_root)
        if args.api:
            fixture.execute(sql.SQL("CREATE ROLE bind_api LOGIN PASSWORD {}").format(sql.Literal(fixture.password)))
        configure(fixture)
        store, access, secret, aws = stack.enter_context(FENCE.minio(fixture.scratch, args.minio_bin))
        token = secrets.token_hex(32)
        gateway_port, loader_port = INGEST.port(), INGEST.port()
        gateway_url = f"postgres://bind_gateway:{fixture.password}@127.0.0.1:{fixture.pg_port}/postgres?sslmode=disable"
        loader_url = f"postgres://bind_loader:{fixture.password}@127.0.0.1:{fixture.pg_port}/postgres?sslmode=disable"
        env = {"PATH": os.environ["PATH"], "MESH_SCHEDULER_MAX_WORKERS": "4"}
        loader_env = {
            **env,
            "HTTP_PORT": str(loader_port),
            "BIND_LOADER_REQUEST_WRITES": "true",
            "BIND_LOADER_DATABASE_URL": loader_url,
            "BIND_STREAM_REGISTER_DATABASE_URL": gateway_url,
            "BIND_STREAM_REGISTER_TOKEN": token,
            "BIND_OBJECT_STORE_HOST": store,
            "BIND_OBJECT_STORE_BUCKET": FENCE.BUCKET,
            "BIND_OBJECT_STORE_REGION": "us-east-1",
            "BIND_OBJECT_STORE_ACCESS_KEY": access,
            "BIND_OBJECT_STORE_SECRET_KEY": secret,
            "BIND_OBJECT_STORE_TLS": "false",
        }
        gateway_env = {
            **env,
            "BIND_GATEWAY_PG_URL": gateway_url,
            "BIND_SHARD_COUNT": "1",
            "BIND_LOADER_REGISTER_ORIGIN": f"http://127.0.0.1:{loader_port}",
            "BIND_STREAM_REGISTER_TOKEN": token,
            "BIND_R2_ENDPOINT": f"http://{store}",
            "BIND_R2_SEGMENTS_BUCKET": FENCE.BUCKET,
            "BIND_R2_REGION": "us-east-1",
            "BIND_R2_ACCESS_KEY_ID": access,
            "BIND_R2_SECRET_ACCESS_KEY": secret,
        }
        if args.hosted_publisher:
            from hosted import verify_hosted
            verify_hosted(args, fixture, loader_env, gateway_env, aws, GATEWAY, WRITE, SNAPSHOT_SOURCES)
            return

        with GATEWAY["launch"](args.loader, loader_env, fixture.scratch), ExitStack() as services:
            def metrics():
                status, headers, body = GATEWAY["exchange"](f"127.0.0.1:{loader_port}", "GET", "/metrics")
                assert status == 200, body
                assert ("content-type", "text/plain; version=0.0.4; charset=utf-8") in [
                    (name.lower(), value) for name, value in headers
                ]
                return {name: float(value) for name, value in (
                    line.split() for line in body.decode().splitlines() if not line.startswith("#")
                )}

            def units():
                return fixture.select("""
                    SELECT first_ordinal, snapshot_version, target_incarnation, retention, log_rows, event_rows, drop_counts
                    FROM loader_units WHERE settled_at IS NOT NULL ORDER BY first_ordinal
                """)

            @contextmanager
            def retry_gateway():
                port = INGEST.port()
                directory = fixture.scratch / "retry"
                directory.mkdir()
                with GATEWAY["launch"](args.gateway, {
                    **gateway_env,
                    "HTTP_PORT": str(port),
                    "BIND_GATEWAY_ID": "loader-process-retry",
                }, directory):
                    eventually("retry gateway key snapshot", lambda:
                               INGEST.request(port, {}, key="unknown")[0] == 401)
                    yield port

            with GATEWAY["launch"](args.gateway, {
                **gateway_env,
                "HTTP_PORT": str(gateway_port),
                "BIND_GATEWAY_ID": "loader-process-check",
            }, fixture.scratch):
                eventually("gateway key snapshot", lambda:
                           INGEST.request(gateway_port, {}, key="unknown")[0] == 401)
                if args.api:
                    from install_progress import verify_install_progress
                    verify_install_progress(args, fixture, gateway_port, retry_gateway, aws, GATEWAY, WRITE)
                    return
                batch = INGEST.payload(records=[{"ts": str(time.time_ns()), "severity": 9,
                                                "body": {"message": "durable"}, "attrs": {"proof": "loader"}}])
                INGEST.assert_status(INGEST.request(gateway_port, batch), 200)
                eventually("loader claim", lambda: fixture.select("SELECT ordinal FROM loader_segments"))
                eventually("frozen target rejection", lambda:
                           "no qualified target" in (fixture.scratch / f"{args.loader.name}.log").read_text())
                assert fixture.select("SELECT count(*) FROM loader_units") == [(0,)]
                assert fixture.writer.sql("SELECT count() FROM logs") == "0"

                fixture.open_target()
                (ordinal, wire_sha256, segment_no, boot), = eventually("prepared dispatcher handoff", lambda:
                    fixture.select("""
                        SELECT first_ordinal, wire_sha256, segment_no, boot_id
                        FROM loader_write_requests JOIN loader_unit_segments USING (shard_id, first_ordinal)
                        JOIN loader_segments USING (ordinal, shard_id)
                    """))
                raw = fixture.scratch / "gateway.slot"
                key = FENCE.slot(f"segments/0/loader-process-check/{boot}/", segment_no)
                aws("get-object", "--key", key, str(raw))
                assert sha256(raw.read_bytes()).hexdigest() == wire_sha256
                assert fixture.select("SELECT count(*) FROM usage_ledger") == [(0,)]
                assert fixture.select("SELECT count(*) FROM loader_unit_marks") == [(0,)]
                assert fixture.writer.sql("SELECT count() FROM logs") == "0"
                samples = metrics()
                assert samples[COMPLETED_LOGS] == samples[COMPLETED_EVENTS] == samples[UNCLAIMED] == 0

                if args.outage:
                    docker = WRITE["docker"]
                    docker("stop", "--time", "10", fixture.writer_name, timeout=20)
                    assert docker("inspect", "--format", "{{.State.Running}}", fixture.writer_name) == "false"
                    outage_start = metrics()[LAG]

                fixture.execute("INSERT INTO public.loader_raw_snapshots VALUES (%s, %s)", (
                    SNAPSHOT + 1, Jsonb({"1": {"registry_empty": True, "logs_retention_days": RETENTION + 1}}),
                ))
                services.enter_context(fixture.dispatcher(args.dispatcher))
                if args.outage:
                    eventually("real gateway heartbeat queued during ClickHouse outage", lambda: fixture.select("""
                        SELECT 1 FROM loader_segments WHERE gateway_id = 'loader-process-check'
                            AND segment_no > %s AND flush_ns IS NULL
                    """, (segment_no,)), timeout=40)
                    samples = metrics()
                    outage_peak = samples[LAG]
                    assert outage_peak >= outage_start + 5, (outage_start, outage_peak)
                    assert samples[COMPLETED_LOGS] == samples[COMPLETED_EVENTS] == samples[UNCLAIMED] == 0
                    assert units() == []
                    assert docker("inspect", "--format", "{{.State.Running}}", fixture.writer_name) == "false"
                    docker("start", fixture.writer_name)
                    assert WRITE["published_port"](fixture.writer_name, 8123) == fixture.writer.port
                    fixture.writer.ready()
                expected_pin = (SNAPSHOT, WRITE["TARGET"], {"1": RETENTION})
                expected_first = (ordinal, *expected_pin, 1, 0, [0, 0, 0, 0, 0])
                eventually("first exact mark and settlement", lambda: units()[:1] == [expected_first])
                (flush_ns,), = fixture.select("SELECT flush_ns FROM loader_segments WHERE ordinal = %s", (ordinal,))

                def repeated_unit():
                    copies = fixture.select("""
                        SELECT first_ordinal FROM loader_unit_segments JOIN loader_segments USING (ordinal, shard_id)
                        WHERE gateway_id = 'loader-process-retry' AND original_rows = 1
                    """)
                    return next((entry for entry in units() if (entry[0],) in copies), None)

                with retry_gateway() as retry_port:
                    INGEST.assert_status(INGEST.request(retry_port, batch), 200)
                    repeated = eventually("cross-node duplicate batch settles", repeated_unit)
                    assert repeated[1:] == (
                        SNAPSHOT + 1, WRITE["TARGET"], {"1": RETENTION + 1}, 0, 0, [1, 0, 0, 0, 0],
                    ), repeated

                eventually("idle heartbeat settles", lambda: fixture.select("""
                    SELECT 1 FROM loader_segments JOIN loader_unit_segments USING (ordinal)
                    WHERE gateway_id = 'loader-process-check' AND original_rows = 0
                        AND loader_segments.closed = false AND loader_segments.flush_ns IS NOT NULL
                """), timeout=40)
                assert fixture.select("SELECT watermark_ns > %s FROM loader_shards WHERE shard_id=0", (flush_ns,)) == [(True,)]
                samples = metrics()
                assert samples[COMPLETED_LOGS] == round(1 / 60, 6), samples
                assert samples[COMPLETED_EVENTS] == samples[UNCLAIMED] == 0
                if args.outage:
                    assert samples[LAG] < outage_peak, (outage_peak, samples)
                    print(f"PASS ClickHouse outage/recovery lag {outage_start:.3f}s -> {outage_peak:.3f}s -> "
                          f"{samples[LAG]:.3f}s", flush=True)

            eventually("clean stream retirement", lambda:
                       fixture.select("SELECT retirement_kind FROM loader_streams") == [("clean",), ("clean",)])
            assert fixture.select("""
                SELECT gateway_id, count(*) FILTER (WHERE original_rows = 1), count(*) FILTER (WHERE s.closed)
                FROM loader_segments AS s JOIN loader_unit_segments AS m USING (ordinal)
                GROUP BY gateway_id ORDER BY gateway_id
            """) == [("loader-process-check", 1, 1), ("loader-process-retry", 1, 1)]
            assert fixture.select("""
                SELECT project_id, batch_id, ordinal, batch_position FROM batches_seen
            """) == [(1, batch["batch_id"], ordinal, 0)]
            assert fixture.select("""
                SELECT segment_id, project_id, flush_ns, record_count, billable_bytes FROM usage_ledger
            """) == [(ordinal, 1, flush_ns, 1, 200)]
            assert fixture.select("SELECT table_name, write_epoch > 0 FROM loader_unit_marks") == [("logs", True)]
            assert fixture.select("SELECT table_name, state FROM loader_write_attempts") == [("logs", "terminal")]
            assert fixture.select("""
                SELECT project_id, segment_id, record_index, shape, body FROM project_install_progress
            """) == [(1, ordinal, 0, "unmatched", {"message": "durable"})]
            assert fixture.writer.sql("""
                SELECT rec_seq, project_id, env, service, release, severity, body, attrs['proof'],
                    retention_days, template_id, event_id, parser_version, toUnixTimestamp64Milli(ingest_ts) > 0
                FROM logs
            """) == f'{ordinal << 24}\t1\tproduction\tmobile\tv1.2.3\t9\t{{"message":"durable"}}\tloader\t{RETENTION}\t0\t0\t0\t1'
            assert fixture.writer.sql("SELECT count() FROM events") == "0"
            fixture.execute("SELECT loader_register_stream(0, 'metrics-gap', 'boot')", user="bind_gateway")
            gap_file = fixture.scratch / "gap.slot"
            gap_file.write_bytes(b"discovered payload")
            aws("put-object", "--key", FENCE.slot("segments/0/metrics-gap/boot/", 2), "--body", str(gap_file),
                "--metadata", "bind-slot=data")
            eventually("object behind a gap is exposed as unclaimed", lambda: metrics()[UNCLAIMED] > 0)
            assert fixture.select("SELECT count(*) FROM loader_segments WHERE gateway_id = 'metrics-gap'") == [(0,)]
            fixture.execute("""
                UPDATE loader_unclaimed_segments SET discovered_at = statement_timestamp() - interval '10 minutes'
                WHERE shard_id = 0 AND gateway_id = 'metrics-gap' AND segment_no = 2
            """)
            assert metrics()[UNCLAIMED] >= 600
            fixture.execute("""
                UPDATE loader_units SET first_finished_at = statement_timestamp() - interval '61 seconds'
                WHERE log_rows > 0
            """)
            assert metrics()[COMPLETED_LOGS] == 0
            print(f"PASS real object hash, snapshot {SNAPSHOT}, qualified exact mark and raw log rec_seq {ordinal << 24}")
            print("PASS cross-node batch retry: two copies, one owner, one log, one 200-byte ledger charge, zero events")
            print("PASS heartbeat advanced the watermark and close trailers retired both streams")
            print("PASS metrics expose an aged unclaimed object and expire completed rows from the rate window")


def main():
    parser = ArgumentParser(description=__doc__)
    for binary in ("gateway", "loader", "dispatcher"):
        parser.add_argument(binary, type=lambda value: Path(value).resolve())
    parser.add_argument("--api", type=lambda value: Path(value).resolve(),
                        help="run the install-progress route through the native API")
    parser.add_argument("--outage", action="store_true", help="stop and restart the disposable ClickHouse writer")
    parser.add_argument("--hosted-publisher", type=lambda value: Path(value).resolve(),
                        help="run the qualified hosted path using this native registry publish driver")
    parser.add_argument("--minio-bin", type=Path, help="start a disposable local MinIO executable")
    parser.add_argument("--ddl-root", type=Path, default=ROOT / "db/migrations/clickhouse")
    run(parser.parse_args())


if __name__ == "__main__":
    main()
