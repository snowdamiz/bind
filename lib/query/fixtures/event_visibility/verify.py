#!/usr/bin/env python3
"""Exercise the Mesh event reader against the committed PostgreSQL and ClickHouse schemas."""

from datetime import datetime, timezone
import json
import os
from pathlib import Path
import runpy
import subprocess
import sys
import tempfile
import time
import uuid


HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[3]
STORAGE = ROOT / "evals/storage"
sys.path.insert(0, str(STORAGE))
from ch_http import CHClient

PG = runpy.run_path(str(ROOT / "db/tests/migrations/event_visibility/verify.py"))
API = PG["API"]
WORKER = PG["WORKER"]
SEQ = PG["MAX_SEQ"]
FIRST_PARSE_SEQ = PG["SEQ"]
EVENT = 9007199254740995
TEMPLATE_A = 2**63 - 1
TEMPLATE_B = 2
OLD_VISIBLE = {"old", "live-v1", "live-v2", "other-template", "edge"}
AFTER_FIRST = (OLD_VISIBLE - {"old"}) | {"first", "first-parse"}
AFTER_SECOND = (AFTER_FIRST - {"first"}) | {"second"}


def utc(minute_ms):
    return datetime.fromtimestamp(minute_ms // 1000, timezone.utc).strftime("%Y-%m-%d %H:%M:%S+00")


def row(label, template=TEMPLATE_A, version=1, generation=0, seq=SEQ, edge=0, offset=0,
        project=1, event=EVENT):
    return dict(env=label, template_id=str(template), parser_version=version, gen=generation,
                rec_seq=str(seq), edge=edge, offset=offset, project_id=project, event_id=str(event))


def insert(ch, minute, rows):
    payload = []
    for row_data in rows:
        columns = dict(row_data)
        ts = utc(minute + columns.pop("offset")).removesuffix("+00")
        payload.append(json.dumps(dict(columns, ts=ts, ingest_ts=ts, retention_days=396)))
    ch.execute("INSERT INTO bind.events FORMAT JSONEachRow\n" + "\n".join(payload))


def observed(ch, project, generation):
    data = ch.query_json(
        "SELECT project_id, toString(event_id) AS event_id, toString(template_id) AS template_id, "
        "parser_version, gen, edge, toString(rec_seq) AS rec_seq, env, "
        "concat(toString(toStartOfMinute(ts), 'UTC'), '+00') AS minute "
        f"FROM bind.events WHERE project_id = {project} AND gen = {generation}"
    )
    return data["data"]


def writer(db, sql, project=1):
    scoped = PG["scoped"](sql, project=project)
    result = subprocess.run(db.psql(WORKER, "bind_test"), input=f"BEGIN;\n{scoped};\nCOMMIT;\n",
                            capture_output=True, text=True, timeout=20)
    assert result.returncode == 0, result.stderr
    return result.stdout.strip()


def opened(db, request, members, **kwargs):
    return int(writer(db, PG["open_sql"](request, members, **kwargs), kwargs.get("project", 1)))


def run_reader(binary, db, ch, minute, *, role=API, project=1, event=EVENT, **overrides):
    env = {
        **os.environ,
        "FIXTURE_POSTGRES": db.url(role, "bind_test"),
        "FIXTURE_CLICKHOUSE": ch.url,
        "FIXTURE_CLICKHOUSE_ROLE": "fixture_worker" if role == WORKER else "fixture_dash",
        "FIXTURE_EVENT": str(event),
        "FIXTURE_ORG": f"00000000-0000-0000-0000-{project:012d}",
        "FIXTURE_PROJECT": str(project),
        "FIXTURE_MINUTE": str(minute),
        **overrides,
    }
    return subprocess.Popen([binary], env=env, text=True,
                            stdout=subprocess.PIPE, stderr=subprocess.PIPE)


def read_result(process, error=None):
    try:
        output, stderr = process.communicate(timeout=30)
    finally:
        if process.poll() is None:
            process.kill()
            process.communicate()
    if error is not None:
        assert process.returncode != 0 and error in stderr, (output, stderr)
        assert "total=" not in output, output
        return []
    assert process.returncode == 0, (output, stderr)
    return output.splitlines()


def verify_read(lines, title, visible, *, pending="", published=0, buckets=()):
    assert lines[:3] == [f"pending={pending}", f"published={published}", f"total={len(visible)}"], lines
    labels = [line.split("|")[1:] for line in lines[3:] if line.startswith("label|")]
    assert {label for label, count in labels if count == "1"} == visible, lines
    assert all(count in ("0", "1") for _, count in labels), lines
    actual_buckets = sorted(line.removeprefix("bucket|") for line in lines[3:] if line.startswith("bucket|"))
    assert actual_buckets == sorted(buckets), lines
    print(f"{title}: {', '.join(lines[:3])}; visible={','.join(sorted(visible)) or 'none'}", flush=True)
    for bucket in actual_buckets:
        print(f"  bucket {bucket}", flush=True)


def cutover_during_read(binary, db, ch, minute, labels, publish):
    with subprocess.Popen(db.psql("bind_test_admin", "bind_test"), text=True,
                          stdin=subprocess.PIPE, stdout=subprocess.PIPE) as owner:
        owner.stdin.write("BEGIN; LOCK public.rollup_dirty IN ACCESS EXCLUSIVE MODE;\n\\echo locked\n")
        owner.stdin.flush()
        assert owner.stdout.readline().strip() == "locked"
        reader = run_reader(binary, db, ch, minute, FIXTURE_LABELS=labels)
        try:
            deadline = time.monotonic() + 8
            while time.monotonic() < deadline:
                blocked = db.query(
                    "SELECT EXISTS (SELECT FROM pg_stat_activity "
                    "WHERE usename = 'bind_api' AND query LIKE '%FROM public.rollup_dirty%' "
                    "AND cardinality(pg_blocking_pids(pid)) > 0)"
                )
                if blocked == "t":
                    break
                assert reader.poll() is None, "reader completed before the dirty read blocked"
                time.sleep(0.01)
            else:
                raise AssertionError("reader did not block on rollup_dirty")
            owner.stdin.write(f"SET LOCAL ROLE {WORKER};\n{PG['scoped'](publish)};\nCOMMIT;\n\\q\n")
            owner.stdin.flush()
            assert owner.communicate(timeout=5)[0].strip() == "t"
            assert owner.returncode == 0
            return read_result(reader)
        finally:
            if owner.poll() is None:
                owner.kill()
            if reader.poll() is None:
                reader.kill()
                reader.communicate()


def verify_capacity(binary, db, seed, minute):
    # The second tenant already has one published member. Fill the other
    # template with 1023 prior and replacement identities, then add one more.
    seqs = [SEQ - 4000 - offset for offset in range(1023)]
    template = 4
    previous = (0, 1, "capacity-old", utc(minute))
    members = [PG["member"](seq, "capacity-new", utc(minute), previous) for seq in seqs]
    pending = opened(db, 4, members, template="tpl_B", project=2)
    insert(seed, minute, [
        row(label, template=template, version=version, generation=generation, seq=seq, project=2, event=2)
        for seq in seqs
        for label, version, generation in [("capacity-old", 1, 0), ("capacity-new", 3, pending)]
    ])
    assert writer(db, PG["publish_sql"](pending, observed(seed, 2, pending), project=2), 2) == "t"
    at_limit = read_result(run_reader(
        binary, db, seed, minute, project=2, event=2, FIXTURE_BUCKETS="no",
        FIXTURE_DELETIONS="at-limit", FIXTURE_LABELS="capacity-old,capacity-new,tenant-published",
    ))
    assert at_limit == [
        "pending=", "published=1024", "total=1024",
        "label|capacity-old|0", "label|capacity-new|1023", "label|tenant-published|1",
    ], at_limit
    print("At transport limit: 1024 published members, 1024 journal identities; "
          "1024 visible, 0 prior capacity rows", flush=True)
    last = opened(db, 5, [PG["member"](seqs[0], "capacity-extra", utc(minute),
                                      (pending, 3, "capacity-new", utc(minute)))],
                  version=4, template="tpl_B", project=2)
    insert(seed, minute, [row("capacity-extra", template=template, version=4, generation=last,
                              seq=seqs[0], project=2, event=2)])
    assert writer(db, PG["publish_sql"](last, observed(seed, 2, last), project=2), 2) == "t"
    read_result(run_reader(binary, db, seed, minute, project=2, event=2),
                error="published event membership exceeds 1024 rows")
    print("Rejected: published event membership exceeds 1024 rows", flush=True)


def fixture(binary, db, ch):
    PG["bootstrap"](db)
    print(f"PostgreSQL {db.query('SHOW server_version', database='postgres')}", flush=True)
    version = ch.execute("SELECT version()")
    assert version == "26.3.72.6", version
    assert ch.execute("SELECT engine FROM system.tables WHERE database = 'bind' AND name = 'events'") == "ReplicatedMergeTree"
    print(f"ClickHouse {version}, bind.events ReplicatedMergeTree", flush=True)
    ch.execute("CREATE USER fixture_dash IDENTIFIED WITH no_password DEFAULT ROLE bind_dash_role")
    ch.execute("CREATE USER fixture_worker IDENTIFIED WITH no_password DEFAULT ROLE bind_backfill_role")
    ch.execute("CREATE USER fixture_seed IDENTIFIED WITH no_password DEFAULT ROLE bind_admin_role")
    seed = CHClient(ch.url, user="fixture_seed", password="")
    db.query(f"""
        ALTER TABLE registry_templates ALTER COLUMN storage_id RESTART WITH {TEMPLATE_A};
        UPDATE registry_templates SET storage_id = DEFAULT WHERE project_id = 1 AND id = 'tpl_A';
        ALTER TABLE registry_event_types ALTER COLUMN storage_id RESTART WITH {EVENT};
        UPDATE registry_event_types SET storage_id = DEFAULT WHERE project_id = 1;
        ALTER SEQUENCE public.rollup_dirty_revision RESTART WITH 9007199254740993;
    """)
    minute = int(ch.execute("SELECT toUnixTimestamp(toStartOfMinute(now())) - 240")) * 1000
    first_members = [
        PG["member"](SEQ, "first", utc(minute + 60000), (0, 1, "old", utc(minute))),
        PG["member"](FIRST_PARSE_SEQ, "first-parse", utc(minute + 60000)),
    ]
    first = opened(db, 1, first_members)
    other = opened(db, 2, [PG["member"](SEQ, "tenant-published", utc(minute))], project=2)
    rows = [
        row("old"),
        dict(row("live-v1", seq=SEQ - 1), i01=17),
        dict(row("live-v2", version=2), extra={"fld_probe": "-19"}),
        row("other-template", template=TEMPLATE_B),
        row("edge", edge=1),
        row("orphan", version=3, generation=4294967295),
        row("tenant-member-copy", template=3, version=3, generation=other),
        row("tenant-control", project=2),
        row("foreign-member-copy", project=2, version=3, generation=first),
        row("before", offset=-1000),
        row("until", offset=180000),
    ]
    invalid_published_rows = [
        row("positive-edge", version=3, generation=first, edge=1),
        row("wrong-template", template=TEMPLATE_B, version=3, generation=first),
        row("wrong-version", version=2, generation=first),
        row("wrong-seq", version=3, generation=first, seq=SEQ - 2),
    ]
    insert(seed, minute, rows + [
        row("first", version=3, generation=first, offset=60000),
        row("first-parse", version=3, generation=first, offset=60000, seq=FIRST_PARSE_SEQ),
        row("tenant-published", project=2, event=2, template=3, version=3, generation=other),
    ])
    labels = ",".join(sorted({row_data["env"] for row_data in rows + invalid_published_rows}
                              | {"first", "first-parse", "second", "tenant-published"}))
    assert writer(db, PG["publish_sql"](other, observed(seed, 2, other), project=2), 2) == "t"

    def read(**kwargs):
        return read_result(run_reader(binary, db, ch, minute, FIXTURE_LABELS=labels, **kwargs))

    verify_read(read(FIXTURE_RELATION_FIELDS="2/-2"), "Before cutover", OLD_VISIBLE, pending=first)
    first_publish = PG["publish_sql"](first, observed(seed, 1, first))
    verify_read(cutover_during_read(binary, db, ch, minute, labels, first_publish),
                "Concurrent cutover snapshot", OLD_VISIBLE, pending=first)
    insert(seed, minute, invalid_published_rows)
    buckets = [
        f"{EVENT}|first|{minute + 60000}|9007199254740994|1",
        f"{EVENT}|first-parse|{minute + 60000}|9007199254740995|1",
        f"{EVENT}|old|{minute}|9007199254740996|0",
    ]
    verify_read(read(), "After first cutover", AFTER_FIRST, published=2, buckets=buckets)

    second = opened(db, 3, [PG["member"](SEQ, "second", utc(minute + 120000),
                                       (first, 3, "first", utc(minute + 60000)))], version=4)
    insert(seed, minute, [
        row("second", version=4, generation=second, offset=120000),
    ])
    verify_read(read(), "Pending follow-up", AFTER_FIRST, pending=second, published=2, buckets=buckets)
    assert writer(db, PG["publish_sql"](second, observed(seed, 1, second))) == "t"
    buckets[0] = f"{EVENT}|first|{minute + 60000}|9007199254740997|0"
    buckets.append(f"{EVENT}|second|{minute + 120000}|9007199254740998|1")
    verify_read(read(role=WORKER), "Worker after follow-up", AFTER_SECOND, published=3, buckets=buckets)
    verify_read(read(FIXTURE_DELETIONS=str(SEQ), FIXTURE_BUCKETS="no"),
                "Journal excludes UInt64 max", {"live-v1", "first-parse"}, published=3)
    verify_read(read(FIXTURE_DELETIONS="project", FIXTURE_BUCKETS="no"), "Journal deletes project", set(),
                published=3)
    verify_read(read(project=2, FIXTURE_BUCKETS="no"), "Second tenant at same event ID", {"tenant-control"},
                published=1)
    verify_read(read(project=2, event=2, FIXTURE_BUCKETS="no"), "Second tenant's published row",
                {"tenant-published"}, published=1)
    for message, overrides in [
        ("event visibility requires matching project and organization scopes",
         {"project": 2, "FIXTURE_ORG": "00000000-0000-0000-0000-000000000001"}),
        ("event visibility requires matching project and organization scopes", {"project": 3}),
        ("event deletion journal must match the authorized project", {"FIXTURE_JOURNAL_PROJECT": "2"}),
        ("event deletion journal exceeds 1024 record identities", {"FIXTURE_DELETIONS": "large"}),
    ]:
        read_result(run_reader(binary, db, ch, minute, **overrides), error=message)
        print(f"Rejected: {message}", flush=True)
    verify_capacity(binary, db, seed, minute)


def main():
    meshc = os.environ.get("MESHC") or str(ROOT / ".build/toolchain/bin/meshc")
    runner = runpy.run_path(str(ROOT / "scripts/migrate"))
    migrations = runner["read_migrations"]("clickhouse", runner["CLICKHOUSE_FILENAME"])
    compose_id = f"bind-event-visibility-{uuid.uuid4().hex[:10]}"
    compose_file = STORAGE / "docker-compose.yml"
    compose = ["docker", "compose", "-p", compose_id, "-f", compose_file]
    with tempfile.TemporaryDirectory(prefix="bind-event-visibility-") as tmp:
        binary = Path(tmp) / "fixture"
        subprocess.run([meshc, "build", HERE / "mesh", "-o", binary], check=True, timeout=120)
        try:
            subprocess.run([*compose, "up", "-d", "--pull", "never", "--wait", "--wait-timeout", "70"],
                           check=True, timeout=90)
            endpoint = subprocess.check_output([*compose, "port", "clickhouse", "8123"], text=True).strip()
            endpoint = f"http://{endpoint}"
            runner["migrate_clickhouse"](runner["ClickHouse"](endpoint, "bind", "default", ""), migrations)
            with PG["PinnedPostgres"]() as db:
                fixture(binary, db, CHClient(endpoint, user="default", password=""))
        finally:
            subprocess.run([*compose, "down", "--volumes"], check=True, timeout=30)


if __name__ == "__main__":
    main()
