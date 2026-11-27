#!/usr/bin/env python3
"""Exercise an opted-in native chat listener with real stores and a loopback model."""

from datetime import datetime, timezone
import json
import os
from pathlib import Path
import runpy
import shutil
import subprocess
import sys
from tempfile import TemporaryDirectory
from threading import Event
from uuid import uuid4

from verify import (
    FRAMES, MIGRATIONS, ROOT, api_environment, append, ask, call_api, chat_api, cookie, error,
    open_port, recv, resume, send, socket,
)


TURN = runpy.run_path(str(Path(__file__).resolve().parents[1] / "turn/fixture/verify.py"))
QUERY = TURN["QUERY"]
PROJECT, ORG, USER, TOKEN = (TURN[key] for key in ("PROJECT", "ORG", "USER", "SESSION_TOKEN"))


def build(work, port):
    source = work / "source"
    source.mkdir()
    for path in ("lib", "native", "services"):
        if sys.platform == "darwin":
            subprocess.run(["cp", "-cR", ROOT / path, source], check=True)
        else:
            shutil.copytree(ROOT / path, source / path,
                            ignore=shutil.ignore_patterns(".mesh", "target", "__pycache__"))
    (source / "vendor").symlink_to(ROOT / "vendor")
    client = source / "lib/llm/client/llm_client.mpl"
    external = '"https://us.openrouter.ai/api/v1/chat/completions"'
    original = client.read_text()
    assert original.count(external) == 1
    client.unlink()
    client.write_text(original.replace(external, f'"http://127.0.0.1:{port}/api/v1/chat/completions"'))
    api = work / "api"
    subprocess.run([os.environ.get("MESHC", "meshc"), "build", source / "services/api", "-o", api],
                   check=True, timeout=180)
    return api


def provision(sql, ch):
    QUERY["seed"](ch, sql)
    TURN["prepare"](sql, ch)
    sql("-c", "CREATE ROLE bind_gateway NOSUPERUSER NOBYPASSRLS")
    for name in ("chat_ask_admission", "project_deletion_requests", "project_model_processing"):
        file, = MIGRATIONS.glob(f"*_{name}.up.sql")
        sql("-1", "-f", file)
    sql("-1", "-f", FRAMES)
    # A login with only the metering functions, separate from the API and worker logins.
    sql("-c", f"""
        CREATE ROLE local_chat_meter LOGIN NOSUPERUSER NOBYPASSRLS;
        GRANT EXECUTE ON FUNCTION public.llm_reserve(bigint,uuid,integer,text,text,text,integer,bigint),
          public.llm_finalize(bigint,uuid,integer,text,bigint,text,integer,integer,integer,integer,integer,integer,text)
          TO local_chat_meter;
        INSERT INTO loader_raw_snapshots(version, projects)
        SELECT version + 1, jsonb_set(projects, ARRAY['{PROJECT}', 'logs_retention_days'], '1')
        FROM loader_raw_snapshots ORDER BY version DESC LIMIT 1;
        UPDATE memberships SET role='owner' WHERE (org_id, user_id)=('{ORG}','{USER}');
    """)
    ch.execute("GRANT bind_dash_role TO bind_dash")
    ch.execute("ALTER USER bind_dash IDENTIFIED BY 'other-local-dash-fixture'")
    expiry_second = int(ch.execute("SELECT toUnixTimestamp(now('UTC')) + 300"))
    source_second = expiry_second - 86_400
    date = datetime.fromtimestamp(source_second, timezone.utc).strftime("%Y-%m-%d %H:%M:%S")
    for project, body in [(PROJECT, "Visible listener sentinel"), (QUERY["FOREIGN"], "Visible foreign sentinel")]:
        row = dict(project_id=int(project), rec_seq=99018, retention_days=30,
                   service="listener", body=body, ts=date + ".987654321")
        ch.execute("INSERT INTO bind.logs FORMAT JSONEachRow\n" + json.dumps(row), user="logs_seed")
    return source_second * 10**9 + 987_654_321, expiry_second * 10**9


def configure(work, url, endpoint):
    credentials = work / "credentials"
    credentials.mkdir(mode=0o700)
    for name, secret in {
        "openrouter_api_key": "turn-fixture-credential",
        "clickhouse_chat_password": QUERY["PASSWORD"],
        "clickhouse_dash_password": "other-local-dash-fixture",
        "chat_meter_database_url": url.replace("//postgres@", "//local_chat_meter@"),
    }.items():
        path = credentials / name
        path.touch(mode=0o600)
        path.write_text(secret + "\n")
    return dict(CREDENTIALS_DIRECTORY=str(credentials), BIND_LOGS_CLICKHOUSE_URL=endpoint,
                BIND_LOGS_CLICKHOUSE_PASSWORD_FILE=str(credentials / "clickhouse_dash_password"),
                BIND_CHAT_EXECUTION="1", BIND_CHAT_FAST_MODEL="deepseek/deepseek-v4.1-flash-1017",
                BIND_CHAT_STRONG_MODEL="openai/gpt-6.2-sol", BIND_CHAT_FAST_ENDPOINTS="fixture/us",
                BIND_CHAT_STRONG_ENDPOINTS="fixture/us", BIND_CHAT_FAST_RESERVED_NUSD="100",
                BIND_CHAT_STRONG_RESERVED_NUSD="200")


