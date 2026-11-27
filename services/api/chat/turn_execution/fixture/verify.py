#!/usr/bin/env python3
"""Execute stored asks with the native bridge and disposable loopback services."""

from concurrent.futures import ThreadPoolExecutor
from hashlib import sha256
import json
import os
from pathlib import Path
import runpy
import subprocess
from tempfile import TemporaryDirectory
from threading import Event
import time
from uuid import uuid4

HERE = Path(__file__).resolve().parent
CHAT = HERE.parents[1]
ROOT = HERE.parents[4]
TURN = runpy.run_path(str(CHAT / "turn/fixture/verify.py"))
FRAMES = runpy.run_path(str(CHAT / "frames/fixture/verify.py"))
QUERY = TURN["QUERY"]
PROJECT, ORG, USER, THREAD, TOKEN = (TURN[key] for key in ("PROJECT", "ORG", "USER", "THREAD", "SESSION_TOKEN"))
TOKEN_HASH = sha256(bytes.fromhex(TOKEN)).hexdigest()


def verify(work, executable, server, sql, url, ch, cutoff):
    credentials = work / "credentials"
    credentials.mkdir(mode=0o700)
    credential = credentials / "openrouter_api_key"
    credential.touch(mode=0o600)
    credential.write_text("turn-fixture-credential\n")
    api_url = url.replace("//postgres@", "//bind_api@")
    ir = {"kind": "scalar", "source": {"event": QUERY["EVENT"]},
          "time": {"from_ns": str(cutoff - 3_600_000_000_000), "until_ns": str(cutoff)},
          "measures": [{"name": "sales", "agg": "sum", "field": QUERY["PRICE"]}],
          "filters": [{"field": "env", "op": "eq", "value": "production"}]}
    query = TURN["tool"]("run_query", {"ir": ir, "purpose": "Measure scoped sales"})
    update = TURN["tool"]("update_item", {"item_id": "itm_Note", "patch": {"title": "Private execution draft"}})
    update["id"] = "execution_update"

    def ask(*, upgraded=True):
        return TURN["add_ask"](sql, "What were production sales?", upgraded=upgraded)

    def set_script(script):
        server.requests.clear()
        server.errors.clear()
        server.script = script
        return server.connections

    with QUERY["traced_clickhouse"](ch) as (endpoint, reads, _):
        env = os.environ | dict(
            CREDENTIALS_DIRECTORY=str(credentials), FIXTURE_DATABASE_URL=api_url,
            FIXTURE_METER_URL=url.replace("//postgres@", "//bind_worker@"), FIXTURE_CLICKHOUSE=endpoint,
            FIXTURE_PROJECT=PROJECT, FIXTURE_ORG=ORG, FIXTURE_USER=USER, FIXTURE_THREAD=THREAD,
            FIXTURE_PASSWORD=QUERY["PASSWORD"], FIXTURE_SESSION=TOKEN,
            FIXTURE_SOURCE_NS=str(time.time_ns() + 3_600_000_000_000), FIXTURE_EXECUTE_CLAIM="1")

        def native(request_id, **overrides):
            result = subprocess.run([executable], env=env | dict(FIXTURE_REQUEST=request_id) | overrides,
                                    capture_output=True, text=True, check=True, timeout=15)
            return json.loads(result.stdout)

        def replay(after):
            result = native("", FIXTURE_REPLAY_AFTER=str(after))
            assert isinstance(result, list), result
            return result

        def frame_count(request_id):
            return sql("-c", f"SELECT count(*) FROM chat_frames WHERE request_id='{request_id}'")

        def remove_result(request_id):
            sql("-c", f"""
                DELETE FROM chat_result_payloads AS payload USING chat_result_calls AS call
                WHERE call.turn_id='{request_id}' AND
                    (payload.project_id, payload.user_id, payload.thread_id, payload.result_number)
                    = (call.project_id, call.user_id, call.thread_id, call.result_number)
            """)

        def fail(request_id, outcome, **overrides):
            before = set_script([])
            result = native(request_id, **overrides)
            assert result["status"] == outcome and result["first"] == result["last"], result
            frame, = replay(result["first"] - 1)
            assert frame["outcome"] == "failed" and frame["request_id"] == request_id, frame
            assert server.connections == before and not server.errors, server.errors

        legacy = ask(upgraded=False)
        before = set_script([])
        assert native(legacy) == {"status": "closed"} and frame_count(legacy) == "2"
        assert server.connections == before

        claimed = ask()
        arrived, release = Event(), Event()

        def hold_model(_request):
            arrived.set()
            assert release.wait(10)
            return [query, update]

        def checked_text(request):
            result, draft = [json.loads(message["content"])["data"] for message in TURN["messages"](request, "tool")]
            assert result["rows"] == [["63"]] and draft == {"status": "pending_confirmation"}, (result, draft)
            return "Scoped sales were {{%s.sales[0]}}. A change is ready." % result["result_id"]

        before = set_script([hold_model, checked_text])
        with ThreadPoolExecutor(max_workers=2) as workers:
            winner = workers.submit(native, claimed)
            try:
                assert arrived.wait(10), (winner.done(), server.errors)
                duplicate = workers.submit(native, claimed).result(timeout=8)
                assert duplicate == {"status": "in_flight"} and server.connections == before + 1, duplicate
            finally:
                release.set()
            receipt = winner.result(timeout=12)
        assert receipt["status"] == "published" and server.connections == before + 2 and not server.errors, receipt
        frames = replay(receipt["first"] - 1)
        assert [frame["kind"] for frame in frames] == ["result", "action", "text", "text", "done"], frames
        assert [frame["seq"] for frame in frames] == list(range(receipt["first"], receipt["last"] + 1)), frames
        assert frames[2]["text"] == "Scoped sales were 63. " and frames[-1]["outcome"] == "complete", frames
        assert frames[1]["action_id"] == sql("-c", f"SELECT id FROM chat_pending_actions WHERE turn_id='{claimed}'")
        assert "Private execution draft" not in json.dumps(frames)
        assert sql("-c", f"SELECT count(*) FROM llm_calls WHERE run_id='{claimed}' AND status='ok'") == "2"
        assert sum(not statement.startswith("EXPLAIN AST") for statement, *_ in reads) == 1, reads
        assert all(params["SQL_bind_project"] == PROJECT and params["readonly"] == "1" for _, params, _, _ in reads)
        assert native(claimed) == {"status": "closed"} and server.connections == before + 2
        print("PASS concurrent duplicate while provider is held, one turn billed, scoped query and staged action replay", flush=True)

        before = set_script([])
        scoped = ask()
        assert native(scoped, FIXTURE_SESSION="00" * 32) == {"error": "access_revoked"}
        assert native(scoped, FIXTURE_ORG=QUERY["HIDDEN_ORG"]) == {"error": "access_revoked"}
        assert native(scoped, FIXTURE_USER=QUERY["OTHER_USER"]) == {"error": "access_revoked"}
        assert native(scoped, FIXTURE_PROJECT=QUERY["FOREIGN"]) == {"error": "access_revoked"}
        assert native(scoped, FIXTURE_THREAD=QUERY["OTHER_THREAD"]) == {"status": "closed"}
        assert native(str(uuid4())) == {"status": "closed"}
        assert frame_count(scoped) == "2" and server.connections == before
        assert sql("-c", f"SELECT attempt IS NULL FROM chat_frame_turns WHERE request_id='{scoped}'") == "t"
        print("PASS forged user, organization, project and thread, missing ask, and legacy receipt leave provider untouched", flush=True)

        fail(ask(), "turn_config_unavailable", FIXTURE_CONFIG_DENIED="1")
        fail(ask(), "turn_refused", FIXTURE_CONSENT="0")
        fail(ask(), "turn_timeout", FIXTURE_DEADLINE_MS="0")
        aged = ask()
        sql("-c", f"UPDATE chat_messages SET created_at=clock_timestamp()-interval '121 seconds' WHERE request_id='{aged}'")
        fail(aged, "turn_timeout")
        expired = ask()
        sql("-c", f"UPDATE chat_frame_turns SET deadline=clock_timestamp() WHERE request_id='{expired}'")
        before = set_script([])
        assert native(expired) == {"status": "closed"} and frame_count(expired) == "3"
        assert server.connections == before
        missing = ask()
        sql("-c", f"""
            INSERT INTO chat_result_turns (project_id, user_id, thread_id, turn_id, cutoff_ns, registry_epoch, deletion_epoch)
            SELECT project_id, user_id, thread_id, request_id, {cutoff}, 2147483647, 2147483647
            FROM chat_messages WHERE request_id='{missing}'
        """)
        fail(missing, "turn_result_unavailable")
        print("PASS durable expiry, caller deadline, aged ask, missing current result authority, config and guard refusal", flush=True)

        delayed = ask()
        released = Event()

        def late_reply(_request):
            assert released.wait(4)
            return "This reply arrived after the deadline."

        before = set_script([late_reply])
        try:
            failure = native(delayed, FIXTURE_DEADLINE_MS="1000")
            assert failure["status"] == "turn_timeout" and failure["first"] == failure["last"], failure
            frame, = replay(failure["first"] - 1)
            assert frame["kind"] == "done" and frame["outcome"] == "failed", frame
            assert server.connections == before + 1 and not server.errors
        finally:
            released.set()
        print("PASS caller deadline publishes a terminal failure while the provider reply is still held", flush=True)

        revoked = ask()

        def revoke_session(_request):
            sql("-c", f"DELETE FROM sessions WHERE token_hash=decode('{TOKEN_HASH}', 'hex')")
            return "The question was checked."

        before = set_script([revoke_session])
        try:
            assert native(revoked) == {"error": "access_revoked"}
            assert frame_count(revoked) == "2" and server.connections == before + 1 and not server.errors
            assert native(revoked) == {"error": "access_revoked"} and server.connections == before + 1
        finally:
            sql("-c", f"INSERT INTO sessions (token_hash, user_id) VALUES (decode('{TOKEN_HASH}', 'hex'), '{USER}')")
        assert native(revoked) == {"status": "in_flight"} and server.connections == before + 1
        print("PASS session revoked during a provider call blocks publication and later execution", flush=True)

        missing_payload = ask()

        def remove_before_projection(_request):
            remove_result(missing_payload)
            return "The scoped query completed."

        before = set_script([[query], remove_before_projection])
        failure = native(missing_payload)
        assert failure["status"] == "turn_failed" and failure["first"] == failure["last"], failure
        frame, = replay(failure["first"] - 1)
        assert frame["kind"] == "done" and frame["outcome"] == "failed", frame
        assert server.connections == before + 2 and not server.errors
        print("PASS loss of a committed result payload before projection publishes only terminal failure", flush=True)

        lost_claim = ask()
        before = set_script([])
        with FRAMES["drop_commit_ack"](api_url, statement=b"public.chat_frames_claim(") as (proxied, dropped):
            assert native(lost_claim, FIXTURE_DATABASE_URL=proxied) == {"error": "storage_unavailable"}
            assert dropped.is_set()
        assert native(lost_claim) == {"status": "in_flight"} and server.connections == before
        assert sql("-c", f"SELECT count(*) FROM chat_result_turns WHERE turn_id='{lost_claim}'") == "0"
        assert frame_count(lost_claim) == "2"
        sql("-c", f"UPDATE chat_frame_turns SET deadline=clock_timestamp() WHERE request_id='{lost_claim}'")
        assert native(lost_claim) == {"status": "closed"} and frame_count(lost_claim) == "3"
        assert server.connections == before
        print("PASS lost claim COMMIT acknowledgement grants zero provider requests and expires without recovery", flush=True)

        lost_publish = ask()

        def cite(request):
            message, = TURN["messages"](request, "tool")
            result = json.loads(message["content"])["data"]["result_id"]
            return "Scoped sales were {{%s.sales[0]}}." % result

        before = set_script([[query], cite])
        with FRAMES["drop_commit_ack"](api_url, statement=b"public.chat_frames_publish(",
                                      after_commit=lambda: remove_result(lost_publish)) as (proxied, dropped):
            receipt = native(lost_publish, FIXTURE_DATABASE_URL=proxied)
            assert dropped.is_set()
        assert receipt["status"] == "published" and not server.errors and server.connections == before + 2, receipt
        result, text, done = replay(receipt["first"] - 1)
        assert result["kind"] == "result" and text["text"] == "Scoped sales were 63." and done["outcome"] == "complete"
        assert frame_count(lost_publish) == "5"
        assert sql("-c", f"""
            SELECT count(*) FROM chat_result_payloads JOIN chat_result_calls
            USING (project_id,user_id,thread_id,result_number) WHERE turn_id='{lost_publish}'
        """) == "0"
        print("PASS lost publication COMMIT acknowledgement retries the frozen answer after its result payload is gone", flush=True)

        changed_epoch = ask()

        def advance_epoch(_request):
            QUERY["append_deletion"](sql, 790, "record_ids", [2])
            return [query]

        before = set_script([advance_epoch])
        assert native(changed_epoch) == {"status": "closed"}
        seq = int(sql("-c", f"SELECT first_seq FROM chat_frame_turns WHERE request_id='{changed_epoch}'"))
        frame, = (entry for entry in replay(seq - 1) if entry["request_id"] == changed_epoch)
        assert frame["code"] == "authority_changed" and frame["outcome"] == "failed", frame
        assert server.connections == before + 1 and not server.errors
        assert sql("-c", f"SELECT count(*) FROM chat_result_calls WHERE turn_id='{changed_epoch}'") == "0"
        print("PASS deletion epoch advances during a provider call and closes the stale claim before tool dispatch", flush=True)


def main():
    with TemporaryDirectory(prefix="bind-chat-execution-") as directory, TURN["provider"]() as server:
        work = Path(directory)
        executable = TURN["build"](work, server.server_port)
        with QUERY["postgres"](work) as (url, sql), QUERY["clickhouse"]() as ch:
            print(f"PostgreSQL {sql('-c', 'SHOW server_version')} / ClickHouse {ch.execute('SELECT version()')}", flush=True)
            cutoff = QUERY["seed"](ch, sql)
            TURN["prepare"](sql, ch)
            migration, = (ROOT / "db/migrations/postgres").glob("*_chat_frames.up.sql")
            sql("-1", "-f", migration)
            verify(work, executable, server, sql, url, ch, cutoff)


if __name__ == "__main__":
    main()
