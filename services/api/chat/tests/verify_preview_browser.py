#!/usr/bin/env python3
"""Verify frozen T7.4 previews in the built app against the native API and ledger."""

from datetime import datetime, timedelta, timezone
import json
import os
from pathlib import Path
import runpy
import subprocess
from tempfile import TemporaryDirectory
from uuid import uuid4

from verify import FRAMES, ROOT, append, ask, call_api, chat_api, closed, cookie, migrate_admission, open_port, replay, socket
from verify_auth import digest

CHAT = Path(__file__).resolve().parents[1]
LEDGER = runpy.run_path(str(CHAT / "result_store/fixture/verify.py"))
QUERY = runpy.run_path(str(CHAT / "tools/run_query/fixture/verify.py"))
PROJECT, ORG, USER, PEER, FOREIGN, OTHER_THREAD = (
    LEDGER[key] for key in ("PROJECT", "VISIBLE_ORG", "USER_ID", "PEER", "FOREIGN", "OTHER_THREAD")
)
compact = LEDGER["compact"]
QUESTION = "Show the frozen checkout series and total."
ANSWER = "The stored checkout evidence is ready."
PASSWORD = "frozen-preview-fixture"
WIDE = "9007199254740993"


def execute_previews(ch):
    for user, role in (("bind_chat", "bind_chat_role"), ("bind_dash", "bind_dash_role"),
                       ("preview_seed", "bind_admin_role")):
        ch.execute(f"CREATE USER {user} IDENTIFIED BY '{PASSWORD}' DEFAULT ROLE {role}")
    start = datetime.now(timezone.utc).replace(minute=0, second=0, microsecond=0) - timedelta(hours=2)
    stop = start + timedelta(hours=2)
    stamp = "%Y-%m-%d %H:%M:%S"
    rows = []
    for seq, (project, env, amount, hour) in enumerate((
        (PROJECT, "frozen-series", 12, 0), (PROJECT, "frozen-series", 36, 1),
        (PROJECT, "frozen-scalar", int(WIDE), 1), (FOREIGN, "frozen-series", 777, 1),
    ), 1):
        ts = (start + timedelta(hours=hour, minutes=5)).strftime(stamp)
        rows.append(dict(project_id=int(project), event_id=8001, rec_seq=seq, ts=ts, ingest_ts=ts,
                         retention_days=1, env=env, service="checkout", i01=amount))
    ch.execute("INSERT INTO bind.events FORMAT JSONEachRow\n" + "\n".join(map(compact, rows)),
               user="preview_seed", password=PASSWORD)

    def execute(title, primitive, env, statement, measures, config, **query):
        statement += (f"\nFROM bind.events WHERE event_id = 8001 AND env = '{env}'"
                      f" AND ts >= '{start.strftime(stamp)}' AND ts < '{stop.strftime(stamp)}'")
        if primitive == "timeseries":
            statement += "\nGROUP BY period, bucket, g0 ORDER BY bucket, g0"
        result = ch.query_json(statement, user="bind_chat", password=PASSWORD,
                               params=dict(SQL_bind_project=PROJECT, readonly=1, quota_key=PROJECT))
        item = dict(spec_version=1, title=title, primitive=primitive, config=config, layout=dict(w=8, h=4),
                    ownership=dict(origin="user", pinned=True, user_modified=["title"]),
                    provenance=dict(created_by="chat"),
                    query=dict(source=dict(event="evt_Checkout"), measures=measures,
                               filters=[dict(field="env", op="eq", value=env)], **query))
        return item, dict(binding="", compiled_sql=statement, rows=result["data"],
                          duration_ms=round(result["statistics"]["elapsed"] * 1000))

    measure = dict(name="revenue", agg="sum", field="fld_CheckoutAmount")
    window = dict(from_ns=str(int(start.timestamp()) * 10**9), until_ns=str(int(stop.timestamp()) * 10**9))
    series = execute("Frozen checkout revenue", "timeseries", "frozen-series",
                     "SELECT 0 AS period, toStartOfHour(ts) AS bucket, service AS g0, sumOrNull(i01) AS m0",
                     [measure], dict(style="line", y_format="currency_usd"),
                     kind="series", group_by=["service"], time=window | dict(interval="1h"))
    scalar = execute("Frozen checkout total", "metric_tile", "frozen-scalar",
                     "SELECT toString(sumOrNull(i01)) AS m0, toString(count()) AS m1",
                     [measure, dict(name="orders", agg="count")], dict(format="currency_usd", compare="none"),
                     kind="scalar", time=window)
    assert [(row["g0"], int(row["m0"])) for row in series[1]["rows"]] == [("checkout", 12), ("checkout", 36)]
    assert scalar[1]["rows"] == [dict(m0=WIDE, m1="1")]
    expired = series[0] | dict(title="Expired checkout preview"), series[1]
    return [series, scalar, expired]


