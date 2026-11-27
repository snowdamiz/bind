#!/usr/bin/env python3
"""Drive compiled frame and ask modules against a disposable PG17 database."""

from concurrent.futures import ThreadPoolExecutor
from contextlib import contextmanager
from hashlib import sha256
import json
import os
from pathlib import Path
from select import select
import shutil
from socket import create_connection
from socketserver import BaseRequestHandler, ThreadingTCPServer
import subprocess
import sys
from tempfile import TemporaryDirectory
from threading import Barrier, Event, Thread
from time import time_ns
from urllib.parse import urlsplit
from uuid import uuid4

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[4]
sys.path.insert(0, str(ROOT))
from lib.magiclink.tests.verify_http import MIGRATIONS, database  # noqa: E402

ORG, OTHER_ORG, OWNER, PEER, OTHER = (str(uuid4()) for _ in range(5))
OWNER_TOKEN, SECOND_TOKEN, PEER_TOKEN, OTHER_TOKEN = (uuid4().hex * 2 for _ in range(4))
PREVIEW, ACTION = str(uuid4()), str(uuid4())
MIGRATION = "20261127102823_chat_frames"


def build(work):
    src = work / "src"
    for path in ("lib/session", "lib/redact", "services/api/chat/grounding", "services/api/chat/frames"):
        shutil.copytree(ROOT / path, src / path, ignore=shutil.ignore_patterns("fixture", ".mesh", "mesh.lock"))
    driver = src / "driver"
    (driver / "chat").mkdir(parents=True)
    shutil.copyfile(ROOT / "services/api/chat/storage.mpl", driver / "chat/storage.mpl")
    shutil.copyfile(ROOT / "services/api/logs_access.mpl", driver / "logs_access.mpl")
    shutil.copyfile(HERE / "main.mpl.in", driver / "main.mpl")
    (driver / "mesh.toml").write_text("""[package]
name = "bind-chat-frame-fixture"
version = "0.1.0"

[dependencies]
bind-chat-frames = { path = "../services/api/chat/frames" }
bind-chat-grounding = { path = "../services/api/chat/grounding" }
bind-session = { path = "../lib/session" }
""")
    binary = work / "chat-frames"
    subprocess.run([os.environ.get("MESHC", "meshc"), "build", driver, "-o", binary],
                   cwd=work, check=True, timeout=150)
    return binary


def provision(sql):
    sql("-c", """
        SET client_min_messages = warning;
        CREATE ROLE bind_migrator LOGIN NOSUPERUSER NOBYPASSRLS;
        -- The shared disposable cluster helper installs its own auth fixture.
        DROP SCHEMA public CASCADE;
        CREATE SCHEMA public AUTHORIZATION bind_migrator;
        GRANT USAGE ON SCHEMA public TO PUBLIC;
        CREATE ROLE bind_api LOGIN NOSUPERUSER NOBYPASSRLS;
        CREATE ROLE bind_gateway LOGIN NOSUPERUSER NOBYPASSRLS;
        CREATE ROLE bind_loader LOGIN NOSUPERUSER NOBYPASSRLS;
        CREATE ROLE bind_worker LOGIN NOSUPERUSER NOBYPASSRLS;
        CREATE ROLE bind_worker_sandbox LOGIN NOSUPERUSER NOBYPASSRLS;
    """)
    files = sorted(MIGRATIONS.glob("*.up.sql"))
    arguments = [arg for file in files if file.name < MIGRATION for arg in ("-f", file)]
    sql("-1", "-c", "SET LOCAL ROLE bind_migrator", *arguments)
    tokens = ", ".join(f"(decode('{sha256(bytes.fromhex(token)).hexdigest()}', 'hex'), '{user}')"
                       for token, user in ((OWNER_TOKEN, OWNER), (SECOND_TOKEN, OWNER),
                                           (PEER_TOKEN, PEER), (OTHER_TOKEN, OTHER)))
    sql("-c", f"""
        GRANT SELECT, UPDATE (last_seen_at) ON public.sessions TO bind_api;
        GRANT SELECT ON public.memberships, public.projects TO bind_api;
        INSERT INTO public.users (id) VALUES ('{OWNER}'), ('{PEER}'), ('{OTHER}');
        INSERT INTO public.organizations (id, slug, name) VALUES
            ('{ORG}', 'fixture', 'Fixture'), ('{OTHER_ORG}', 'other', 'Other');
        INSERT INTO public.memberships (org_id, user_id, role) VALUES
            ('{ORG}', '{OWNER}', 'member'), ('{ORG}', '{PEER}', 'member'), ('{OTHER_ORG}', '{OTHER}', 'member');
        INSERT INTO public.projects (org_id, slug, name, access) VALUES
            ('{ORG}', 'fixture', 'Fixture', 'org'), ('{OTHER_ORG}', 'other', 'Other', 'org');
        INSERT INTO public.sessions (token_hash, user_id) VALUES {tokens};
    """)


