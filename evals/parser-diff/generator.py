"""Deterministic, bounded, seed-replayable synthetic differential fuzzer generator.

Implements the section 17 differential generator contract:
  - Pure-Python SplitMix64 PRNG with per-case SHA-256 seed derivation so any
    single ``(seed, case_index)`` replays identically in O(1) across Python
    versions and platforms.
  - Emits schema-valid ``ParserSpec`` v1 objects covering all 3 match kinds,
    all 11 hole classes, all 9 transforms, pre-scrubbed redaction tokens,
    signed 64-bit numeric boundaries, IEEE 754 binary64 arithmetic, and UTF-8
    edge cases (U+00A0, U+3000, combining marks, emoji).
  - Allocates 50% of its budget to ``until``, ``rest``, ``quoted``, and ``json``
    holes adjacent to literals (including regex metacharacters), where RE2-based
    SQL compilation and hand-written scanners are most likely to diverge.
  - Produces both clean constructed inputs (carrying ``oracle_expect_match=True``
    when values contain no spec literal) and mutated/adversarial inputs.
  - Strictly bounded and 100% synthetic (zero customer data).
"""

from __future__ import annotations

from decimal import Decimal
import hashlib
from typing import Any, Sequence, TypeVar

from canonical import (
    INT64_MAX,
    INT64_MIN,
    classify_spec_sql_support,
    dumps_lossless,
)

from constructed import from_bindings

T = TypeVar("T")

DEFAULT_CONTEXT: dict[str, Any] = {
    "hmac_keys": {
        "edge": "bind-conformance-edge-key-v1",
        "server": "bind-conformance-server-key-v1",
    },
    "reference_ts_ms": 1795701600000,
}

NO_KEYS_CONTEXT: dict[str, Any] = {
    "reference_ts_ms": 1795701600000,
}

TIME_UNITS = ("ns", "us", "ms", "s", "m", "h", "d")
BYTE_UNITS = ("B", "KB", "MB", "GB", "TB", "KiB", "MiB", "GiB", "TiB")
CAST_TARGETS = ("string", "int", "float", "bool", "json")
PARSE_TIME_FORMATS = (
    "auto",
    "iso8601",
    "rfc3339",
    "rfc2822",
    "syslog",
    "apache",
    "unix_s",
    "unix_ms",
    "unix_us",
    "unix_ns",
)
PII_CLASSES = (
    "none",
    "pseudonymous_id",
    "email",
    "phone",
    "ip",
    "name",
    "address",
    "secret",
    "free_text",
)
SCALAR_HOLE_CLASSES = ("word", "int", "float", "uuid", "hex", "ip", "time")
DELIMITER_HOLE_CLASSES = ("until", "rest", "quoted", "json")

MASK_TOKENS = (
    "<card>",
    "<secret:jwt>",
    "<name>",
    "<redacted>",
    "<phone>",
    "<us_ssn>",
)
PSEUDONYM_TOKENS = (
    "<email:9f2c41d07a3b55e1>",
    "<ip:0123456789abcdef>",
    "<pseudonymous_id:abcdef0123456789>",
)
NEUTRAL_ANGLE_TOKENS = ("<nil>", "<b>bold", "<unknown:1234567890abcdef>")

LITERALS_SIMPLE = (
    " ",
    "=",
    ":",
    ";",
    ",",
    " | ",
    " -> ",
    ",id=",
    " key=",
    " ms",
    "::",
)
LITERALS_REGEX_META = (
    ".*+",
    "[x]",
    "(a|b)",
    "$^?",
    "\\",
    "{1,2}",
    ".0",
    ":8080",
    "\\s+",
)
LITERALS_UNICODE = (
    "\u00a0",
    "\u3000",
    "—",
    " café ",
    " 🚀 ",
)

MAX_RECORD_BYTES = 65536


class SplitMix64:
    """Deterministic 64-bit PRNG independent of Python stdlib random state."""

    def __init__(self, seed: int) -> None:
        self._state = seed & 0xFFFFFFFFFFFFFFFF

    def next_u64(self) -> int:
        self._state = (self._state + 0x9E3779B97F4A7C15) & 0xFFFFFFFFFFFFFFFF
        z = self._state
        z = ((z ^ (z >> 30)) * 0xBF58476D1CE4E5B9) & 0xFFFFFFFFFFFFFFFF
        z = ((z ^ (z >> 27)) * 0x94D049BB133111EB) & 0xFFFFFFFFFFFFFFFF
        return (z ^ (z >> 31)) & 0xFFFFFFFFFFFFFFFF

    def randint(self, low: int, high: int) -> int:
        if low > high:
            raise ValueError(f"empty randint range: {low} > {high}")
        span = high - low + 1
        return low + (self.next_u64() % span)

    def randfloat(self) -> float:
        return (self.next_u64() >> 11) * (1.0 / (1 << 53))

    def choice(self, seq: Sequence[T]) -> T:
        if not seq:
            raise ValueError("cannot choose from empty sequence")
        return seq[self.next_u64() % len(seq)]

    def chance(self, numerator: int, denominator: int = 100) -> bool:
        return (self.next_u64() % denominator) < numerator


