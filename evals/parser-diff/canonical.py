"""Lossless canonical result codec, validators, and SQL refusal normalization.

Implements section 17 / section 5 canonical encoding and strict validation:
  - Signed 64-bit integers are preserved losslessly as exact Python ``int`` or
    canonical base-10 decimal strings (never routed through float64).
  - Floating-point values compare bit-for-bit via 16-char big-endian lowercase
    IEEE 754 binary64 hex (finite values only; +0.0 != -0.0).
  - Timestamps compare as exact signed 64-bit integer Unix milliseconds.
  - Strings and enums compare as exact UTF-8 byte sequences (no normalization).
  - JSON fields compare structurally with arbitrary-precision exact numbers.
  - Field statuses are validated strictly against the five discriminated
    variants (``ok``, ``redacted``, ``dropped``, ``missing``, ``parse_error``);
    this module never infers or guesses a parse status.
"""

from __future__ import annotations

from decimal import Decimal, localcontext
import json
import math
import re
import struct
from typing import Any

INT64_MIN = -(1 << 63)
INT64_MAX = (1 << 63) - 1

VALID_FIELD_STATUSES = frozenset({"ok", "redacted", "dropped", "missing", "parse_error"})
VALID_FIELD_TYPES = frozenset({"string", "enum", "int", "float", "bool", "timestamp", "json"})
DOCUMENTED_SQL_REFUSAL_CODES = frozenset({"unsupported_json_hole"})

_INT64_RE = re.compile(r"^(?:0|-?[1-9][0-9]*)$")
_FLOAT64_HEX_RE = re.compile(r"^[0-9a-f]{16}$")


class ValidationError(ValueError):
    """Raised when a runner emits a malformed or non-canonical result."""


def is_exact_int(value: Any) -> bool:
    """Return True iff *value* is a Python int and not a bool."""
    return isinstance(value, int) and not isinstance(value, bool)


def loads_lossless(text: str) -> Any:
    """Parse JSON preserving exact integers and arbitrary-precision decimals."""
    return json.loads(text, parse_float=Decimal)


def dumps_lossless(value: Any, *, sort_keys: bool = False) -> str:
    """Serialize *value* to compact JSON without losing int64 or Decimal precision."""
    if value is None:
        return "null"
    if isinstance(value, bool):
        return "true" if value else "false"
    if isinstance(value, int):
        return str(value)
    if isinstance(value, Decimal):
        if not value.is_finite():
            raise ValueError(f"non-finite Decimal cannot be encoded as JSON: {value!r}")
        return str(value)
    if isinstance(value, float):
        if not math.isfinite(value):
            raise ValueError(f"non-finite float cannot be encoded as JSON: {value!r}")
        return json.dumps(value, allow_nan=False)
    if isinstance(value, str):
        return json.dumps(value, ensure_ascii=False)
    if isinstance(value, (list, tuple)):
        return "[" + ",".join(dumps_lossless(item, sort_keys=sort_keys) for item in value) + "]"
    if isinstance(value, dict):
        items = sorted(value.items(), key=lambda kv: kv[0]) if sort_keys else value.items()
        parts: list[str] = []
        for k, v in items:
            if not isinstance(k, str):
                raise TypeError(f"JSON object key must be str, got {type(k).__name__}")
            parts.append(json.dumps(k, ensure_ascii=False) + ":" + dumps_lossless(v, sort_keys=sort_keys))
        return "{" + ",".join(parts) + "}"
    raise TypeError(f"unsupported JSON value type: {type(value).__name__}")


def float64_to_hex(value: float) -> str:
    """Encode a finite IEEE 754 binary64 float as 16 lowercase big-endian hex chars."""
    if not isinstance(value, (int, float)) or isinstance(value, bool):
        raise ValidationError(f"expected float, got {type(value).__name__}")
    fval = float(value)
    if not math.isfinite(fval):
        raise ValidationError(f"float value must be finite, got {value!r}")
    return struct.pack(">d", fval).hex()


