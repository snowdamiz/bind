"""Private source-preserving transport for the pinned public parser cases.

The shared codec compares mathematical JSON values. Runtime inputs have a
different contract: number spelling, duplicate record members and escapes are
observable. Keep their source alongside (not instead of) the comparison value.
"""
from __future__ import annotations

from decimal import Decimal, InvalidOperation
import json
from pathlib import Path
from typing import Any, Callable

from public_checkout import load_public_core

load_public_core()

from canonical import ValidationError, dumps_lossless, json_values_equal

RAW_INPUT = "raw_input_json"


def _reject_constant(value: str) -> None:
    raise ValidationError(f"non-JSON constant: {value}")


_DECODER = json.JSONDecoder(parse_float=Decimal, parse_constant=_reject_constant)


class _Source:
    """Walk JSON grammar at envelope boundaries; retain exact value spans.

    raw_decode determines the end of each value, including nested containers.
    Only envelope keys must be unique; record objects inside values may repeat
    keys. Their original slice is never reconstructed from the decoded dict.
    """
    def __init__(self, text: str):
        if not isinstance(text, str):
            raise ValidationError("JSON source must be a string")
        try:
            text.encode("utf-8")
        except UnicodeError as exc:
            raise ValidationError("JSON source must be UTF-8") from exc
        self.text = text
        self.pos = 0

    def _space(self) -> None:
        while self.pos < len(self.text) and self.text[self.pos] in " \t\r\n":
            self.pos += 1

    def _take(self, token: str) -> bool:
        self._space()
        if self.text.startswith(token, self.pos):
            self.pos += len(token)
            return True
        return False

    def _expect(self, token: str) -> None:
        if not self._take(token):
            raise ValidationError(f"expected {token!r} at JSON offset {self.pos}")

    def _value(self) -> tuple[Any, str]:
        self._space()
        start = self.pos
        try:
            value, self.pos = _DECODER.raw_decode(self.text, start)
        except (ValueError, InvalidOperation, RecursionError) as exc:
            raise ValidationError(f"invalid JSON value at offset {start}: {exc}") from exc
        return value, self.text[start:self.pos]

    def _finish(self) -> None:
        self._space()
        if self.pos != len(self.text):
            raise ValidationError(f"trailing JSON at offset {self.pos}")

    def object(self) -> tuple[dict[str, Any], dict[str, str]]:
        self._expect("{")
        values, sources = {}, {}
        if not self._take("}"):
            while True:
                key, _ = self._value()
                if not isinstance(key, str):
                    raise ValidationError("JSON envelope key must be a string")
                if key in values:
                    raise ValidationError(f"duplicate JSON envelope key: {key!r}")
                self._expect(":")
                values[key], sources[key] = self._value()
                if self._take("}"):
                    break
                self._expect(",")
        self._finish()
        return values, sources

    def array(self) -> list[str]:
        self._expect("[")
        sources = []
        if not self._take("]"):
            while True:
                _, raw = self._value()
                sources.append(raw)
                if self._take("]"):
                    break
                self._expect(",")
        self._finish()
        return sources


def validated_input(case: dict[str, Any]) -> dict[str, str] | None:
    """Return source members only after binding the complete envelope to input."""
    if RAW_INPUT not in case:
        if "suite" in case:
            raise ValidationError("golden case is missing raw input source")
        return None
    decoded, sources = _Source(case[RAW_INPUT]).object()
    try:
        equal = json_values_equal(decoded, case.get("input"))
    except (ValueError, TypeError, UnicodeError, InvalidOperation, RecursionError) as exc:
        raise ValidationError("invalid raw input comparison value") from exc
    if not equal:
        raise ValidationError("raw input source does not match decoded input")
    return sources


def load_suite(path: Path) -> dict[str, Any]:
    """Read exact UTF-8 bytes, checking suite, vector and input envelopes."""
    try:
        suite, sources = _Source(path.read_bytes().decode("utf-8")).object()
    except UnicodeError as exc:
        raise ValidationError(f"invalid UTF-8 golden suite: {path}") from exc
    if "vectors" not in sources:
        raise ValidationError(f"missing vectors in golden suite: {path}")
    vectors = []
    for fragment in _Source(sources["vectors"]).array():
        vector, members = _Source(fragment).object()
        if "input" not in members or RAW_INPUT in vector:
            raise ValidationError(f"missing input or reserved transport metadata in {path}")
        vector[RAW_INPUT] = members["input"]
        validated_input(vector)
        vectors.append(vector)
    suite["vectors"] = vectors
    return suite


def input_json(case: dict[str, Any]) -> str:
    """Return the exact input fragment, or the existing generated encoding."""
    if validated_input(case) is not None:
        return case[RAW_INPUT]
    return dumps_lossless(case["input"])


def sql_input(case: dict[str, Any], *,
              encode: Callable[[Any], str] = dumps_lossless,
              private_fixture: bool = False) -> tuple[str, str]:
    """Return record body and args for the existing SQL hex-string encoders.

    Conventional private fixtures intentionally include malformed raw bodies,
    so their explicit overrides remain separate from validated public source.
    """
    members = validated_input(case)
    data = case["input"]
    if members is not None:
        body = data.get("line", "") if data["kind"] == "text" else members.get("object", "null")
        return body, members.get("args", "[]")
    body = data.get("line", "") if data["kind"] == "text" else (
        data.get("body_json", encode(data.get("object"))) if private_fixture
        else encode(data.get("object"))
    )
    args = (data.get("args_json", encode(data.get("args", []))) if private_fixture
            else encode(data.get("args", [])))
    return body, args


def read_reproducer(path: Path) -> dict[str, Any]:
    """Accept a full reproducer or standalone case, with unambiguous metadata."""
    try:
        doc, members = _Source(path.read_bytes().decode("utf-8")).object()
    except UnicodeError as exc:
        raise ValidationError(f"invalid UTF-8 reproducer: {path}") from exc
    if "case" in members:
        if RAW_INPUT in members:
            raise ValidationError("raw input source belongs inside reproducer case")
        case, case_members = _Source(members["case"]).object()
    else:
        case, case_members = doc, members
    if "input" not in case_members:
        raise ValidationError("reproducer missing input")
    _Source(case_members["input"]).object()
    if case.get("expected") is not None and RAW_INPUT not in case:
        raise ValidationError("golden reproducer is missing raw input source; reload the pinned suite")
    validated_input(case)
    for key in ("seed", "case_index"):
        if key in doc and key not in case:
            case[key] = doc[key]
    return case
