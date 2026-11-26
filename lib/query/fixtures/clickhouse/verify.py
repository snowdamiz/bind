"""Seed the real storage-spike tables and check the ClickHouse authorization boundary."""

from datetime import datetime, timezone
import json
import os
import sys

sys.path.insert(0, sys.argv[1])
from ch_http import CHClient

READER = "bind_logs_query_fixture"
SEEDER = "bind_logs_seed_fixture"
HOST = os.environ["BIND_QUERY_TEST_ENDPOINT"]
A = 101
B = 202
MAX_PROJECT = 4294967295
SENSITIVE_TABLE = "bind.query_fixture_admin_only"
LITERAL = "' OR 1=1 -- \\N\t\n&SQL_bind_project=202# café\x00"
SEARCH_TERM = "restart timeout"


def settings(project):
    return {"readonly": 1, "SQL_bind_project": str(project), "quota_key": str(project)}


def setup(ch):
    version = ch.execute("SELECT version()")
    assert version == "26.3.72.6", version
    engine = ch.execute(
        "SELECT engine FROM system.tables WHERE database = 'bind' AND name = 'logs'"
    )
    assert engine == "ReplicatedMergeTree", engine
    print(f"PASS: ClickHouse {version}, actual bind.logs ReplicatedMergeTree", file=sys.stderr)

    ch.execute(f"CREATE USER {READER} IDENTIFIED WITH no_password DEFAULT ROLE bind_dash_role")
    ch.execute(f"CREATE USER {SEEDER} IDENTIFIED WITH no_password DEFAULT ROLE bind_admin_role")
    ch.execute(f"ALTER USER {READER} SETTINGS log_query_settings = 1")
    ch.execute(
        "CREATE USER bind_logs_index_fixture IDENTIFIED WITH no_password "
        "DEFAULT ROLE bind_dash_role SETTINGS force_data_skipping_indices = 'idx_body_text'"
    )
    ch.execute(f"CREATE TABLE {SENSITIVE_TABLE} (marker String) ENGINE = Memory")
    ch.execute(f"INSERT INTO {SENSITIVE_TABLE} VALUES ('admin-only')")
    base_seconds = int(ch.execute("SELECT toUnixTimestamp(now()) - 60"))
    base_utc = datetime.fromtimestamp(base_seconds, timezone.utc).strftime("%Y-%m-%d %H:%M:%S")
    rows = [
        (A, 0, 1, "prod", "api", "v1", 17, "A before range"),
        (A, 1, 4, "prod", "api", "v1", 9, "A start boundary"),
        (A, 2, 18446744073709551614, "prod", "worker", "v2", 18, "A RESTART timeout"),
        (A, 2, 18446744073709551615, "prod", "api", "v2", 17, "A Timeout restart"),
        (A, 3, 9, LITERAL, "api", "", 255, f"A literal value\n{SEARCH_TERM}"),
        (A, 4, 10, "prod", "api", "v1", 17, "A exclusive boundary"),
        (B, 2, 19, "prod", "api", "v2", 17, f"B {SEARCH_TERM}"),
        (MAX_PROJECT, 2, 20, "prod", "api", "v2", 17, "maximum project"),
    ]
    rows.extend((A, 5, seq, "prod", "api", "v1", 9, "A page cap") for seq in range(1000, 1201))
    values = [
        dict(
            project_id=project, env=env, service=service, release=release,
            ts=f"{base_utc}.{offset:09d}", severity=severity, rec_seq=str(seq),
            template_id="18446744073709551615", event_id="18446744073709551614",
            body=body, retention_days=30,
        )
        for project, offset, seq, env, service, release, severity, body in rows
    ]
    ch.execute(
        "INSERT INTO bind.logs FORMAT JSONEachRow\n"
        + "\n".join(json.dumps(row, ensure_ascii=False) for row in values),
        user=SEEDER,
    )
    assert ch.execute(
        "SELECT arraySort(groupUniqArray(project_id)) FROM bind.logs", user=SEEDER,
    ) == "[101,202,4294967295]"
    print(base_seconds * 1_000_000_000)


