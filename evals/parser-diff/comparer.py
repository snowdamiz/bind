"""Cross-runtime result comparer, SQL refusal checker, and failure minimizer."""

from __future__ import annotations

from copy import deepcopy
from typing import Any, Mapping, Sequence

from canonical import (
    classify_spec_sql_support,
    diff_json_values,
    dumps_lossless,
    validate_float64_hex,
    validate_int64_str,
    validate_int64_value,
    validate_match_result,
)

RUNTIME_ORDER = ("mesh", "ts", "sql")


def compare_field_results(
    field_name: str,
    left_label: str,
    left: dict[str, Any],
    right_label: str,
    right: dict[str, Any],
    *,
    strict_error_codes: bool = False,
) -> tuple[list[str], list[str]]:
    """Compare two validated FieldResults; returns ``(diffs, diagnostic_notes)``."""
    diffs: list[str] = []
    notes: list[str] = []

    l_status = left["status"]
    r_status = right["status"]
    if l_status != r_status:
        diffs.append(
            f"field {field_name!r}: status mismatch "
            f"({left_label}={l_status!r}, {right_label}={r_status!r})"
        )
        return diffs, notes

    if l_status in ("dropped", "missing"):
        return diffs, notes

    if l_status == "redacted":
        if left["token"] != right["token"]:
            diffs.append(
                f"field {field_name!r}: redacted token mismatch "
                f"({left_label}={left['token']!r}, {right_label}={right['token']!r})"
            )
        return diffs, notes

    if l_status == "parse_error":
        if left["code"] != right["code"]:
            msg = (
                f"field {field_name!r}: parse_error code mismatch "
                f"({left_label}={left['code']!r}, {right_label}={right['code']!r})"
            )
            notes.append(msg)
            if strict_error_codes:
                diffs.append(msg)
        return diffs, notes

    # status == "ok"
    l_type = left["type"]
    r_type = right["type"]
    if l_type != r_type:
        diffs.append(
            f"field {field_name!r}: ok type mismatch "
            f"({left_label}={l_type!r}, {right_label}={r_type!r})"
        )
        return diffs, notes

    l_val = left["value"]
    r_val = right["value"]

    if l_type in ("string", "enum"):
        l_bytes = l_val.encode("utf-8")
        r_bytes = r_val.encode("utf-8")
        if l_bytes != r_bytes:
            diffs.append(
                f"field {field_name!r}: {l_type} UTF-8 mismatch "
                f"({left_label}={l_val!r} [{l_bytes.hex()}], "
                f"{right_label}={r_val!r} [{r_bytes.hex()}])"
            )
    elif l_type == "int":
        l_int = validate_int64_str(l_val)
        r_int = validate_int64_str(r_val)
        if l_val != r_val or l_int != r_int:
            diffs.append(
                f"field {field_name!r}: int64 mismatch "
                f"({left_label}={l_val}, {right_label}={r_val})"
            )
    elif l_type == "float":
        l_hex = validate_float64_hex(l_val)
        r_hex = validate_float64_hex(r_val)
        if l_hex != r_hex:
            diffs.append(
                f"field {field_name!r}: IEEE binary64 mismatch "
                f"({left_label}=0x{l_hex}, {right_label}=0x{r_hex})"
            )
    elif l_type == "bool":
        if l_val is not r_val:
            diffs.append(
                f"field {field_name!r}: bool mismatch "
                f"({left_label}={l_val!r}, {right_label}={r_val!r})"
            )
    elif l_type == "timestamp":
        l_ts = validate_int64_value(l_val, label=f"{left_label}.{field_name}")
        r_ts = validate_int64_value(r_val, label=f"{right_label}.{field_name}")
        if l_ts != r_ts:
            diffs.append(
                f"field {field_name!r}: timestamp ms mismatch "
                f"({left_label}={l_ts}, {right_label}={r_ts})"
            )
    elif l_type == "json":
        j_diffs = diff_json_values(l_val, r_val, path=f"$.{field_name}")
        for jd in j_diffs:
            diffs.append(f"field {field_name!r} ({left_label} vs {right_label}): {jd}")
    else:
        diffs.append(f"field {field_name!r}: unhandled field type {l_type!r}")

    return diffs, notes


