#!/usr/bin/env python3
"""Serve committed ledger results through the assembled API and disposable PostgreSQL."""

from decimal import Decimal
from http.client import HTTPConnection
import json
import os
from pathlib import Path
import subprocess
import sys
from tempfile import TemporaryDirectory
from uuid import uuid4

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "result_store/fixture"))
from verify import (
    AFTER_DELETION_ASK, ASK, FOREIGN, FOREIGN_THREAD, FRESH_ASK, HIDDEN_ORG, OTHER_THREAD, PEER, PROJECT, ROOT, THREAD,
    USER_ID, VISIBLE_ORG, append_deletion, build_fixture, compact, database, query_wire, setup,
)
from verify_auth import ORIGIN, TEMPLATE, api_process, digest, open_port

MISSING = "chat_result_not_found"
COLUMNS = [{"name": "amount", "type": "Decimal(38, 20)"}]
EXACT = "123456789.12345678901234567890"
PREVIEW_ENTRY = dict(binding="", compiled_sql="SELECT amount", duration_ms=3)
PREVIEW_TAIL = [{"amount": 2}] * 4999
ITEM_DRAFT = json.loads((ROOT / "lib/query/schema/fixtures/valid/item-metric-tile-scalar.json").read_text())
ITEM_DRAFT.pop("id")