def derive_case_seed(master_seed: str | int, case_index: int) -> int:
    """Derive a deterministic 64-bit seed for ``(master_seed, case_index)``."""
    digest = hashlib.sha256(f"bind-t216-v1:{master_seed}:{case_index}".encode("utf-8")).digest()
    return int.from_bytes(digest[:8], "big")


def _field_id(case_index: int, field_idx: int) -> str:
    return f"fld_d{case_index:07d}f{field_idx:02d}"


def _template_id(case_index: int) -> str:
    return f"tpl_d{case_index:08d}"


def _make_field(
    case_index: int,
    field_idx: int,
    name: str,
    source: dict[str, Any],
    ftype: str,
    *,
    pii: str | None = None,
    transforms: list[dict[str, Any]] | None = None,
) -> dict[str, Any]:
    field: dict[str, Any] = {
        "id": _field_id(case_index, field_idx),
        "name": name,
        "from": source,
        "type": ftype,
        "semantic": "unknown",
    }
    if pii is not None:
        field["pii"] = pii
    if transforms:
        field["transforms"] = transforms
    return field


def _wrap_spec(
    case_index: int,
    match: dict[str, Any],
    fields: list[dict[str, Any]],
    sample_test: dict[str, Any],
) -> dict[str, Any]:
    return {
        "spec_version": 1,
        "template": _template_id(case_index),
        "event": f"diff.case_{case_index % 1000}",
        "version": 1,
        "status": "active",
        "origin": "agent",
        "source": {"kind": "mined"},
        "match": match,
        "fields": fields,
        "tests": [sample_test],
    }


def _clean_value_for_hole(
    rng: SplitMix64,
    hole_class: str,
    forbidden_literals: Sequence[str],
) -> str:
    """Generate a valid clean token for *hole_class* avoiding *forbidden_literals*."""
    if hole_class == "word":
        candidates = [
            "ord_8f2a",
            "alpha",
            "item42",
            "caf\u00e9",
            "tok\u00a0nb",
            "tok\u3000id",
            "e\u0301moji\U0001f680",
            "UPPER_Case",
        ]
    elif hole_class == "int":
        candidates = [
            "0",
            "42",
            "-1999",
            "212",
            str(INT64_MAX),
            str(INT64_MIN),
            "9007199254740993",
            "-9007199254740993",
        ]
    elif hole_class == "float":
        candidates = [
            "0.0",
            "-0.0",
            "19.99",
            "-42.25",
            "1.5e2",
            "6.022e23",
            "1e-12",
            "1999",
        ]
    elif hole_class == "uuid":
        candidates = [
            "550e8400-e29b-41d4-a716-446655440000",
            "0195a3b4-c5d6-7e8f-9012-abcdef012345",
        ]
    elif hole_class == "hex":
        candidates = ["deadbeef", "0123456789abcdef", "CAFEBABE", "00ff"]
    elif hole_class == "ip":
        candidates = [
            "203.0.113.42",
            "10.20.30.40",
            "2001:db8::1",
            "2001:db8:85a3::8a2e:370:7334",
            "::1",
        ]
    elif hole_class == "time":
        candidates = [
            "2026-11-26T14:00:00Z",
            "2026-11-26T14:00:00.125+05:30",
            "1970-01-01T05:30:00.125+0530",
            "26/Nov/2026:14:00:00 +0000",
            "Nov 26 14:00:00",
        ]
    elif hole_class == "quoted":
        candidates = [
            '"hello world"',
            "'single quoted'",
            '"esc\\\\n\\t\\"ok"',
            '"it\\\'s fine"',
            '"caf\u00e9 \U0001f680"',
            '""',
        ]
    elif hole_class == "json":
        candidates = [
            '{"k":1,"ok":true}',
            '[1,"two",false,null]',
            '{"nested":{"arr":[10,20]},"txt":"a}b"}',
            "{}",
            "[]",
        ]
    elif hole_class == "until":
        candidates = ["plain_text", "two words", "caf\u00e9", "", "12345"]
    elif hole_class == "rest":
        candidates = ["tail text", "multi word tail", "caf\u00e9 \U0001f680", ""]
    else:
        raise ValueError(f"unknown hole class: {hole_class}")

    # Pick a candidate that does not contain any forbidden literal (so clean
    # constructed lines satisfy the section 17 non-collision oracle).
    start = rng.randint(0, len(candidates) - 1)
    for offset in range(len(candidates)):
        cand = candidates[(start + offset) % len(candidates)]
        if hole_class in ("quoted", "json", "uuid", "time", "rest"):
            # Self-delimited classes or final rest are not cut by following literals.
            return cand
        if all(lit not in cand for lit in forbidden_literals):
            return cand
    return "x" if hole_class in ("word", "until", "rest") else candidates[0]


