#!/usr/bin/env python3
"""Run T7.1 against the pinned Mesh WebSocket runtime and disposable PostgreSQL."""

from concurrent.futures import ThreadPoolExecutor
from contextlib import contextmanager
import json
import os
from pathlib import Path
import subprocess
import sys
from tempfile import TemporaryDirectory
from uuid import uuid4

from websockets.exceptions import ConnectionClosed
from websockets.sync.client import connect

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[3]
sys.path.insert(0, str(ROOT))
from lib.magiclink.tests.verify_http import (  # noqa: E402
    MIGRATIONS, ORIGIN, TEMPLATE, USER_ID, call_api, database, digest, open_port, wait_for_fixture,
)
sys.path.insert(0, str(ROOT / "services/api/tests"))
from verify_logs import provision_logs_authority  # noqa: E402

PROJECT, FOREIGN, DELETED = 1, 2, 3
ORG, OTHER_ORG = str(uuid4()), str(uuid4())
PEER, OUTSIDER = str(uuid4()), str(uuid4())
OWNER_TOKEN, SECOND_TOKEN, PEER_TOKEN, OTHER_TOKEN = (uuid4().hex * 2 for _ in range(4))
CHAT = MIGRATIONS / "20261127023517_chat_threads"
ADMISSION = MIGRATIONS / "20261127093020_chat_ask_admission"
FRAMES = MIGRATIONS / "20261127102823_chat_frames.up.sql"
QUESTION = "How many refunds? ' \\ café\nline\t🧪"


def cookie(token):
    return f"__Host-bind_session={token}"


def migrate_admission(sql):
    sql("-c", "CREATE ROLE bind_migrator NOSUPERUSER NOBYPASSRLS; "
        "GRANT USAGE, CREATE ON SCHEMA public TO bind_migrator")
    for step in ("up", "down", "up"):
        sql("-1", "-c", "SET LOCAL ROLE bind_migrator", "-f", ADMISSION.with_suffix(f".{step}.sql"))


def provision(sql, *, admission=True):
    sql("-c", "CREATE ROLE bind_api LOGIN NOSUPERUSER NOBYPASSRLS")
    for name in ("projects_and_ingest", "audit_log", "github_oauth", "membership_discovery"):
        migration, = MIGRATIONS.glob(f"*_{name}.up.sql")
        sql("-1", "-f", migration)
    provision_logs_authority(sql)
    sql("-1", "-f", CHAT.with_suffix(".up.sql"))
    sql("-1", "-f", CHAT.with_suffix(".down.sql"))
    sql("-1", "-f", CHAT.with_suffix(".up.sql"))
    if admission:
        migrate_admission(sql)
    result_store, = MIGRATIONS.glob("*_chat_result_store.up.sql")
    sql("-1", "-f", result_store, "-f", FRAMES)
    for name in ("dashboard_revisions", "dashboard_save_authority", "alert_rules", "notification_outbox",
                 "notification_channel_authority", "chat_pending_actions"):
        migration, = MIGRATIONS.glob(f"*_{name}.up.sql")
        sql("-1", "-f", migration)
    sql("-c", f"""
        GRANT SELECT, UPDATE (last_seen_at) ON public.sessions TO bind_api;
        GRANT SELECT ON public.memberships, public.projects TO bind_api;
        INSERT INTO public.users (id) VALUES ('{PEER}'), ('{OUTSIDER}');
        INSERT INTO public.organizations (id, slug, name) VALUES
            ('{ORG}', 'owner', 'Owner'), ('{OTHER_ORG}', 'other', 'Other');
        INSERT INTO public.memberships (org_id, user_id, role) VALUES
            ('{ORG}', '{USER_ID}', 'member'), ('{ORG}', '{PEER}', 'member'),
            ('{OTHER_ORG}', '{OUTSIDER}', 'member');
        INSERT INTO public.projects (org_id, slug, name, access) VALUES
            ('{ORG}', 'first', 'First', 'org'), ('{OTHER_ORG}', 'second', 'Second', 'org'),
            ('{ORG}', 'removed', 'Removed', 'org');
        INSERT INTO public.sessions (token_hash, user_id) VALUES
            (decode('{digest(OWNER_TOKEN)}', 'hex'), '{USER_ID}'),
            (decode('{digest(SECOND_TOKEN)}', 'hex'), '{USER_ID}'),
            (decode('{digest(PEER_TOKEN)}', 'hex'), '{PEER}'),
            (decode('{digest(OTHER_TOKEN)}', 'hex'), '{OUTSIDER}');
    """)


