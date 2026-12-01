"""Deterministic, synthetic values; never execute the expressions in CallSite."""

import json
import random
import re
from datetime import datetime, timedelta, timezone
from typing import NamedTuple
from uuid import UUID

CLASSES = frozenset("word int float uuid hex ip time quoted json until rest".split())
WORDS = "amber birch coral delta elm fern glacier harbor iris juniper kelp lotus maple nova olive pine quartz reed spruce tulip".split()
MONTHS = "Jan Feb Mar Apr May Jun Jul Aug Sep Oct Nov Dec".split()
TYPE_CLASSES = {
    "int": "int", "integer": "int", "int8": "int", "int16": "int", "int32": "int",
    "int64": "int", "uint": "int", "uint8": "int", "uint16": "int", "uint32": "int",
    "uint64": "int", "bigint": "int", "float": "float", "double": "float",
    "float32": "float", "float64": "float", "float80": "float", "number": "float", "decimal": "float",
    "uuid": "uuid", "date": "time", "datetime": "time", "timestamp": "time",
    "json": "json", "object": "json", "array": "json", "ipaddress": "ip",
}
STRING_TYPES = {"string", "str"}


class Value(NamedTuple):
    value: object
    text: str
    capture: object  # value of the source expression as received by the SDK

    @classmethod
    def native(cls, value: object, text: str) -> "Value":
        return cls(value, text, value)


def json_text(value: object) -> str:
    return json.dumps(value, ensure_ascii=False, separators=(",", ":"), allow_nan=False)


def type_name(hole: dict) -> str:
    return (hole.get("type_hint") or "").strip().lower().rstrip("?")


def is_boolean(hole: dict) -> bool:
    hint = type_name(hole)
    if hint in {"bool", "boolean"}:
        return True
    if hint in STRING_TYPES or hint in TYPE_CLASSES:
        return False
    return (hole.get("expr") or "").strip() in {"true", "false"}


def is_json_stringify(hole: dict) -> bool:
    # A recognized string-returning call, not a name-based JSON heuristic.
    return re.fullmatch(r"JSON\s*\.\s*stringify\s*\(.*\)", (hole.get("expr") or "").strip(), re.S) is not None


def choose_class(hole: dict, next_literal: str | None, *, opaque: bool = False) -> str:
    hint = hole.get("class_hint")
    if hint is not None:
        if hint not in CLASSES:
            raise ValueError(f"unknown class_hint: {hint!r}")
        return hint

    type_hint = type_name(hole)
    if type_hint in TYPE_CLASSES:
        return TYPE_CLASSES[type_hint]
    if type_hint.endswith("[]") or type_hint.startswith(("array<", "record<", "dictionary<", "[")):
        return "json"
    if type_hint in {"bool", "boolean"}:
        return "word"

    expr = (hole.get("expr") or "").strip()
    try:
        literal = json.loads(expr)
    except ValueError:
        literal = expr[1:-1] if re.fullmatch(r"'(?:[^'\\]|\\.)*'", expr) else None
    if isinstance(literal, str):
        return ("until" if next_literal else "rest") if any(c.isspace() for c in literal) else "word"
    if is_json_stringify(hole):
        return "json"
    # String evidence rules out inferred numeric/structured types. Prose
    # hints can still refine which string lexer to exercise.
    evidence = " ".join([hole.get("name_hint") or "", expr, type_hint])
    evidence = re.sub(r"([a-z0-9])([A-Z])", r"\1 \2", evidence).lower()
    free_text = re.search(r"\b(message|description|reason|details|text|error)\b", evidence) or opaque or hole.get("origin") == "opaque"
    if type_hint in STRING_TYPES:
        return ("until" if next_literal else "rest") if free_text else "word"
    if isinstance(literal, bool):
        return "word"
    if isinstance(literal, int):
        return "int"
    if isinstance(literal, float):
        return "float"
    if isinstance(literal, (list, dict)):
        return "json"
    if re.fullmatch(r"[+-]?\d+", expr):
        return "int"
    if re.fullmatch(r"0[xX][0-9a-fA-F]+", expr):
        return "hex"
    # Split camelCase so e.g. orderUUID, ipAddress and errorMessage work.
    if re.search(r"\buuid\b", evidence):
        return "uuid"
    if re.search(r"\b(ip|ipv[46]|ipaddress)\b", evidence):
        return "ip"
    if re.search(r"\b(hex|checksum|digest)\b", evidence):
        return "hex"
    if re.search(r"\b(date|timestamp|datetime)\b", evidence):
        return "time"
    if re.search(r"\b(json|stringify)\b", evidence):
        return "json"
    if re.search(r"\b(count|cents|bytes|retry|attempt|statuscode|duration|ms)\b", evidence):
        return "int"
    if free_text:
        return "until" if next_literal else "rest"
    return "word"