def migrate(sql, direction):
    sql("-1", "-c", "SET LOCAL ROLE bind_migrator", "-f", MIGRATIONS / f"{MIGRATION}.{direction}.sql")


def native(binary, url, op, *, token=OWNER_TOKEN, project=1, **values):
    env = dict(os.environ, OP=op, TOKEN=token, PROJECT=str(project),
               DATABASE=url.replace("//postgres@", "//bind_api@"), FIRST="Ready. ",
               QUESTION="Question?", ITEM_ID=PREVIEW, ACTION_ID=ACTION)
    env.update({key.upper(): str(value) for key, value in values.items()})
    result = subprocess.check_output([binary], text=True, env=env, timeout=12)
    return json.loads(result.splitlines()[-1])


@contextmanager
def drop_commit_ack(url, *, statement=None, after_commit=None):
    destination = urlsplit(url)
    dropped = Event()

    class Relay(BaseRequestHandler):
        def handle(self):
            with create_connection((destination.hostname, destination.port), timeout=5) as pg:
                pending = bytearray()
                recent = b""
                armed = statement is None
                while True:
                    readable, _, _ = select([self.request, pg], [], [], 10)
                    if not readable:
                        return
                    for source in readable:
                        chunk = source.recv(65536)
                        if not chunk:
                            return
                        if source is self.request:
                            if statement is not None and not armed:
                                recent += chunk
                                armed = statement in recent
                                recent = recent[-len(statement):]
                            pg.sendall(chunk)
                            continue
                        pending.extend(chunk)
                        while len(pending) >= 5:
                            end = 1 + int.from_bytes(pending[1:5], "big")
                            if len(pending) < end:
                                break
                            frame = pending[:end]
                            del pending[:end]
                            if (armed and not dropped.is_set()
                                    and frame[0] == ord("C") and frame[5:] == b"COMMIT\0"):
                                dropped.set()
                                if after_commit is not None:
                                    after_commit()
                                return
                            self.request.sendall(frame)

    with ThreadingTCPServer(("127.0.0.1", 0), Relay) as server:
        thread = Thread(target=server.serve_forever)
        thread.start()
        try:
            yield url.replace(f":{destination.port}/", f":{server.server_address[1]}/"), dropped
        finally:
            server.shutdown()
            thread.join()


def seqs(frames):
    return [frame["seq"] for frame in frames]


def assert_page(page, after, next_seq, head, reply):
    *frames, control = page
    assert seqs(frames) == list(range(after + 1, next_seq + 1)), page
    assert all(frame["reply_to"] == reply for frame in frames), page
    assert control == {
        "kind": "status", "status": "replayed", "seq": 0, "reply_to": reply,
        "thread_id": control["thread_id"], "next_seq": next_seq, "head_seq": head, "has_more": next_seq < head,
    }, control
    return frames


