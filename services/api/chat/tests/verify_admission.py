#!/usr/bin/env python3
"""Exercise durable ask admission across native API processes and PostgreSQL."""

from concurrent.futures import ThreadPoolExecutor
from contextlib import contextmanager
import os
from pathlib import Path
from select import select
from socket import create_connection
from socketserver import BaseRequestHandler, ThreadingTCPServer
import subprocess
from tempfile import TemporaryDirectory
from threading import Barrier, Event, Thread
from urllib.parse import urlsplit
from uuid import uuid4

from verify import (
    FOREIGN, OTHER_ORG, OTHER_TOKEN, OUTSIDER, OWNER_TOKEN, PEER, PEER_TOKEN,
    PROJECT, ROOT, SECOND_TOKEN, USER_ID, append, ask, chat_api, database, error,
    migrate_admission, provision, recv, replay, send, socket,
)


def seed_usage(sql, user, project, count, age):
    sql("-c", f"""
        INSERT INTO public.chat_ask_admissions (user_id, project_id, admitted_at)
        SELECT '{user}', {project}, now() - interval '{age}' FROM generate_series(1, {count})
    """)


def counts(sql):
    return tuple(map(int, sql("-c", """
        SELECT (SELECT count(*) FROM chat_threads), (SELECT count(*) FROM chat_messages),
               (SELECT count(*) FROM chat_ask_admissions)
    """).split("|")))


def verify_cutoffs_and_privileges(sql):
    for user, project, count, window in (
        (USER_ID, FOREIGN, 20, "10 minutes"),
        (USER_ID, FOREIGN, 200, "24 hours"),
        (PEER, PROJECT, 60, "10 minutes"),
    ):
        assert sql("-c", f"""
            BEGIN;
            INSERT INTO public.chat_ask_admissions (user_id, project_id, admitted_at)
            SELECT '{user}', {project}, '2026-03-08 09:00:00+00'::timestamptz - interval '{window}'
            FROM generate_series(1, {count});
            SET LOCAL TIME ZONE 'America/New_York';
            SELECT public.chat_ask_within_limits('{USER_ID}', {PROJECT},
                '2026-03-08 09:00:00+00'::timestamptz + delta)
            FROM unnest(ARRAY[interval '-1 microsecond', interval '0', interval '1 microsecond']) AS delta;
            ROLLBACK;
        """) == "f\nt\nt"
    assert sql("-c", """
        SELECT has_table_privilege('bind_api', 'public.chat_ask_admissions', 'SELECT, INSERT, DELETE'),
               has_function_privilege('bind_api',
                   'public.chat_ask_within_limits(uuid,bigint,timestamptz)', 'EXECUTE');
    """) == "f|f"
    sql("-c", f"""
        BEGIN; SET LOCAL ROLE bind_api;
        SET LOCAL bind.user_id = '{USER_ID}'; SET LOCAL bind.project_id = '{PROJECT}';
        DO $test$
        BEGIN
            PERFORM public.chat_reserve_ask('{USER_ID}', {FOREIGN});
            RAISE EXCEPTION 'admission accepted mismatched project scope';
        EXCEPTION WHEN insufficient_privilege THEN NULL;
        END
        $test$;
        ROLLBACK;
    """)
    print("PASS exact rolling expiry at all three cutoffs, including a day across DST, and private quota authority")


def race(first, second, command=None):
    start = Barrier(2, timeout=4)

    def contender(port, token, project):
        with socket(port, token, project) as ws:
            start.wait()
            send(ws, command or ask(str(uuid4()), text="quota contender"))
            frame = recv(ws)
            if frame["kind"] == "error":
                assert frame == dict(kind="error", seq=0, reply_to=1, code="rate_limited")
                return None
            assert frame["status"] == "stored" and recv(ws)["outcome"] == "stored"
            return frame["thread_id"]

    with ThreadPoolExecutor(max_workers=2) as pool:
        results = [pool.submit(contender, *args) for args in (first, second)]
        return [result.result() for result in results]