def validate_float64_hex(hex_str: Any) -> str:
    """Validate a canonical 16-char lowercase finite IEEE 754 binary64 hex string."""
    if not isinstance(hex_str, str) or not _FLOAT64_HEX_RE.fullmatch(hex_str):
        raise ValidationError(
            f"float value must be 16 lowercase hex chars, got {hex_str!r}"
        )
    bits = int(hex_str, 16)
    exponent = (bits >> 52) & 0x7FF
    if exponent == 0x7FF:
        raise ValidationError(f"non-finite IEEE 754 binary64 pattern: {hex_str}")
    return hex_str


def hex_to_float64(hex_str: str) -> float:
    """Decode a validated 16-char big-endian IEEE 754 binary64 hex string."""
    validate_float64_hex(hex_str)
    return struct.unpack(">d", bytes.fromhex(hex_str))[0]


def validate_int64_str(text: Any) -> int:
    """Validate a canonical signed 64-bit decimal integer string."""
    if not isinstance(text, str) or not _INT64_RE.fullmatch(text):
        raise ValidationError(
            f"int value must be canonical base-10 decimal string, got {text!r}"
        )
    parsed = int(text)
    if parsed < INT64_MIN or parsed > INT64_MAX:
        raise ValidationError(f"int value out of signed 64-bit range: {text}")
    return parsed


def validate_int64_value(value: Any, *, label: str = "timestamp") -> int:
    """Validate an exact signed 64-bit integer value (strictly int, not bool/float)."""
    if not is_exact_int(value):
        raise ValidationError(
            f"{label} must be an exact integer, got {type(value).__name__} ({value!r})"
        )
    if value < INT64_MIN or value > INT64_MAX:
        raise ValidationError(f"{label} out of signed 64-bit range: {value}")
    return value


def _to_exact_decimal(value: Any) -> Decimal:
    if is_exact_int(value):
        return Decimal(value)
    if isinstance(value, Decimal):
        if not value.is_finite():
            raise ValidationError(f"non-finite Decimal in json value: {value!r}")
        return value
    if isinstance(value, float):
        if not math.isfinite(value):
            raise ValidationError(f"non-finite float in json value: {value!r}")
        return Decimal.from_float(value)
    raise TypeError(f"not a JSON number: {type(value).__name__}")


def _is_json_number(value: Any) -> bool:
    return (is_exact_int(value) or isinstance(value, (Decimal, float))) and not isinstance(
        value, bool
    )


def diff_json_values(left: Any, right: Any, path: str = "$") -> list[str]:
    """Return structural differences between two JSON values with lossless numerics."""
    if left is None or right is None:
        if left is right:
            return []
        return [f"{path}: {dumps_lossless(left)} != {dumps_lossless(right)}"]

    if isinstance(left, bool) or isinstance(right, bool):
        if isinstance(left, bool) and isinstance(right, bool) and left is right:
            return []
        return [
            f"{path}: bool/type mismatch ({type(left).__name__}={dumps_lossless(left)} "
            f"vs {type(right).__name__}={dumps_lossless(right)})"
        ]

    if _is_json_number(left) and _is_json_number(right):
        d_left = _to_exact_decimal(left)
        d_right = _to_exact_decimal(right)
        # Use generous precision so 64-bit integers and high-precision JSON
        # decimals never lose trailing digits during comparison.
        with localcontext() as ctx:
            ctx.prec = max(100, len(str(d_left)) + len(str(d_right)) + 16)
            if d_left == d_right:
                return []
        return [f"{path}: numeric mismatch ({left!s} != {right!s})"]

    if type(left) is not type(right):
        return [
            f"{path}: type mismatch ({type(left).__name__}={dumps_lossless(left)} "
            f"vs {type(right).__name__}={dumps_lossless(right)})"
        ]

    if isinstance(left, str):
        if left.encode("utf-8") == right.encode("utf-8"):
            return []
        return [
            f"{path}: string mismatch ({left!r} [{left.encode('utf-8').hex()}] "
            f"!= {right!r} [{right.encode('utf-8').hex()}])"
        ]

    if isinstance(left, list):
        diffs: list[str] = []
        if len(left) != len(right):
            diffs.append(f"{path}: array length mismatch ({len(left)} != {len(right)})")
        for idx, (a, b) in enumerate(zip(left, right)):
            diffs.extend(diff_json_values(a, b, f"{path}[{idx}]"))
        return diffs

    if isinstance(left, dict):
        diffs = []
        left_keys = set(left.keys())
        right_keys = set(right.keys())
        for missing_right in sorted(left_keys - right_keys):
            diffs.append(f"{path}.{missing_right}: present on left, absent on right")
        for missing_left in sorted(right_keys - left_keys):
            diffs.append(f"{path}.{missing_left}: absent on left, present on right")
        for key in sorted(left_keys & right_keys):
            diffs.extend(diff_json_values(left[key], right[key], f"{path}.{key}"))
        return diffs

    raise ValidationError(f"{path}: unsupported JSON value type {type(left).__name__}")