def api_environment(work, url, port, http, assembled):
    database_url = url.replace("postgres@127", "bind_api@127")
    env = {key: value for key, value in os.environ.items() if not key.startswith("BIND_")}
    if assembled:
        token = work / "fake-postmark-token"
        token.write_text("unused-fixture-token\n")
        env.update(BIND_AUTH_DATABASE_URL=database_url, HTTP_PORT=str(http), BIND_CHAT_WS_PORT=str(port),
                   BIND_APP_ORIGIN=ORIGIN, BIND_PUBLIC_DAILY_BYTE_CAP="1048576",
                   BIND_AUTH_EMAIL_TEMPLATE=str(TEMPLATE), BIND_AUTH_EMAIL_SENDER="login@bind.example",
                   BIND_AUTH_SUPPORT_EMAIL="support@bind.example",
                   BIND_AUTH_POSTMARK_ENDPOINT="http://127.0.0.1:1/email",
                   BIND_AUTH_POSTMARK_TOKEN_FILE=str(token))
    else:
        env.update(DATABASE_URL=database_url, CHAT_WS_PORT=str(port), CHAT_HTTP_PORT=str(http))
    return env


@contextmanager
def chat_api(work, binary, url, *, assembled=False, environment=None):
    port, http = open_port(), open_port()
    while port == http:
        http = open_port()
    env = api_environment(work, url, port, http, assembled) | (environment or {})
    log = work / f"api-{port}.log"
    with log.open("w") as output, subprocess.Popen(
        [binary], env=env, stdout=output, stderr=subprocess.STDOUT,
    ) as process:
        try:
            wait_for_fixture(process, http)
            yield port, http
        except Exception:
            print(log.read_text(), file=sys.stderr)
            raise
        finally:
            if process.poll() is None:
                process.terminate()
                try:
                    process.wait(timeout=5)
                except subprocess.TimeoutExpired:
                    process.kill()
                    process.wait(timeout=5)


def socket(port, token=OWNER_TOKEN, project=PROJECT, *, origin=ORIGIN, headers=(), path=None):
    if token:
        headers = [("Cookie", cookie(token)), *headers]
    return connect(
        f"ws://127.0.0.1:{port}" + (path or f"/v1/ws/chat/{project}"),
        origin=origin, additional_headers=headers, compression=None,
        open_timeout=3, close_timeout=2, max_size=65536,
    )


def closed(ws, code):
    try:
        ws.recv(timeout=3)
    except ConnectionClosed as error:
        assert error.rcvd and error.rcvd.code == code, error
    else:
        raise AssertionError(f"expected close {code}")


def recv(ws):
    raw = ws.recv(timeout=4)
    assert isinstance(raw, str) and len(raw.encode()) <= 65_536, raw
    frame = json.loads(raw)
    assert frame["kind"] in {"status", "done", "error", "text", "result", "item", "action"}
    assert isinstance(frame["seq"], int) and isinstance(frame["reply_to"], int)
    return frame


def ask(request, thread=None, text=QUESTION, seq=1):
    return dict(kind="ask", seq=seq, thread_id=thread, request_id=request, text=text)


def resume(thread, after=0, seq=2):
    return dict(kind="resume", seq=seq, thread_id=thread, after_seq=after)


def send(ws, frame):
    ws.send(json.dumps(frame, ensure_ascii=False))


def append(ws, command):
    send(ws, command)
    status, done = recv(ws), recv(ws)
    assert status == dict(kind="status", status="stored", seq=done["seq"] - 1,
                          reply_to=command["seq"], thread_id=done["thread_id"], request_id=command["request_id"],
                          text=command["text"]), status
    assert done == dict(kind="done", outcome="stored", seq=done["seq"], reply_to=command["seq"],
                        thread_id=done["thread_id"], request_id=command["request_id"]), done
    return done