def startup_denied(work, api, url, environment, message):
    result = subprocess.run([api], env=api_environment(work, url, open_port(), open_port(), True) | environment,
                            capture_output=True, text=True, timeout=8)
    assert result.returncode != 0 and message in result.stderr, (result.returncode, result.stdout, result.stderr)


def turn_frames(ws, thread, request, first, reply_to):
    frames = []
    while not frames or frames[-1]["kind"] != "done":
        frame = recv(ws)
        assert (frame["thread_id"], frame["request_id"], frame["seq"], frame["reply_to"]) == (
            thread, request, first + len(frames), reply_to), frame
        frames.append(frame)
    return frames


def replay_page(ws, thread, after, reply_to):
    send(ws, resume(thread, after, reply_to))
    frames = []
    while True:
        frame = recv(ws)
        assert frame["reply_to"] == reply_to and frame["thread_id"] == thread, frame
        if frame.get("status") == "replayed":
            assert frame["seq"] == 0 and frame["next_seq"] == after + len(frames), frame
            assert frame["has_more"] == (frame["next_seq"] < frame["head_seq"]), frame
            return frames, frame
        assert frame["seq"] == after + len(frames) + 1, frame
        frames.append(frame)


def processing(sql, revision, enabled):
    sql("-c", f"""
        SET LOCAL ROLE bind_api;
        SET LOCAL bind.org_id = '{ORG}';
        SET LOCAL bind.user_id = '{USER}';
        SET LOCAL bind.project_id = '{PROJECT}';
        SELECT public.project_model_processing_set({PROJECT}, {revision}, {str(enabled).lower()});
    """)