def compare_match_results(
    left_label: str,
    left: dict[str, Any],
    right_label: str,
    right: dict[str, Any],
    *,
    strict_error_codes: bool = False,
) -> tuple[list[str], list[str]]:
    """Compare two canonical MatchResults; returns ``(diffs, diagnostic_notes)``."""
    v_left = validate_match_result(left, case_id=left_label)
    v_right = validate_match_result(right, case_id=right_label)

    if v_left["matched"] != v_right["matched"]:
        return (
            [
                f"matched mismatch ({left_label}={v_left['matched']}, "
                f"{right_label}={v_right['matched']})"
            ],
            [],
        )
    if not v_left["matched"]:
        return [], []

    l_fields = v_left["fields"]
    r_fields = v_right["fields"]
    diffs: list[str] = []
    notes: list[str] = []

    for missing_right in sorted(set(l_fields.keys()) - set(r_fields.keys())):
        diffs.append(
            f"field {missing_right!r}: present in {left_label}, missing in {right_label}"
        )
    for missing_left in sorted(set(r_fields.keys()) - set(l_fields.keys())):
        diffs.append(
            f"field {missing_left!r}: missing in {left_label}, present in {right_label}"
        )
    for fname in sorted(set(l_fields.keys()) & set(r_fields.keys())):
        f_diffs, f_notes = compare_field_results(
            fname,
            left_label,
            l_fields[fname],
            right_label,
            r_fields[fname],
            strict_error_codes=strict_error_codes,
        )
        diffs.extend(f_diffs)
        notes.extend(f_notes)
    return diffs, notes


def compare_case(
    case: dict[str, Any],
    runtime_outputs: Mapping[str, dict[str, Any]],
    *,
    strict_error_codes: bool = False,
) -> dict[str, Any]:
    """Compare all runtime outputs for a single case and classify SQL refusal."""
    cid = case["id"]
    diffs: list[str] = []
    diagnostic_notes: list[str] = []
    evaluated: dict[str, dict[str, Any]] = {}
    sql_disposition = "not_run"

    expected_sql = classify_spec_sql_support(case["spec"])
    declared_sql = case.get("sql")
    if isinstance(declared_sql, dict) and "supported" in declared_sql:
        if bool(declared_sql["supported"]) != bool(expected_sql["supported"]):
            diffs.append(
                f"vector sql metadata mismatch: declared supported={declared_sql['supported']}, "
                f"structural supported={expected_sql['supported']}"
            )
        elif not expected_sql["supported"]:
            dec_code = declared_sql.get("refusal_code")
            if dec_code != expected_sql["refusal_code"]:
                diffs.append(
                    f"vector sql refusal_code mismatch: declared={dec_code!r}, "
                    f"expected={expected_sql['refusal_code']!r}"
                )

    ordered_runtimes = [r for r in RUNTIME_ORDER if r in runtime_outputs] + [
        r for r in runtime_outputs if r not in RUNTIME_ORDER
    ]

    for rname in ordered_runtimes:
        out = runtime_outputs[rname]
        if rname == "sql":
            if not expected_sql["supported"]:
                wanted_code = expected_sql["refusal_code"]
                if out.get("outcome") == "refused" and out.get("documented") and out.get("code") == wanted_code:
                    sql_disposition = "documented_refusal"
                elif out.get("outcome") == "evaluated":
                    sql_disposition = "missing_expected_sql_refusal"
                    diffs.append(
                        f"sql: missing_expected_sql_refusal (expected {wanted_code!r}, "
                        "but SQL compiler compiled and evaluated the spec)"
                    )
                elif out.get("outcome") == "invalid_output":
                    sql_disposition = "invalid_output"
                    diffs.append(f"sql: invalid_canonical_output ({out.get('error')})")
                else:
                    sql_disposition = "wrong_sql_refusal_code"
                    diffs.append(
                        f"sql: wrong_sql_refusal_code (expected {wanted_code!r}, "
                        f"got outcome={out.get('outcome')!r} code={out.get('code')!r} "
                        f"raw={out.get('raw_error')!r})"
                    )
            else:
                if out.get("outcome") == "evaluated":
                    sql_disposition = "evaluated"
                    evaluated["sql"] = out["result"]
                elif out.get("outcome") == "invalid_output":
                    sql_disposition = "invalid_output"
                    diffs.append(f"sql: invalid_canonical_output ({out.get('error')})")
                else:
                    sql_disposition = "unexpected_sql_refusal"
                    diffs.append(
                        f"sql: unexpected_sql_refusal on SQL-supported spec "
                        f"(outcome={out.get('outcome')!r}, code={out.get('code')!r}, "
                        f"raw={out.get('raw_error')!r})"
                    )
        else:
            if out.get("outcome") == "evaluated":
                evaluated[rname] = out["result"]
            elif out.get("outcome") == "invalid_output":
                diffs.append(f"{rname}: invalid_canonical_output ({out.get('error')})")
            else:
                diffs.append(f"{rname}: unexpected non-evaluated outcome {out!r}")

    # Pairwise comparison across all evaluated runtimes
    eval_names = [r for r in ordered_runtimes if r in evaluated]
    for idx in range(len(eval_names)):
        for jdx in range(idx + 1, len(eval_names)):
            left_name = eval_names[idx]
            right_name = eval_names[jdx]
            pair_diffs, pair_notes = compare_match_results(
                left_name,
                evaluated[left_name],
                right_name,
                evaluated[right_name],
                strict_error_codes=strict_error_codes,
            )
            diffs.extend(pair_diffs)
            diagnostic_notes.extend(pair_notes)

    # Golden vector expected check (if provided)
    if "expected" in case and case["expected"] is not None:
        expected_result = case["expected"]
        for rname in eval_names:
            exp_diffs, exp_notes = compare_match_results(
                rname,
                evaluated[rname],
                "expected",
                expected_result,
                strict_error_codes=strict_error_codes,
            )
            diffs.extend(exp_diffs)
            diagnostic_notes.extend(exp_notes)

    # Clean constructed-line oracle (section 17)
    if case.get("oracle_expect_match") is True:
        for rname in eval_names:
            if not evaluated[rname]["matched"]:
                diffs.append(
                    f"{rname}: constructed_line_oracle_missed "
                    "(clean constructed line with no literal collision failed to match)"
                )

    # The construction's original value bindings are independent of all
    # three scanner/transform implementations. Do not project pairwise
    # results into an oracle, or skip pairwise checking excluded fields.
    oracle = case.get("constructed_oracle")
    if oracle is not None:
        expected = oracle["fields"]
        excluded = oracle["excluded"]
        declared = {field["name"] for field in case["spec"]["fields"]}
        if set(expected) & set(excluded) or set(expected) | set(excluded) != declared:
            raise ValueError("constructed oracle must account for every declared field exactly once")
        for rname in eval_names:
            result = evaluated[rname]
            if not result["matched"]:
                continue  # the independent match oracle already fails this case
            actual = result["fields"]
            if set(actual) != declared:
                diffs.append(f"{rname}: constructed oracle field set mismatch "
                             f"(missing={sorted(declared - set(actual))}, "
                             f"extra={sorted(set(actual) - declared)})")
            for name, wanted in expected.items():
                if name in actual:
                    field_diffs, field_notes = compare_field_results(
                        name, rname, actual[name], "constructed oracle", wanted,
                        strict_error_codes=strict_error_codes,
                    )
                    diffs.extend(field_diffs)
                    diagnostic_notes.extend(field_notes)

    return {
        "id": cid,
        "passed": len(diffs) == 0,
        "sql_disposition": sql_disposition,
        "evaluated_runtimes": eval_names,
        "diffs": diffs,
        "diagnostic_notes": diagnostic_notes,
    }