def verify_concurrent_limits(sql, first, second, legacy, legacy_thread):
    sql("-c", """
        CREATE FUNCTION fixture_hold_chat_insert() RETURNS trigger LANGUAGE plpgsql AS $$
        BEGIN
            PERFORM pg_sleep(0.25);
            RETURN NEW;
        END
        $$;
        CREATE TRIGGER fixture_hold_chat_insert BEFORE INSERT ON chat_messages FOR EACH ROW
        WHEN (NEW.content = 'quota contender') EXECUTE FUNCTION fixture_hold_chat_insert();
    """)
    seed_usage(sql, USER_ID, PROJECT, 19, "1 minute")
    before = counts(sql)
    assert race((first, OWNER_TOKEN, PROJECT), (second, SECOND_TOKEN, FOREIGN)).count(None) == 1
    assert counts(sql) == tuple(value + 1 for value in before)
    with socket(second, SECOND_TOKEN) as ws:
        send(ws, ask(str(uuid4()), legacy_thread, seq=17))
        error(ws, "rate_limited", 17)
        assert append(ws, legacy)["thread_id"] == legacy_thread
        assert replay(ws, legacy_thread, 0)[1]["head_seq"] == 2
        send(ws, legacy | {"text": "changed question"})
        error(ws, "request_conflict", 1)
    assert counts(sql) == tuple(value + 1 for value in before)
    with socket(first, OTHER_TOKEN, FOREIGN) as ws:
        send(ws, ask(legacy["request_id"], legacy_thread))
        error(ws, "thread_not_found", 1)
        independent = append(ws, legacy | {"text": "foreign question"})
        assert independent["thread_id"] != legacy_thread

    # The remaining contenders have empty user windows and contend only on the project.
    sql("-c", f"""
        TRUNCATE public.chat_ask_admissions;
        INSERT INTO public.chat_ask_admissions (user_id, project_id, admitted_at)
        SELECT gen_random_uuid(), {PROJECT}, now() FROM generate_series(1, 59);
    """)
    before = counts(sql)
    assert race((first, OWNER_TOKEN, PROJECT), (second, PEER_TOKEN, PROJECT)).count(None) == 1
    assert counts(sql) == tuple(value + 1 for value in before)
    with socket(first, PEER_TOKEN) as ws:
        send(ws, ask(str(uuid4())))
        error(ws, "rate_limited", 1)

    sql("-c", "TRUNCATE public.chat_ask_admissions")
    seed_usage(sql, USER_ID, PROJECT, 19, "1 minute")
    before = counts(sql)
    duplicate = ask(str(uuid4()), text="quota contender")
    stored, replayed = race((first, OWNER_TOKEN, PROJECT), (second, SECOND_TOKEN, PROJECT), duplicate)
    assert stored is not None and stored == replayed
    assert counts(sql) == tuple(value + 1 for value in before)
    print("PASS independent processes enforce the user cap across projects and the project cap across users")
    print("PASS quota denial writes nothing, concurrent and legacy asks replay, and tenant request IDs stay isolated")


def verify_daily_limit(sql, first, second):
    sql("-c", "TRUNCATE public.chat_ask_admissions")
    seed_usage(sql, USER_ID, PROJECT, 100, "12 hours")
    seed_usage(sql, USER_ID, FOREIGN, 99, "1 hour")
    with socket(first) as ws:
        append(ws, ask(str(uuid4())))
    with socket(second, SECOND_TOKEN, FOREIGN) as ws:
        denied = ask(str(uuid4()))
        before = counts(sql)
        assert before[2] == 200
        send(ws, denied)
        error(ws, "rate_limited", 1)
        assert counts(sql) == before
        sql("-c", """
            UPDATE public.chat_ask_admissions SET admitted_at = now() - interval '24 hours'
            WHERE (admitted_at, id) = (SELECT admitted_at, id FROM public.chat_ask_admissions
                ORDER BY admitted_at, id LIMIT 1)
        """)
        append(ws, denied)
        after = counts(sql)
        assert after == (before[0] + 1, before[1] + 1, 200)
    print("PASS the 200/day cap spans projects and admits a previously denied ask when a charge ages out")


def verify_rollback_and_aging(sql, port):
    sql("-c", """
        TRUNCATE public.chat_ask_admissions;
        CREATE FUNCTION fixture_fail_chat_commit() RETURNS trigger LANGUAGE plpgsql AS $$
        BEGIN
            RAISE EXCEPTION 'fixture deferred failure';
        END
        $$;
        CREATE CONSTRAINT TRIGGER fixture_fail_chat_commit AFTER INSERT ON chat_messages
        DEFERRABLE INITIALLY DEFERRED FOR EACH ROW
        EXECUTE FUNCTION fixture_fail_chat_commit();
    """)
    seed_usage(sql, OUTSIDER, FOREIGN, 65, "25 hours")
    before = counts(sql)
    command = ask(str(uuid4()))
    with socket(port) as ws:
        send(ws, command)
        error(ws, "storage_unavailable", 1)
        assert counts(sql) == before
        sql("-c", "DROP TRIGGER fixture_fail_chat_commit ON chat_messages")
        append(ws, command)
        assert counts(sql) == (before[0] + 1, before[1] + 1, 2)
        assert sql("-c", f"SELECT count(*) FROM chat_ask_admissions WHERE user_id = '{OUTSIDER}'") == "1"
        append(ws, ask(str(uuid4())))
        assert counts(sql) == (before[0] + 2, before[1] + 2, 2)
        assert sql("-c", f"SELECT count(*) FROM chat_ask_admissions WHERE user_id = '{OUTSIDER}'") == "0"
    print("PASS failed COMMIT rolls back the thread, message, charge and cleanup; retry reclaims expired usage in batches")