def verify(port, ledger, url, sql):
    owner, peer = (uuid4().hex * 2 for _ in range(2))
    sql("-c", f"""INSERT INTO sessions (token_hash, user_id) VALUES
        (decode('{digest(owner)}', 'hex'), '{USER_ID}'), (decode('{digest(peer)}', 'hex'), '{PEER}')""")

    def ledger_call(operation, **fields):
        settings = dict(operation=operation, org=VISIBLE_ORG, user=USER_ID, project=PROJECT, thread=THREAD, ask=ASK)
        settings.update(fields)
        settings["database"] = url.replace("//postgres@", "//bind_api@")
        env = {f"LEDGER_{key.upper()}": str(value) for key, value in settings.items()}
        return json.loads(subprocess.check_output([ledger], env=os.environ | env, timeout=10))

    def reserve(index, kind="query", **scope):
        turn = ledger_call("open", **scope)
        args = scope | dict(index=index, kind=kind, cutoff=turn["cutoff"], registry=turn["registry"],
                            deletion=turn["deletion"])
        return args | ledger_call("reserve", **args)

    def publish_query(index, rows, **scope):
        entry = reserve(index, **scope)
        payload = entry | query_wire(entry["id"], COLUMNS, rows, 1)
        assert ledger_call("publish_query", **payload, query='{"params":["RAW_BINDING"]}') is True
        return entry["id"]

    def publish_preview(index, item=ITEM_DRAFT, **scope):
        entry = reserve(index, "preview", **scope)
        rows = compact([PREVIEW_ENTRY | dict(rows=[{"amount": "exact"}] + PREVIEW_TAIL,
                                             params=["RAW_BINDING"], rows_read=999,
                                             progress={"read_rows": 999}, model_json="MODEL")])
        assert ledger_call("publish_preview", **entry, rows=rows.replace('"exact"', EXACT),
                           item=compact(item)) is True
        return entry["id"], entry["preview"]

    def get(result="r1", *, project=PROJECT, thread=THREAD, token=owner, origin=ORIGIN, preview=None,
            status=200, code=None):
        path = f"/v1/projects/{project}/chat/threads/{thread}/results/{result}"
        if preview is not None:
            path += f"/previews/{preview}"
        headers = {} if origin is None else {"Origin": origin}
        if token is not None:
            headers["Cookie"] = f"__Host-bind_session={token}"
        conn = HTTPConnection("127.0.0.1", port, timeout=5)
        try:
            conn.request("GET", path, headers=headers)
            response = conn.getresponse()
            raw = response.read()
            assert response.status == status, (path, response.status, raw)
            assert response.getheader("Content-Type").split(";")[0] == "application/json"
            assert response.getheader("Cache-Control") == "no-store" and response.getheader("Vary") == "Origin"
            assert response.getheader("Access-Control-Allow-Origin") == (ORIGIN if origin == ORIGIN else None)
            assert response.getheader("Access-Control-Allow-Credentials") == ("true" if origin == ORIGIN else None)
        finally:
            conn.close()
        body = json.loads(raw, parse_float=Decimal)
        if code:
            assert body["error"]["code"] == code, body
            assert body["error"]["message"] and body["error"]["fix"]
        return body

    query_id = publish_query(0, [f"[{EXACT}]", "[2]"])
    preview_result_id, preview_id = publish_preview(1)
    reserved = reserve(2)["id"]
    foreign_id = publish_query(0, ["[999]"], org=HIDDEN_ORG, project=FOREIGN, user=PEER, thread=FOREIGN_THREAD)
    assert query_id == foreign_id == "r1"
    query = {"kind": "query", "result_id": query_id, "data": {
        "columns": COLUMNS, "rows": [[Decimal(EXACT)], [2]], "row_count": 2,
        "duration_ms": 9, "compiled_sql": "SELECT i01 FROM SQL_CANARY",
    }}
    preview = {"kind": "preview", "result_id": preview_result_id, "data": {
        "results": [PREVIEW_ENTRY | dict(rows=[{"amount": Decimal(EXACT)}] + PREVIEW_TAIL)],
        "fits_dashboard_limits": True,
    }}
    query_response, preview_response = get(query_id), get(preview_result_id)
    assert query_response == get(query_id, origin=None) == query
    assert preview_response == preview
    assert query_response["data"]["rows"][0][0].as_tuple() == Decimal(EXACT).as_tuple()
    assert preview_response["data"]["results"][0]["rows"][0]["amount"].as_tuple() == Decimal(EXACT).as_tuple()
    detail = get(preview_result_id, preview=preview_id)
    assert detail == preview | {"preview_id": preview_id, "item": ITEM_DRAFT}
    assert detail["data"]["results"][0]["rows"][0]["amount"].as_tuple() == Decimal(EXACT).as_tuple()
    assert get(foreign_id, project=FOREIGN, thread=FOREIGN_THREAD, token=peer)["data"]["rows"] == [[999]]
    print("PASS query and preview public JSON, exact decimals, CORS, and no-store", flush=True)

    get(origin="https://elsewhere.example", status=403, code="origin_mismatch")
    for token in (None, "0" * 64):
        get(token=token, status=401, code="unauthenticated")
    missing = get(reserved, status=404, code=MISSING)
    for options in (
        dict(result=query_id), dict(result=reserved), dict(result="r999"),
        dict(preview=str(uuid4())), dict(preview=preview_id.upper()), dict(token=peer),
        dict(thread=OTHER_THREAD), dict(project=FOREIGN),
    ):
        assert get(**({"result": preview_result_id, "preview": preview_id} | options),
                   status=404, code=MISSING) == missing
    legacy, legacy_preview = publish_preview(4, item={"title": "Incomplete older draft"})
    assert get(legacy)["kind"] == "preview"
    assert get(legacy, preview=legacy_preview, status=404, code=MISSING) == missing
    assert get(preview_result_id, preview=legacy_preview, status=404, code=MISSING) == missing
    print("PASS preview requires the exact result and preview pair, validated ItemSpec, and current thread scope", flush=True)
    for options in (
        dict(token=peer), dict(thread=OTHER_THREAD), dict(thread=THREAD.upper()),
        dict(project="0" + PROJECT), dict(project=FOREIGN), dict(thread=FOREIGN_THREAD, token=peer),
        dict(project=FOREIGN, thread=FOREIGN_THREAD), dict(result="r01"), dict(result="R1"),
        dict(result="r1%0a"), dict(result="r1000000000"), dict(result="r999"),
    ):
        assert get(**options, status=404, code=MISSING) == missing
    assert get(query_id + f"?project_id={FOREIGN}&thread={FOREIGN_THREAD}&result=r2") == query
    sql("-c", f"UPDATE projects SET access = 'restricted' WHERE id = {PROJECT}")
    assert get(status=404, code=MISSING) == missing
    sql("-c", f"UPDATE projects SET access = 'org' WHERE id = {PROJECT}")
    assert get() == query
    print("PASS authentication, exact path IDs, and cross-user, thread and project isolation", flush=True)

    stale_id = publish_query(3, ["[3]"])
    assert get(stale_id)["data"]["rows"] == [[3]]
    sql("-c", f"""UPDATE chat_result_payloads SET published_ns = 1, expires_ns = 86400000000001
        WHERE project_id = {PROJECT} AND result_number IN (1, 2)""")
    for result_id in (query_id, preview_result_id):
        assert get(result_id, status=404, code=MISSING) == missing
    assert get(preview_result_id, preview=preview_id, status=404, code=MISSING) == missing
    sql("-c", f"INSERT INTO registry_event_types (project_id, id, name) VALUES ({PROJECT}, 'evt_New', 'New')")
    assert get(stale_id, status=404, code=MISSING) == missing
    fresh_id, fresh_preview = publish_preview(0, ask=FRESH_ASK)
    assert get(fresh_id) == preview | {"result_id": fresh_id}
    assert get(fresh_id, preview=fresh_preview) == detail | {"result_id": fresh_id, "preview_id": fresh_preview}
    append_deletion(sql, 1, "record_ids", [7])
    assert get(fresh_id, status=404, code=MISSING) == missing
    assert get(fresh_id, preview=fresh_preview, status=404, code=MISSING) == missing
    current_id = publish_query(0, ["[7]"], ask=AFTER_DELETION_ASK)
    assert get(current_id)["data"]["rows"] == [[7]]
    append_deletion(sql, 2, "actor", value_digest="a" * 64)
    assert get(current_id, status=404, code=MISSING) == missing
    assert sql("-c", f"SELECT count(*) FROM chat_result_payloads WHERE project_id = {PROJECT}") == "6"
    sql("-c", f"DELETE FROM sessions WHERE token_hash = decode('{digest(owner)}', 'hex')")
    get(status=401, code="unauthenticated")
    print("PASS expiry before purge, registry and deletion fences, and session revocation", flush=True)


