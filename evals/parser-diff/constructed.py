"""Expected values from the generator's chosen bindings, not from a matcher.

This is deliberately not a fourth general parser. Only the operations used
by clean construction are supported; adding a construction which needs a
new operation must extend this oracle. Ambiguous bindings and unsettled
numeric contracts are recorded separately; runtime comparisons still run.
"""
from __future__ import annotations

from datetime import datetime, timezone
from decimal import Decimal
from math import gcd, isfinite
import re
from typing import Any

from canonical import INT64_MIN, INT64_MAX, float64_to_hex, loads_lossless


class FieldError(Exception):
    pass


class OpenDomain(Exception):
    pass


SAFE_INT = (1 << 53) - 1
TIME = dict(zip(("ns", "us", "ms", "s", "m", "h", "d"),
                (1, 1000, 10**6, 10**9, 60*10**9, 3600*10**9, 86400*10**9)))
BYTES = {**dict(zip(("B", "KB", "MB", "GB", "TB"), (1000**i for i in range(5)))),
         **dict(zip(("KiB", "MiB", "GiB", "TiB"), (1024**i for i in range(1, 5))))}


def _int64(value: Any, mismatch: str) -> int:
    if isinstance(value, bool):
        raise FieldError(mismatch)
    if isinstance(value, str) and not re.fullmatch(r"[+-]?[0-9]+", value):
        raise FieldError(mismatch)
    if not isinstance(value, (str, int, float, Decimal)):
        raise FieldError(mismatch)
    n = int(value)
    if not isinstance(value, str) and value != n:
        raise FieldError(mismatch)
    if not INT64_MIN <= n <= INT64_MAX:
        raise FieldError("int_overflow")
    return n


def _float(value: Any, mismatch: str) -> float:
    if isinstance(value, bool) or not isinstance(value, (str, int, float, Decimal)):
        raise FieldError(mismatch)
    if isinstance(value, str) and not re.fullmatch(
        r"[+-]?(?:[0-9]+(?:\.[0-9]+)?|\.[0-9]+)(?:[eE][+-]?[0-9]+)?", value
    ):
        raise FieldError(mismatch)
    n = float(value)
    if not isfinite(n):
        raise FieldError("float_overflow")
    return n


def _time(token: str, context: dict[str, Any]) -> int:
    # These are the three calendar forms selected by the generator.
    if "/" in token:
        instant = datetime.strptime(token, "%d/%b/%Y:%H:%M:%S %z")
    elif token[0].isalpha():
        year = datetime.fromtimestamp(context["reference_ts_ms"] / 1000, timezone.utc).year
        instant = datetime.strptime(f"{year} {token}", "%Y %b %d %H:%M:%S").replace(tzinfo=timezone.utc)
    else:
        instant = datetime.fromisoformat(token.replace("Z", "+00:00"))
    elapsed = instant - datetime(1970, 1, 1, tzinfo=timezone.utc)
    return (elapsed.days * 86400 + elapsed.seconds) * 1000 + elapsed.microseconds // 1000