def append_deletion(sql, kind, *, project=1, org=ORG, **criteria):
    selector = json.dumps({"kind": kind} | criteria)
    records = "ARRAY[101]" if kind == "record_ids" else "ARRAY[]"
    sql("-c", f"""
        BEGIN; SET LOCAL ROLE bind_worker;
        SET LOCAL bind.project_id = '{project}'; SET LOCAL bind.org_id = '{org}';
        SELECT public.deletion_append_request({project}, '{uuid4()}', '{selector}', {records}::public.event_rec_seq[]);
        COMMIT;
    """)


def verify(binary, url, sql):
    def run(op, **kwargs):
        return native(binary, url, op, **kwargs)

    legacy = str(uuid4())
    thread = run("legacy", request=legacy, question="Legacy café 🧪")["thread_id"]
    assert run("legacy", thread=thread, request=str(uuid4()))["seq"] == 4
    migrate(sql, "up")
    migrate(sql, "down")
    migrate(sql, "up")
    assert run("legacy", thread=thread, request=str(uuid4()))["seq"] == 6
    frames = assert_page(run("replay", thread=thread, after=1), 1, 6, 6, 9)
    assert frames[0] == dict(kind="done", seq=2, reply_to=9, thread_id=thread, request_id=legacy, outcome="stored")
    zero = assert_page(run("replay", thread=thread), 0, 6, 6, 9)
    assert zero[0]["text"] == "Legacy café 🧪"
    assert assert_page(run("replay", thread=thread, after=4), 4, 6, 6, 9) == zero[4:]
    assert run("replay", thread=thread, after=7) == {"error": "invalid_cursor"}
    assert run("claim", thread=thread, request=legacy, attempt=str(uuid4())) == {"status": "closed"}
    print("PASS non-BYPASSRLS up/down/up, legacy odd and even cursor continuity, and old append before activation")

    request, attempt, newer, expiry_ask = (str(uuid4()) for _ in range(4))
    key = dict(thread=thread, request=request, attempt=attempt)
    admission = run("ask", thread=thread, request=request)
    assert seqs(admission) == [7, 8] and admission[1]["outcome"] == "stored"
    assert run("publish", **key) == {"status": "closed"}
    assert run("claim", **key) == {"status": "claimed", "epoch": 0}
    assert run("claim", **key) == {"status": "in_flight"}
    assert run("claim", **(key | {"attempt": str(uuid4())})) == {"status": "in_flight"}
    assert run("publish", **(key | {"attempt": str(uuid4())})) == {"status": "closed"}
    assert run("publish", **key, bad_event="yes") == {"error": "frame_invalid"}
    assert run("publish", **key, first="sk-proj-abcdefghijklmnopqrstuvwxyzabcdefghijk") == {"error": "frame_invalid"}
    assert run("publish", **key, first=("a" * 16384)) == {"error": "frame_invalid"}
    assert sql("-c", "SELECT frame_head FROM chat_threads") == "8"

    barrier = Barrier(2, timeout=4)
    def publish():
        barrier.wait()
        return run("publish", **key)
    def ask():
        barrier.wait()
        return run("ask", thread=thread, request=newer, token=SECOND_TOKEN)
    with ThreadPoolExecutor(max_workers=2) as executor:
        answer, ask_receipt = executor.submit(publish), executor.submit(ask)
        answer, ask_receipt = answer.result(), ask_receipt.result()

    first, last = answer["first_seq"], answer["last_seq"]
    assert (first, last, seqs(ask_receipt)) in ((9, 14, [15, 16]), (11, 16, [9, 10]))
    commands = assert_page(run("replay", thread=thread, after=8), 8, 16, 16, 9)
    answer_frames = [frame for frame in commands if frame["request_id"] == request]
    expected = [
        {"kind": "result", "result_id": "r7"}, {"kind": "item", "result_id": "r7", "item_id": PREVIEW},
        {"kind": "action", "action_id": ACTION}, {"kind": "text", "text": "Ready. "},
        {"kind": "text", "text": "Details follow."}, {"kind": "done", "outcome": "complete"},
    ]
    assert answer_frames == [
        payload | dict(seq=first + index, thread_id=thread, request_id=request, reply_to=9)
        for index, payload in enumerate(expected)
    ]
    assert run("ask", thread=thread, request=request) == admission
    assert run("publish", **key) == answer
    assert run("publish", **key, first="Changed.") == {"status": "frame_conflict"}
    assert run("claim", **key) == {"status": "closed"}
    assert run("legacy", thread=thread, request=str(uuid4())) == {"error": "append_failed"}
    print("PASS one run per ask, exact checked frame order, concurrent append and publication, stable receipt and conflict")

    last_key = dict(thread=thread, request=newer, attempt=str(uuid4()))
    assert run("claim", **last_key) == {"status": "claimed", "epoch": 0}
    with drop_commit_ack(url) as (proxy, dropped):
        assert native(binary, proxy, "publish", **last_key).get("error")
        assert dropped.is_set()
    assert run("publish", **last_key) == dict(status="committed", first_seq=17, last_seq=22)
    assert sql("-c", "SELECT frame_head, (SELECT count(*) FROM chat_frames) FROM chat_threads") == "22|22"
    print("PASS durable commit with a discarded PostgreSQL acknowledgement and an exact retry")

    expiry_key = dict(thread=thread, request=expiry_ask, attempt=str(uuid4()))
    run("ask", thread=thread, request=expiry_ask)
    assert run("claim", **expiry_key)["status"] == "claimed"
    expires_ns = time_ns() + 30_000_000_000
    expires = run("publish", **expiry_key, expires_ns=expires_ns)
    assert expires == dict(status="committed", first_seq=25, last_seq=30)
    assert sql("-c", f"SELECT expires_ns FROM chat_frame_turns WHERE request_id = '{expiry_ask}'") == str(expires_ns)
    sql("-c", f"UPDATE chat_frame_turns SET expires_ns = 1 WHERE request_id = '{expiry_ask}'")
    page = assert_page(run("replay", thread=thread, after=24), 24, 30, 30, 9)
    assert [frame["status"] for frame in page[:-1]] == ["expired"] * 5
    assert run("publish", **expiry_key, expires_ns=expires_ns) == expires

    crashed = str(uuid4())
    crash_key = dict(thread=thread, request=crashed, attempt=str(uuid4()))
    run("ask", thread=thread, request=crashed)
    assert run("claim", **crash_key)["status"] == "claimed"
    sql("-c", f"UPDATE chat_frame_turns SET deadline = clock_timestamp() WHERE request_id = '{crashed}'")
    # Publish can cause the timeout transition. The closed status must commit it.
    assert run("publish", **crash_key) == {"status": "closed"}
    assert sql("-c", f"SELECT first_seq, last_seq FROM chat_frame_turns WHERE request_id = '{crashed}'") == "33|33"
    for index in range(4):
        run("ask", thread=thread, request=str(uuid4()), question=f"Later question {index}?")
    first_page = assert_page(run("replay", thread=thread, reply=12), 0, 32, 41, 12)
    second_page = assert_page(run("replay", thread=thread, after=32, reply=13), 32, 41, 41, 13)
    assert second_page[0]["code"] == "turn_timeout" and second_page[0]["request_id"] == crashed
    assert seqs(first_page + second_page) == list(range(1, 42))
    assert_page(run("replay", thread=thread, after=41), 41, 41, 41, 9)
    print("PASS disconnect pagination across timeout, expired slots and concurrent-era frames")

    assert run("replay", thread=thread, token=PEER_TOKEN) == {"error": "thread_not_found"}
    assert run("publish", **key, token=PEER_TOKEN) == {"status": "closed"}
    assert run("replay", thread=thread, token=OTHER_TOKEN, project=2) == {"error": "thread_not_found"}
    assert run("publish", **key, token=OTHER_TOKEN, project=2) == {"status": "closed"}
    assert run("publish", **key, token=str(uuid4())) == {"error": "unauthenticated"}
    assert sql("-c", """
        SELECT has_table_privilege('bind_api', 'public.chat_frames', 'SELECT,INSERT,UPDATE,DELETE'),
               has_function_privilege('bind_api', 'public.chat_frames_purge(integer)', 'EXECUTE'),
               has_function_privilege('bind_api', 'public.chat_frames_allocate(bigint,uuid,uuid,integer)', 'EXECUTE')
    """) == "f|f|f"

    stale_key = dict(thread=thread, request=str(uuid4()), attempt=str(uuid4()))
    run("ask", thread=thread, request=stale_key["request"])
    assert run("claim", **stale_key) == {"status": "claimed", "epoch": 0}
    append_deletion(sql, "record_ids")
    assert run("publish", **stale_key) == {"status": "closed"}
    assert run("publish", **key) == {"status": "closed"}
    page = assert_page(run("replay", thread=thread, after=8), 8, 40, 44, 9)
    assert sum(frame.get("status") == "expired" for frame in page) == 15
    stale = assert_page(run("replay", thread=thread, after=43), 43, 44, 44, 9)
    assert stale[0]["code"] == "authority_changed"
    assert sql("-c", "SET ROLE bind_worker; SELECT public.chat_frames_purge(10)") == "10"
    assert sql("-c", "SET ROLE bind_worker; SELECT public.chat_frames_purge(10)") == "5"
    assert sql("-c", "SELECT count(*) FROM chat_frames WHERE slot = 'content' AND payload IS NOT NULL") == "0"

    sql("-c", f"DELETE FROM chat_messages WHERE request_id = '{expiry_ask}'")
    assert sql("-c", f"SELECT count(*) FROM chat_frames WHERE request_id = '{expiry_ask}'") == "0"
    assert run("replay", thread=thread, after=22) == {"error": "thread_not_found"}

    cold = str(uuid4())
    cold_thread = run("ask", request=cold)[0]["thread_id"]
    sql("-c", f"UPDATE chat_frame_turns SET deadline = clock_timestamp() WHERE request_id = '{cold}'")
    expired_unclaimed, = assert_page(run("replay", thread=cold_thread, after=2), 2, 3, 3, 9)
    assert expired_unclaimed["code"] == "turn_timeout"
    assert run("claim", thread=cold_thread, request=cold, attempt=str(uuid4())) == {"status": "closed"}
    assert_page(run("replay", thread=cold_thread, after=3), 3, 3, 3, 9)
    expired_source = dict(thread=cold_thread, request=str(uuid4()), attempt=str(uuid4()))
    run("ask", thread=cold_thread, request=expired_source["request"])
    assert run("claim", **expired_source) == {"status": "claimed", "epoch": 1}
    assert run("publish", **expired_source, epoch=1, expires_ns=1) == {"status": "closed"}
    source_failure, = assert_page(run("replay", thread=cold_thread, after=5), 5, 6, 6, 9)
    assert source_failure["code"] == "source_expired"

    other_session = dict(token=OTHER_TOKEN, project=2)
    other_thread = run("ask", request=str(uuid4()), **other_session)[0]["thread_id"]
    append_deletion(sql, "actor", project=2, org=OTHER_ORG, value_digest="a" * 64)
    assert run("replay", thread=other_thread, **other_session) == {"error": "access_revoked"}

    append_deletion(sql, "project")
    assert run("replay", thread=thread) == {"error": "access_revoked"}
    assert run("publish", **key) == {"error": "access_revoked"}
    print("PASS denied foreign, unauthenticated and deleted authority; epoch invalidation, purge and ask cascade")


def main():
    with TemporaryDirectory(prefix="bind-chat-frames-") as directory:
        work = Path(directory)
        binary = build(work)
        with database(work) as (url, sql):
            provision(sql)
            verify(binary, url, sql)


if __name__ == "__main__":
    main()
