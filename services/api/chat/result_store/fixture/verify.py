#!/usr/bin/env python3
"""Verify the native result repository with the real PostgreSQL authorities."""

from concurrent.futures import ThreadPoolExecutor
import json
import os
from pathlib import Path
import subprocess
import sys
from tempfile import TemporaryDirectory
from threading import Barrier
import time

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parents[2] / "tests"))
from verify_auth import HIDDEN_ORG
from verify_logs import (
    FOREIGN, PROJECT, ROOT, USER_ID, VISIBLE_ORG, append_deletion, database, provision, provision_logs_authority,
)

MIGRATIONS = ROOT / "db/migrations/postgres"
MIGRATION = MIGRATIONS / "20261127093010_chat_result_store"
THREAD = "8aaaaaaa-0000-4000-8000-000000000001"
OTHER_THREAD = "8aaaaaaa-0000-4000-8000-000000000002"
PEER_THREAD = "8aaaaaaa-0000-4000-8000-000000000003"
FOREIGN_THREAD = "8aaaaaaa-0000-4000-8000-000000000004"
PEER = "8aaaaaaa-0000-4000-8000-000000000005"
ASK = "8aaaaaaa-0000-4000-8000-000000000011"
OTHER_ASK = "8aaaaaaa-0000-4000-8000-000000000015"
NEXT_ASK = "8aaaaaaa-0000-4000-8000-000000000012"
FRESH_ASK = "8aaaaaaa-0000-4000-8000-000000000013"
AFTER_DELETION_ASK = "8aaaaaaa-0000-4000-8000-000000000014"
DENIED = {"error": "result_scope_denied"}
STALE = {"error": "result_authority_changed"}
INVALID = {"error": "result_invalid"}
CALL_CONFLICT = {"error": "result_call_conflict"}
UNAVAILABLE = {"error": "result_store_unavailable"}


def compact(value):
    return json.dumps(value, separators=(",", ":"), ensure_ascii=False)


def migrate(sql, direction):
    sql("-1", "-c", "SET LOCAL ROLE bind_result_migrator", "-f", MIGRATION.with_suffix(f".{direction}.sql"))


def setup(sql):
    provision(sql)
    provision_logs_authority(sql)
    for name in ("chat_threads", "dashboard_save_authority"):
        migration, = MIGRATIONS.glob(f"*_{name}.up.sql")
        sql("-1", "-f", migration)
    sql("-c", """
        CREATE ROLE bind_result_migrator NOSUPERUSER NOBYPASSRLS;
        GRANT CREATE ON SCHEMA public TO bind_result_migrator;
        GRANT SELECT, UPDATE ON public.projects, public.memberships TO bind_result_migrator;
        GRANT EXECUTE ON FUNCTION public.event_visibility_project() TO bind_result_migrator;
        ALTER TABLE public.chat_threads OWNER TO bind_result_migrator;
        ALTER TABLE public.chat_messages OWNER TO bind_result_migrator;
    """)
    migrate(sql, "up")
    sql("-c", f"""
        INSERT INTO users(id) VALUES ('{PEER}');
        INSERT INTO memberships(org_id,user_id,role) VALUES
            ('{VISIBLE_ORG}','{PEER}','viewer'), ('{HIDDEN_ORG}','{PEER}','viewer');
        INSERT INTO chat_threads(project_id,user_id,id,first_request_id) VALUES
            ({PROJECT},'{USER_ID}','{THREAD}','{ASK}'),
            ({PROJECT},'{USER_ID}','{OTHER_THREAD}','{OTHER_ASK}'),
            ({PROJECT},'{PEER}','{PEER_THREAD}','{ASK}'),
            ({FOREIGN},'{PEER}','{FOREIGN_THREAD}','{ASK}');
        INSERT INTO chat_messages(project_id,user_id,thread_id,ordinal,request_id,content)
        SELECT project_id,user_id,id,1,first_request_id,'stored ask' FROM chat_threads;
        INSERT INTO chat_messages(project_id,user_id,thread_id,ordinal,request_id,content) VALUES
            ({PROJECT},'{USER_ID}','{THREAD}',2,'{NEXT_ASK}','next ask'),
            ({PROJECT},'{USER_ID}','{THREAD}',3,'{FRESH_ASK}','fresh ask'),
            ({PROJECT},'{USER_ID}','{THREAD}',4,'{AFTER_DELETION_ASK}','after deletion');
    """)