def _default_type_for_hole(hole_class: str) -> str:
    if hole_class == "int":
        return "int"
    if hole_class == "float":
        return "float"
    if hole_class == "time":
        return "timestamp"
    if hole_class == "json":
        return "json"
    return "string"


def _pick_delimiter(rng: SplitMix64, *, allow_regex_meta: bool = True) -> str:
    roll = rng.randint(0, 99)
    if allow_regex_meta and roll < 40:
        return rng.choice(LITERALS_REGEX_META)
    if roll < 65:
        return rng.choice(LITERALS_UNICODE)
    return rng.choice(LITERALS_SIMPLE)


def _gen_tricky_delimiter_case(
    rng: SplitMix64,
    case_index: int,
    *,
    allow_json_hole: bool,
) -> dict[str, Any]:
    """Profile 1 (50% budget): until/rest/quoted/json next to literals."""
    use_json = allow_json_hole and rng.chance(24, 100)
    primary_class = "json" if use_json else rng.choice(("until", "quoted", "rest"))

    prefix = rng.choice(("evt ", "p=", "msg:", "log[0]=", "caf\u00e9:"))
    delim1 = _pick_delimiter(rng)
    delim2 = _pick_delimiter(rng)

    segments: list[dict[str, Any]] = [{"lit": prefix}]
    holes: list[tuple[str, str]] = []

    if primary_class == "rest":
        # Place a quoted or until hole before rest so delimiters are exercised too.
        lead_class = rng.choice(("until", "quoted", "word"))
        segments.append({"hole": "h0", "class": lead_class})
        holes.append(("h0", lead_class))
        segments.append({"lit": delim1})
        segments.append({"hole": "h1", "class": "rest"})
        holes.append(("h1", "rest"))
    elif primary_class == "until":
        segments.append({"hole": "h0", "class": "until"})
        holes.append(("h0", "until"))
        segments.append({"lit": delim1})
        tail_class = rng.choice(("word", "int", "quoted", "until", "rest"))
        segments.append({"hole": "h1", "class": tail_class})
        holes.append(("h1", tail_class))
        if tail_class == "until":
            segments.append({"lit": delim2})
            segments.append({"hole": "h2", "class": "word"})
            holes.append(("h2", "word"))
        elif tail_class != "rest" and rng.chance(50, 100):
            segments.append({"lit": delim2})
    else:
        # quoted or json followed directly by a literal and another hole
        segments.append({"hole": "h0", "class": primary_class})
        holes.append(("h0", primary_class))
        segments.append({"lit": delim1})
        tail_class = rng.choice(("until", "word", "int", "rest"))
        segments.append({"hole": "h1", "class": tail_class})
        holes.append(("h1", tail_class))
        if tail_class == "until":
            segments.append({"lit": delim2})

    literals = [seg["lit"] for seg in segments if "lit" in seg]
    values: dict[str, str] = {}
    for hname, hclass in holes:
        values[hname] = _clean_value_for_hole(rng, hclass, literals)

    fields: list[dict[str, Any]] = []
    for idx, (hname, hclass) in enumerate(holes):
        ftype = _default_type_for_hole(hclass)
        transforms: list[dict[str, Any]] = []
        if ftype == "string" and rng.chance(25, 100):
            transforms.append({"op": "lower"})
        elif ftype == "int" and rng.chance(25, 100):
            ftype = "float"
            transforms.append({"op": "scale", "div": rng.choice((10, 100, 1000))})
        fields.append(_make_field(case_index, idx, f"f_{hname}", {"hole": hname}, ftype, transforms=transforms))

    clean_line = _render_text_segments(segments, values)
    spec = _wrap_spec(
        case_index,
        {"kind": "text", "segments": segments},
        fields,
        {"line": clean_line, "expect": {}},
    )

    # 55% mutated (including next-literal inside values), 45% clean constructed
    if rng.chance(45, 100):
        return _pack_case(
            case_index=case_index,
            profile="tricky_delimiters",
            kind="constructed_clean",
            spec=spec,
            input_obj={"kind": "text", "line": clean_line},
            context=DEFAULT_CONTEXT,
            oracle_expect_match=True,
            bindings=values,
        )

    mut_line, mut_tag = _mutate_text_line(rng, segments, values, clean_line)
    return _pack_case(
        case_index=case_index,
        profile="tricky_delimiters",
        kind=f"mutated:{mut_tag}",
        spec=spec,
        input_obj={"kind": "text", "line": mut_line},
        context=DEFAULT_CONTEXT,
        oracle_expect_match=None,
    )