def publish(sql, ledger, url, thread, request, previews):
    def call(operation, **values):
        settings = dict(operation=operation, database=url.replace("//postgres@", "//bind_api@"),
                        org=ORG, user=USER, project=PROJECT, thread=thread, ask=request) | values
        env = {f"LEDGER_{key.upper()}": str(value) for key, value in settings.items()}
        return json.loads(subprocess.check_output([ledger], env=os.environ | env, timeout=10))

    opened = call("open")
    basis = {key: opened[key] for key in ("cutoff", "registry", "deletion")}
    details = []
    for index, (item, evidence) in enumerate(previews):
        args = basis | dict(index=index, kind="preview", arguments=compact({"item": item}))
        entry = call("reserve", **args)
        assert entry["id"] == f"r{index + 1}" and entry["preview"] and not entry["published"], entry
        publication = call("publish_preview", **args, **entry, item=compact(item), rows=compact([evidence]))
        assert publication is True, publication
        details.append(dict(kind="preview", result_id=entry["id"], preview_id=entry["preview"], item=item,
                            data=dict(results=[evidence], fits_dashboard_limits=True)))

    # Receipt-only asks store their question and receipts. Enroll the fixture
    # turn as verify_confirmation_browser.py does, then claim and publish it.
    sql("-c", f"""
        INSERT INTO chat_frame_turns (project_id,user_id,thread_id,request_id,deadline)
        VALUES ({PROJECT},'{USER}','{thread}','{request}',clock_timestamp() + interval '120 seconds')
    """)
    scope = f"""
        BEGIN; SET LOCAL ROLE bind_api;
        SET LOCAL bind.org_id = '{ORG}'; SET LOCAL bind.project_id = '{PROJECT}';
        SET LOCAL bind.user_id = '{USER}';
    """
    args = f"{PROJECT},'{USER}','{thread}','{request}','{uuid4()}'"
    assert sql("-c", scope + f"SELECT status, deletion_epoch FROM chat_frames_claim({args}); COMMIT") == "claimed|0"
    expiry = int(sql("-c", f"SELECT min(expires_ns) FROM chat_result_payloads WHERE thread_id = '{thread}'"))
    content = [dict(kind="item", result_id=detail["result_id"], item_id=detail["preview_id"]) for detail in details]
    content.append(dict(kind="text", text=ANSWER))
    assert sql("-c", scope + f"""
        SELECT * FROM chat_frames_publish({args}, 0, 'complete', $frames${compact(content)}$frames$, {expiry});
        COMMIT;
    """) == "committed|3|7"
    return details, [dict(kind="status", status="stored", text=QUESTION), dict(kind="done", outcome="stored"),
                     *content, dict(kind="done", outcome="complete")]


def verify_results(sql, http, origin, owner, peer, thread, details):
    sql("-c", f"""
        INSERT INTO chat_threads (project_id,user_id,id,first_request_id) VALUES
            ({PROJECT},'{PEER}','{thread}','{uuid4()}'),
            ({FOREIGN},'{PEER}','{thread}','{uuid4()}')
    """)

    def get(detail, *, project=PROJECT, selected=thread, token=owner, status=200):
        path = f"/v1/projects/{project}/chat/threads/{selected}/results/{detail['result_id']}/previews/{detail['preview_id']}"
        code, headers, body = call_api(http, "GET", path, cookie=cookie(token) if token else None, origin=origin)
        assert code == status, (path, code, body)
        assert headers["cache-control"] == "no-store" and headers["vary"] == "Origin", headers
        assert headers["access-control-allow-origin"] == origin, headers
        return json.loads(body)

    for detail in details:
        assert get(detail) == detail
    series, scalar, expired = details
    missing = get(series | dict(preview_id=str(uuid4())), status=404)
    assert missing["error"]["code"] == "chat_result_not_found"
    for detail, options in (
        (series | dict(preview_id=scalar["preview_id"]), {}),
        (series | dict(preview_id=series["preview_id"].upper()), {}),
        (series | dict(result_id="r01"), {}),
        (series, dict(token=peer)),
        (series, dict(project=FOREIGN, token=peer)),
        (series, dict(selected=OTHER_THREAD)),
    ):
        assert get(detail, **options, status=404) == missing
    assert get(series, token=None, status=401)["error"]["code"] == "unauthenticated"
    # Age just the control payload so the browser can still replay its reference.
    sql("-c", f"""
        UPDATE chat_result_payloads SET published_ns = 1, expires_ns = 86400000000001
        WHERE (project_id, user_id, thread_id, result_number) = ({PROJECT},'{USER}','{thread}',3)
    """)
    assert get(expired, status=404) == missing
    assert get(series) == series and get(scalar) == scalar
    print("PASS exact preview projection, scoped identifiers and expired payload denial before purge", flush=True)