def json_values_equal(left: Any, right: Any) -> bool:
    """Return True iff *left* and *right* are lossless-equal JSON values."""
    return len(diff_json_values(left, right)) == 0


def validate_field_result(entry: Any, *, field_name: str = "<field>") -> dict[str, Any]:
    """Strictly validate one discriminated FieldResult without guessing status."""
    if not isinstance(entry, dict):
        raise ValidationError(f"field {field_name!r}: expected object, got {type(entry).__name__}")
    if "status" not in entry or not isinstance(entry["status"], str):
        raise ValidationError(f"field {field_name!r}: missing string 'status'")

    status = entry["status"]
    if status not in VALID_FIELD_STATUSES:
        raise ValidationError(f"field {field_name!r}: unknown status {status!r}")

    keys = set(entry.keys())
    if status == "ok":
        if keys != {"status", "type", "value"}:
            raise ValidationError(
                f"field {field_name!r}: status='ok' must have exact keys "
                f"{{'status','type','value'}}, got {sorted(keys)}"
            )
        ftype = entry["type"]
        if not isinstance(ftype, str) or ftype not in VALID_FIELD_TYPES:
            raise ValidationError(f"field {field_name!r}: unknown field type {ftype!r}")
        value = entry["value"]
        if ftype in ("string", "enum"):
            if not isinstance(value, str):
                raise ValidationError(
                    f"field {field_name!r}: {ftype} value must be str, got {type(value).__name__}"
                )
        elif ftype == "int":
            validate_int64_str(value)
        elif ftype == "float":
            validate_float64_hex(value)
        elif ftype == "bool":
            if not isinstance(value, bool):
                raise ValidationError(
                    f"field {field_name!r}: bool value must be bool, got {type(value).__name__}"
                )
        elif ftype == "timestamp":
            validate_int64_value(value, label=f"field {field_name!r} timestamp")
        elif ftype == "json":
            # Verify the JSON value is lossless-serializable (rejects NaN/Inf).
            dumps_lossless(value)
        return entry

    if status == "redacted":
        if keys != {"status", "token"}:
            raise ValidationError(
                f"field {field_name!r}: status='redacted' must have exact keys "
                f"{{'status','token'}}, got {sorted(keys)}"
            )
        if not isinstance(entry["token"], str) or not entry["token"]:
            raise ValidationError(f"field {field_name!r}: redacted token must be non-empty str")
        return entry

    if status == "parse_error":
        if keys != {"status", "code"}:
            raise ValidationError(
                f"field {field_name!r}: status='parse_error' must have exact keys "
                f"{{'status','code'}}, got {sorted(keys)}"
            )
        if not isinstance(entry["code"], str) or not entry["code"]:
            raise ValidationError(f"field {field_name!r}: parse_error code must be non-empty str")
        return entry

    if status in ("dropped", "missing"):
        if keys != {"status"}:
            raise ValidationError(
                f"field {field_name!r}: status={status!r} must have exact key "
                f"{{'status'}}, got {sorted(keys)}"
            )
        return entry

    raise AssertionError(f"unhandled status {status!r}")