def error(ws, code, reply_to=0):
    frame = recv(ws)
    assert frame == dict(kind="error", seq=0, reply_to=reply_to, code=code), frame


def age_recent_asks(sql):
    sql("-c", "UPDATE chat_ask_admissions SET admitted_at = admitted_at - interval '11 minutes' "
        "WHERE admitted_at > now() - interval '10 minutes'")


def replay(ws, thread, cursor):
    command = resume(thread, cursor)
    send(ws, command)
    frames = []
    while len(frames) <= 32:
        frame = recv(ws)
        assert frame["reply_to"] == command["seq"] and frame["thread_id"] == thread, frame
        if frame["seq"] == 0:
            assert frame["kind"] == "status" and frame["status"] == "replayed", frame
            assert frame["next_seq"] == cursor + len(frames), frame
            assert frame["has_more"] == (frame["next_seq"] < frame["head_seq"]), frame
            return frames, frame
        assert frame["seq"] == cursor + len(frames) + 1, frame
        frames.append(frame)
    raise AssertionError("replay exceeded its page limit")


def context(http, thread, token=OWNER_TOKEN, project=PROJECT):
    status, _, body = call_api(http, "GET", f"/context/{project}/{thread}", cookie=cookie(token))
    return status, json.loads(body)


def create(port, sql, initial):
    for options in (
        {"token": None}, {"token": OTHER_TOKEN}, {"project": FOREIGN}, {"origin": "https://elsewhere.example"},
        {"headers": [("Origin", ORIGIN)]}, {"headers": [("Cookie", cookie(OWNER_TOKEN))]},
        {"path": "/v1/ws/chat/01"}, {"path": f"/v1/ws/chat/{PROJECT}?project_id={FOREIGN}"},
    ):
        with socket(port, **options) as ws:
            closed(ws, 1008)
    with socket(port) as ws:
        ws.send(json.dumps(initial).encode())
        closed(ws, 1003)
    assert sql("-c", "SELECT count(*) FROM public.chat_threads") == "0"

    with socket(port) as ws:
        raw = json.dumps(initial)
        for invalid in (
            "{", "[]", raw.replace('"ask"', '"tool"'), raw.replace('"seq": 1', '"seq": 1.0'),
            raw[:-1] + ', "project_id": 2}', raw[:-1] + ', "kind": "ask"}',
            raw[:-1] + ', "k\\u0069nd": "ask"}',
        ):
            ws.send(invalid)
            error(ws, "invalid_frame")
        for text in ("   ", "\0", "é" * 3001):
            send(ws, initial | {"text": text})
            error(ws, "invalid_question")
        ws.send(raw + " " * (65537 - len(raw)))
        error(ws, "frame_too_large")
        ws.send(raw + " " * (65536 - len(raw)))
        status, done = recv(ws), recv(ws)
        assert status["text"] == QUESTION and status["seq"] == 1 and done["seq"] == 2
        assert done["outcome"] == "stored" and status["request_id"] == initial["request_id"]
        print("PASS strict upgrade admission, closed JSON and text-only WebSocket, exact 64 KiB boundary")
        return done["thread_id"]