def _gen_scalar_boundary_case(rng: SplitMix64, case_index: int) -> dict[str, Any]:
    """Profile 2 (15% budget): scalar hole lexers, adjacent holes, UTF-8 spaces."""
    segments: list[dict[str, Any]] = []
    holes: list[tuple[str, str]] = []

    if rng.chance(50, 100):
        segments.append({"lit": rng.choice(("k=", "t=", "addr=", "u="))})

    first_class = rng.choice(SCALAR_HOLE_CLASSES)
    seg0: dict[str, Any] = {"hole": "h0"}
    # Exercise omitted default class ("word") explicitly
    if not (first_class == "word" and rng.chance(50, 100)):
        seg0["class"] = first_class
    segments.append(seg0)
    holes.append(("h0", first_class))

    adjacent = rng.chance(40, 100)
    if adjacent:
        second_class = rng.choice(("word", "int", "hex"))
        segments.append({"hole": "h1", "class": second_class})
        holes.append(("h1", second_class))
    else:
        delim = rng.choice((":8080", ".0", "0", "f", "e1", " ", "\u00a0", "\u3000", ","))
        segments.append({"lit": delim})
        second_class = rng.choice(SCALAR_HOLE_CLASSES)
        segments.append({"hole": "h1", "class": second_class})
        holes.append(("h1", second_class))

    literals = [seg["lit"] for seg in segments if "lit" in seg]
    values: dict[str, str] = {}
    for hname, hclass in holes:
        values[hname] = _clean_value_for_hole(rng, hclass, literals)
    # Prevent accidental digit/hex merging across adjacent holes for clean cases
    is_clean_oracle = True
    if adjacent:
        if first_class == "int" and holes[1][1] == "word":
            values["h0"] = "212"
            values["h1"] = "ms"
        elif first_class == "float" and holes[1][1] == "word":
            values["h0"] = "1.5"
            values["h1"] = "ex"
        else:
            is_clean_oracle = False

    fields = [
        _make_field(case_index, idx, f"f_{hname}", {"hole": hname}, _default_type_for_hole(hclass))
        for idx, (hname, hclass) in enumerate(holes)
    ]
    clean_line = _render_text_segments(segments, values)
    spec = _wrap_spec(
        case_index,
        {"kind": "text", "segments": segments},
        fields,
        {"line": clean_line, "expect": {}},
    )

    if rng.chance(45, 100):
        return _pack_case(
            case_index=case_index,
            profile="scalar_boundaries",
            kind="constructed_clean" if is_clean_oracle else "constructed_adjacent",
            spec=spec,
            input_obj={"kind": "text", "line": clean_line},
            context=DEFAULT_CONTEXT,
            oracle_expect_match=True if is_clean_oracle else None,
            bindings=values,
        )

    mut_line, mut_tag = _mutate_text_line(rng, segments, values, clean_line)
    return _pack_case(
        case_index=case_index,
        profile="scalar_boundaries",
        kind=f"mutated:{mut_tag}",
        spec=spec,
        input_obj={"kind": "text", "line": mut_line},
        context=DEFAULT_CONTEXT,
        oracle_expect_match=None,
    )