def verify(port, http, sql, server, reads, source_ns, expires_ns):
    reached, release = Event(), Event()
    request = str(uuid4())
    search = TURN["tool"]("search_logs", {"time": {"from_ns": str(source_ns),
                           "until_ns": str(source_ns + 1)}, "text": "visible"})
    preview = TURN["tool"]("preview_item", {"item": TURN["DISPATCH"]["NOTE"]})
    search["id"], preview["id"] = "native_search", "native_preview"
    update = TURN["tool"]("update_item", {"item_id": "itm_Note", "patch": {"title": "Reviewed note"}})
    update["id"] = "native_update"
    guarded_results = []

    def model_held(model_request):
        assert model_request["provider"] == {
            "only": ["fixture/us"], "zdr": True, "data_collection": "deny",
            "require_parameters": True, "allow_fallbacks": False,
        }, model_request["provider"]
        assert TURN["SECRET"] not in json.dumps(model_request)
        assert "Count visible logs." in json.dumps(model_request)
        assert sql("-c", f"SELECT (attempt IS NOT NULL)::text FROM chat_frame_turns WHERE request_id='{request}'") == "true"
        reached.set()
        assert release.wait(12)
        return [search, preview, update]

    def final_prose(model_request):
        messages = TURN["messages"](model_request, "tool")
        logs, item, change = [json.loads(message["content"])["data"] for message in messages]
        assert [row["body"] for row in logs["rows"]] == ["Visible listener sentinel"], logs
        assert item["code"] == "preview_valid" and change == {"status": "pending_confirmation"}, (item, change)
        guarded_results.append(item["result_id"])
        return "The visible logs were checked."

    server.script = [model_held, final_prose]
    question = "Count visible logs. " + TURN["SECRET"]
    try:
        with socket(port, TOKEN, PROJECT) as original:
            receipt = append(original, ask(request, text=question, seq=11))
            thread = receipt["thread_id"]
            assert receipt["seq"] == 2 and reached.wait(10), (
                server.errors, server.connections,
                sql("-c", f"SELECT first_seq, last_seq FROM chat_frame_turns WHERE request_id='{request}'"))
            assert sql("-c", f"SELECT count(*) FROM chat_frames WHERE request_id='{request}'") == "2"
            # The live socket still accepts confirmation while the provider is held.
            send(original, dict(kind="confirm", seq=12, thread_id=thread, action_id=str(uuid4())))
            error(original, "no_pending_action", 12)
            send(original, dict(kind="cancel", seq=13, thread_id=thread, turn_id=request))
            error(original, "no_active_turn", 13)
            with socket(port, TOKEN, PROJECT) as retry:
                assert append(retry, ask(request, text=question, seq=21))["seq"] == 2
                empty, control = replay_page(retry, thread, 2, 22)
                assert not empty and control["head_seq"] == 2
                release.set()
                live = turn_frames(original, thread, request, 3, 11)
                assert [frame["kind"] for frame in live] == ["item", "action", "text", "done"], live
                item_id = sql("-c", f"SELECT preview_id FROM chat_result_calls WHERE turn_id='{request}'")
                assert live[0] == dict(kind="item", seq=3, reply_to=11, request_id=request,
                                       thread_id=thread, result_id="r1", item_id=item_id), live[0]
                assert guarded_results == ["r1"]
                path = f"/v1/projects/{PROJECT}/chat/threads/{thread}/results/r1"
                status, _, body = call_api(http, "GET", path, cookie=cookie(TOKEN))
                assert status == 200 and json.loads(body)["kind"] == "preview", (status, body)
                assert live[2]["text"] == "The visible logs were checked." and live[3]["outcome"] == "complete", live
                replayed, control = replay_page(retry, thread, 2, 23)
                assert replayed == [frame | {"reply_to": 23} for frame in live] and control["head_seq"] == 6
                send(retry, dict(kind="confirm", seq=24, thread_id=thread, action_id=live[1]["action_id"]))
                applied = recv(retry)
                assert applied == dict(kind="action", status="applied", seq=0, reply_to=24, thread_id=thread,
                                       action_id=live[1]["action_id"], action_kind="update_item",
                                       target_id="itm_Note", version="2"), applied
    finally:
        release.set()
    with socket(port, TOKEN, PROJECT) as retry:
        assert append(retry, ask(request, text=question, seq=25))["seq"] == 2
        recovered = turn_frames(retry, thread, request, 3, 25)
        assert recovered == [frame | {"reply_to": 25} for frame in live], recovered
    assert reads and all(user == "bind_chat" and params["SQL_bind_project"] == PROJECT
                         and params["readonly"] == "1" and status == 200
                         for _, params, user, status in reads), reads
    assert len(server.requests) == 2 and server.connections == 2 and not server.errors, server.errors
    assert sql("-c", f"SELECT count(*) FROM llm_calls WHERE run_id='{request}' AND status='ok'") == "2"
    assert sql("-c", f"SELECT count(*) FROM chat_messages WHERE request_id='{request}'") == "1"
    lease = int(sql("-c", f"SELECT expires_ns FROM chat_frame_turns WHERE request_id='{request}'"))
    assert lease == expires_ns, (lease, expires_ns)
    print("PASS committed native ask, guarded provider, scoped ClickHouse, checked item/text, replay and confirmation",
          flush=True)

    denied_request = str(uuid4())
    processing(sql, 0, False)
    read_count = len(reads)
    with socket(port, TOKEN, PROJECT) as ws:
        receipt = append(ws, ask(denied_request, text="This project has opted out.", seq=31))
        denied = turn_frames(ws, receipt["thread_id"], denied_request, 3, 31)
        assert len(denied) == 1 and denied[0]["outcome"] == "failed", denied
        send(ws, dict(kind="cancel", seq=32, thread_id=receipt["thread_id"], turn_id=denied_request))
        error(ws, "no_active_turn", 32)
    assert len(reads) == read_count and server.connections == 2
    assert sql("-c", f"SELECT status FROM llm_calls WHERE run_id='{denied_request}'") == "guard_blocked"
    print("PASS current project opt-out gives one durable terminal frame and zero new provider or tool reads",
          flush=True)


def main():
    with TemporaryDirectory(prefix="bind-chat-listener-execution-") as directory, TURN["provider"]() as server:
        work = Path(directory)
        api = build(work, server.server_port)
        with QUERY["postgres"](work) as (url, sql), QUERY["clickhouse"]() as ch:
            print(f"PostgreSQL {sql('-c', 'SHOW server_version')} / ClickHouse {ch.execute('SELECT version()')}",
                  flush=True)
            source_ns, expires_ns = provision(sql, ch)
            with QUERY["traced_clickhouse"](ch) as (endpoint, reads, _):
                env = configure(work, url, endpoint)
                startup_denied(work, api, url, env | {"BIND_CHAT_STRONG_ENDPOINTS": ""},
                               "invalid chat route for BIND_CHAT_STRONG")
                api_login = work / "wrong-meter"
                api_login.write_text(url.replace("//postgres@", "//bind_api@"))
                startup_denied(work, api, url, env | {"BIND_CHAT_METER_DATABASE_URL_FILE": str(api_login)},
                               "chat metering requires its own database credential")
                with chat_api(work, api, url, assembled=True, environment=env) as (port, http):
                    verify(port, http, sql, server, reads, source_ns, expires_ns)
    print("PASS stopped fixture processes and removed disposable build and database resources", flush=True)


if __name__ == "__main__":
    main()
