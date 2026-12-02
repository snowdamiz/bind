#!/usr/bin/env python3
"""Compile §5 golden vectors and evaluate their projections on ClickHouse."""
import argparse
from concurrent.futures import ThreadPoolExecutor
from datetime import datetime, timezone
from decimal import Decimal
import hashlib
import hmac
import json
import math
from pathlib import Path
import shlex
import struct
import subprocess
import sys
import tempfile
from urllib.error import HTTPError, URLError
from urllib.parse import urlencode, urlsplit
from urllib.request import build_opener, ProxyHandler, Request

sys.path.insert(0, str(Path(__file__).resolve().parents[4] / "evals/parser-diff"))
from public_checkout import load_public_core, verify_suite_paths

load_public_core()

from canonical import ValidationError, validate_int64_str
from comparer import compare_match_results
from input_transport import load_suite, sql_input, validated_input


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


def query(url, sql, params=None, *, query_timeout=15):
    options = {"readonly": 1, "max_execution_time": query_timeout, "max_threads": 2}
    options.update(params or {})
    try:
        request = Request(url.rstrip("/") + "/?" + urlencode(options), data=sql.encode())
        response = build_opener(ProxyHandler({})).open(request, timeout=query_timeout + 15)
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


def spec_source(vector):
    if "spec_json" in vector:
        return vector["spec_json"]
    return encode(vector["spec"])


