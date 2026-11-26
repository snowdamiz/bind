#!/usr/bin/env python3
"""Compile §5 golden vectors and evaluate their projections on ClickHouse."""
import argparse
from concurrent.futures import ThreadPoolExecutor
from datetime import datetime, timezone
from decimal import Decimal
import hashlib
import hmac
import json
from pathlib import Path
import shlex
import subprocess
import tempfile
from urllib.error import HTTPError, URLError
from urllib.parse import urlencode, urlsplit
from urllib.request import build_opener, ProxyHandler, Request


def encode(value):
    if isinstance(value, Decimal):
        return str(value)
    if isinstance(value, list):
        return "[" + ",".join(map(encode, value)) + "]"
    if isinstance(value, dict):
        return "{" + ",".join(encode(key) + ":" + encode(item) for key, item in value.items()) + "}"
    return json.dumps(value, ensure_ascii=False, separators=(",", ":"), allow_nan=False)


def sql_string(value):
    return "unhex('" + value.encode().hex() + "')"


def query(url, sql, params=None):
    options = {"readonly": 1, "max_execution_time": 15, "max_threads": 2}
    options.update(params or {})
    try:
        request = Request(url.rstrip("/") + "/?" + urlencode(options), data=sql.encode())
        response = build_opener(ProxyHandler({})).open(request, timeout=30)
        with response:
            return response.read().decode()
    except HTTPError as error:
        raise RuntimeError(error.read().decode()[:1200]) from error
    except (OSError, URLError) as error:
        raise RuntimeError(f"ClickHouse request failed: {error}") from error


def plans_for(binary, specs):
    with tempfile.TemporaryDirectory(prefix="bind-parser-sql-") as directory:
        path = Path(directory) / "specs.json"
        path.write_text(json.dumps(specs, ensure_ascii=False))
        output = subprocess.check_output([binary, str(path)], text=True)
    plans = [json.loads(line) for line in output.splitlines()]
    if len(plans) != len(specs):
        raise RuntimeError(f"compiler emitted {len(plans)} plans for {len(specs)} specs")
    for plan in plans:
        if "fields" in plan:
            plan["fields"] = [json.loads(field) for field in plan["fields"]]
    return dict(zip(specs, plans))