@contextmanager
def drop_commit_ack(url):
    destination = urlsplit(url)
    armed, dropped = Event(), Event()

    class Relay(BaseRequestHandler):
        def handle(self):
            # This fixture connects with sslmode=disable, so backend packets are framed plaintext.
            with create_connection((destination.hostname, destination.port), timeout=5) as pg:
                pending = bytearray()
                while True:
                    readable, _, _ = select([self.request, pg], [], [], 10)
                    if not readable:
                        return
                    for source in readable:
                        chunk = source.recv(65536)
                        if not chunk:
                            return
                        if source is self.request:
                            pg.sendall(chunk)
                            continue
                        pending.extend(chunk)
                        while len(pending) >= 5:
                            end = 1 + int.from_bytes(pending[1:5], "big")
                            if len(pending) < end:
                                break
                            frame = pending[:end]
                            del pending[:end]
                            if armed.is_set() and frame[0] == ord("C") and frame[5:] == b"COMMIT\0":
                                dropped.set()
                                armed.clear()
                                return
                            self.request.sendall(frame)

    with ThreadingTCPServer(("127.0.0.1", 0), Relay) as server:
        proxy_url = url.replace(f":{destination.port}/", f":{server.server_address[1]}/")
        thread = Thread(target=server.serve_forever)
        thread.start()
        try:
            yield proxy_url, armed, dropped
        finally:
            server.shutdown()
            thread.join()


def verify_lost_commit(work, api, url, sql):
    sql("-c", "TRUNCATE public.chat_ask_admissions")
    seed_usage(sql, USER_ID, PROJECT, 19, "1 minute")
    before = counts(sql)
    command = ask(str(uuid4()), text="ask with a lost COMMIT reply")
    with drop_commit_ack(url) as (proxy_url, armed, dropped):
        with chat_api(work, api, proxy_url, assembled=True) as (port, _), socket(port) as ws:
            # Complete the upgrade's authorization transaction before arming the relay.
            send(ws, dict(kind="resume", thread_id=str(uuid4()), seq=1, after_seq=0))
            error(ws, "thread_not_found", 1)
            armed.set()
            send(ws, command)
            error(ws, "storage_unavailable", 1)
            assert dropped.is_set()
    assert counts(sql) == tuple(value + 1 for value in before)
    with chat_api(work, api, url, assembled=True) as (port, _), socket(port, SECOND_TOKEN) as ws:
        replayed = append(ws, command)
        assert replayed["seq"] == 2
        assert append(ws, command | {"thread_id": replayed["thread_id"]}) == replayed
        send(ws, ask(str(uuid4())))
        error(ws, "rate_limited", 1)
    assert counts(sql) == tuple(value + 1 for value in before)
    print("PASS PostgreSQL committed before its reply was dropped; another API process replays the ask at quota")


def main():
    with TemporaryDirectory(prefix="bind-t7-5-") as temp:
        work = Path(temp)
        api = work / "api"
        meshc = os.environ.get("MESHC", "meshc")
        subprocess.run([meshc, "build", ROOT / "services/api", "-o", api], check=True, timeout=150)
        with database(work) as (url, sql):
            provision(sql, admission=False)
            legacy, legacy_thread = ask(str(uuid4()), text="stored before admission"), str(uuid4())
            sql("-c", f"""
                INSERT INTO public.memberships (org_id, user_id, role) VALUES ('{OTHER_ORG}', '{USER_ID}', 'member');
                INSERT INTO public.chat_threads (project_id, user_id, id, first_request_id, message_count, content_bytes)
                VALUES ({PROJECT}, '{USER_ID}', '{legacy_thread}', '{legacy['request_id']}', 1, length('{legacy['text']}'));
                INSERT INTO public.chat_messages (project_id, user_id, thread_id, ordinal, request_id, content)
                VALUES ({PROJECT}, '{USER_ID}', '{legacy_thread}', 1, '{legacy['request_id']}', '{legacy['text']}');
            """)
            migrate_admission(sql)
            assert counts(sql) == (1, 1, 0)
            verify_cutoffs_and_privileges(sql)
            with (chat_api(work, api, url, assembled=True) as (first, _),
                  chat_api(work, api, url, assembled=True) as (second, _)):
                verify_concurrent_limits(sql, first, second, legacy, legacy_thread)
                verify_daily_limit(sql, first, second)
                verify_rollback_and_aging(sql, first)
            verify_lost_commit(work, api, url, sql)
    print("PASS stopped native APIs and PostgreSQL and removed disposable fixtures")


if __name__ == "__main__":
    main()