def main():
    with TemporaryDirectory(prefix="bind-chat-result-route-") as scratch:
        work = Path(scratch)
        api = work / "api"
        subprocess.run([os.environ.get("MESHC", "meshc"), "build", ROOT / "services/api", "-o", api],
                       check=True, timeout=120)
        ledger = build_fixture(work)
        with database(work) as (url, sql):
            print(f"PostgreSQL {sql('-c', 'SHOW server_version')}", flush=True)
            setup(sql)
            token = work / "unused-token"
            token.write_text("unused-fixture-token\n")
            env = {key: value for key, value in os.environ.items() if not key.startswith("BIND_")}
            env.update(BIND_AUTH_DATABASE_URL=url.replace("//postgres@", "//bind_api@"), BIND_APP_ORIGIN=ORIGIN,
                       BIND_PUBLIC_DAILY_BYTE_CAP="1048576", BIND_AUTH_EMAIL_TEMPLATE=str(TEMPLATE),
                       BIND_AUTH_EMAIL_SENDER="login@bind.example", BIND_AUTH_SUPPORT_EMAIL="support@bind.example",
                       BIND_AUTH_POSTMARK_ENDPOINT="http://127.0.0.1:1/email", BIND_AUTH_POSTMARK_TOKEN_FILE=str(token))
            port = open_port()
            with api_process(api, env, port):
                verify(port, ledger, url, sql)


if __name__ == "__main__":
    main()