def fixture_vectors():
    def vector(name, match, fields, data, expected, *, context=None, supported=True):
        spec = {"spec_version": 1, "match": match, "fields": fields}
        sql = {"supported": supported}
        if not supported:
            sql["refusal_code"] = "unsupported_json_hole"
        return {
            "id": name, "spec": spec, "input": data, "sql": sql,
            "expected": expected, "context": context or {},
        }

    def field(name, kind, source, *ops):
        return {"name": name, "type": kind, "from": source, "transforms": list(ops)}

    def ok(kind, value):
        return {"status": "ok", "type": kind, "value": value}

    key = "a'b\\[x]"
    label = "close'); SELECT 9876543; --\n\x00"
    literal = "prefix $.*+? ' \\ \n\x00"
    yield vector("literal_is_data", {"kind": "text", "segments": [{"lit": literal}, {"hole": "x", "class": "int"}]},
                 [field("x", "int", {"hole": "x"})], {"kind": "text", "line": literal + "-4"},
                 {"matched": True, "fields": {"x": ok("int", "-4")}})
    yield vector("binary64_rounding_and_signed_zero", {"kind": "text", "segments": [
        {"hole": "amount", "class": "float"}, {"lit": ";"}, {"hole": "zero", "class": "float"},
    ]}, [field("amount", "float", {"hole": "amount"}), field("zero", "float", {"hole": "zero"})],
        {"kind": "text", "line": "6.022e23;-0"}, {"matched": True, "fields": {
            "amount": ok("float", "44dfe154f457ea13"), "zero": ok("float", "8000000000000000"),
        }})
    yield vector("path_map_and_output_name_are_data", {"kind": "object", "shape": [key]},
                 [field(label, "enum", {"path": key}, {"op": "enum_map", "map": {"raw\x00\\": label}})],
                 {"kind": "object", "object": {key: "raw\x00\\"}},
                 {"matched": True, "fields": {label: ok("enum", label)}})
    yield vector("typed_structured_numbers_and_missing", {"kind": "object", "shape": ["id"]}, [
        field("id", "int", {"path": "id"}),
        field("overflow", "int", {"path": "wide"}),
        field("missing", "string", {"path": "null"}, {"op": "drop"}),
        field("flag", "bool", {"path": "flag"}),
        field("payload", "json", {"path": "payload"}),
    ], {"kind": "object", "object": {
        "id": Decimal("9223372036854775807.0"), "wide": Decimal("9223372036854775808.0"),
        "null": None, "flag": False, "payload": [False, {"nested": []}],
    }}, {"matched": True, "fields": {
        "id": ok("int", "9223372036854775807"),
        "overflow": {"status": "parse_error", "code": "int_overflow"},
        "missing": {"status": "missing"},
        "flag": ok("bool", False), "payload": ok("json", [False, {"nested": []}]),
    }})
    yield vector("object_message_json_refusal", {
        "kind": "object", "shape": ["msg"],
        "message": {"path": "msg", "segments": [{"hole": "x", "class": "json"}]},
    }, [], {"kind": "object", "object": {"msg": "{}"}}, {"matched": True, "fields": {}}, supported=False)
    keys = {"edge": "test-edge", "server": "test-server"}
    digest = hmac.digest(keys["edge"].encode(), b"hello", hashlib.sha256)
    tag = hmac.digest(keys["server"].encode(), digest, hashlib.sha256).hex()[:16]
    yield vector("explicit_hash_and_args", {"kind": "args", "strings": ["", ""]},
                 [field("hash", "string", {"arg": 0}, {"op": "hash", "kind": "user"})],
                 {"kind": "args", "strings": ["", ""], "args": ["hello"]},
                 {"matched": True, "fields": {"hash": ok("string", f"<user:{tag}>")}},
                 context={"hmac_keys": keys})