def run_browsers(work, fixture):
    subprocess.run([
        "openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "1", "-subj", "/CN=127.0.0.1",
        "-keyout", work / "browser.key", "-out", work / "browser.crt",
    ], check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=15)
    web = ROOT / "web"
    subprocess.run([
        web / "node_modules/.bin/playwright", "test", "--config", "fixture/chat-preview.playwright.config.ts",
        "--workers", "1", "--output", work / "browser-results",
    ], cwd=web, env={
        **os.environ, "BIND_API_PROXY": "", "VITE_BIND_API_ORIGIN": "", "BIND_CHAT_PREVIEW_BROWSER": compact(fixture),
    }, check=True, timeout=120)


def main():
    with TemporaryDirectory(prefix="bind-chat-preview-browser-") as directory:
        work = Path(directory)
        api = work / "api"
        subprocess.run([os.environ.get("MESHC", "meshc"), "build", ROOT / "services/api", "-o", api],
                       check=True, timeout=150)
        ledger = LEDGER["build_fixture"](work)
        with LEDGER["database"](work) as (url, sql), QUERY["clickhouse"]() as ch:
            LEDGER["setup"](sql)
            migrate_admission(sql)
            sql("-1", "-f", FRAMES)
            print(f"PostgreSQL {sql('-c', 'SHOW server_version')} / ClickHouse {ch.execute('SELECT version()')}", flush=True)
            previews = execute_previews(ch)
            owner, peer = (uuid4().hex * 2 for _ in range(2))
            sql("-c", f"""INSERT INTO sessions (token_hash, user_id) VALUES
                (decode('{digest(owner)}', 'hex'), '{USER}'), (decode('{digest(peer)}', 'hex'), '{PEER}')""")
            credential = work / "clickhouse-credential"
            credential.write_text(PASSWORD)
            origin = f"https://127.0.0.1:{open_port()}"
            with QUERY["traced_clickhouse"](ch) as (endpoint, reads, _):
                with chat_api(work, api, url, assembled=True, environment=dict(
                    BIND_APP_ORIGIN=origin, BIND_LOGS_CLICKHOUSE_URL=endpoint,
                    BIND_LOGS_CLICKHOUSE_PASSWORD_FILE=str(credential),
                )) as (port, http):
                    request = str(uuid4())
                    with socket(port, owner, PROJECT, origin=origin) as ws:
                        thread = append(ws, ask(request, text=QUESTION))["thread_id"]
                    details, transcript = publish(sql, ledger, url, thread, request, previews)
                    with socket(port, owner, PROJECT, origin=origin, headers=[("Origin", origin)]) as ws:
                        closed(ws, 1008)
                    with socket(port, owner, PROJECT, origin=origin) as ws:
                        ws.send(b'{"kind":"resume","seq":2}')
                        closed(ws, 1003)
                    with socket(port, owner, PROJECT, origin=origin) as ws:
                        frames, control = replay(ws, thread, 0)
                        assert frames == [frame | dict(seq=index, reply_to=2, thread_id=thread, request_id=request)
                                          for index, frame in enumerate(transcript, 1)], frames
                        assert control["head_seq"] == len(transcript) and not control["has_more"], control
                    print("PASS native receipt, strict text framing and contiguous replay with reference-only item frames", flush=True)
                    verify_results(sql, http, origin, owner, peer, thread, details)
                    run_browsers(work, dict(work=str(work), origin=origin, cookie=cookie(owner), user=USER,
                                            project=PROJECT, thread=thread, request=request, details=details,
                                            transcript=transcript, http=f"http://127.0.0.1:{http}", ws=f"ws://127.0.0.1:{port}"))
                    assert reads == [], reads
                    assert sql("-c", f"SELECT count(*) FROM chat_result_payloads WHERE thread_id = '{thread}'") == "3"
                    print("PASS zero secondary ClickHouse requests and all three ledger payloads remain stored", flush=True)
    print("PASS stopped the fixtures and removed disposable resources", flush=True)


if __name__ == "__main__":
    main()