def validate_match_result(result: Any, *, case_id: str = "<case>") -> dict[str, Any]:
    """Strictly validate one canonical MatchResult envelope."""
    if not isinstance(result, dict):
        raise ValidationError(f"{case_id}: expected result object, got {type(result).__name__}")
    matched = result.get("matched")
    if not isinstance(matched, bool):
        raise ValidationError(f"{case_id}: 'matched' must be bool, got {matched!r}")
    if not matched:
        extra = set(result.keys()) - {"matched"}
        if extra:
            raise ValidationError(
                f"{case_id}: unmatched result must not contain extra keys: {sorted(extra)}"
            )
        return {"matched": False}
    if set(result.keys()) != {"matched", "fields"}:
        raise ValidationError(
            f"{case_id}: matched result must have exact keys {{'matched','fields'}}, "
            f"got {sorted(result.keys())}"
        )
    fields = result["fields"]
    if not isinstance(fields, dict):
        raise ValidationError(f"{case_id}: 'fields' must be object, got {type(fields).__name__}")
    validated_fields: dict[str, dict[str, Any]] = {}
    for fname, fentry in fields.items():
        if not isinstance(fname, str):
            raise ValidationError(f"{case_id}: field name must be str")
        validated_fields[fname] = validate_field_result(fentry, field_name=f"{case_id}.{fname}")
    return {"matched": True, "fields": validated_fields}


def classify_spec_sql_support(spec: dict[str, Any]) -> dict[str, Any]:
    """Structurally determine whether a ParserSpec is SQL-supported or refused.

    Per section 5 and T2.1.5, any ``text`` spec or ``object`` ``message``
    sub-pattern containing a ``json`` hole MUST be refused by the ClickHouse
    SQL compiler with ``unsupported_json_hole``. Structured ``json`` fields
    read via ``from.path`` or ``from.arg`` (and ``cast`` to ``json``) remain
    SQL-supported.
    """
    match = spec.get("match")
    if not isinstance(match, dict):
        raise ValidationError("spec.match must be an object")
    kind = match.get("kind")
    segments: list[Any] = []
    if kind == "text":
        segments = match.get("segments") or []
    elif kind == "object":
        message = match.get("message")
        if isinstance(message, dict):
            segments = message.get("segments") or []
    elif kind == "args":
        segments = []
    else:
        raise ValidationError(f"unknown spec.match.kind: {kind!r}")

    for seg in segments:
        if isinstance(seg, dict) and "hole" in seg and seg.get("class") == "json":
            return {
                "supported": False,
                "refusal_code": "unsupported_json_hole",
            }
    return {"supported": True}


def normalize_sql_compile_error(raw_error: str) -> dict[str, Any]:
    """Parse a SQL compiler error into a normalized refusal envelope.

    Extracts the machine-readable code prefix before ``:`` and marks whether it
    belongs to ``DOCUMENTED_SQL_REFUSAL_CODES``. Unexpected compiler errors are
    preserved intact with ``documented=False`` and never masked.
    """
    if not isinstance(raw_error, str) or not raw_error.strip():
        return {
            "outcome": "compile_error",
            "code": "empty_error",
            "documented": False,
            "raw_error": str(raw_error),
        }
    prefix, sep, detail = raw_error.partition(":")
    code = prefix.strip() if sep else raw_error.strip()
    is_documented = code in DOCUMENTED_SQL_REFUSAL_CODES
    return {
        "outcome": "refused" if is_documented else "compile_error",
        "code": code,
        "documented": is_documented,
        "detail": detail.strip() if sep else "",
        "raw_error": raw_error,
    }