def _gen_numeric_ieee_int64_case(rng: SplitMix64, case_index: int) -> dict[str, Any]:
    """Profile 3 (15% budget): lossless int64 boundaries, IEEE binary64 bits, unit, unix_s."""
    variant = rng.randint(0, 3)
    if variant == 0:
        # Int64 boundaries + overflow + IEEE scale (single binary64 op)
        segments = [
            {"lit": "i="},
            {"hole": "n", "class": "int"},
            {"lit": " f="},
            {"hole": "x", "class": "float"},
        ]
        div_factor = rng.choice((10, 100, 1000, -100, 3, 7))
        mul_factor = rng.choice((10, 100, -3, 1024))
        scale_op = {"op": "scale", "div": div_factor} if rng.chance(60, 100) else {"op": "scale", "mul": mul_factor}
        fields = [
            _make_field(case_index, 0, "n_int", {"hole": "n"}, "int"),
            _make_field(case_index, 1, "n_scaled", {"hole": "n"}, "float", transforms=[scale_op]),
            _make_field(case_index, 2, "x_raw", {"hole": "x"}, "float"),
            _make_field(case_index, 3, "x_scaled", {"hole": "x"}, "float", transforms=[scale_op]),
        ]
        n_val = rng.choice((
            "0",
            "-0",
            "1999",
            "-1999",
            str(INT64_MAX),
            str(INT64_MIN),
            "9223372036854775808",
            "-9223372036854775809",
            "9007199254740993",
            "-9007199254740993",
        ))
        x_val = rng.choice((
            "0.0",
            "-0.0",
            "-0",
            "1999",
            "0.1",
            "6.022e23",
            "5e-324",
            "1.7976931348623157e308",
            "1e309",
        ))
        line = f"i={n_val} f={x_val}"
        spec = _wrap_spec(
            case_index,
            {"kind": "text", "segments": segments},
            fields,
            {"line": "i=1999 f=1.5", "expect": {}},
        )
        return _pack_case(
            case_index=case_index,
            profile="numeric_ieee_int64",
            kind="constructed_numeric",
            spec=spec,
            input_obj={"kind": "text", "line": line},
            context=DEFAULT_CONTEXT,
            oracle_expect_match=True,
            bindings={"n": n_val, "x": x_val},
        )

    if variant == 1:
        # Unit conversions (time-to-time or cross-base byte conversions)
        if rng.chance(50, 100):
            u_from, u_to = rng.choice(TIME_UNITS), rng.choice(TIME_UNITS)
        else:
            u_from, u_to = rng.choice(BYTE_UNITS), rng.choice(BYTE_UNITS)
        segments = [{"lit": "v="}, {"hole": "v", "class": "float"}]
        fields = [
            _make_field(
                case_index,
                0,
                "converted",
                {"hole": "v"},
                "float",
                transforms=[{"op": "unit", "from": u_from, "to": u_to}],
            )
        ]
        val = rng.choice(("0", "-0.0", "1", "9", "1024", "1999.5", "1000000", "-42.125"))
        line = f"v={val}"
        spec = _wrap_spec(
            case_index,
            {"kind": "text", "segments": segments},
            fields,
            {"line": "v=9", "expect": {}},
        )
        return _pack_case(
            case_index=case_index,
            profile="numeric_ieee_int64",
            kind="constructed_unit",
            spec=spec,
            input_obj={"kind": "text", "line": line},
            context=DEFAULT_CONTEXT,
            oracle_expect_match=True,
            bindings={"v": val},
        )

    if variant == 2:
        # parse_time unix_s / unix_ms / unix_us / unix_ns exact decimal & sub-ms truncation
        fmt = rng.choice(("unix_s", "unix_ms", "unix_us", "unix_ns"))
        segments = [{"lit": "ts="}, {"hole": "ts", "class": "rest"}]
        fields = [
            _make_field(
                case_index,
                0,
                "ts_raw",
                {"hole": "ts"},
                "timestamp",
                transforms=[{"op": "parse_time", "format": fmt}],
            ),
            _make_field(
                case_index,
                1,
                "ts_via_float",
                {"hole": "ts"},
                "timestamp",
                transforms=[{"op": "cast", "to": "float"}, {"op": "parse_time", "format": fmt}],
            ),
        ]
        val = rng.choice((
            "0",
            "1.001",
            "-1.005",
            "-1.0019",
            "1795701600",
            "1795701600.123999",
            "-1500000",
            "-1500000.5",
            "9223372036854775807",
            "9223372036854775808",
        ))
        line = f"ts={val}"
        spec = _wrap_spec(
            case_index,
            {"kind": "text", "segments": segments},
            fields,
            {"line": "ts=1795701600", "expect": {}},
        )
        return _pack_case(
            case_index=case_index,
            profile="numeric_ieee_int64",
            kind="constructed_unix_time",
            spec=spec,
            input_obj={"kind": "text", "line": line},
            context=DEFAULT_CONTEXT,
            oracle_expect_match=True,
            bindings={"ts": val},
        )

    # variant == 3: args structured numbers with explicit cast to int/float/bool
    val = rng.choice((
        0,
        1,
        -1,
        INT64_MAX,
        INT64_MIN,
        9007199254740993,
        Decimal("1.0"),
        Decimal("-0.0"),
        Decimal("0.75"),
        Decimal("9223372036854775807.0"),
        Decimal("9223372036854775808.0"),
        True,
        False,
        None,
        "1999",
    ))
    fields = [
        _make_field(case_index, 0, "as_int", {"arg": 0}, "int"),
        _make_field(case_index, 1, "cast_int", {"arg": 0}, "int", transforms=[{"op": "cast", "to": "int"}]),
        _make_field(case_index, 2, "cast_float", {"arg": 0}, "float", transforms=[{"op": "cast", "to": "float"}]),
        _make_field(case_index, 3, "cast_bool", {"arg": 0}, "bool", transforms=[{"op": "cast", "to": "bool"}]),
        _make_field(case_index, 4, "as_json", {"arg": 0}, "json"),
    ]
    strings = ["val=", ""]
    spec = _wrap_spec(
        case_index,
        {"kind": "args", "strings": strings},
        fields,
        {"args": [1], "expect": {}},
    )
    return _pack_case(
        case_index=case_index,
        profile="numeric_ieee_int64",
        kind="constructed_args_numeric",
        spec=spec,
        input_obj={"kind": "args", "strings": strings, "args": [val]},
        context=DEFAULT_CONTEXT,
        oracle_expect_match=True,
    )