def verify(port, http, sql, thread, initial):
    with socket(port) as ws:
        retry = append(ws, initial | {"seq": 10})
        assert retry["thread_id"] == thread and retry["seq"] == 2
        frames, page = replay(ws, thread, 0)
        assert [frame["kind"] for frame in frames] == ["status", "done"] and frames[0]["text"] == QUESTION
        assert page["head_seq"] == 2 and not page["has_more"]
        assert [f["kind"] for f in replay(ws, thread, 1)[0]] == ["done"]
        assert replay(ws, thread, 2)[0] == []
        send(ws, resume(thread, 3))
        error(ws, "invalid_cursor", 2)
        send(ws, initial | {"text": "different", "seq": 3})
        error(ws, "request_conflict", 3)
        for kind, key, code in (("confirm", "action_id", "no_pending_action"),
                                ("cancel", "turn_id", "no_active_turn")):
            send(ws, {"kind": kind, "seq": 4, "thread_id": thread, key: initial["request_id"]})
            error(ws, code, 4)
    assert sql("-c", "SELECT count(*) FROM public.chat_threads") == "1"
    assert sql("-c", "SELECT count(*) FROM public.chat_messages") == "1"
    assert context(http, thread) == (200, [{"ordinal": 1, "text": QUESTION}])
    print("PASS initial ask retry and full or partial replay after connection and server process restart")

    for token, project in ((OTHER_TOKEN, FOREIGN), (PEER_TOKEN, PROJECT)):
        with socket(port, token, project) as ws:
            send(ws, resume(thread))
            error(ws, "thread_not_found", 2)
            send(ws, ask(str(uuid4()), thread))
            error(ws, "thread_not_found", 1)
        assert context(http, thread, token, project) == (404, None)
    for settings, count in (
        ("", 0), (f"SET LOCAL bind.project_id = '{PROJECT}';", 0),
        (f"SET LOCAL bind.user_id = '{USER_ID}'; SET LOCAL bind.project_id = '{FOREIGN}';", 0),
        (f"SET LOCAL bind.user_id = '{PEER}'; SET LOCAL bind.project_id = '{PROJECT}';", 0),
        (f"SET LOCAL bind.user_id = '{USER_ID}'; SET LOCAL bind.project_id = '{PROJECT}';", 1),
    ):
        result = sql("-c", "BEGIN; SET LOCAL ROLE bind_api; " + settings +
                     "SELECT (SELECT count(*) FROM chat_threads), (SELECT count(*) FROM chat_messages); ROLLBACK")
        assert result == f"{count}|{count}", result
    sql("-c", f"""
        BEGIN;
        SET LOCAL ROLE bind_api;
        SET LOCAL bind.user_id = '{OUTSIDER}';
        SET LOCAL bind.project_id = '{FOREIGN}';
        DO $test$
        BEGIN
            INSERT INTO public.chat_messages (project_id, user_id, thread_id, ordinal, request_id, content)
            VALUES ({PROJECT}, '{USER_ID}', '{thread}', 2, gen_random_uuid(), 'wrong scope');
            RAISE EXCEPTION 'chat row-level security allowed a cross-scope insert';
        EXCEPTION WHEN insufficient_privilege THEN
            NULL;
        END
        $test$;
        ROLLBACK;
    """)
    print("PASS foreign tenant and same-project peer cannot replay, load context, or append, with forced RLS")

    def append_on_new_socket(token, command):
        with socket(port, token) as ws:
            return append(ws, command)["seq"]

    same = ask(str(uuid4()), thread, "one concurrent question")
    with ThreadPoolExecutor(max_workers=2) as executor:
        results = [executor.submit(append_on_new_socket, token, same) for token in (OWNER_TOKEN, SECOND_TOKEN)]
        assert [result.result() for result in results] == [4, 4]
        distinct = [executor.submit(append_on_new_socket, token, ask(str(uuid4()), thread, "parallel"))
                    for token in (OWNER_TOKEN, SECOND_TOKEN)]
        assert sorted(result.result() for result in distinct) == [6, 8]

    with socket(port) as ws:
        for n in range(5, 29):
            if n == 21:
                age_recent_asks(sql)
            assert append(ws, ask(str(uuid4()), thread, "small"))["seq"] == n * 2
        response, messages = context(http, thread)
        assert response == 200 and [message["ordinal"] for message in messages] == list(range(5, 29))
        for n in range(29, 31):
            assert append(ws, ask(str(uuid4()), thread, "é" * 1500))["seq"] == n * 2
        status, messages = context(http, thread)
        assert status == 200 and [message["ordinal"] for message in messages] == [29, 30]
        assert sum(len(message["text"].encode()) for message in messages) == 6000
        first, page = replay(ws, thread, 0)
        assert len(first) == 32 and page["next_seq"] == 32 and page["head_seq"] == 60 and page["has_more"]
        rest, page = replay(ws, thread, page["next_seq"])
        assert len(rest) == 28 and page["next_seq"] == 60 and not page["has_more"]
        print("PASS concurrent append idempotency, 32-frame pages, and 24-message / 6,000-byte recent context")

        sql("-c", f"DELETE FROM public.memberships WHERE org_id = '{ORG}' AND user_id = '{USER_ID}'")
        send(ws, resume(thread))
        closed(ws, 1008)
    assert sql("-c", "SELECT count(*) FROM public.chat_messages") == "30"
    with socket(port, token=OTHER_TOKEN, project=FOREIGN) as ws:
        foreign = append(ws, initial)
        assert foreign["thread_id"] != thread and foreign["seq"] == 2
        sql("-c", f"DELETE FROM public.sessions WHERE token_hash = decode('{digest(OTHER_TOKEN)}', 'hex')")
        send(ws, resume(foreign["thread_id"]))
        closed(ws, 1008)
    print("PASS established sockets honor membership and session revocation and creation keys stay scoped")