def verify_authorization(ch):
    read = "SELECT DISTINCT project_id FROM bind.logs ORDER BY project_id"
    params = settings(A)
    assert ch.execute(read, params=params, user=READER) == str(A)
    assert ch.execute(read, params=settings(B), user=READER) == str(B)
    assert ch.execute(read, params=settings(MAX_PROJECT), user=READER) == str(MAX_PROJECT)
    assert ch.execute(
        f"SELECT count() FROM bind.logs WHERE project_id = {B}", params=params, user=READER
    ) == "0"
    assert ch.execute(read, params=settings(0), user=READER) == ""
    for project in ("4294967296", "4294967397", "-1", "not-a-number"):
        ch.expect_error(read, params=settings(project), user=READER, contains="CANNOT_PARSE_TEXT")
    ch.expect_error(
        read, params={"readonly": 1, "quota_key": str(A)}, user=READER,
        contains="Unknown setting 'SQL_bind_project'",
    )
    ch.expect_error(
        read, params={"readonly": 1, "SQL_bind_project": str(A)}, user=READER,
        contains="QUOTA_REQUIRES_CLIENT_KEY",
    )
    for stmt, code in [
        (f"SELECT project_id FROM bind.logs SETTINGS SQL_bind_project = '{B}'", "READONLY"),
        ("SELECT project_id FROM bind.logs SETTINGS readonly = 0", "READONLY"),
        ("SELECT project_id FROM bind.logs SETTINGS max_result_rows = 100000", "READONLY"),
        ("INSERT INTO bind.logs (project_id) VALUES (101)", "ACCESS_DENIED"),
        ("SET ROLE NONE", "READONLY"),
        ("BACKUP TABLE bind.logs TO Null", "ACCESS_DENIED"),
        (f"SELECT marker FROM {SENSITIVE_TABLE}", "ACCESS_DENIED"),
    ]:
        ch.expect_error(stmt, params=params, user=READER, contains=f"({code})")

    # Check the effective profile independently of the compiler's LIMIT.
    profile = ch.execute(
        "SELECT getSetting('readonly'), getSetting('max_execution_time'), "
        "getSetting('max_rows_to_read'), getSetting('max_result_rows'), "
        "getSetting('max_memory_usage'), getSetting('timeout_overflow_mode'), "
        "getSetting('read_overflow_mode'), getSetting('result_overflow_mode'), "
        "getSetting('serialize_query_plan')",
        params=params, user=READER,
    )
    assert profile == "1\t5\t500000000\t10000\t2147483648\tthrow\tthrow\tthrow\tfalse", profile
    print("PASS: logs row policy, invalid tenants, immutable settings, read-role grants", file=sys.stderr)


def verify_mesh_requests(ch):
    # Run before raw read-role probes so these counters can only come from the Mesh requests.
    quotas = ch.execute(
        "SELECT quota_key, queries FROM system.quotas_usage "
        "WHERE quota_name = 'bind_project_quota' AND quota_key IN ('101', '202', '4294967295')"
    )
    counts = dict(line.split("\t") for line in quotas.splitlines())
    assert set(counts) == {"101", "202", "4294967295"}, counts
    assert all(int(count) > 0 for count in counts.values()), counts
    print("PASS: Mesh sends the authenticated project as the ClickHouse quota key")
    ch.execute("SYSTEM FLUSH LOGS")
    readonly = ch.execute(
        "SELECT DISTINCT Settings['readonly'] FROM system.query_log "
        f"WHERE type = 'QueryFinish' AND query_kind = 'Select' AND initial_user = '{READER}'"
    )
    assert readonly == "1", readonly
    print("PASS: all successful Mesh queries used readonly=1")
    verify_authorization(ch)


if __name__ == "__main__":
    client = CHClient(HOST)
    if "--verify" in sys.argv:
        verify_mesh_requests(client)
    else:
        setup(client)