def query_wire(result, columns, rows, model_count=None, *, count=None):
    row_count = len(rows) if count is None else count
    metadata = dict(result_id=result, row_count=row_count, duration_ms=9)
    column_json = compact(columns)
    row_json = "[" + ",".join(rows) + "]"
    model = ""
    if model_count is not None:
        envelope = metadata | dict(truncated=model_count < row_count)
        model = compact(envelope)[:-1] + ',"columns":' + column_json
        model += ',"rows":[' + ",".join(rows[:model_count]) + "]}"
    return dict(id=result, count=row_count, columns=column_json, rows=row_json, model=model)


def parallel(*tasks):
    barrier = Barrier(len(tasks))

    def run(task):
        barrier.wait(timeout=5)
        return task()

    with ThreadPoolExecutor(max_workers=len(tasks)) as pool:
        return list(pool.map(run, tasks))


def commit_while_read_waits(url, sql, change, waiting_sql, read):
    pg = Path(os.environ.get("PG_BINDIR") or subprocess.check_output(
        ["pg_config", "--bindir"], text=True).strip())
    with subprocess.Popen([pg / "psql", "-XqAtw", "-v", "ON_ERROR_STOP=1", url],
                          stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True) as writer:
        try:
            writer.stdin.write("BEGIN;\n" + change + ";\n\\echo ready\n")
            writer.stdin.flush()
            assert writer.stdout.readline().strip() == "ready"
            with ThreadPoolExecutor(max_workers=1) as executor:
                pending = executor.submit(read)
                try:
                    deadline = time.monotonic() + 1.2
                    while sql("-c", f"""SELECT EXISTS (
                        SELECT FROM pg_stat_activity WHERE usename = 'bind_api'
                        AND wait_event_type = 'Lock' AND query LIKE '%{waiting_sql}%'
                    )""") != "t":
                        assert not pending.done() and time.monotonic() < deadline
                        time.sleep(0.02)
                finally:
                    writer.stdin.write("COMMIT;\n\\q\n")
                    writer.stdin.flush()
                assert writer.wait(timeout=5) == 0
                return pending.result(timeout=5)
        finally:
            if writer.poll() is None:
                writer.terminate()