def evaluate_all_runners(
    cases: Sequence[dict[str, Any]],
    runners: Sequence[Any],
) -> dict[str, dict[str, dict[str, Any]]]:
    """Run all configured runners on *cases* and index outputs by ``case_id -> runtime``."""
    per_runtime: dict[str, dict[str, dict[str, Any]]] = {}
    for runner in runners:
        per_runtime[runner.name] = runner.run_cases(cases)
    by_case: dict[str, dict[str, dict[str, Any]]] = {}
    for case in cases:
        cid = case["id"]
        by_case[cid] = {runner.name: per_runtime[runner.name][cid] for runner in runners}
    return by_case


def minimize_case(
    case: dict[str, Any],
    runners: Sequence[Any],
    *,
    strict_error_codes: bool = False,
    max_steps: int = 32,
) -> tuple[dict[str, Any], dict[str, Any], dict[str, dict[str, Any]]]:
    """Deterministically shrink a failing case while preserving a real disagreement."""
    current_case = deepcopy(case)
    outputs = evaluate_all_runners([current_case], runners)[current_case["id"]]
    current_cmp = compare_case(current_case, outputs, strict_error_codes=strict_error_codes)
    if current_cmp["passed"]:
        return current_case, current_cmp, outputs

    steps = 0

    def try_candidate(cand: dict[str, Any]) -> bool:
        nonlocal current_case, current_cmp, outputs, steps
        if steps >= max_steps:
            return False
        steps += 1
        cand_outputs = evaluate_all_runners([cand], runners)[cand["id"]]
        cand_cmp = compare_case(cand, cand_outputs, strict_error_codes=strict_error_codes)
        if not cand_cmp["passed"]:
            current_case = cand
            current_cmp = cand_cmp
            outputs = cand_outputs
            return True
        return False

    # 1. Drop unnecessary fields one at a time.
    changed = True
    while changed and steps < max_steps:
        changed = False
        fields = current_case["spec"].get("fields", [])
        for idx in range(len(fields) - 1, -1, -1):
            if steps >= max_steps:
                break
            cand = deepcopy(current_case)
            cand["spec"]["fields"] = fields[:idx] + fields[idx + 1 :]
            if "constructed_oracle" in cand:
                name = fields[idx]["name"]
                for part in ("fields", "excluded"):
                    cand["constructed_oracle"][part].pop(name, None)
            if try_candidate(cand):
                changed = True
                break

    # 2. Drop trailing transforms on remaining fields.
    changed = True
    while changed and steps < max_steps:
        changed = False
        fields = current_case["spec"].get("fields", [])
        for idx, field in enumerate(fields):
            transforms = field.get("transforms") or []
            # A changed transform is no longer the constructed recipe.
            # Keep its original oracle evidence instead of fabricating
            # an expected result for a mutated field.
            if "constructed_oracle" in current_case or not transforms:
                continue
            cand = deepcopy(current_case)
            trimmed = transforms[:-1]
            if trimmed:
                cand["spec"]["fields"][idx]["transforms"] = trimmed
            else:
                cand["spec"]["fields"][idx].pop("transforms", None)
            if try_candidate(cand):
                changed = True
                break

    # 3. For text inputs, try shortening the line from the tail if it preserves failure.
    if current_case["input"].get("kind") == "text":
        line = current_case["input"]["line"]
        if len(line) > 32 and steps < max_steps:
            for cut in (len(line) // 2, len(line) // 4):
                if cut < 4 or steps >= max_steps:
                    break
                cand = deepcopy(current_case)
                cand["input"]["line"] = line[:cut]
                cand["oracle_expect_match"] = None
                cand.pop("constructed_oracle", None)
                if try_candidate(cand):
                    line = cand["input"]["line"]

    return current_case, current_cmp, outputs


def format_reproducer(
    case: dict[str, Any],
    comparison: dict[str, Any],
    runtime_outputs: Mapping[str, dict[str, Any]],
) -> dict[str, Any]:
    """Build a self-contained replayable failure artifact JSON document."""
    return {
        "schema_version": 1,
        "id": case["id"],
        "seed": case.get("seed"),
        "case_index": case.get("case_index"),
        "profile": case.get("profile"),
        "kind": case.get("kind"),
        "sql_disposition": comparison["sql_disposition"],
        "diffs": comparison["diffs"],
        "diagnostic_notes": comparison["diagnostic_notes"],
        "case": {
            "id": case["id"],
            "spec": case["spec"],
            "input": case["input"],
            "context": case.get("context", {}),
            "sql": classify_spec_sql_support(case["spec"]),
            **(
                {"expected": case["expected"]}
                if "expected" in case and case["expected"] is not None
                else {}
            ),
            **(
                {"constructed_oracle": case["constructed_oracle"]}
                if "constructed_oracle" in case else {}
            ),
            **(
                {"oracle_expect_match": case["oracle_expect_match"]}
                if case.get("oracle_expect_match") is not None
                else {}
            ),
        },
        "runtime_outputs": dict(runtime_outputs),
    }


def summarize_disagreement_line(
    case: dict[str, Any],
    comparison: dict[str, Any],
) -> str:
    """Format one concise human-readable disagreement log line."""
    head_diff = comparison["diffs"][0] if comparison["diffs"] else "unknown diff"
    extra = f" (+{len(comparison['diffs']) - 1} more)" if len(comparison["diffs"]) > 1 else ""
    seed_info = (
        f" [seed={case['seed']} index={case['case_index']}]"
        if "seed" in case and "case_index" in case
        else ""
    )
    return f"DISAGREEMENT {case['id']}{seed_info} (sql={comparison['sql_disposition']}): {head_diff}{extra}"


def serialize_report(report: dict[str, Any]) -> str:
    """Losslessly serialize a report/reproducer dict to UTF-8 JSON."""
    return dumps_lossless(report, sort_keys=False) + "\n"