def _gen_transforms_and_redaction_case(rng: SplitMix64, case_index: int) -> dict[str, Any]:
    """Profile 4 (10% budget): transforms, hash/mask/drop, and pre-scrubbed tokens."""
    hole_class = rng.choice(("word", "ip", "int", "quoted", "until", "rest"))
    if hole_class == "until":
        segments: list[dict[str, Any]] = [
            {"lit": "raw="},
            {"hole": "v", "class": "until"},
            {"lit": ";end"},
        ]
    else:
        segments = [{"lit": "raw="}, {"hole": "v", "class": hole_class}]

    has_keys = rng.chance(70, 100)
    context = DEFAULT_CONTEXT if has_keys else NO_KEYS_CONTEXT

    pii = rng.choice(PII_CLASSES)
    hash_op: dict[str, Any] = {"op": "hash"}
    if rng.chance(50, 100):
        hash_op["kind"] = rng.choice(("user", "email", "acct"))

    fields: list[dict[str, Any]] = [
        _make_field(case_index, 0, "f_lower", {"hole": "v"}, "string", transforms=[{"op": "lower"}]),
        _make_field(
            case_index,
            1,
            "f_hash",
            {"hole": "v"},
            "string",
            pii=pii,
            transforms=[hash_op],
        ),
        _make_field(
            case_index,
            2,
            "f_mask_tok",
            {"hole": "v"},
            "string",
            transforms=[{"op": "mask", "mode": "token", "kind": "hidden"}],
        ),
        _make_field(
            case_index,
            3,
            "f_drop",
            {"hole": "v"},
            "string",
            transforms=[{"op": "drop"}],
        ),
        _make_field(
            case_index,
            4,
            "f_enum",
            {"hole": "v"},
            "enum",
            transforms=[
                {
                    "op": "enum_map",
                    "map": {"ok": "OK", "err": "ERROR", "caf\u00e9": "CAFE"},
                    **({"default": "OTHER"} if rng.chance(50, 100) else {}),
                }
            ],
        ),
    ]
    if hole_class in ("ip", "word"):
        fields.append(
            _make_field(
                case_index,
                5,
                "f_mask_ip",
                {"hole": "v"},
                "string",
                transforms=[{"op": "mask", "mode": "ip_prefix"}],
            )
        )
    else:
        fields.append(
            _make_field(
                case_index,
                5,
                "f_as_int",
                {"hole": "v"},
                "int",
            )
        )

    # Pick either a normal value, a pre-scrubbed mask token, a pseudonym token, or neutral <nil>
    roll = rng.randint(0, 99)
    if roll < 30:
        token = rng.choice(MASK_TOKENS)
        kind_tag = "prescrubbed_mask"
    elif roll < 55:
        token = rng.choice(PSEUDONYM_TOKENS)
        kind_tag = "prescrubbed_pseudonym"
    elif roll < 70:
        token = rng.choice(NEUTRAL_ANGLE_TOKENS)
        kind_tag = "neutral_angle"
    else:
        token = rng.choice((
            "OK",
            "CAF\u00c9",
            "\u0130STANBUL",
            "203.0.113.42",
            "2001:db8:85a3::8a2e:370:7334",
            "42",
            '"hello"',
        ))
        kind_tag = "normal_value"

    if hole_class == "quoted" and not token.startswith('"') and rng.chance(50, 100):
        rendered_val = dumps_lossless(token)
    else:
        rendered_val = token

    line = f"raw={rendered_val};end" if hole_class == "until" else f"raw={rendered_val}"
    spec = _wrap_spec(
        case_index,
        {"kind": "text", "segments": segments},
        fields,
        {"line": "raw=ok;end" if hole_class == "until" else "raw=ok", "expect": {}},
    )
    return _pack_case(
        case_index=case_index,
        profile="transforms_and_redaction",
        kind=f"redaction:{kind_tag}",
        spec=spec,
        input_obj={"kind": "text", "line": line},
        context=context,
        oracle_expect_match=None,
    )