def evaluate(url, vector, plan):
    if not vector["sql"]["supported"]:
        error = plan.get("error", "")
        if not error.startswith(vector["sql"]["refusal_code"] + ":"):
            raise AssertionError(f"expected JSON hole refusal, got {error or 'compiled SQL'}")
        return "refused"
    if "error" in plan:
        raise AssertionError(f"unexpected compiler error: {plan['error']}")

    data = vector["input"]
    kind = data["kind"]
    body = data.get("line", "") if kind == "text" else encode(data.get("object"))
    args = encode(data.get("args", []))
    strings = data.get("strings", [])
    template = "CAST([" + ",".join(map(sql_string, strings)) + "] AS Array(String))"
    context = vector["context"]
    epoch = context.get("reference_ts_ms", 0)
    year = datetime.fromtimestamp(epoch // 1000, timezone.utc).year
    keys = context.get("hmac_keys", {})
    params = {"param_bind_parser_spec": plan["spec_hex"]}
    if plan["uses_hash"]:
        params.update({f"param_bind_parser_{key}": keys.get(key, "").encode().hex()
                       for key in ("edge", "server")})
    projections = [plan["matched_sql"] + " AS matched"]
    for index, field in enumerate(plan["fields"]):
        expr = field["value_sql"]
        if field["kind"] == "float":
            expr = f"lower(leftPad(hex(reinterpretAsUInt64({expr})), 16, '0'))"
        projections.extend([f"{field['status_sql']} AS s{index}", f"{expr} AS v{index}",
                            f"{field['detail_sql']} AS d{index}"])
    input_cols = (
        f"{sql_string(kind)}, {sql_string(body)}, {sql_string(args)}, {template}, "
        f"{year}::Int64, {str(bool(keys)).lower()}"
    )
    sql = plan["with_sql"] + (
        ",\nparser_input AS (SELECT arrayJoin([(" + input_cols + ")]) AS row_,"
        " row_.1 AS parser_kind,row_.2 AS parser_body,row_.3 AS parser_args,"
        " row_.4 AS parser_strings,row_.5 AS parser_year,row_.6 AS parser_has_hash_keys)"
        "\nSELECT " + ", ".join(projections) + "\nFROM " + plan["from_sql"] + "\nFORMAT JSONEachRow"
    )
    actual = json.loads(query(url, sql, params), parse_float=Decimal)
    result = {"matched": bool(actual["matched"])}
    if result["matched"]:
        result["fields"] = {}
        for index, field in enumerate(plan["fields"]):
            status, value, detail = (actual[f"{prefix}{index}"] for prefix in "svd")
            assert status == "ok" or value is None, "non-success field exposed a typed value"
            entry = {"status": status}
            if status == "ok":
                kind = field["kind"]
                if kind == "json":
                    value = json.loads(value, parse_float=Decimal)
                elif kind == "timestamp":
                    value = int(value)
                elif kind == "int":
                    value = str(value)
                entry.update(type=kind, value=value)
            elif status in ("parse_error", "redacted"):
                entry["code" if status == "parse_error" else "token"] = detail
            result["fields"][field["name"]] = entry
    expected = vector["expected"]
    if result["matched"] != expected["matched"]:
        raise AssertionError(f"expected matched={expected['matched']}, got matched={result['matched']}")
    if result["matched"]:
        actual_fields, expected_fields = result["fields"], expected["fields"]
        for name in actual_fields.keys() | expected_fields.keys():
            actual, wanted = actual_fields.get(name), expected_fields.get(name)
            if actual != wanted:
                raise AssertionError(f"{name}: expected {repr(wanted)[:250]}, got {repr(actual)[:250]}")
    return "evaluated"


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--meshc", default="meshc")
    parser.add_argument("--url", required=True)
    parser.add_argument("--select", help="run only vectors whose ID contains this string")
    parser.add_argument("suites", type=Path, nargs="*")
    options = parser.parse_args()
    url = urlsplit(options.url)
    if url.scheme != "http" or url.hostname not in {"localhost", "127.0.0.1", "::1"}:
        parser.error("use the loopback HTTP URL of a local test ClickHouse")
    vectors = list(fixture_vectors())
    for path in options.suites:
        suite = json.loads(path.read_text(), parse_float=Decimal)
        for vector in suite["vectors"]:
            vector["context"] = suite["context"] | vector.get("context", {})
            vectors.append(vector)
    if options.select:
        vectors = [vector for vector in vectors if options.select in vector["id"]]
    if not vectors:
        parser.error("no vectors selected")

    fixture = Path(__file__).resolve().parent
    project = fixture.parents[3]
    build = project / ".build"
    build.mkdir(exist_ok=True)
    version = query(options.url, "SELECT version()").strip()
    print(f"ClickHouse {version}", flush=True)
    with tempfile.TemporaryDirectory(dir=build, prefix="parser-sql-") as directory:
        binary = str(Path(directory) / "fixture")
        command = [options.meshc, "build", str(fixture), "--output", binary]
        print(shlex.join(command), flush=True)
        subprocess.run(command, check=True)
        specs = list(dict.fromkeys(encode(vector["spec"]) for vector in vectors))
        plans = plans_for(binary, specs)

    def run(vector):
        try:
            return evaluate(options.url, vector, plans[encode(vector["spec"])]), None
        except (RuntimeError, AssertionError) as error:
            return "failed", f"{vector['id']}: {error}"

    counts = {"evaluated": 0, "refused": 0, "failed": 0}
    with ThreadPoolExecutor(max_workers=4) as pool:
        for status, error in pool.map(run, vectors):
            counts[status] += 1
            if error:
                print(error, flush=True)
    print("  ".join(f"{name}={count}" for name, count in counts.items()))
    return 1 if counts["failed"] else 0


if __name__ == "__main__":
    raise SystemExit(main())
