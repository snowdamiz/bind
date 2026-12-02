"""Strict, lossless comparison of the Mesh suite runner's result envelope."""

from __future__ import annotations

import argparse
from decimal import Decimal, DecimalException
import json
from pathlib import Path
import sys
from typing import Any

from public_checkout import load_public_core, verify_suite_paths

load_public_core()

from canonical import ValidationError, is_exact_int
from comparer import compare_match_results


class _Object(dict):
    """Remember duplicate keys without changing the raw input fixture."""

    def __init__(self, pairs: list[tuple[str, Any]]) -> None:
        super().__init__()
        self.duplicates: set[str] = set()
        for key, value in pairs:
            if key in self:
                self.duplicates.add(key)
            self[key] = value


def _reject_constant(token: str) -> None:
    raise ValidationError(f"invalid nonfinite JSON number: {token}")


def _load(path: Path) -> Any:
    return json.loads(
        path.read_text(encoding="utf-8"),
        parse_float=Decimal,
        parse_constant=_reject_constant,
        object_pairs_hook=_Object,
    )


def _object(value: Any, label: str) -> dict[str, Any]:
    if not isinstance(value, dict):
        raise ValidationError(f"{label}: expected a JSON object")
    if isinstance(value, _Object) and value.duplicates:
        raise ValidationError(f"{label}: duplicate keys {sorted(value.duplicates)!r}")
    return value


def _string(value: Any, label: str) -> str:
    if not isinstance(value, str) or not value:
        raise ValidationError(f"{label}: expected a nonempty string")
    value.encode("utf-8")
    return value


def _comparison_value(value: Any, label: str) -> Any:
    # Only compare the projected expected result, never the raw suite input.
    # Some public vectors intentionally contain duplicate input object members.
    if isinstance(value, dict):
        obj = _object(value, label)
        for key in obj:
            key.encode("utf-8")
        return {
            key: _comparison_value(item, f"{label}.{key}")
            for key, item in obj.items()
        }
    if isinstance(value, list):
        return [_comparison_value(item, f"{label}[{i}]") for i, item in enumerate(value)]
    if isinstance(value, str):
        value.encode("utf-8")
    return value


def _header(document: Any, label: str) -> str:
    obj = _object(document, label)
    version = obj.get("schema_version")
    if not is_exact_int(version) or version != 1:
        raise ValidationError(f"{label}: schema_version must be integer 1, got {version!r}")
    return _string(obj.get("suite"), f"{label}.suite")


def _rows(document: dict[str, Any], *, expected: bool) -> list[tuple[str, Any]]:
    array_key, value_key = ("vectors", "expected") if expected else ("results", "result")
    rows = document.get(array_key)
    if not isinstance(rows, list) or not rows:
        raise ValidationError(f"{array_key}: expected a nonempty array")
    seen: set[str] = set()
    projected: list[tuple[str, Any]] = []
    for index, row in enumerate(rows):
        label = f"{array_key}[{index}]"
        obj = _object(row, label)
        if not expected and set(obj) != {"id", "result"}:
            raise ValidationError(f"{label}: expected exact keys 'id' and 'result'")
        cid = _string(obj.get("id"), f"{label}.id")
        if cid in seen:
            raise ValidationError(f"{label}: duplicate result ID {cid!r}")
        seen.add(cid)
        if value_key not in obj:
            raise ValidationError(f"{label}: missing {value_key!r} for {cid!r}")
        projected.append((cid, _comparison_value(obj[value_key], f"{label}.{value_key}")))
    return projected


def compare_suite(suite_path: Path, results_path: Path) -> int:
    """Return the checked vector count or fail on any malformed/mismatching result."""
    expected = _load(suite_path)
    actual = _load(results_path)
    suite_name = _header(expected, "expected suite")
    actual_name = _header(actual, "Mesh output")
    if set(actual) != {"schema_version", "suite", "results"}:
        raise ValidationError("Mesh output: expected exact keys 'schema_version', 'suite', 'results'")
    if suite_name != actual_name:
        raise ValidationError(f"suite mismatch: expected {suite_name!r}, got {actual_name!r}")
    expected_rows = _rows(expected, expected=True)
    actual_rows = _rows(actual, expected=False)
    if len(expected_rows) != len(actual_rows):
        raise ValidationError(
            f"{suite_name}: expected {len(expected_rows)} results, got {len(actual_rows)}"
        )
    diffs: list[str] = []
    for i, ((cid, wanted), (actual_id, got)) in enumerate(zip(expected_rows, actual_rows)):
        if cid != actual_id:
            raise ValidationError(
                f"{suite_name}: result ID/order mismatch at {i}: expected {cid!r}, got {actual_id!r}"
            )
        result_diffs, _ = compare_match_results(
            f"expected:{cid}", wanted, f"mesh:{cid}", got, strict_error_codes=True,
        )
        diffs.extend(f"{cid}: {diff}" for diff in result_diffs)
    if diffs:
        raise ValidationError(f"{suite_name}: " + "\n".join(diffs))
    return len(expected_rows)


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("suite", type=Path)
    parser.add_argument("results", type=Path)
    args = parser.parse_args()
    try:
        suite, = verify_suite_paths([args.suite])
        count = compare_suite(suite, args.results)
    except (OSError, ValueError, DecimalException) as error:
        print(f"Mesh conformance failed: {error}", file=sys.stderr)
        return 1
    print(f"Mesh conformance passed {count} vectors: {args.suite.name}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