def _unix(value: Any, fmt: str) -> int:
    if fmt == "unix_s":
        # Decimal construction uses the source token, or the shortest decimal
        # spelling after an explicit binary64 conversion.
        ms = int(Decimal(str(value)) * 1000)
        if not INT64_MIN <= ms <= INT64_MAX:
            raise FieldError("invalid_time")
    else:
        try:
            integer = _int64(value, "invalid_time")
        except FieldError:
            raise FieldError("invalid_time") from None
        factor = {"unix_ms": 1, "unix_us": 1000, "unix_ns": 10**6}[fmt]
        ms = (abs(integer) // factor) * (-1 if integer < 0 else 1)
    if abs(ms) > SAFE_INT:
        raise OpenDomain("timestamp result domain (#45)")
    return ms


def _quoted(token: str) -> str:
    # Decode the generated quote repertoire via JSON, not scanner boundaries.
    # A JSON string requires escaping double quotes even inside single quotes.
    body = token[1:-1]
    body = re.sub(r'\\.|"', lambda m: {"\\'": "'", '"': '\\"'}.get(m[0], m[0]), body)
    return loads_lossless('"' + body + '"')


def _has_open_json_number(value: Any) -> bool:
    if isinstance(value, bool):
        return False
    if isinstance(value, (int, Decimal)):
        return abs(value) > SAFE_INT or Decimal(str(float(value))) != value
    if isinstance(value, list):
        return any(_has_open_json_number(v) for v in value)
    if isinstance(value, dict):
        return any(_has_open_json_number(v) for v in value.values())
    return False


def _field(field: dict[str, Any], value: Any, hole_class: str | None,
           context: dict[str, Any]) -> dict[str, Any]:
    target = field["type"]
    ops = field.get("transforms", [])
    structured = hole_class is None
    if structured and value is None:
        return {"status": "missing"}
    if isinstance(value, str) and value == "<card>":
        return {"status": "redacted", "token": value}
    if isinstance(value, str) and value == "<email:9f2c41d07a3b55e1>":
        return {"status": "ok", "type": "string", "value": value} if target == "string" else {
            "status": "redacted", "token": value}
    try:
        if hole_class == "quoted":
            value = _quoted(value)
        if hole_class == "json":
            value = loads_lossless(value)
        if hole_class == "int" and target != "string":
            # A lexically valid integer still has a field-level range check
            # before implicit numeric conversion and scaling.
            _int64(value, "cast_failed")
        for op in ops:
            name = op["op"]
            if name == "lower":
                value = value.lower()
            elif name == "scale":
                n = _float(value, "type_mismatch")
                value = n * op["mul"] if "mul" in op else n / op["div"]
            elif name == "unit":
                table = TIME if op["from"] in TIME else BYTES
                mul, div = table[op["from"]], table[op["to"]]
                common = gcd(mul, div)
                value = (_float(value, "type_mismatch") * (mul // common)) / (div // common)
            elif name == "cast":
                if op["to"] == "float":
                    value = _float(value, "cast_failed")
                elif op["to"] == "int":
                    value = int(value) if isinstance(value, bool) else _int64(value, "cast_failed")
                elif op["to"] == "bool":
                    if isinstance(value, str):
                        value = {"true": True, "1": True, "false": False, "0": False}.get(value.lower(), value)
                    if not isinstance(value, bool):
                        if isinstance(value, (int, Decimal)) and value in (0, 1):
                            value = bool(value)
                        else:
                            raise FieldError("cast_failed")
                else:
                    raise AssertionError(f"unhandled constructed cast {op}")
            elif name == "parse_time":
                value = _unix(value, op["format"])
            else:
                raise AssertionError(f"unhandled constructed transform {op}")
        if target == "int":
            if structured and not ops and isinstance(value, str):
                raise FieldError("type_mismatch")
            value = str(_int64(value, "type_mismatch" if structured else "cast_failed"))
        elif target == "float":
            value = float64_to_hex(_float(value, "cast_failed"))
        elif target == "bool":
            if not isinstance(value, bool):
                raise FieldError("type_mismatch")
        elif target == "timestamp" and not ops:
            value = _time(value, context)
        elif target == "json":
            if _has_open_json_number(value):
                raise OpenDomain("structured JSON number precision (#45)")
        elif target not in ("string", "timestamp"):
            raise AssertionError(f"unhandled constructed type {target}")
        return {"status": "ok", "type": target, "value": value}
    except FieldError as error:
        return {"status": "parse_error", "code": str(error)}


def from_bindings(spec: dict[str, Any], input_obj: dict[str, Any],
                  context: dict[str, Any], holes: dict[str, str] | None = None) -> dict[str, Any]:
    """Project the original (pre-render) bindings into per-field expectations."""
    match = spec["match"]
    segments = match.get("segments", match.get("message", {}).get("segments", []))
    classes = {seg["hole"]: seg.get("class", "word") for seg in segments if "hole" in seg}
    literals = [seg["lit"] for seg in segments if "lit" in seg]
    if holes is not None and any(lit in text for lit in literals for text in holes.values()):
        return {"fields": {}, "excluded": {field["name"]: "literal collision" for field in spec["fields"]}}
    expected: dict[str, Any] = {}
    excluded: dict[str, str] = {}
    for field in spec["fields"]:
        source = field["from"]
        hole_class = None
        if "hole" in source:
            assert holes is not None
            value = holes[source["hole"]]
            hole_class = classes[source["hole"]]
        elif "arg" in source:
            value = input_obj["args"][source["arg"]]
        else:
            value = input_obj["object"]
            for key in source["path"].split("."):
                value = value.get(key) if isinstance(value, dict) else None
        try:
            expected[field["name"]] = _field(field, value, hole_class, context)
        except OpenDomain as error:
            excluded[field["name"]] = str(error)
    return {"fields": expected, "excluded": excluded}