def _gen_object_or_args_case(
    rng: SplitMix64,
    case_index: int,
    *,
    allow_json_hole: bool,
) -> dict[str, Any]:
    """Profile 5 (10% budget): object (with/without message) and args matchers."""
    if rng.chance(60, 100):
        # Object matcher
        with_message = rng.chance(55, 100)
        message_json_hole = with_message and allow_json_hole and rng.chance(25, 100)
        shape = ["req.id", "msg"] if with_message else ["req.id", "meta.count"]
        match: dict[str, Any] = {"kind": "object", "shape": shape}
        fields = [
            _make_field(case_index, 0, "req_id", {"path": "req.id"}, "string"),
            _make_field(case_index, 1, "count", {"path": "meta.count"}, "int"),
            _make_field(case_index, 2, "opt_flag", {"path": "opt.flag"}, "bool"),
            _make_field(case_index, 3, "payload", {"path": "payload"}, "json"),
        ]
        if with_message:
            if message_json_hole:
                msg_segs: list[dict[str, Any]] = [
                    {"lit": "body="},
                    {"hole": "js", "class": "json"},
                    {"lit": " done"},
                ]
                fields.append(_make_field(case_index, 4, "msg_js", {"hole": "js"}, "json"))
                sample_msg = 'body={"a":1} done'
            else:
                msg_segs = [
                    {"lit": "user="},
                    {"hole": "u", "class": "until"},
                    {"lit": " ms="},
                    {"hole": "ms", "class": "int"},
                ]
                fields.append(_make_field(case_index, 4, "msg_user", {"hole": "u"}, "string"))
                fields.append(
                    _make_field(
                        case_index,
                        5,
                        "msg_sec",
                        {"hole": "ms"},
                        "float",
                        transforms=[{"op": "unit", "from": "ms", "to": "s"}],
                    )
                )
                sample_msg = "user=alice ms=250"
            match["message"] = {"path": "msg", "segments": msg_segs}
        else:
            sample_msg = "plain"

        obj: dict[str, Any] = {
            "req": {"id": rng.choice(("r_1", "caf\u00e9", "<email:9f2c41d07a3b55e1>"))},
            "meta": {"count": rng.choice((0, 42, -7, INT64_MAX, None, "not_int"))},
            "payload": rng.choice((
                {"k": 1, "ok": True},
                [1, False, None, {"nested": []}],
                {"big": 9007199254740991},
                None,
            )),
        }
        if with_message:
            obj["msg"] = sample_msg
        if rng.chance(50, 100):
            obj["opt"] = {"flag": rng.choice((True, False, None, 1))}

        is_clean = True
        mut_tag = "constructed_object"
        if rng.chance(35, 100):
            is_clean = False
            mutation = rng.choice(("drop_shape_key", "non_string_msg", "mut_msg_lit", "extra_keys"))
            mut_tag = f"mutated:{mutation}"
            if mutation == "drop_shape_key":
                del obj["req"]
            elif mutation == "non_string_msg" and with_message:
                obj["msg"] = 12345
            elif mutation == "mut_msg_lit" and with_message:
                obj["msg"] = "user=a ms=b ms=250" if not message_json_hole else 'body={"a":1} nope'
            elif mutation == "extra_keys":
                obj["extra_unused"] = {"nested": [1, 2, 3]}
                is_clean = True

        spec = _wrap_spec(
            case_index,
            match,
            fields,
            {"object": {"req": {"id": "r_1"}, "meta": {"count": 1}, "msg": sample_msg}, "expect": {}},
        )
        return _pack_case(
            case_index=case_index,
            profile="object_and_args",
            kind=mut_tag,
            spec=spec,
            input_obj={"kind": "object", "object": obj},
            context=DEFAULT_CONTEXT,
            oracle_expect_match=True if is_clean else None,
            bindings=({"js": '{"a":1}'} if message_json_hole else {"u": "alice", "ms": "250"})
            if with_message else None,
        )

    # Args matcher
    strings = ["order ", " amt=", " ok=", ""]
    fields = [
        _make_field(case_index, 0, "order_id", {"arg": 0}, "string"),
        _make_field(
            case_index,
            1,
            "amount_usd",
            {"arg": 1},
            "float",
            transforms=[{"op": "scale", "div": 100}],
        ),
        _make_field(case_index, 2, "ok_flag", {"arg": 2}, "bool"),
    ]
    args: list[Any] = [
        rng.choice(("ord_1", "<card>", "<email:9f2c41d07a3b55e1>", None)),
        rng.choice((1999, -500, Decimal("19.99"), "1999", None)),
        rng.choice((True, False, None, "true")),
    ]
    in_strings = list(strings)
    is_clean = True
    kind_tag = "constructed_args"
    if rng.chance(30, 100):
        is_clean = False
        mutation = rng.choice(("wrong_arity", "wrong_strings"))
        kind_tag = f"mutated:{mutation}"
        if mutation == "wrong_arity":
            args = args[:-1]
        else:
            in_strings = ["order ", " amt=", " bad=", ""]

    spec = _wrap_spec(
        case_index,
        {"kind": "args", "strings": strings},
        fields,
        {"args": ["ord_1", 1999, True], "expect": {}},
    )
    return _pack_case(
        case_index=case_index,
        profile="object_and_args",
        kind=kind_tag,
        spec=spec,
        input_obj={"kind": "args", "strings": in_strings, "args": args},
        context=DEFAULT_CONTEXT,
        oracle_expect_match=True if is_clean else None,
    )


def _render_text_segments(segments: Sequence[dict[str, Any]], values: dict[str, str]) -> str:
    parts: list[str] = []
    for seg in segments:
        if "lit" in seg:
            parts.append(seg["lit"])
        else:
            parts.append(values[seg["hole"]])
    return "".join(parts)