def verify_thread_cap(port, sql):
    age_recent_asks(sql)
    full = "é" * 3000
    first = ask(str(uuid4()), text=full)
    with socket(port, SECOND_TOKEN) as ws:
        thread = append(ws, first)["thread_id"]
        for ordinal in range(2, 101):
            if ordinal % 20 == 1:
                age_recent_asks(sql)
            assert append(ws, ask(str(uuid4()), thread, full))["seq"] == ordinal * 2
        age_recent_asks(sql)
        charged = sql("-c", "SELECT count(*) FROM chat_ask_admissions")
        send(ws, ask(str(uuid4()), thread, "over the cap"))
        error(ws, "thread_limit", 1)
        assert append(ws, first)["seq"] == 2
        assert sql("-c", "SELECT count(*) FROM chat_ask_admissions") == charged
    assert sql("-c", f"SELECT message_count, content_bytes FROM chat_threads WHERE id = '{thread}'") == "100|600000"
    sql("-c", f"DELETE FROM public.chat_threads WHERE id = '{thread}'")
    assert sql("-c", f"SELECT count(*) FROM chat_messages WHERE thread_id = '{thread}'") == "0"
    print("PASS durable 600,000-byte thread cap, retry at capacity, and scoped cascade")


def verify_answer_replay(port, sql):
    first = ask(str(uuid4()), text="Saved question")
    with socket(port, PEER_TOKEN) as ws:
        thread = append(ws, first)["thread_id"]
    request = first["request_id"]
    attempt = str(uuid4())
    sql("-c", f"""
        INSERT INTO public.chat_frame_turns (project_id,user_id,thread_id,request_id,deadline)
        VALUES ({PROJECT},'{PEER}','{thread}','{request}',clock_timestamp() + interval '120 seconds');
    """)
    parameters = f"{PROJECT},'{PEER}','{thread}','{request}','{attempt}'"
    authorization = f"""
        BEGIN; SET LOCAL ROLE bind_api;
        SET LOCAL bind.org_id = '{ORG}'; SET LOCAL bind.project_id = '{PROJECT}';
        SET LOCAL bind.user_id = '{PEER}';
    """
    assert sql("-c", authorization + f"SELECT status FROM public.chat_frames_claim({parameters}); COMMIT") == "claimed"
    committed = sql("-c", authorization + f"""
        SELECT status FROM public.chat_frames_publish({parameters}, 0, 'complete',
            '[{{"kind":"text","text":"A stored answer."}}]', NULL);
        COMMIT;
    """)
    assert committed == "committed", committed
    with socket(port, PEER_TOKEN) as ws:
        frames, page = replay(ws, thread, 2)
        assert [(row["seq"], row["kind"]) for row in frames] == [(3, "text"), (4, "done")]
        assert frames[0]["text"] == "A stored answer." and frames[1]["outcome"] == "complete"
        assert page["next_seq"] == 4 and page["head_seq"] == 4
        next_ask = ask(str(uuid4()), thread=thread, text="A later question")
        assert append(ws, next_ask)["seq"] == 6
        assert append(ws, next_ask)["seq"] == 6
        assert sql("-c", f"SELECT count(*) FROM public.chat_frame_turns WHERE thread_id='{thread}'") == "1"
        status, done = replay(ws, thread, 4)[0]
        assert status["text"] == "A later question" and done["outcome"] == "stored"
        assert (status["seq"], done["seq"]) == (5, 6)
        sql("-c", f"UPDATE public.chat_frame_turns SET expires_ns=1 WHERE request_id='{request}'")
        expired, *remaining = replay(ws, thread, 2)[0]
        assert expired == dict(kind="status", status="expired", seq=3, reply_to=2,
                               thread_id=thread, request_id=request), expired
        assert [row["seq"] for row in remaining] == [4, 5, 6]
        send(ws, resume(thread, 9_007_199_254_740_991))
        error(ws, "invalid_cursor", 2)
        send(ws, resume(thread, 9_007_199_254_740_992))
        error(ws, "invalid_frame", 0)
    print("PASS replayed answer frames and accepted later receipt-only asks on the same sequence")