def fixture_vectors():
    def text_match(kind):
        return {"kind": "text", "segments": [{"hole": "x", "class": kind}]}

    hole = {"hole": "x"}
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
    for label, old, new in [
        ("forward", "9007199254740992", "9007199254740993"),
        ("reverse", "9007199254740993", "9007199254740992"),
    ]:
        # This direct fixture retains duplicate members past Python's dict
        # decoder, unlike a parsed shared corpus object.
        yield vector("raw_duplicate_numeric_member_" + label,
            {"kind": "object", "shape": ["v"]}, [
                field("implicit", "int", {"path": "v"}),
                field("cast", "int", {"path": "v"}, {"op": "cast", "to": "int"}),
            ], {"kind": "object", "body_json": '{"v":' + old + ',"v":' + new + '}'},
            {"matched": True, "fields": {"implicit": ok("int", new), "cast": ok("int", new)}})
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

    hash_user = {"op": "hash", "kind": "user"}
    hash_again = {"op": "hash", "kind": "other"}
    drop = {"op": "drop"}
    mask = {"op": "mask", "kind": "hidden"}
    lower = {"op": "lower"}
    redacted = {"status": "redacted", "token": "<hidden>"}
    dropped = {"status": "dropped"}
    args_match = {"kind": "args", "strings": ["", ""]}
    source = {"arg": 0}
    for label, token in (
        ("final", "<email:9f2c41d07a3b55e1>"),
        ("inner_edge", f"<email:~{digest.hex()}>"),
    ):
        is_inner = label == "inner_edge"
        marker = {"status": "redacted", "token": "<redacted>" if is_inner else token}
        kept = marker if is_inner else ok("string", token)
        for match, data in (
            (args_match, {"kind": "args", "strings": ["", ""], "args": [token]}),
            (text_match("quoted"), {"kind": "text", "line": encode(token)}),
        ):
            input_source = source if data["kind"] == "args" else hole
            yield vector(f"incoming_{label}_{data['kind']}_token_bypasses_transforms", match, [
                field("keep", "string", input_source, hash_user, lower),
                field("would_mask", "string", input_source, hash_user, mask),
                field("would_drop", "string", input_source, hash_user, drop),
                field("numeric", "int", input_source, hash_user),
            ], data, {"matched": True, "fields": {
                "keep": kept, "would_mask": kept, "would_drop": kept, "numeric": marker,
            }}, context={"hmac_keys": keys})

    def error(code):
        return {"status": "parse_error", "code": code}

    def hash_text(text):
        inner_digest = hmac.digest(keys["edge"].encode(), text.encode(), hashlib.sha256)
        result = hmac.digest(keys["server"].encode(), inner_digest, hashlib.sha256).hex()[:16]
        return ok("string", f"<user:{result}>")

    cast_int = {"op": "cast", "to": "int"}
    cast_string = {"op": "cast", "to": "string"}
    cast_float = {"op": "cast", "to": "float"}
    scale_half = {"op": "scale", "div": 2}

    bounded_float = {"kind": "text", "segments": [
        {"hole": "x", "class": "float"}, {"lit": ";"},
    ]}
    for label, match, delimiter in (
        ("terminal", text_match("float"), ""),
        ("bounded", bounded_float, ";"),
    ):
        for name, raw, valid in (
            ("trailing", "19.", False),
            ("negative_trailing", "-19.", False),
            ("before_exponent", "19.e2", False),
            ("bare_dot", ".", False),
            ("signed_dot", "+.", False),
            ("double_dot", "19.99.", False),
            ("incomplete_exponent", "1e+", False),
            ("integer", "19", True),
            ("signed_fraction", "+19.0", True),
            ("leading_dot", ".5", True),
            ("leading_dot_exponent", "-.5E+1", True),
            ("negative_exponent", "1e-2", True),
        ):
            expected = {"matched": True, "fields": {"x": ok("string", raw)}} if valid else {"matched": False}
            yield vector(f"float_decimal_{label}_{name}", match, [field("x", "string", hole)],
                         {"kind": "text", "line": raw + delimiter}, expected)

    # Historical differential reproducer: bind-t216-v3, index 88.
    historical_float = {"kind": "text", "segments": [
        {"hole": "h0", "class": "float"}, {"lit": "0"}, {"hole": "h1", "class": "float"},
    ]}
    for label, raw, expected in (
        ("truncated", "19.99019.", {"matched": False}),
        ("first_literal_cannot_complete_fraction", "19.019019.99", {"matched": False}),
        ("complete", "19.99019.99", {"matched": True, "fields": {
            "f_h0": ok("float", "4033fd70a3d70a3d"), "f_h1": ok("float", "4033fd70a3d70a3d"),
        }}),
    ):
        yield vector(f"float_decimal_historical_{label}", historical_float, [
            field("f_h0", "float", {"hole": "h0"}), field("f_h1", "float", {"hole": "h1"}),
        ], {"kind": "text", "line": raw}, expected)

    adjacent_float = {"kind": "text", "segments": [
        {"hole": "x", "class": "float"}, {"hole": "tail"},
    ]}
    for label, raw, captured, tail in (
        ("trailing", "19.", "19", "."),
        ("before_exponent", "19.e2", "19", ".e2"),
        ("incomplete_exponent", "1e+", "1", "e+"),
        ("leading_dot_exponent", "-.5E+1ms", "-.5E+1", "ms"),
        ("no_backtrack", "19.99", None, None),
    ):
        expected = {"matched": False} if captured is None else {"matched": True, "fields": {
            "x": ok("string", captured), "tail": ok("string", tail),
        }}
        yield vector(f"float_decimal_adjacent_{label}", adjacent_float, [
            field("x", "string", hole), field("tail", "string", {"hole": "tail"}),
        ], {"kind": "text", "line": raw}, expected)

    for label, raw, direct, cast, scaled in (
        ("trailing", "19.", error("cast_failed"), error("cast_failed"), error("type_mismatch")),
        ("before_exponent", "19.e2", error("cast_failed"), error("cast_failed"), error("type_mismatch")),
        ("leading_dot_exponent", ".5E+1", ok("float", "4014000000000000"),
         ok("float", "4014000000000000"), ok("float", "4004000000000000")),
    ):
        yield vector(f"float_decimal_conversion_{label}", text_match("rest"), [
            field("raw", "string", hole), field("direct", "float", hole),
            field("cast", "float", hole, cast_float), field("scaled", "float", hole, scale_half),
        ], {"kind": "text", "line": raw}, {"matched": True, "fields": {
            "raw": ok("string", raw), "direct": direct, "cast": cast, "scaled": scaled,
        }})

    wide = "9223372036854775808"
    yield vector("int_hole_compat_string_drop_hash_and_cast", text_match("int"), [
        field("raw", "string", hole),
        field("drop", "string", hole, drop),
        field("hash", "string", hole, hash_user),
        field("cast_string", "string", hole, cast_string),
        field("cast_json", "json", hole, {"op": "cast", "to": "json"}),
    ], {"kind": "text", "line": wide}, {"matched": True, "fields": {
        "raw": ok("string", wide), "drop": dropped, "hash": hash_text(wide),
        "cast_string": ok("string", wide), "cast_json": ok("json", int(wide)),
    }}, context={"hmac_keys": keys})
    yield vector("int_hole_compat_scale_and_leading_numeric_cast", text_match("int"), [
        field("direct_int", "int", hole),
        field("direct_float", "float", hole),
        field("scale", "float", hole, scale_half),
        field("cast_int", "float", hole, cast_int, scale_half),
        field("cast_float", "float", hole, cast_float, scale_half),
        field("cast_string", "float", hole, cast_string, scale_half),
    ], {"kind": "text", "line": wide}, {"matched": True, "fields": {
        "direct_int": error("int_overflow"), "direct_float": error("int_overflow"),
        "scale": error("int_overflow"),
        "cast_int": error("int_overflow"), "cast_float": ok("float", "43d0000000000000"),
        "cast_string": ok("float", "43d0000000000000"),
    }})
    for prefix, ops in (("scale", (scale_half,)), ("lower_scale", (lower, scale_half))):
        for label, raw, scaled in (
            ("ordinary", "+00043", "21.5"),
            ("overflow", wide, "4611686018427388000"),
        ):
            yield vector(f"int_hole_{prefix}_cast_string_{label}", text_match("int"),
                         [field("x", "string", hole, *ops, cast_string)],
                         {"kind": "text", "line": raw},
                         {"matched": True, "fields": {"x": ok("string", scaled)}})
    yield vector("int_hole_compat_noncanonical_hash_input", text_match("int"), [
        field("raw_hash", "string", hole, hash_user),
        field("canonical_hash", "string", hole, cast_int, hash_user),
    ], {"kind": "text", "line": "+00042"}, {"matched": True, "fields": {
        "raw_hash": hash_text("+00042"), "canonical_hash": hash_text("42"),
    }}, context={"hmac_keys": keys})

    inner_marker = {"status": "redacted", "token": "<redacted>"}
    inner = f"<user:~{digest.hex()}>"
    escaped_inner = r"\u003cuser:\u007e" + digest.hex() + r"\u003e"
    split = [
        {"lit": "é<"}, {"hole": "x", "class": "until"}, {"lit": ":"},
        {"hole": "digest", "class": "until"}, {"lit": "> "},
        {"hole": "sibling", "class": "rest"},
    ]
    split_fields = [
        field("label", "string", hole, drop),
        field("digest", "string", {"hole": "digest"}, hash_user),
        field("sibling", "string", {"hole": "sibling"}),
    ]
    yield vector("custom_inner_edge_overlap_with_utf8_prefix_and_sibling",
                 {"kind": "text", "segments": split}, split_fields,
                 {"kind": "text", "line": f"é{inner} <nil>"},
                 {"matched": True, "fields": {
                     "label": inner_marker, "digest": inner_marker, "sibling": ok("string", "<nil>"),
                 }})
    yield vector("custom_inner_edge_overlap_in_decoded_object_message",
                 {"kind": "object", "shape": ["msg"], "message": {"path": "msg", "segments": split}},
                 split_fields, {"kind": "object", "body_json": '{"msg":"é' + escaped_inner + ' keep"}'},
                 {"matched": True, "fields": {
                     "label": inner_marker, "digest": inner_marker, "sibling": ok("string", "keep"),
                 }})
    yield vector("custom_inner_edge_fits_typed_hole", text_match("int"),
                 [field("x", "int", hole)], {"kind": "text", "line": inner},
                 {"matched": True, "fields": {"x": inner_marker}})
    yield vector("custom_incoming_final_and_mask_shapes_remain_ordinary",
                 {"kind": "args", "strings": ["", "", "", ""]},
                 [field("final", "string", source, drop),
                  field("mask", "string", {"arg": 1}, drop), field("nil", "string", {"arg": 2})],
                 {"kind": "args", "strings": ["", "", "", ""], "args": [f"<user:{tag}>", "<user>", "<nil>"]},
                 {"matched": True, "fields": {"final": dropped, "mask": dropped, "nil": ok("string", "<nil>")}})
    yield vector("custom_inner_edge_embedded_in_decoded_quoted_capture", text_match("quoted"),
                 [field("x", "string", hole)], {"kind": "text", "line": '"prefix ' + escaped_inner + ' suffix"'},
                 {"matched": True, "fields": {"x": inner_marker}})
    yield vector("custom_inner_edge_nested_object_key",
                 {"kind": "object", "shape": ["payload"]},
                 [field("payload", "json", {"path": "payload"}), field("safe", "json", {"path": "payload.safe"})],
                 {"kind": "object", "body_json": '{"payload":{"nested":[{"' + escaped_inner + '":1}],"safe":[]}}'},
                 {"matched": True, "fields": {"payload": inner_marker, "safe": ok("json", [])}})
    yield vector("custom_inner_edge_nested_args_value", args_match,
                 [field("x", "json", source, drop)],
                 {"kind": "args", "strings": ["", ""], "args_json": '[{"nested":[["before ' + escaped_inner + '"]]}]'},
                 {"matched": True, "fields": {"x": inner_marker}})
    yield vector("custom_inner_edge_decoded_by_json_cast", text_match("rest"),
                 [field("x", "json", hole, {"op": "cast", "to": "json"})],
                 {"kind": "text", "line": '{"nested":["' + escaped_inner + '"]}'},
                 {"matched": True, "fields": {"x": inner_marker}})
    yield vector("custom_inner_edge_adjacent_spans_at_input_limit",
                 {"kind": "text", "segments": [
                     {"hole": "empty", "class": "until"}, {"lit": inner},
                     {"hole": "x", "class": "rest"},
                 ]},
                 [field("empty", "string", {"hole": "empty"}), field("x", "string", hole)],
                 {"kind": "text", "line": inner * (65536 // len(inner)) + "a" * (65536 % len(inner))},
                 {"matched": True, "fields": {"empty": ok("string", ""), "x": inner_marker}})
    for name, near_match in (("incomplete", inner[:-1]), ("uppercase", inner.replace(digest.hex(), digest.hex().upper()))):
        yield vector(f"custom_inner_edge_{name}_is_ordinary", text_match("rest"),
                     [field("x", "string", hole)], {"kind": "text", "line": near_match},
                     {"matched": True, "fields": {"x": ok("string", near_match)}})

    yield vector("explicit_transforms_after_hash", args_match, [
        field("keep", "string", source, hash_user, {"op": "cast", "to": "string"}, lower, hash_again),
        field("hide", "string", source, hash_user, mask),
        field("drop", "string", source, hash_user, drop),
        field("mapped", "enum", source, hash_user, {"op": "enum_map", "map": {f"<user:{tag}>": "known"}}),
        field("ip", "string", source, hash_user, {"op": "mask", "mode": "ip_prefix"}),
    ], {"kind": "args", "strings": ["", ""], "args": ["hello"]}, {"matched": True, "fields": {
        "keep": ok("string", f"<user:{tag}>"), "hide": redacted, "drop": dropped,
        "mapped": ok("enum", "known"), "ip": error("invalid_ip"),
    }}, context={"hmac_keys": keys})

    cast_bool = {"op": "cast", "to": "bool"}
    bool_fields = [
        field("implicit", "bool", source),
        field("explicit", "bool", source, cast_bool),
        field("float", "bool", source, cast_float, cast_bool),
    ]
    for name, number, expected in (
        ("one", Decimal("1.0"), ok("bool", True)),
        ("negative_zero", Decimal("-0.0"), ok("bool", False)),
        ("fraction", Decimal("0.75"), error("cast_failed")),
    ):
        yield vector(f"structured_bool_{name}", args_match, bool_fields,
                     {"kind": "args", "strings": ["", ""], "args": [number]},
                     {"matched": True, "fields": {
                         "implicit": error("type_mismatch"), "explicit": expected, "float": expected,
                     }})

    yield vector("reduced_unit_factors_binary64", text_match("float"), [
        field("byte_ratio", "float", hole, {"op": "unit", "from": "KiB", "to": "KB"}),
        field("time_ratio", "float", hole, {"op": "unit", "from": "ms", "to": "s"}),
    ], {"kind": "text", "line": "9"}, {"matched": True, "fields": {
        "byte_ratio": ok("float", "40226e978d4fdf3b"), "time_ratio": ok("float", "3f826e978d4fdf3b"),
    }})

    def parse_time(fmt):
        return {"op": "parse_time", "format": fmt}

    # Exact seconds admit the same leading-dot grammar as float holes,
    # without rounding the original decimal through Float64.
    for name, raw, millis in (
        ("unsigned", ".5", 500),
        ("negative_submillisecond", "-.0009", 0),
        ("signed_exponent", "+.5e-2", 5),
        ("exact_negative", "-.00199999999999999999", -1),
        ("padded_exponent", "-.5E+000000002", -50000),
        ("maximum", ".9223372036854775807e16", 9223372036854775807),
        ("minimum", "-.9223372036854775808e16", -9223372036854775808),
        ("overflow", ".9223372036854775808e16", None),
        ("underflow", "-.9223372036854775809e16", None),
    ):
        expected = {"matched": True, "fields": {
            "ts": ok("timestamp", millis) if millis is not None else error("invalid_time"),
        }}
        for kind in ("rest", "float"):
            yield vector(f"unix_s_leading_dot_{kind}_{name}", text_match(kind),
                         [field("ts", "timestamp", hole, parse_time("unix_s"))],
                         {"kind": "text", "line": raw}, expected)
    for name, raw in (("bare_dot", "."), ("trailing", "19."), ("mantissa", ".e2"),
                      ("exponent", ".5e+"), ("padded", " .5")):
        for kind in ("rest", "float"):
            expected = {"matched": False} if kind == "float" else {"matched": True, "fields": {
                "ts": error("invalid_time"),
            }}
            yield vector(f"unix_s_invalid_{kind}_{name}", text_match(kind),
                         [field("ts", "timestamp", hole, parse_time("unix_s"))],
                         {"kind": "text", "line": raw}, expected)

    for matcher, match, field_source, payload in (
        ("object", {"kind": "object", "shape": ["x"]}, {"path": "x"},
         lambda raw: {"kind": "object", "object": {"x": raw}}),
        ("args", args_match, source,
         lambda raw: {"kind": "args", "strings": ["", ""], "args": [raw]}),
    ):
        unit_fields = [
            field("identity", "float", field_source, {"op": "unit", "from": "ms", "to": "ms"}),
            field("multiplied", "float", field_source, {"op": "unit", "from": "s", "to": "ms"}),
            field("divided", "float", field_source, {"op": "unit", "from": "ms", "to": "s"}),
            field("cross_base", "float", field_source, {"op": "unit", "from": "KiB", "to": "KB"}),
            field("integer", "int", field_source, {"op": "unit", "from": "s", "to": "ms"}),
            field("implicit_float", "float", field_source),
            field("implicit_int", "int", field_source),
        ]
        for name, raw, valid in (
            ("valid", "-.5E+2", True), ("bare_dot", ".", False), ("trailing", "19.", False),
            ("exponent", ".5e+", False), ("padded", " .5", False), ("hex", "0x10", False),
            ("empty", "", False), ("boolean", True, False),
        ):
            fields = {f["name"]: error("type_mismatch") for f in unit_fields}
            if valid:
                fields.update(identity=ok("float", "c049000000000000"),
                              multiplied=ok("float", "c0e86a0000000000"),
                              divided=ok("float", "bfa999999999999a"),
                              cross_base=ok("float", "c04999999999999a"),
                              integer=ok("int", "-50000"))
            yield vector(f"unit_strict_numeric_{matcher}_{name}", match, unit_fields,
                         payload(raw), {"matched": True, "fields": fields})

    formats = ("unix_ms", "unix_us", "unix_ns")
    yield vector("unix_subsecond_boolean_requires_cast", args_match, [
        field(fmt + suffix, "timestamp", source, *ops, parse_time(fmt))
        for fmt in formats for suffix, ops in (("", []), ("_cast", [cast_int]))
    ], {"kind": "args", "strings": ["", ""], "args": [True]}, {"matched": True, "fields": {
        fmt + suffix: wanted
        for fmt, millis in zip(formats, (1, 0, 0))
        for suffix, wanted in (("", error("invalid_time")), ("_cast", ok("timestamp", millis)))
    }})

    cast_json = {"op": "cast", "to": "json"}
    object_match = {"kind": "object", "shape": ["x"]}
    for name, payload, wanted in (
        ("split_decimal", '{"x": 1 . 2}', error("invalid_json")),
        ("split_exponent", '[1e + 2]', error("invalid_json")),
        ("leading_zero", '[01]', error("invalid_json")),
        ("valid_spacing", ' { "x" : [ 1e2, "1 . 2", -3.5 ] } ', ok("json", {"x": [100, "1 . 2", -3.5]})),
        ("wide_number", ' { "x" : 18446744073709551616 } ', ok("json", {"x": 18446744073709551616})),
    ):
        yield vector(f"cast_json_{name}", text_match("rest"), [field("x", "json", hole, cast_json)],
                     {"kind": "text", "line": payload}, {"matched": True, "fields": {"x": wanted}})
    # The intermediate JSON tag must not erase the original numeric token.
    # Unlike an explicit cast, implicit string finalization still refuses JSON.
    for matcher, match, binding, payload in (
        ("object", object_match, {"path": "x"},
         lambda raw: {"kind": "object", "body_json": '{"x":' + raw + '}'}),
        ("args", args_match, source,
         lambda raw: {"kind": "args", "strings": ["", ""], "args_json": '[' + raw + ']'}),
    ):
        for label, raw, wanted in (
            ("wide_integer", "9007199254740993", ok("string", "9007199254740993")),
            ("int64_decimal", "-9223372036854775808.0", ok("string", "-9223372036854775808.0")),
            ("fraction", "1.0000000000000001", ok("string", "1.0000000000000001")),
            ("exponent", "1.2300E+0002", ok("string", "1.2300E+0002")),
            ("signed_zero", "-0.0", ok("string", "-0.0")),
            ("json_whitespace", encode(" \t-0.125e+2\r\n"), ok("string", "-0.125e+2")),
            ("boolean", "true", ok("string", "true")),
            ("object", '{"x":9007199254740993}', ok("string", '{"x":9007199254740993}')),
            ("array", "[9007199254740993]", ok("string", "[9007199254740993]")),
            ("json_string", encode('"9007199254740993"'), ok("string", '"9007199254740993"')),
            ("json_null", encode("null"), ok("string", "null")),
        ):
            yield vector(f"json_number_string_cast_{matcher}_{label}", match, [
                field("explicit", "string", binding, cast_json, cast_string),
                field("implicit", "string", binding, cast_json),
                field("calendar", "timestamp", binding, cast_json, parse_time("iso8601")),
                field("ip", "string", binding, cast_json, {"op": "mask", "mode": "ip_prefix"}),
            ], payload(raw), {"matched": True, "fields": {
                "explicit": wanted, "implicit": error("type_mismatch"),
                "calendar": error("invalid_time"), "ip": error("invalid_ip"),
            }})

        # Decode and quote each string/key separately; no parse of a whole
        # numeric-containing container through ClickHouse's JSON number types.
        escaped = r'"\u0061\/\\\/\u000B\u001F\u2028\u2029\uD83D\uDE00\u0022\\u0041"'
        decoded = 'a/\\/\x0b\x1f\u2028\u2029😀"\\u0041'
        container = r' { "\u006b\/" : [9007199254740993, 1.0000000000000001, ' + escaped + ', {"x":false, "y": null}] } '
        canonical = '{"k/":[9007199254740993,1.0000000000000001,' + encode(decoded) + ',{"x":false,"y":null}]}'
        for label, raw, expected in (
            ("escaped_scalar", encode(escaped), encode(decoded)),
            ("container", container, canonical),
            ("container_from_text", encode(container), canonical),
        ):
            yield vector(f"json_stringify_{matcher}_{label}", match, [
                field("encoded", "string", binding, cast_json, cast_string),
                field("implicit", "string", binding, cast_json),
            ], payload(raw), {"matched": True, "fields": {
                "encoded": ok("string", expected), "implicit": error("type_mismatch"),
            }})

        hidden = r'\u003cemail:~' + "a" * 64 + '>'
        for label, raw in (
            ("nested_value", encode('{"v":["' + hidden + '"]}')),
            ("duplicate_key", encode('{"v":"' + hidden + '","v":"public"}')),
            ("nested_key", encode('{"' + hidden + '":1}')),
        ):
            # Scan raw/decoded inner tags before a lossy object projection.
            yield vector(f"json_stringify_{matcher}_{label}_redacted", match, [
                field("encoded", "string", binding, cast_json, cast_string),
            ], payload(raw), {"matched": True, "fields": {
                "encoded": {"status": "redacted", "token": "<redacted>"},
            }})

        # The new diagnostic rule is restricted to explicit JSON-lane
        # operations, not other previously typed bool or text values.
        yield vector(f"json_stringify_{matcher}_typed_controls", match, [
            field("plain", "string", binding, cast_string),
            field("calendar", "timestamp", binding, parse_time("iso8601")),
            field("ip", "string", binding, {"op": "mask", "mode": "ip_prefix"}),
        ], payload("true"), {"matched": True, "fields": {
            "plain": ok("string", "true"), "calendar": error("type_mismatch"),
            "ip": error("type_mismatch"),
        }})
    # The JSON scalar can re-enter the existing exact integer, binary64, and
    # boolean conversion lanes without making containers or JSON strings numeric.
    for matcher, match, binding, payload in (
        ("object", object_match, {"path": "x"},
         lambda raw: {"kind": "object", "body_json": '{"x":' + raw + '}'}),
        ("args", args_match, source,
         lambda raw: {"kind": "args", "strings": ["", ""], "args_json": '[' + raw + ']'}),
    ):
        for label, raw, integer, bits, boolean in (
            ("wide", "9007199254740993", "9007199254740993", "4340000000000000", None),
            ("max", "9223372036854775807", "9223372036854775807", "43e0000000000000", None),
            ("above", "9223372036854775808", "int_overflow", "43e0000000000000", None),
            ("below", "-9223372036854776000", "int_overflow", "c3e0000000000000", None),
            ("fraction", "1.000000000000000000001", None, "3ff0000000000000", None),
            ("negative_zero", "-0.0", "0", "8000000000000000", False),
            ("one", "1.00", "1", "3ff0000000000000", True),
            ("json_whitespace", encode(" \t1.0\r\n"), "1", "3ff0000000000000", True),
            ("boolean", "true", None, None, None),
            ("object", '{"x":1}', None, None, None),
            ("array", "[1]", None, None, None),
            ("json_string", encode('"1"'), None, None, None),
            ("json_null", encode("null"), None, None, None),
        ):
            def int_result(explicit):
                if integer == "int_overflow":
                    return error("int_overflow")
                if integer is None:
                    return error("cast_failed" if explicit else "type_mismatch")
                return ok("int", integer)

            def scalar_result(kind, value, explicit):
                if value is None:
                    return error("cast_failed" if explicit else "type_mismatch")
                return ok(kind, value)

            int_explicit = int_result(True)
            yield vector(f"json_numeric_conversion_{matcher}_{label}", match, [
                field("int_explicit", "int", binding, cast_json, cast_int),
                field("int_implicit", "int", binding, cast_json),
                field("float_explicit", "float", binding, cast_json, cast_float),
                field("float_implicit", "float", binding, cast_json),
                field("bool_explicit", "bool", binding, cast_json, cast_bool),
                field("bool_implicit", "bool", binding, cast_json),
                field("drop_after_int", "string", binding, cast_json, cast_int, drop),
            ], payload(raw), {"matched": True, "fields": {
                "int_explicit": int_explicit, "int_implicit": int_result(False),
                "float_explicit": scalar_result("float", bits, True),
                "float_implicit": scalar_result("float", bits, False),
                "bool_explicit": scalar_result("bool", boolean, True),
                "bool_implicit": scalar_result("bool", boolean, False),
                "drop_after_int": dropped if int_explicit["status"] == "ok" else int_explicit,
            }})
    # Arithmetic consumes binary64, while explicit Unix conversions consume
    # the original decimal token. Only the JSON numeric scalar may cross
    # either boundary; a decoded JSON string/bool/container is not numeric.
    arithmetic = {
        "scale_mul": ({"op": "scale", "mul": 2}, lambda n: n * 2),
        "scale_div": ({"op": "scale", "div": 2}, lambda n: n / 2),
        "unit_mul": ({"op": "unit", "from": "s", "to": "ms"}, lambda n: n * 1000),
        "unit_div": ({"op": "unit", "from": "ms", "to": "s"}, lambda n: n / 1000),
        "unit_ratio": ({"op": "unit", "from": "KiB", "to": "KB"}, lambda n: n * 128 / 125),
        "unit_identity": ({"op": "unit", "from": "s", "to": "s"}, lambda n: n),
    }
    unix_formats = ("unix_s", "unix_ms", "unix_us", "unix_ns")

    def arithmetic_result(token, name):
        if token is None:
            return error("type_mismatch")
        result = arithmetic[name][1](float(token))
        return (ok("float", struct.pack(">d", result).hex()) if math.isfinite(result)
                else error("float_overflow"))

    # Do not require timestamp results beyond the shared safe-integer domain.
    # In particular signed Int64 endpoints are tested only with unix_ns,
    # whose quotient is in that domain; signed overflow is rejected before
    # division even when its quotient would be safe.
    for matcher, match, binding, payload in (
        ("object", object_match, {"path": "x"},
         lambda raw: {"kind": "object", "body_json": '{"x":' + raw + '}'}),
        ("args", args_match, source,
         lambda raw: {"kind": "args", "strings": ["", ""], "args_json": '[' + raw + ']'}),
        ("text", text_match("rest"), hole,
         lambda raw: {"kind": "text", "line": raw}),
    ):
        def converted(raw, as_text=False):
            return payload(encode(raw) if as_text and matcher != "text" else raw)

        def routes(label, raw, token, epochs, *, as_text=False, names=None, prefix=(cast_json,)):
            names = list(arithmetic) if names is None else names
            fields = [field(name, "float", binding, *prefix, arithmetic[name][0]) for name in names]
            fields += [field(fmt, "timestamp", binding, *prefix, parse_time(fmt)) for fmt in epochs]
            wanted = {name: arithmetic_result(token, name) for name in names}
            wanted.update({fmt: ok("timestamp", value) if value is not None else error("invalid_time")
                           for fmt, value in epochs.items()})
            return vector(f"json_numeric_arithmetic_{matcher}_{label}", match, fields,
                          converted(raw, as_text), {"matched": True, "fields": wanted})

        yield routes("ordinary", "1234", "1234", dict(zip(unix_formats, (1234000, 1234, 1, 0))))
        yield routes("negative", "-1234", "-1234", dict(zip(unix_formats, (-1234000, -1234, -1, 0))))
        yield routes("fraction_rounds_to_one", "1.0000000000000001", "1.0000000000000001",
                     dict(zip(unix_formats, (1000, None, None, None))))
        yield routes("exact_fraction", "1.001", "1.001", dict(zip(unix_formats, (1001, None, None, None))))
        yield routes("negative_fraction", "-1.0019", "-1.0019",
                     dict(zip(unix_formats, (-1001, None, None, None))))
        yield routes("parsed_numeric_text", " \t1.001\r\n", "1.001",
                     dict(zip(unix_formats, (1001, None, None, None))), as_text=True)
        yield routes("signed_zero", "-0.0", "-0.0", dict(zip(unix_formats, (0, 0, 0, 0))))
        yield routes("wide", "9007199254740993", "9007199254740993",
                     {"unix_us": 9007199254740, "unix_ns": 9007199254})
        yield routes("safe_ms", "9007199254740991.0", "9007199254740991.0",
                     {"unix_ms": 9007199254740991, "unix_us": 9007199254740, "unix_ns": 9007199254}, names=[])
        yield routes("safe_seconds", "9007199254740.991", "9007199254740.991",
                     {"unix_s": 9007199254740991}, names=[])
        yield routes("negative_safe_seconds", "-9007199254740.991", "-9007199254740.991",
                     {"unix_s": -9007199254740991}, names=[])
        yield routes("max_ns", "9223372036854775807.0", "9223372036854775807.0",
                     {"unix_ns": 9223372036854}, names=[])
        yield routes("min_ns", "-9223372036854775808.0", "-9223372036854775808.0",
                     {"unix_ns": -9223372036854}, names=[])
        yield routes("max_ns_exponent", "9.223372036854775807e18", "9.223372036854775807e18",
                     {"unix_ns": 9223372036854}, names=[])
        yield routes("above_int64", "9223372036854775808", None, dict.fromkeys(unix_formats), names=[])
        yield routes("below_int64", "-9223372036854775809", None, dict.fromkeys(unix_formats), names=[])
        for label, raw, as_text in (
            ("true", "true", False), ("false", "false", False),
            ("quoted_number", '"1"', True), ("null", "null", True),
            ("array", "[1]", False), ("object", '{"n":1}', False),
        ):
            yield routes(label, raw, None, dict.fromkeys(unix_formats), as_text=as_text)

        # Existing typed decimal-text conversion paths must still work. An
        # explicitly parsed JSON string above cannot take the same route.
        yield routes("direct_typed_text", "1", "1", dict(zip(unix_formats, (1000, 1, 0, 0))),
                     as_text=True, prefix=())
        if matcher != "text":
            yield vector(f"json_numeric_arithmetic_{matcher}_implicit_text_control", match, [
                field("implicit", "int", binding),
                field("explicit", "int", binding, cast_int),
            ], payload(encode("1")), {"matched": True, "fields": {
                "implicit": error("type_mismatch"), "explicit": ok("int", "1"),
            }})

    # Restart R2: the JSON lane's permitted consumers are not general
    # coercions. Construct the expected value/token independently of SQL
    # or Mesh dispatch. A structured string containing JSON is intentionally
    # distinct from a structured value that was already parsed.
    consumer_rows = (
        # label, JSON token, exact int (or diagnostic), canonical hash text
        ("one", "1", "1", "1"),
        ("zero", "-0.0", "0", "0"),
        ("exponent", "4.2e1", "42", "42"),
        ("fraction", "1.25", "type_mismatch", "1.25"),
        ("fraction_rounds_to_one", "1.0000000000000001", "type_mismatch", "1"),
        ("true", "true", "type_mismatch", "true"),
        ("false", "false", "type_mismatch", "false"),
        ("string_number", '"1"', "type_mismatch", None),
        ("string_calendar", '"2026-12-02T00:00:00Z"', "type_mismatch", None),
        ("string_ip", '"192.0.2.1"', "type_mismatch", None),
        ("array", "[1]", "type_mismatch", None),
        ("object", '{"n":1}', "type_mismatch", None),
        ("null", "null", "type_mismatch", None),
    )
    calendar_formats = ("auto", "iso8601", "rfc3339", "rfc2822", "syslog", "apache")
    enum_map = {"op": "enum_map", "map": {"1": "one"}, "default": "fallback"}
    ip_mask = {"op": "mask", "mode": "ip_prefix"}
    mismatch = error("type_mismatch")

    for matcher, match, binding, payload in (
        ("object", object_match, {"path": "x"},
         lambda raw: {"kind": "object", "body_json": '{"x":' + raw + '}'}),
        ("args", args_match, source,
         lambda raw: {"kind": "args", "strings": ["", ""], "args_json": '[' + raw + ']'}),
        ("text", text_match("rest"), hole,
         lambda raw: {"kind": "text", "line": raw}),
    ):
        for label, raw, integer, canonical in consumer_rows:
            value = json.loads(raw, parse_float=Decimal)
            is_numeric = type(value) in (int, Decimal)
            # For structured S/Z, feed typed text containing a quoted JSON
            # string / null. A direct structured null never reaches cast.
            data = payload(encode(raw) if matcher != "text" and (isinstance(value, str) or value is None)
                           else raw)
            wanted_int = mismatch if integer == "type_mismatch" else ok("int", integer)
            wanted_stamp = mismatch if integer == "type_mismatch" else ok("timestamp", int(integer))
            wanted_float = ok("float", struct.pack(">d", float(raw)).hex()) if is_numeric else mismatch
            wanted_bool = ok("bool", integer == "1") if is_numeric and integer in ("0", "1") else mismatch
            prefix = (cast_json,)
            stem = f"json_consumer_{matcher}_{label}"
            yield vector(stem + "_final", match, [
                field("string", "string", binding, *prefix),
                field("enum", "enum", binding, *prefix),
                field("int", "int", binding, *prefix),
                field("float", "float", binding, *prefix),
                field("bool", "bool", binding, *prefix),
                field("timestamp", "timestamp", binding, *prefix),
                field("json", "json", binding, *prefix),
                field("repeat_timestamp", "timestamp", binding, *prefix, cast_json),
            ], data, {"matched": True, "fields": {
                "string": mismatch, "enum": mismatch, "int": wanted_int, "float": wanted_float,
                "bool": wanted_bool, "timestamp": wanted_stamp, "json": ok("json", value),
                "repeat_timestamp": wanted_stamp,
            }})
            wanted_hash = mismatch if canonical is None else hash_text(canonical)
            wanted_mask = mismatch if canonical is None else {
                "status": "redacted", "token": wanted_hash["value"],
            }
            yield vector(stem + "_hash", match, [
                field("hash", "string", binding, *prefix, hash_user),
                field("repeat_json", "string", binding, *prefix, cast_json, hash_user),
                field("repeat_hash", "string", binding, *prefix, hash_user, hash_again),
                field("nonstring", "int", binding, *prefix, hash_user),
                field("after_string", "string", binding, *prefix, cast_string, hash_user),
                field("after_explicit_int", "timestamp", binding, *prefix, cast_int),
            ], data, {"matched": True, "fields": {
                "hash": wanted_hash, "repeat_json": wanted_hash, "repeat_hash": wanted_hash,
                "nonstring": wanted_mask, "after_string": hash_text(raw),
                "after_explicit_int": error("cast_failed") if integer == "type_mismatch" else wanted_stamp,
            }}, context={"hmac_keys": keys})

            yield vector(stem + "_nonnumeric", match, [
                field("lower", "string", binding, *prefix, lower),
                field("enum", "enum", binding, *prefix, enum_map),
                field("ip", "string", binding, *prefix, ip_mask),
                field("mask", "string", binding, *prefix, mask),
                field("drop", "json", binding, *prefix, drop),
                field("cast_string", "string", binding, *prefix, cast_string),
            ], data, {"matched": True, "fields": {
                "lower": mismatch, "enum": mismatch, "ip": error("invalid_ip"),
                "mask": redacted, "drop": dropped, "cast_string": ok("string", raw),
            }})

        # Explicit calendar formats reject quoted JSON timestamps even
        # though the corresponding ordinary typed text is valid.
        calendar = '"2026-12-02T00:00:00Z"'
        yield vector(f"json_consumer_{matcher}_calendar_formats", match, [
            field(fmt, "timestamp", binding, cast_json, parse_time(fmt)) for fmt in calendar_formats
        ], payload(encode(calendar) if matcher != "text" else calendar), {"matched": True, "fields": {
            fmt: error("invalid_time") for fmt in calendar_formats
        }})
        yield vector(f"json_consumer_{matcher}_hash_missing_keys", match, [
            field("hash", "string", binding, cast_json, hash_user),
        ], payload("true"), {"matched": True, "fields": {"hash": mismatch}})

        # Explicitly parsed typed text must go through the same consumer
        # dispatch, including JSON whitespace around a boolean scalar.
        padded_bool = " \ttrue\r\n"
        yield vector(f"json_consumer_{matcher}_parsed_bool_whitespace", match, [
            field("hash", "string", binding, cast_json, hash_user),
            field("repeat", "string", binding, cast_json, cast_json, hash_user),
            field("text", "string", binding, cast_json, cast_string),
            field("bool", "bool", binding, cast_json, cast_bool),
        ], payload(encode(padded_bool) if matcher != "text" else padded_bool), {"matched": True, "fields": {
            "hash": hash_text("true"), "repeat": hash_text("true"), "text": ok("string", "true"),
            "bool": error("cast_failed"),
        }}, context={"hmac_keys": keys})

        yield vector(f"json_consumer_{matcher}_numeric_reentry", match, [
            field("int_json_hash", "string", binding, cast_json, cast_int, cast_json, hash_user),
            field("float_string", "string", binding, cast_json, cast_float, cast_string),
            field("float_hash", "string", binding, cast_json, cast_float, hash_user),
            field("bool_json_hash", "string", binding, cast_json, cast_bool, cast_json, hash_user),
            field("time", "timestamp", binding, cast_json, cast_int),
        ], payload("1.00"), {"matched": True, "fields": {
            "int_json_hash": hash_text("1"), "float_string": ok("string", "1"),
            "float_hash": hash_text("1"), "bool_json_hash": hash_text("true"),
            "time": ok("timestamp", 1),
        }}, context={"hmac_keys": keys})

        # Preserve the reviewed Mesh canonical hash convention without
        # changing exact JSON text casts or accepted timestamp range.
        for label, raw, canonical in (
            ("decimal_one", "1.00", "1"),
            ("small_fixed", "1e-6", "0.000001"),
            ("small_scientific", "1e-7", "1e-7"),
            ("large_fixed", "1e20", "100000000000000000000"),
            ("large_scientific", "1e21", "1e+21"),
            ("negative_fixed", "-1.25e20", "-125000000000000000000"),
            ("wide_rounding", "9007199254740993", "9007199254740992"),
            ("nonfinite", "1e9999", None),
        ):
            wanted = mismatch if canonical is None else hash_text(canonical)
            yield vector(f"json_consumer_{matcher}_hash_numeric_{label}", match, [
                field("json_scalar", "string", binding, cast_json, hash_user),
                field("raw", "string", binding, hash_user),
                field("explicit_text", "string", binding, cast_json, cast_string),
            ], payload(raw), {"matched": True, "fields": {
                "json_scalar": wanted,
                "raw": hash_text(raw) if matcher == "text" else wanted,
                "explicit_text": ok("string", raw),
            }}, context={"hmac_keys": keys})

        # Implicit numeric timestamp errors keep their integer diagnostics;
        # explicit parse_time errors are still invalid_time.
        for label, raw, diagnostic in (
            ("fraction", "1.0000000000000001", "type_mismatch"),
            ("overflow", "9223372036854775808", "int_overflow"),
        ):
            yield vector(f"json_consumer_{matcher}_timestamp_error_{label}", match, [
                field("wrapped", "timestamp", binding, cast_json),
                field("explicit", "timestamp", binding, cast_json, parse_time("unix_ms")),
            ], payload(raw), {"matched": True, "fields": {
                "wrapped": error(diagnostic), "explicit": error("invalid_time"),
            }})

        if matcher != "text":
            yield vector(f"json_consumer_{matcher}_typed_controls", match, [
                field("raw", "string", binding),
                field("hash", "string", binding, hash_user),
                field("number_without_cast", "int", binding),
                field("number_with_cast", "int", binding, cast_int),
                field("mapped", "enum", binding, enum_map),
                field("lower", "string", binding, lower),
            ], payload(encode("1")), {"matched": True, "fields": {
                "raw": ok("string", "1"), "hash": hash_text("1"),
                "number_without_cast": mismatch, "number_with_cast": ok("int", "1"),
                "mapped": ok("enum", "one"), "lower": ok("string", "1"),
            }}, context={"hmac_keys": keys})
            yield vector(f"json_consumer_{matcher}_structured_null_is_missing", match, [
                field("hash", "string", binding, cast_json, hash_user),
                field("timestamp", "timestamp", binding, cast_json),
                field("mask", "string", binding, cast_json, mask),
                field("drop", "json", binding, cast_json, drop),
            ], payload("null"), {"matched": True, "fields": {
                name: {"status": "missing"} for name in ("hash", "timestamp", "mask", "drop")
            }}, context={"hmac_keys": keys})

    # A leading cast on an int hole takes the special scale path. It must
    # consume the JSON scalar without reinterpreting it as an unchecked
    # textual integer, while preserving the prior raw-hole range behavior.
    for label, raw in (("ordinary", "1"), ("wide", "9007199254740993")):
        yield vector(f"json_numeric_arithmetic_int_hole_{label}", text_match("int"), [
            field(name, "float", hole, cast_json, op)
            for name, (op, _) in arithmetic.items()
        ], {"kind": "text", "line": raw}, {"matched": True, "fields": {
            name: arithmetic_result(raw, name) for name in arithmetic
        }})
    for name, match, data in (
        ("object", object_match, {"kind": "object", "body_json": '{"x": 1 . 2}'}),
        ("args", args_match, {"kind": "args", "strings": ["", ""], "args_json": '[1e + 2]'}),
    ):
        yield vector(f"reject_malformed_{name}_json", match, [], data, {"matched": False})

    for name, kind, raw, canonical, cast in (
        ("int", "int", "+00042", "42", cast_int),
        ("float", "float", ".5E+1", "4014000000000000", cast_float),
        ("bool", "word", "TRUE", True, cast_bool),
    ):
        yield vector(f"lower_text_{name}", text_match(kind), [
            field("direct", name, hole), field("lowered", name, hole, lower),
            field("lexeme", "string", hole),
        ], {"kind": "text", "line": raw}, {"matched": True, "fields": {
            "direct": ok(name, canonical), "lowered": ok(name, canonical), "lexeme": ok("string", raw),
        }})
        yield vector(f"lower_structured_{name}", args_match, [
            field("direct", name, source), field("lowered", name, source, lower),
            field("cast", name, source, lower, cast),
        ], {"kind": "args", "strings": ["", ""], "args": [raw]}, {"matched": True, "fields": {
            "direct": error("type_mismatch"), "lowered": error("type_mismatch"), "cast": ok(name, canonical),
        }})

    for sign, expected_ms, expected_float in (("+", 10000, "4024000000000000"), ("-", 100, "3fb999999999999a")):
        padded = "1E" + sign + "0" * 32 + "1"
        yield vector(f"padded_exponent_{sign}", text_match("float"), [
            field("lexeme", "string", hole), field("numeric", "float", hole),
            field("seconds", "timestamp", hole, parse_time("unix_s")),
        ], {"kind": "text", "line": padded}, {"matched": True, "fields": {
            "lexeme": ok("string", padded), "numeric": ok("float", expected_float),
            "seconds": ok("timestamp", expected_ms),
        }})

    yield vector("fractional_seconds_decimal_then_truncate", text_match("rest"), [
        field("raw", "timestamp", hole, parse_time("unix_s")),
        field("float", "timestamp", hole, cast_float, parse_time("unix_s")),
    ], {"kind": "text", "line": "-1.005"}, {"matched": True, "fields": {
        "raw": ok("timestamp", -1005), "float": ok("timestamp", -1005),
    }})
    for name, number, expected in (
        ("integral", Decimal("-1500000.0"), [-1500000, -1500, -1]),
        ("fractional", Decimal("-1500000.5"), [None, None, None]),
        ("overflow", Decimal("9223372036854775808"), [None, None, None]),
    ):
        yield vector(f"unix_subsecond_{name}", args_match, [
            field(fmt + suffix, "timestamp", source, *ops, parse_time(fmt))
            for fmt in formats for suffix, ops in (("", []), ("_float", [cast_float]))
        ], {"kind": "args", "strings": ["", ""], "args": [number]}, {"matched": True, "fields": {
            fmt + suffix: ok("timestamp", value) if value is not None else error("invalid_time")
            for fmt, value in zip(formats, expected) for suffix in ("", "_float")
        }})
    yield vector("unix_subsecond_fractional_text", text_match("rest"), [
        field(fmt, "timestamp", hole, parse_time(fmt)) for fmt in ("unix_ms", "unix_us", "unix_ns")
    ], {"kind": "text", "line": "-1500000.5"}, {"matched": True, "fields": {
        fmt: error("invalid_time") for fmt in ("unix_ms", "unix_us", "unix_ns")
    }})

    yield vector("compact_iso_offset", text_match("time"), [
        field("iso", "timestamp", hole, parse_time("iso8601")),
        field("rfc", "timestamp", hole, parse_time("rfc3339")),
    ], {"kind": "text", "line": "1970-01-01T05:30:00.125+0530"}, {"matched": True, "fields": {
        "iso": ok("timestamp", 125), "rfc": ok("timestamp", 125),
    }})
    yield vector("apostrophe_escape_inside_double_quotes", text_match("quoted"),
                 [field("x", "string", hole)], {"kind": "text", "line": "\"it\\'s\""},
                 {"matched": True, "fields": {"x": ok("string", "it's")}})

    for kind, line, matched, left in (
        ("word", "<secret:jwt> tail", True, ok("string", "<secret")),
        ("word", "<secret:jwt>:tail", True, {"status": "redacted", "token": "<secret:jwt>"}),
        ("int", "<secret:jwt> tail", False, None),
        ("int", "<secret:jwt>:tail", True, {"status": "redacted", "token": "<secret:jwt>"}),
    ):
        yield vector(f"token_before_colon_{kind}_{line.endswith(':tail')}", {"kind": "text", "segments": [
            {"hole": "x", "class": kind}, {"lit": ":"}, {"hole": "tail", "class": "rest"},
        ]}, [field("x", "string", hole), field("tail", "string", {"hole": "tail"})],
            {"kind": "text", "line": line}, {"matched": matched, "fields": {
                "x": left, "tail": ok("string", "tail" if line.endswith(":tail") else "jwt> tail"),
            }})

    pseudonym = "<email:9f2c41d07a3b55e1>"
    token_map = {"op": "enum_map", "map": {"hello": pseudonym, f"<user:{tag}>": pseudonym}}
    token_digest = hmac.digest(keys["edge"].encode(), pseudonym.encode(), hashlib.sha256)
    token_tag = hmac.digest(keys["server"].encode(), token_digest, hashlib.sha256).hex()[:16]
    yield vector("hash_tracks_generated_tag_identity", args_match, [
        field("lowered_token_shape", "string", source, token_map, lower, hash_again),
        field("mapped_generated_tag", "string", source, hash_user, token_map, hash_again),
    ], {"kind": "args", "strings": ["", ""], "args": ["hello"]}, {"matched": True, "fields": {
        "lowered_token_shape": ok("string", f"<other:{token_tag}>"),
        "mapped_generated_tag": ok("string", f"<other:{token_tag}>"),
    }}, context={"hmac_keys": keys})
    yield vector("token_shaped_transform_output_requires_hash_keys", args_match, [
        field("x", "string", source, token_map, hash_again),
    ], {"kind": "args", "strings": ["", ""], "args": ["hello"]},
        {"matched": True, "fields": {"x": error("type_mismatch")}})

    for name, delimiter, line, left, right in (
        ("whole", ";", "<card>;<card>", {"status": "redacted", "token": "<card>"},
         {"status": "redacted", "token": "<card>"}),
        ("leading", ";", "<card> note;<card> note", ok("string", "<card> note"), ok("string", "<card> note")),
        ("internal_delimiter", ":", "<secret:jwt> tail", ok("string", "<secret"), ok("string", "jwt> tail")),
    ):
        yield vector(f"until_rest_token_{name}", {"kind": "text", "segments": [
            {"hole": "x", "class": "until"}, {"lit": delimiter}, {"hole": "tail", "class": "rest"},
        ]}, [field("x", "string", hole), field("tail", "string", {"hole": "tail"})],
            {"kind": "text", "line": line}, {"matched": True, "fields": {"x": left, "tail": right}})

    for line, valid in (
        ("1::2:3:4:5:6:7", True), ("1::2:3:4:5:6:7:8", False),
        ("1::2:3:4:5:192.0.2.1", True), ("1::2:3:4:5:6:192.0.2.1", False),
    ):
        yield vector("ipv6_compression_" + line, text_match("ip"),
                     [field("x", "string", hole)], {"kind": "text", "line": line},
                     {"matched": valid, "fields": {"x": ok("string", line)}})

    strings = ["\\" + "/" * 32768, "", ""]
    payload = "a" * (65536 - len(encode([strings, [1, ""]]).encode()))
    for number in (1, 10):
        yield vector(f"args_slashes_at_size_boundary_{number}", {"kind": "args", "strings": strings},
                     [field("x", "int", source)], {"kind": "args", "strings": strings, "args": [number, payload]},
                     {"matched": number == 1, "fields": {"x": ok("int", str(number))}})

    yield {
        "id": "duplicate_spec_literal",
        "spec_json": r'{"spec_version":1,"match":{"kind":"text","segments":[{"lit":"first","l\u0069t":"second"}]},"fields":[]}',
        "sql": {"supported": False, "refusal_code": "duplicate_spec_key"},
    }


    # R3: shortest binary64 text must preserve incumbent Mesh/Rust
    # identities rather than Dragonbox/JS's ties-to-even choice.
    canonical_rows = (
        ("lower_even", "1000000000000000.25", "430c6bf526340002", "1000000000000000.3"),
        ("negative_lower_even", "-1000000000000000.25", "c30c6bf526340002", "-1000000000000000.3"),
        ("already_upper_even", "1000000000000000.75", "430c6bf526340006", "1000000000000000.8"),
        ("negative_upper_even", "-1000000000000000.75", "c30c6bf526340006", "-1000000000000000.8"),
        ("neighbor_below", "1000000000000000.125", "430c6bf526340001", "1000000000000000.1"),
        ("neighbor_above", "1000000000000000.375", "430c6bf526340003", "1000000000000000.4"),
        ("hundredth_tie", "100000000000000.125", "42d6bcc41e900008", "100000000000000.13"),
        ("thousandth_tie", "10000000000000.0625", "42a2309ce5400020", "10000000000000.063"),
        ("ten_thousandth_tie", "1000000000000.03125", "426d1a94a2000100", "1000000000000.0313"),
        ("min_subnormal", "5e-324", "0000000000000001", "5e-324"),
        ("second_subnormal", "1e-323", "0000000000000002", "1e-323"),
        ("underflow", "1e-325", "0000000000000000", "0"),
        ("negative_underflow", "-1e-325", "8000000000000000", "0"),
        ("negative_zero", "-0.0", "8000000000000000", "0"),
        ("carry_to_one", "0.99999999999999995", "3ff0000000000000", "1"),
        ("carry_to_fixed", "0.00000099999999999999995", "3eb0c6f7a0b5ed8d", "0.000001"),
        ("carry_to_scientific", "999999999999999999999", "444b1ae4d6e2ef50", "1e+21"),
        ("below_fixed_window", "9.999999999999997e-7", "3eb0c6f7a0b5ed8c", "9.999999999999997e-7"),
        ("min_normal", "2.2250738585072014e-308", "0010000000000000", "2.2250738585072014e-308"),
        ("max_finite", "1.7976931348623157e+308", "7fefffffffffffff", "1.7976931348623157e+308"),
    )
    for matcher, match, binding, payload in (
        ("object", object_match, {"path": "x"},
         lambda raw: {"kind": "object", "body_json": '{"x":' + raw + '}'}),
        ("args", args_match, source,
         lambda raw: {"kind": "args", "strings": ["", ""], "args_json": '[' + raw + ']'}),
        ("text", text_match("rest"), hole,
         lambda raw: {"kind": "text", "line": raw}),
    ):
        for label, raw, bits, canonical in canonical_rows:
            hashed = hash_text(canonical)
            yield vector(f"r3_float_text_{matcher}_{label}", match, [
                field("bits", "float", binding, cast_float),
                field("typed_string", "string", binding, cast_float, cast_string),
                field("typed_hash", "string", binding, cast_float, hash_user),
                field("direct_hash", "string", binding, hash_user),
                field("json_hash", "string", binding, cast_json, hash_user),
                field("json_lexeme", "string", binding, cast_json, cast_string),
            ], payload(raw), {"matched": True, "fields": {
                "bits": ok("float", bits), "typed_string": ok("string", canonical),
                "typed_hash": hashed, "direct_hash": hash_text(raw) if matcher == "text" else hashed,
                "json_hash": hashed, "json_lexeme": ok("string", raw),
            }}, context={"hmac_keys": keys})

        raw = "9007199254740993"
        yield vector(f"r3_exact_int_hash_{matcher}", match, [
            field("typed_int", "string", binding, cast_int, hash_user),
            field("json_int", "string", binding, cast_json, cast_int, hash_user),
            field("json_lexeme", "string", binding, cast_json, cast_string),
        ], payload(raw), {"matched": True, "fields": {
            "typed_int": hash_text(raw), "json_int": hash_text(raw),
            "json_lexeme": ok("string", raw),
        }}, context={"hmac_keys": keys})

        if matcher != "text":
            for label, raw, wanted, explicit in (
                ("one", "1.00", ok("timestamp", 1), ok("timestamp", 1)),
                ("fraction", "1.25", error("type_mismatch"), error("invalid_time")),
                ("overflow", "9223372036854775808", error("int_overflow"), error("invalid_time")),
                ("negative_overflow", "-9223372036854775809", error("int_overflow"), error("invalid_time")),
            ):
                yield vector(f"r3_direct_timestamp_{matcher}_{label}", match, [
                    field("implicit", "timestamp", binding),
                    field("explicit", "timestamp", binding, parse_time("unix_ms")),
                    field("wrapped", "timestamp", binding, cast_json),
                ], payload(raw), {"matched": True, "fields": {
                    "implicit": wanted, "explicit": explicit, "wrapped": wanted,
                }})


# Four retained pre-canonical private fixtures historically supplied
# hypothetical fields even when the input must not match. Keep their exact
# source objects, but project only the no-match expectation. New fixtures
# and all actual results must satisfy the strict canonical envelope.
LEGACY_UNMATCHED_FIELDS = frozenset({
    "token_before_colon_int_False",
    "ipv6_compression_1::2:3:4:5:6:7:8",
    "ipv6_compression_1::2:3:4:5:6:192.0.2.1",
    "args_slashes_at_size_boundary_10",
})


def compare_fixture_result(vector, actual):
    expected = vector["expected"]
    if (vector["id"] in LEGACY_UNMATCHED_FIELDS and expected.get("matched") is False
            and set(expected) == {"matched", "fields"}):
        expected = {"matched": False}
    try:
        diffs, _ = compare_match_results("expected", expected, "sql", actual,
                                         strict_error_codes=True)
    except (ValueError, TypeError) as exc:
        raise AssertionError(f"invalid canonical result: {exc}") from exc
    if diffs:
        raise AssertionError("; ".join(diffs))


def evaluate(url, vector, plan, *, query_timeout=15):
    validated_input(vector)
    if not vector["sql"]["supported"]:
        error = plan.get("error", "")
        if not error.startswith(vector["sql"]["refusal_code"] + ":"):
            raise AssertionError(f"expected {vector['sql']['refusal_code']} refusal, got {error or 'compiled SQL'}")
        return "refused"
    if "error" in plan:
        raise AssertionError(f"unexpected compiler error: {plan['error']}")

    data = vector["input"]
    kind = data["kind"]
    body, args = sql_input(vector, encode=encode, private_fixture=True)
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
    actual = json.loads(query(url, sql, params, query_timeout=query_timeout), parse_float=Decimal)
    matched = actual["matched"]
    if not isinstance(matched, bool) and (type(matched) is not int or matched not in (0, 1)):
        raise AssertionError(f"invalid matched projection: {matched!r}")
    result = {"matched": bool(matched)}
    if result["matched"]:
        result["fields"] = {}
        for index, field in enumerate(plan["fields"]):
            status, value, detail = (actual[f"{prefix}{index}"] for prefix in "svd")
            assert status == "ok" or value is None, "non-success field exposed a typed value"
            assert status in ("parse_error", "redacted") or detail is None, "field exposed unexpected detail"
            entry = {"status": status}
            if status == "ok":
                kind = field["kind"]
                if kind == "json":
                    try:
                        value = json.loads(value, parse_float=Decimal)
                    except json.JSONDecodeError as error:
                        raise AssertionError(f"{field['name']}: SQL returned invalid JSON {value!r}") from error
                elif kind in ("timestamp", "int"):
                    if type(value) not in (int, str):
                        raise AssertionError(f"{field['name']}: invalid integer projection {value!r}")
                    try:
                        integer = validate_int64_str(str(value))
                    except ValidationError as exc:
                        raise AssertionError(f"{field['name']}: {exc}") from exc
                    value = integer if kind == "timestamp" else str(integer)
                entry.update(type=kind, value=value)
            elif status in ("parse_error", "redacted"):
                entry["code" if status == "parse_error" else "token"] = detail
            result["fields"][field["name"]] = entry
    compare_fixture_result(vector, result)
    return "evaluated"


def load_golden_vectors(paths):
    vectors = []
    for path in verify_suite_paths(paths) if paths else ():
        suite = load_suite(path)
        for vector in suite["vectors"]:
            vector["context"] = suite["context"] | vector.get("context", {})
            vectors.append(vector)
    return vectors


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--meshc", default="meshc")
    parser.add_argument("--url", required=True)
    parser.add_argument("--select", help="run only vectors whose ID contains this string")
    parser.add_argument("--workers", type=int, default=4,
                        help="parallel fixture queries (default: 4)")
    parser.add_argument("--query-timeout", type=int, default=15,
                        help="per-query ClickHouse time budget in this test harness (default: 15 seconds)")
    parser.add_argument("suites", type=Path, nargs="*")
    options = parser.parse_args()
    if not 1 <= options.workers <= 8 or not 1 <= options.query_timeout <= 120:
        parser.error("workers must be 1-8 and query-timeout must be 1-120 seconds")
    url = urlsplit(options.url)
    if url.scheme != "http" or url.hostname not in {"localhost", "127.0.0.1", "::1"}:
        parser.error("use the loopback HTTP URL of a local test ClickHouse")
    vectors = list(fixture_vectors()) + load_golden_vectors(options.suites)
    if options.select:
        vectors = [vector for vector in vectors if options.select in vector["id"]]
    if not vectors:
        parser.error("no vectors selected")

    fixture = Path(__file__).resolve().parent
    version = query(options.url, "SELECT version()").strip()
    print(f"ClickHouse {version}", flush=True)
    with tempfile.TemporaryDirectory(prefix="parser-sql-") as directory:
        binary = str(Path(directory) / "fixture")
        command = [options.meshc, "build", str(fixture), "--output", binary]
        print(shlex.join(command), flush=True)
        subprocess.run(command, check=True)
        specs = list(dict.fromkeys(map(spec_source, vectors)))
        plans = plans_for(binary, specs)

    def run(vector):
        try:
            return evaluate(options.url, vector, plans[spec_source(vector)],
                            query_timeout=options.query_timeout), None
        except (RuntimeError, AssertionError) as error:
            return "failed", f"{vector['id']}: {error}"

    counts = {"evaluated": 0, "refused": 0, "failed": 0}
    with ThreadPoolExecutor(max_workers=options.workers) as pool:
        for status, error in pool.map(run, vectors):
            counts[status] += 1
            if error:
                print(error, flush=True)
    print("  ".join(f"{name}={count}" for name, count in counts.items()))
    return 1 if counts["failed"] else 0


if __name__ == "__main__":
    raise SystemExit(main())