def _mutate_text_line(
    rng: SplitMix64,
    segments: Sequence[dict[str, Any]],
    values: dict[str, str],
    clean_line: str,
) -> tuple[str, str]:
    """Apply one bounded mutation to a constructed text line."""
    mutation = rng.choice((
        "inject_next_literal",
        "truncate",
        "corrupt_literal",
        "inject_redaction",
        "inject_unicode_space",
        "trailing_garbage",
    ))

    if mutation == "inject_next_literal":
        # Place the immediately following literal inside a hole value.
        mut_values = dict(values)
        for idx, seg in enumerate(segments[:-1]):
            if "hole" in seg and "lit" in segments[idx + 1]:
                hname = seg["hole"]
                hclass = seg.get("class", "word")
                next_lit = segments[idx + 1]["lit"]
                orig = mut_values[hname]
                if hclass == "quoted" and len(orig) >= 2:
                    mut_values[hname] = orig[0] + "pre" + next_lit + "post" + orig[-1]
                elif hclass == "json":
                    mut_values[hname] = dumps_lossless({"delim": next_lit, "n": 1})
                else:
                    mut_values[hname] = orig + next_lit + "extra"
                return _render_text_segments(segments, mut_values), mutation
        return clean_line + "!", "trailing_garbage"

    if mutation == "truncate":
        if len(clean_line) <= 1:
            return "", mutation
        cut = rng.randint(0, len(clean_line) - 1)
        return clean_line[:cut], mutation

    if mutation == "corrupt_literal":
        parts: list[str] = []
        corrupted = False
        for seg in segments:
            if "lit" in seg and not corrupted:
                lit = seg["lit"]
                replacement = "X" if lit[0] != "X" else "Y"
                parts.append(replacement + lit[1:])
                corrupted = True
            elif "lit" in seg:
                parts.append(seg["lit"])
            else:
                parts.append(values[seg["hole"]])
        return "".join(parts), mutation

    if mutation == "inject_redaction":
        mut_values = dict(values)
        hole_names = [seg["hole"] for seg in segments if "hole" in seg]
        if hole_names:
            target = rng.choice(hole_names)
            mut_values[target] = rng.choice(MASK_TOKENS + PSEUDONYM_TOKENS + NEUTRAL_ANGLE_TOKENS)
            return _render_text_segments(segments, mut_values), mutation
        return clean_line, mutation

    if mutation == "inject_unicode_space":
        mut_values = dict(values)
        hole_names = [seg["hole"] for seg in segments if "hole" in seg]
        if hole_names:
            target = rng.choice(hole_names)
            spacer = rng.choice(("\u00a0", "\u3000"))
            mut_values[target] = f"a{spacer}b"
            return _render_text_segments(segments, mut_values), mutation
        return clean_line + "\u00a0", mutation

    return clean_line + " TRAILING", "trailing_garbage"


def _pack_case(
    *,
    case_index: int,
    profile: str,
    kind: str,
    spec: dict[str, Any],
    input_obj: dict[str, Any],
    context: dict[str, Any],
    oracle_expect_match: bool | None,
    bindings: dict[str, str] | None = None,
) -> dict[str, Any]:
    sql_support = classify_spec_sql_support(spec)
    case = {
        "id": f"fuzz_{case_index:06d}_{profile}",
        "case_index": case_index,
        "profile": profile,
        "kind": kind,
        "spec": spec,
        "input": input_obj,
        "context": context,
        "sql": sql_support,
        "oracle_expect_match": oracle_expect_match,
    }
    if oracle_expect_match is True:
        case["constructed_oracle"] = from_bindings(spec, input_obj, context, bindings)
    return case


def generate_case(
    master_seed: str | int,
    case_index: int,
    *,
    allow_json_hole: bool = True,
) -> dict[str, Any]:
    """Deterministically generate a single bounded synthetic differential case."""
    rng = SplitMix64(derive_case_seed(master_seed, case_index))
    # Section 17 budget: 50% on until/rest/quoted/json next to literals.
    bucket = rng.randint(0, 99)
    if bucket < 50:
        case = _gen_tricky_delimiter_case(rng, case_index, allow_json_hole=allow_json_hole)
    elif bucket < 65:
        case = _gen_scalar_boundary_case(rng, case_index)
    elif bucket < 80:
        case = _gen_numeric_ieee_int64_case(rng, case_index)
    elif bucket < 90:
        case = _gen_transforms_and_redaction_case(rng, case_index)
    else:
        case = _gen_object_or_args_case(rng, case_index, allow_json_hole=allow_json_hole)
    case["seed"] = str(master_seed)
    # Verify record size stays within section 5 64 KiB cap unless explicitly tested.
    raw_input = case["input"]
    if raw_input["kind"] == "text":
        assert len(raw_input["line"].encode("utf-8")) <= MAX_RECORD_BYTES
    return case


def generate_batch(
    master_seed: str | int,
    start_index: int,
    count: int,
    *,
    allow_json_hole: bool = True,
) -> list[dict[str, Any]]:
    """Generate *count* deterministic synthetic cases starting at *start_index*."""
    return [
        generate_case(master_seed, start_index + offset, allow_json_hole=allow_json_hole)
        for offset in range(count)
    ]