def verify_config(work, api, stock, url):
    http, ws = open_port(), open_port()
    while ws == http:
        ws = open_port()
    env = api_environment(work, url, ws, http, assembled=True)
    for override in ({"BIND_CHAT_WS_PORT": str(http)}, {"BIND_CHAT_WS_PORT": "65536"},
                     {"BIND_INSTALL_WS_PORT": str(ws)}, {"BIND_LOGS_WS_PORT": str(ws)}):
        result = subprocess.run([api], env={**env, **override}, capture_output=True, text=True, timeout=8)
        assert result.returncode == 1 and "BIND_CHAT_WS_PORT must be a private port" in result.stderr, result
    if stock:
        result = subprocess.run([stock], env=env, capture_output=True, text=True, timeout=8)
        assert result.returncode == 1 and "chat requires the strict Mesh WebSocket runtime" in result.stderr, result
    print("PASS assembled API rejects invalid and shared WebSocket listener ports")


def verify_tombstone(port, sql, live_thread):
    with socket(port, project=DELETED) as ws:
        recorded = append(ws, ask(str(uuid4()), text="Disposable question"))
        tombstone = str(uuid4())
        sql("-c", f"""
            BEGIN; SET LOCAL ROLE bind_worker;
            SET LOCAL bind.org_id = '{ORG}';
            SET LOCAL bind.project_id = '{DELETED}';
            SELECT public.deletion_append_request({DELETED}, '{tombstone}', '{{"kind":"project"}}');
            COMMIT;
        """)
        send(ws, resume(recorded["thread_id"]))
        closed(ws, 1008)
    with socket(port, project=DELETED) as ws:
        closed(ws, 1008)
    assert sql("-c", f"SELECT count(*) FROM public.chat_threads WHERE project_id = {DELETED}") == "1"
    sql("-c", f"DELETE FROM public.chat_threads WHERE project_id = {DELETED}")
    with socket(port) as ws:
        frames, progress = replay(ws, live_thread, 0)
        assert frames[0]["text"] == QUESTION and progress["next_seq"] == 2
    print("PASS tombstone closes an established socket and a reconnect without replaying stored text")


def main():
    meshc = os.environ.get("MESHC", "meshc")
    with TemporaryDirectory(prefix="bind-t7-1-") as temp:
        work = Path(temp)
        binary = work / "chat"
        api = work / "api"
        subprocess.run([meshc, "build", HERE / "mesh", "-o", binary], check=True, timeout=150)
        subprocess.run([meshc, "build", ROOT / "services/api", "-o", api], check=True, timeout=150)
        stock_archive = os.environ.get("BIND_STOCK_MESH_RT")
        stock = work / "api-stock" if stock_archive else None
        if stock:
            subprocess.run([meshc, "build", ROOT / "services/api", "-o", stock], check=True, timeout=150,
                           env={**os.environ, "MESH_RT_LIB_PATH": stock_archive})
        with database(work) as (url, sql):
            provision(sql)
            initial = ask(str(uuid4()))
            verify_config(work, api, stock, url)
            with chat_api(work, api, url, assembled=True) as (port, _):
                thread = create(port, sql, initial)
            with chat_api(work, api, url, assembled=True) as (port, _):
                verify_tombstone(port, sql, thread)
            with chat_api(work, binary, url) as (port, http):
                verify_thread_cap(port, sql)
                verify(port, http, sql, thread, initial)
                verify_answer_replay(port, sql)
    print("PASS stopped all Mesh processes and PostgreSQL and removed disposable build and data")


if __name__ == "__main__":
    main()