def collision_eligible(cls: str, next_literal: str | None) -> bool:
    if not next_literal or not next_literal.strip():
        return False
    if cls in {"until", "rest"}:
        return True
    if cls == "word":
        return not any(c.isspace() for c in next_literal)
    if cls in {"quoted", "json"}:
        # JSON escapes would change the literal's rendered spelling.
        return not any(c in '"\\' or ord(c) < 32 for c in next_literal)
    return False


def value_for(rng: random.Random, cls: str, hole: dict, collision: str | None = None) -> Value:
    if collision is not None and not collision_eligible(cls, collision):
        raise ValueError(f"cannot inject literal into {cls}")
    if cls == "int":
        hint = type_name(hole)
        unsigned = hint.startswith("uint")
        low, high = (0 if unsigned else -999_999), 999_999
        if width := re.fullmatch(r"u?int(8|16|32|64)", hint):
            bits = int(width[1])
            limit = 2 ** (bits if unsigned else bits - 1)
            low, high = max(low, 0 if unsigned else -limit), min(high, limit - 1)
        n = rng.randint(low, high)
        return Value.native(n, str(n))
    if cls == "float":
        n = rng.randint(-999_999, 999_999) / 100
        return Value.native(n, str(n))
    if cls == "uuid":
        text = str(UUID(int=rng.getrandbits(128), version=4))
        return Value.native(text, text)
    if cls == "hex":
        text = f"0x{rng.getrandbits(48):012x}"
        return Value.native(text, text)
    if cls == "ip":
        # Documentation-only addresses, not real customer data.
        text = f"192.0.2.{rng.randint(1, 254)}" if rng.randrange(2) else f"2001:db8::{rng.randint(1, 65535):x}"
        return Value.native(text, text)
    if cls == "time":
        stamp = datetime(2025, 1, 1, tzinfo=timezone.utc) + timedelta(seconds=rng.randrange(31_536_000))
        style = rng.randrange(3)
        month = MONTHS[stamp.month - 1]
        if style == 0:
            text = stamp.isoformat().replace("+00:00", "Z")
        elif style == 1:
            text = f"{month} {stamp.day:2d} {stamp:%H:%M:%S}"
        else:
            text = f"[{stamp.day:02d}/{month}/{stamp.year}:{stamp:%H:%M:%S} +0000]"
        return Value.native(text, text)

    if cls == "word":
        if collision is None and is_boolean(hole):
            flag = bool(rng.randrange(2))
            return Value.native(flag, "true" if flag else "false")
        text = rng.choice(WORDS) + (collision + "tail" if collision else "")
        return Value.native(text, text)

    if cls not in {"until", "rest", "quoted", "json"}:
        raise ValueError(f"unknown hole class: {cls}")
    phrase = " ".join(rng.choices(WORDS, k=rng.randint(1, 5)))
    if collision:
        phrase += collision + "tail"
    if cls == "quoted":
        text = json_text(phrase + (' "note"' if rng.randrange(3) == 0 else ""))
        return Value.native(text, text)
    if cls == "json":
        obj = {"detail": phrase, "count": rng.randrange(100)}
        value = [obj] if rng.randrange(2) else obj
        text = json_text(value)
        capture = text if is_json_stringify(hole) or type_name(hole) in STRING_TYPES else value
        return Value(value, text, capture)
    return Value.native(phrase, phrase)