def verify(binary, url, sql):
    def raw(operation, **fields):
        login = fields.pop("login", "bind_api")
        settings = dict(operation=operation, org=VISIBLE_ORG, user=USER_ID, project=PROJECT,
                        thread=THREAD, ask=ASK)
        settings.update(fields)
        env = {f"LEDGER_{key.upper()}": str(value) for key, value in settings.items()}
        env["LEDGER_DATABASE"] = url.replace("postgresql://postgres@", f"postgresql://{login}@")
        return subprocess.check_output([binary], env=os.environ | env, text=True, timeout=10).strip()

    def call(operation, **fields):
        return json.loads(raw(operation, **fields))

    def turn_fields(view, **fields):
        return dict(ask=view["id"], cutoff=view["cutoff"], registry=view["registry"], deletion=view["deletion"]) | fields

    setup(sql)
    cases = parallel(lambda: call("open"), lambda: call("open"), lambda: call("open"))
    opened = cases[0]
    assert opened == cases[1] == cases[2] and opened["id"] == ASK, cases
    assert call("open", ask=ASK.upper()) == DENIED
    assert call("open", ask=THREAD) == DENIED
    assert call("open", thread=FOREIGN_THREAD) == DENIED
    assert call("open", thread=PEER_THREAD) == DENIED
    assert call("open", project=FOREIGN, org=HIDDEN_ORG) == DENIED
    turn = turn_fields(opened)
    assert call("reserve", **(turn | {"cutoff": opened["cutoff"] + 1})) == DENIED

    def reserve(index, **options):
        return call("reserve", **(turn | dict(index=index) | options))

    first = reserve(0)
    assert first == {"id": "r1", "preview": "", "published": False}
    test_preview, replay, other, preview_replay = parallel(
        lambda: reserve(1, kind="preview"), lambda: reserve(0),
        lambda: reserve(2), lambda: reserve(1, kind="preview"),
    )
    assert replay == first and test_preview == preview_replay and test_preview["preview"], test_preview
    assert {test_preview["id"], other["id"]} == {"r2", "r3"}
    assert reserve(0, arguments='{"ir":{}}') == CALL_CONFLICT
    assert reserve(0, kind="preview") == CALL_CONFLICT
    assert reserve(10) == INVALID
    assert (unpublished := call("web", id=first["id"])) is None, unpublished
    print("PASS stored ask, exact UUIDs, turn cutoff, and concurrent per-call reservation replay", flush=True)

    columns = [dict(name=n, type=t) for n, t in (
        ("wide", "UInt64"), ("amount", "Nullable(Decimal(38, 20))"), ("label", "String"), ("active", "Bool"),
    )]
    value = '["18446744073709551615",123456789.12345678901234567890,"PERSON_CANARY",true]'
    precise = query_wire(first["id"], columns, [value], 1)
    query = '{"ir":{"kind":"scalar","purpose":"RAW_QUERY_CANARY"}}'
    publish = turn | precise | dict(query=query)
    assert call("publish_query", **(publish | {"output_id": "r9"})) == INVALID
    assert call("publish_query", **(publish | {"output_epoch": 1})) == INVALID
    assert call("publish_query", **(publish | {"until": opened["cutoff"] + 1})) == INVALID
    forged = precise["model"].replace("123456789.12345678901234567890", "123456789.12345678901234567891")
    assert call("publish_query", **(publish | {"model": forged})) == INVALID
    assert call("publish_query", **(publish | {"model": precise["model"][:-1] + ',"compiled_sql":"LEAK"}'})) == INVALID
    replies = parallel(lambda: call("publish_query", **publish), lambda: call("publish_query", **publish))
    assert replies == [True, True], replies
    assert call("publish_query", **(publish | {"query": "{}"})) == {"error": "result_publication_conflict"}
    assert reserve(0)["published"]
    raw_web = raw("web", id="r1")
    assert value in raw_web and "SELECT i01 FROM SQL_CANARY" in raw_web, raw_web
    assert raw("model", id="r1") == precise["model"]
    assert "CANARY" not in precise["model"].replace("PERSON_CANARY", "")
    assert call("evidence", id="r1") == dict(query=query, from_ns=17, until_ns=opened["cutoff"], turn=ASK)
    guarded = "[" + value.replace("PERSON_CANARY", "[redacted]") + "]"
    answer = call("ground", id="r1", guarded=guarded,
                  answer="{{r1.wide[0]}} {{r1.amount[0]}} {{r1.label[0]}}")
    assert answer == {"text": "18446744073709551615 123456789.12345678901234567890 [redacted]", "bindings": 3}, answer
    assert call("ground", id="r1", guarded=guarded,
                answer="123456789.12345678901234567890") == {"repair": "unsupported_number"}
    assert call("ground", id="r1", guarded=guarded, answer="{{r1.active[0]}}") == {"text": "true", "bindings": 1}
    print("PASS exact wide integers, decimal lexemes, raw evidence isolation and guarded grounding", flush=True)

    many_columns = [dict(name="count", type="UInt64")]
    rows = [f"[{i}]" for i in range(5000)]
    with_50 = query_wire(other["id"], many_columns, rows, 50)
    assert call("publish_query", **(turn | query_wire(other["id"], many_columns, rows, 51) | {"index": 2})) == INVALID
    assert call("publish_query", **(turn | query_wire(other["id"], many_columns, rows + ["[5000]"]) | {"index": 2})) == INVALID
    assert call("publish_query", **(turn | with_50 | {"index": 2})) is True
    assert len(call("web", id=other["id"])["rows"]) == 5000
    assert call("model", id=other["id"])["rows"] == [[i] for i in range(50)]
    for spelling in ("r0", "r01", "R1", "r1\n", "r", "r9999999999", "r1 OR 1=1"):
        assert call("web", id=spelling) is None, spelling

    preview = test_preview["preview"]
    preview_input = turn | dict(index=1, id=test_preview["id"], preview=preview,
                                item='{"title":"Unsaved item"}',
                                rows='[{"binding":"","sql":"PREVIEW_SQL","rows":[{"value":1.2000}]}]')
    assert call("publish_preview", **(preview_input | {"preview_cutoff": opened["cutoff"] - 1})) == INVALID
    assert call("publish_preview", **(preview_input | {"item": '{"id":"itm_Bad"}'})) == INVALID
    assert call("publish_preview", **preview_input) is True
    assert call("publish_preview", **preview_input) is True
    assert "1.2000" in raw("web", id=test_preview["id"])
    assert call("model", id=test_preview["id"]) is None
    next_turn = turn_fields(call("open", ask=NEXT_ASK))
    assert call("reserve", **next_turn)["id"] == "r4"
    assert call("preview", **(next_turn | dict(preview=preview))) == {
        "item": preview_input["item"], "turn": ASK, "cutoff": opened["cutoff"],
    }
    for spelling in (preview.upper(), preview.replace("-", ""), preview + "\n", THREAD):
        assert call("preview", **(next_turn | dict(preview=spelling))) is None, spelling
    assert call("preview", **(next_turn | dict(preview=preview, expect_epoch=1))) == STALE
    print("PASS 5,000 web rows, 50 model rows, exact result/preview IDs and later-turn save lookup", flush=True)

    for tenant in (dict(thread=OTHER_THREAD, ask=OTHER_ASK), dict(thread=PEER_THREAD, user=PEER),
                   dict(thread=FOREIGN_THREAD, project=FOREIGN, org=HIDDEN_ORG, user=PEER)):
        new_turn = turn_fields(call("open", **tenant), **tenant)
        assert call("web", **(tenant | {"id": "r1"})) is None
        assert call("preview", **(new_turn | {"preview": preview})) is None
        assert call("reserve", **new_turn)["id"] == "r1"
    assert call("web", id="r1", org=HIDDEN_ORG) == DENIED
    assert sql("-c", f"""
        SET ROLE bind_api; SET bind.org_id = '{VISIBLE_ORG}'; SET bind.project_id = '{PROJECT}';
        SET bind.user_id = '{PEER}'; SELECT count(*) FROM chat_result_payloads;
    """) == "0"
    assert call("purge") == UNAVAILABLE
    foreign = dict(thread=FOREIGN_THREAD, project=FOREIGN, org=HIDDEN_ORG, user=PEER)
    sql("-c", f"""
        DELETE FROM chat_messages WHERE project_id = {FOREIGN} AND request_id = '{ASK}';
        INSERT INTO chat_messages(project_id,user_id,thread_id,ordinal,request_id,content)
        VALUES ({FOREIGN},'{PEER}','{FOREIGN_THREAD}',2,'{NEXT_ASK}','follow-up');
    """)
    foreign_ask = foreign | {"ask": NEXT_ASK}
    assert call("reserve", **turn_fields(call("open", **foreign_ask), **foreign))["id"] == "r2"
    print("PASS thread, owner, organization and project isolation under bind_api RLS", flush=True)

    fourth = query_wire("r4", many_columns, ["[4]"], 1)
    retryable = next_turn | fourth
    sql("-c", """
        CREATE FUNCTION fail_ledger_commit() RETURNS trigger LANGUAGE plpgsql AS $$
        BEGIN RAISE EXCEPTION 'injected commit failure'; END $$;
        CREATE CONSTRAINT TRIGGER fail_ledger_commit AFTER UPDATE ON chat_result_calls
            DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION fail_ledger_commit();
    """)
    assert call("publish_query", **retryable) == UNAVAILABLE
    assert call("web", id="r4") is None
    assert sql("-c", "SELECT count(*) FROM chat_result_payloads WHERE result_number = 4") == "0"
    assert not call("reserve", **next_turn)["published"]
    sql("-c", "DROP TRIGGER fail_ledger_commit ON chat_result_calls; DROP FUNCTION fail_ledger_commit()")
    assert call("publish_query", **retryable) is True

    assert sql("-c", "SELECT DISTINCT expires_ns - published_ns FROM chat_result_payloads") == "86400000000000"
    sql("-c", f"""UPDATE chat_result_payloads SET
        published_ns = 1, expires_ns = 86400000000001
        WHERE project_id = {PROJECT} AND result_number IN (1, {test_preview['id'][1:]})""")
    assert call("web", id="r1") is None and call("model", id="r1") is None
    assert call("preview", **(next_turn | {"preview": preview})) is None
    assert sql("-c", f"""
        SET ROLE bind_api; SET bind.org_id = '{VISIBLE_ORG}'; SET bind.project_id = '{PROJECT}';
        SET bind.user_id = '{USER_ID}'; SELECT count(*) FROM chat_result_payloads WHERE result_number = 1;
    """) == "0"
    assert call("purge", login="bind_worker", limit=1) == 1
    assert call("purge", login="bind_worker", limit=5) == 1
    assert call("purge", login="bind_worker", limit=5) == 0
    assert call("publish_query", **publish) is True
    assert call("publish_preview", **preview_input) is True
    assert call("web", id="r1") is None and reserve(0)["published"]
    assert call("evidence", id="r1")["query"] == query
    short = call("reserve", **(next_turn | {"index": 1}))
    shorter = next_turn | query_wire(short["id"], many_columns, ["[5]"]) | dict(index=1)
    assert call("publish_query", **(shorter | {"expires": 1})) == {"error": "result_expired"}
    deadline = int(sql("-c", "SELECT (extract(epoch FROM clock_timestamp()) * 1000000000)::bigint + 60000000000"))
    assert call("publish_query", **(shorter | {"expires": deadline})) is True
    assert sql("-c", f"SELECT expires_ns FROM chat_result_payloads WHERE result_number = {short['id'][1:]}") == str(deadline)
    print("PASS deferred-commit rollback, 24-hour expiry, shorter source expiry and non-resurrecting replay", flush=True)

    assert commit_while_read_waits(url, sql,
        f"DELETE FROM memberships WHERE org_id='{VISIBLE_ORG}' AND user_id='{USER_ID}'",
        "public.chat_result_lock_membership", lambda: call("web", id="r4")) == DENIED
    assert call("web", id="r4") == DENIED and call("reserve", **next_turn) == DENIED
    sql("-c", f"INSERT INTO memberships VALUES ('{VISIBLE_ORG}','{USER_ID}','viewer')")
    sql("-c", f"UPDATE projects SET access='restricted' WHERE id={PROJECT}")
    assert call("web", id="r4") == DENIED
    sql("-c", f"UPDATE memberships SET role='admin' WHERE org_id='{VISIBLE_ORG}' AND user_id='{USER_ID}'")
    assert call("web", id="r4")["rows"] == [[4]]
    assert commit_while_read_waits(url, sql,
        f"INSERT INTO registry_event_types(project_id,id,name) VALUES ({PROJECT},'evt_New','New')",
        "public.dashboard_lock_save_basis", lambda: call("web", id="r4")) == STALE
    assert call("web", id="r4") is None and call("evidence", id="r1") is None
    assert call("reserve", **next_turn) == STALE
    assert call("publish_query", **retryable) == STALE
    assert call("open", ask=NEXT_ASK) == STALE
    fresh = turn_fields(call("open", ask=FRESH_ASK))
    live_call = call("reserve", **fresh)
    live = fresh | query_wire(live_call["id"], many_columns, ["[6]"], 1)
    assert call("publish_query", **live) is True
    live_preview = call("reserve", **(fresh | {"index": 1, "kind": "preview"}))
    assert call("publish_preview", **(fresh | dict(index=1, **live_preview))) is True
    append_deletion(sql, 1, "record_ids", [7])
    assert call("model", id=live_call["id"]) is None and call("web", id=live_call["id"]) is None
    assert call("publish_query", **live) == STALE
    post_delete = turn_fields(call("open", ask=AFTER_DELETION_ASK))
    assert post_delete["deletion"] == 1
    assert call("preview", **(post_delete | {"preview": live_preview["preview"]})) is None
    append_deletion(sql, 2, "actor", value_digest="a" * 64)
    assert call("web", id="r4") == DENIED
    append_deletion(sql, 3, "project")
    assert call("open", ask=AFTER_DELETION_ASK) == DENIED
    print("PASS live membership, restricted roles, stale registry, deletion epoch, pending and deleted project", flush=True)

    migrate(sql, "down")
    assert sql("-c", "SELECT count(*) FROM pg_tables WHERE tablename LIKE 'chat_result_%'") == "0"
    assert sql("-c", "SELECT count(*) FROM chat_messages") == "7"
    migrate(sql, "up")
    assert sql("-c", "SELECT count(*) FROM chat_result_turns") == "0"
    print("PASS migration down/up preserves stored asks", flush=True)


def build_fixture(directory):
    fixture = directory / "fixture"
    fixture.mkdir()
    (fixture / "main.mpl").write_bytes((HERE / "main.mpl.in").read_bytes())
    manifest = (HERE / "mesh.toml").read_text()
    for relative in ("..", "../../tools", "../../grounding", "../../../../../lib/record"):
        manifest = manifest.replace(compact(relative), compact(str((HERE / relative).resolve())))
    (fixture / "mesh.toml").write_text(manifest)
    binary = directory / "chat-result-store"
    subprocess.run([os.environ.get("MESHC", "meshc"), "build", fixture, "-o", binary],
                   check=True, timeout=120)
    return binary


def main():
    with TemporaryDirectory(prefix="bind-chat-result-store-") as scratch:
        directory = Path(scratch)
        binary = build_fixture(directory)
        with database(directory) as (url, sql):
            try:
                verify(binary, url, sql)
            except Exception:
                print((directory / "postgres.log").read_text()[-5000:], file=sys.stderr)
                raise


if __name__ == "__main__":
    main()
