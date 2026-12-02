#!/usr/bin/env python3
"""T2.1.6 Differential Parser Conformance Harness (Mesh CLI, TypeScript CLI, ClickHouse SQL).

Commands:
  golden      Compare all pinned golden vector suites across Mesh, TS, and ClickHouse SQL.
  fuzz        Run deterministic, bounded, seed-replayable differential fuzzing.
  replay      Replay a single failing case from a reproducer file or (seed, case_index).
  self-check  Verify baseline conformance and prove seeded benign mismatches are caught
              and deterministically reproducible.
"""

from __future__ import annotations

import argparse
from collections import Counter
from datetime import datetime, timezone
import os
from pathlib import Path
import sys
import time
from typing import Any, Sequence

# Allow direct script execution (`python3 evals/parser-diff/cli.py ...`).
_HERE = Path(__file__).resolve().parent
if str(_HERE) not in sys.path:
    sys.path.insert(0, str(_HERE))

from public_checkout import (
    PublicCheckoutError, load_public_core, read_pin, verify_runtime_source, verify_suite_paths,
)

load_public_core()

from canonical import ValidationError
from input_transport import RAW_INPUT, load_suite, read_reproducer, validated_input
from comparer import (
    compare_case,
    evaluate_all_runners,
    format_reproducer as public_format_reproducer,
    minimize_case as public_minimize_case,
    serialize_report,
    summarize_disagreement_line,
)
from generator import generate_batch, generate_case
from runners import (
    MeshRunner,
    RunnerConfigError,
    RunnerExecutionError,
    SEEDED_MISMATCH_MODES,
    SeededMismatchRunner,
    SqlRunner,
    TsRunner,
)

PUBLIC_PIN = read_pin()
DEFAULT_BIND_OSS_REF = PUBLIC_PIN["revision"]


def _add_runner_args(parser: argparse.ArgumentParser) -> None:
    parser.add_argument(
        "--mesh-runner",
        default=os.environ.get("BIND_MESH_PARSER_CLI"),
        help="Explicit path to compiled Mesh parser CLI (`lib/parser`). Env: BIND_MESH_PARSER_CLI",
    )
    parser.add_argument(
        "--sql-compiler",
        default=os.environ.get("BIND_SQL_COMPILER_CLI"),
        help="Explicit path to compiled SQL compiler CLI (`lib/parser_sql/tests/clickhouse`). Env: BIND_SQL_COMPILER_CLI",
    )
    parser.add_argument(
        "--ts-runner",
        default=os.environ.get("BIND_TS_RUNNER_CLI"),
        help="Explicit path to compiled bind-oss runtime-ts CLI (`dist/cli.js`). Env: BIND_TS_RUNNER_CLI",
    )
    parser.add_argument(
        "--node-bin",
        default=os.environ.get("NODE_BIN", "node"),
        help="Node.js binary used to invoke --ts-runner (default: node). Env: NODE_BIN",
    )
    parser.add_argument(
        "--clickhouse-url",
        default=os.environ.get("TEST_CLICKHOUSE_URL"),
        help="Loopback HTTP URL of local ClickHouse server. Env: TEST_CLICKHOUSE_URL",
    )
    parser.add_argument(
        "--sql-workers",
        type=int,
        default=4,
        help="Concurrent ClickHouse SELECT workers (default: 4).",
    )
    parser.add_argument(
        "--strict-error-codes",
        action="store_true",
        help="Fail on diagnostic parse_error.code differences (default checks status only, records code diffs).",
    )
    parser.add_argument(
        "--bind-oss-ref",
        default=os.environ.get("BIND_OSS_REF", DEFAULT_BIND_OSS_REF),
        choices=[DEFAULT_BIND_OSS_REF],
        help="Must equal the verified public checkout pin; historical seeds replay with that same core.",
    )
    parser.add_argument(
        "--seed-mismatch",
        default=None,
        help=(
            "Opt-in benign mismatch injector '<runtime>:<mode>' "
            f"(runtime in mesh|ts|sql; mode in {','.join(sorted(SEEDED_MISMATCH_MODES))})."
        ),
    )


def _parse_seed_mismatch(raw: str | None) -> tuple[str, str] | None:
    if not raw:
        return None
    if ":" not in raw:
        raise RunnerConfigError(
            f"--seed-mismatch must have format '<runtime>:<mode>', got {raw!r}"
        )
    runtime, mode = raw.split(":", 1)
    if runtime not in {"mesh", "ts", "sql"}:
        raise RunnerConfigError(f"invalid --seed-mismatch runtime {runtime!r}; expected mesh|ts|sql")
    if mode not in SEEDED_MISMATCH_MODES:
        raise RunnerConfigError(
            f"invalid --seed-mismatch mode {mode!r}; expected one of {sorted(SEEDED_MISMATCH_MODES)}"
        )
    return runtime, mode


def _build_runners(
    args: argparse.Namespace,
    *,
    seed_mismatch_override: tuple[str, str] | None = None,
) -> tuple[list[Any], str, dict[str, Any]]:
    if args.bind_oss_ref != DEFAULT_BIND_OSS_REF:
        raise RunnerConfigError("BIND_OSS_REF must equal the verified public checkout pin")
    missing = []
    if not args.mesh_runner:
        missing.append("--mesh-runner (or BIND_MESH_PARSER_CLI)")
    if not args.sql_compiler:
        missing.append("--sql-compiler (or BIND_SQL_COMPILER_CLI)")
    if not args.ts_runner:
        missing.append("--ts-runner (or BIND_TS_RUNNER_CLI)")
    if not args.clickhouse_url:
        missing.append("--clickhouse-url (or TEST_CLICKHOUSE_URL)")
    if missing:
        raise RunnerConfigError("Missing required explicit pinned paths: " + ", ".join(missing))

    verify_runtime_source()
    mesh = MeshRunner(args.mesh_runner)
    ts = TsRunner(args.ts_runner, node_bin=args.node_bin)
    sql = SqlRunner(
        args.sql_compiler,
        args.clickhouse_url,
        max_workers=max(1, args.sql_workers),
    )
    ch_version = sql.ping()

    runners_map: dict[str, Any] = {"mesh": mesh, "ts": ts, "sql": sql}
    seed_spec = seed_mismatch_override or _parse_seed_mismatch(args.seed_mismatch)
    if seed_spec is not None:
        target_runtime, mode = seed_spec
        runners_map[target_runtime] = SeededMismatchRunner(runners_map[target_runtime], mode)

    meta = {
        "mesh_runner": str(mesh.binary_path),
        "sql_compiler": str(sql.compiler_binary),
        "ts_runner": str(ts.cli_path),
        "node_bin": args.node_bin,
        "clickhouse_url": sql.clickhouse_url,
        "clickhouse_version": ch_version,
        "bind_oss_ref": args.bind_oss_ref,
        "bind_oss_trees": PUBLIC_PIN["trees"],
        "strict_error_codes": bool(args.strict_error_codes),
        "seeded_mismatch": (
            {"runtime": seed_spec[0], "mode": seed_spec[1]} if seed_spec is not None else None
        ),
    }
    return [runners_map["mesh"], runners_map["ts"], runners_map["sql"]], ch_version, meta


def load_golden_suites(paths: Sequence[str]) -> tuple[list[dict[str, Any]], list[str]]:
    """Load golden vector JSON files (or directories of *.json suites) losslessly."""
    suite_files: list[Path] = []
    for raw in paths:
        p = Path(raw).expanduser().resolve()
        if p.is_dir():
            suite_files.extend(sorted(p.glob("*.json")))
        elif p.is_file():
            suite_files.append(p)
        else:
            raise RunnerConfigError(f"golden suite path does not exist: {p}")
    if not suite_files:
        raise RunnerConfigError("no golden suite JSON files found")

    cases: list[dict[str, Any]] = []
    seen_ids: set[str] = set()
    loaded_paths: list[str] = []
    for fpath in suite_files:
        loaded_paths.append(str(fpath))
        suite = load_suite(fpath)
        if not isinstance(suite, dict) or not isinstance(suite.get("vectors"), list):
            raise ValidationError(f"invalid golden vector suite: {fpath}")
        suite_ctx = suite.get("context") or {}
        suite_name = suite.get("suite", fpath.stem)
        for vec in suite["vectors"]:
            cid = vec["id"]
            if cid in seen_ids:
                raise ValidationError(f"duplicate golden vector id: {cid!r}")
            seen_ids.add(cid)
            merged_ctx = dict(suite_ctx)
            if isinstance(vec.get("context"), dict):
                merged_ctx.update(vec["context"])
            cases.append({
                "id": cid,
                "suite": suite_name,
                "spec": vec["spec"],
                "input": vec["input"],
                RAW_INPUT: vec[RAW_INPUT],
                "context": merged_ctx,
                "sql": vec.get("sql"),
                "expected": vec.get("expected"),
                "tags": vec.get("tags", []),
            })
    return cases, loaded_paths


def format_reproducer(
    case: dict[str, Any], comparison: dict[str, Any], outputs: dict[str, Any],
) -> dict[str, Any]:
    """Keep the public artifact shape and attach private source evidence."""
    validated_input(case)
    report = public_format_reproducer(case, comparison, outputs)
    if RAW_INPUT in case:
        report["case"][RAW_INPUT] = case[RAW_INPUT]
    return report


def minimize_case(case: dict[str, Any], runners: Sequence[Any], **kwargs: Any):
    """Only generated cases may change their input while shrinking."""
    if validated_input(case) is not None:
        raise ValidationError("source-bound golden inputs cannot be minimized")
    return public_minimize_case(case, runners, **kwargs)


def _write_out(out_dir: Path | None, report: dict[str, Any], reproducers: Sequence[dict[str, Any]]) -> None:
    if out_dir is None:
        return
    out_dir.mkdir(parents=True, exist_ok=True)
    (out_dir / "report.json").write_text(serialize_report(report), encoding="utf-8")
    if reproducers:
        rep_dir = out_dir / "reproducers"
        rep_dir.mkdir(parents=True, exist_ok=True)
        for rep in reproducers:
            safe_id = "".join(c if (c.isalnum() or c in "-_.") else "_" for c in rep["id"])
            (rep_dir / f"{safe_id}.json").write_text(serialize_report(rep), encoding="utf-8")


def _cmd_golden(args: argparse.Namespace) -> int:
    cases, suite_paths = load_golden_suites(verify_suite_paths(args.suites))
    runners, ch_version, meta = _build_runners(args)
    if args.select:
        cases = [c for c in cases if args.select in c["id"]]
    if not cases:
        raise RunnerConfigError("no golden vectors matched --select filter")

    started = time.monotonic()
    print(
        f"[golden] ClickHouse {ch_version} | vectors={len(cases)} | suites={len(suite_paths)}"
        + (f" | SEEDED_MISMATCH={args.seed_mismatch}" if args.seed_mismatch else ""),
        flush=True,
    )
    by_case = evaluate_all_runners(cases, runners)

    sql_counts: Counter[str] = Counter()
    failures: list[dict[str, Any]] = []
    reproducers: list[dict[str, Any]] = []
    diagnostic_code_diffs = 0

    for case in cases:
        cmp_res = compare_case(case, by_case[case["id"]], strict_error_codes=args.strict_error_codes)
        sql_counts[cmp_res["sql_disposition"]] += 1
        if cmp_res["diagnostic_notes"]:
            diagnostic_code_diffs += len(cmp_res["diagnostic_notes"])
        if not cmp_res["passed"]:
            print(summarize_disagreement_line(case, cmp_res), flush=True)
            failures.append(cmp_res)
            if len(reproducers) < args.max_reproducers:
                reproducers.append(format_reproducer(case, cmp_res, by_case[case["id"]]))

    elapsed = round(time.monotonic() - started, 3)
    report = {
        "schema_version": 1,
        "command": "golden",
        "timestamp_utc": datetime.now(timezone.utc).isoformat(),
        "elapsed_seconds": elapsed,
        "metadata": {**meta, "suites": suite_paths},
        "summary": {
            "total": len(cases),
            "passed": len(cases) - len(failures),
            "disagreements": len(failures),
            "diagnostic_code_diffs": diagnostic_code_diffs,
            "sql_dispositions": dict(sql_counts),
        },
        "disagreements": [
            {"id": f["id"], "sql_disposition": f["sql_disposition"], "diffs": f["diffs"]}
            for f in failures[: args.max_reproducers]
        ],
    }
    _write_out(Path(args.out_dir) if args.out_dir else None, report, reproducers)
    print(
        f"[golden] done in {elapsed}s: total={len(cases)} passed={len(cases) - len(failures)} "
        f"disagreements={len(failures)} sql={dict(sql_counts)} "
        f"diagnostic_code_diffs={diagnostic_code_diffs}",
        flush=True,
    )
    return 0 if not failures else 1


def _cmd_fuzz(args: argparse.Namespace) -> int:
    runners, ch_version, meta = _build_runners(args)
    started = time.monotonic()
    deadline = (started + args.max_seconds) if args.max_seconds and args.max_seconds > 0 else None
    target_cases = args.cases
    if target_cases <= 0 and deadline is None:
        raise RunnerConfigError("specify --cases > 0 or --max-seconds > 0 for bounded fuzzing")

    print(
        f"[fuzz] ClickHouse {ch_version} | seed={args.seed} | start={args.start_index} | "
        f"cases={target_cases if target_cases > 0 else 'unbounded-by-count'} | "
        f"max_seconds={args.max_seconds} | batch={args.batch_size}"
        + (f" | SEEDED_MISMATCH={args.seed_mismatch}" if args.seed_mismatch else ""),
        flush=True,
    )

    profile_counts: Counter[str] = Counter()
    sql_counts: Counter[str] = Counter()
    failures: list[dict[str, Any]] = []
    reproducers: list[dict[str, Any]] = []
    oracle_counts: Counter[str] = Counter()
    oracle_exclusions: Counter[str] = Counter()
    diagnostic_code_diffs = 0
    total_run = 0
    next_index = args.start_index

    while True:
        if target_cases > 0 and total_run >= target_cases:
            break
        if deadline is not None and time.monotonic() >= deadline:
            break
        remaining = (target_cases - total_run) if target_cases > 0 else args.batch_size
        batch_n = min(args.batch_size, remaining)
        batch = generate_batch(args.seed, next_index, batch_n)
        next_index += batch_n

        by_case = evaluate_all_runners(batch, runners)
        for case in batch:
            total_run += 1
            profile_counts[case["profile"]] += 1
            oracle = case.get("constructed_oracle")
            if oracle is not None:
                oracle_counts["cases"] += 1
                oracle_counts["expected_fields"] += len(oracle["fields"])
                oracle_exclusions.update(oracle["excluded"].values())
            cmp_res = compare_case(
                case,
                by_case[case["id"]],
                strict_error_codes=args.strict_error_codes,
            )
            sql_counts[cmp_res["sql_disposition"]] += 1
            if cmp_res["diagnostic_notes"]:
                diagnostic_code_diffs += len(cmp_res["diagnostic_notes"])
            if not cmp_res["passed"]:
                print(summarize_disagreement_line(case, cmp_res), flush=True)
                failures.append({
                    "id": case["id"],
                    "seed": case["seed"],
                    "case_index": case["case_index"],
                    "profile": case["profile"],
                    "kind": case["kind"],
                    "sql_disposition": cmp_res["sql_disposition"],
                    "diffs": cmp_res["diffs"],
                })
                if len(reproducers) < args.max_reproducers:
                    if args.minimize and not args.seed_mismatch:
                        min_case, min_cmp, min_out = minimize_case(
                            case,
                            runners,
                            strict_error_codes=args.strict_error_codes,
                        )
                        reproducers.append(format_reproducer(min_case, min_cmp, min_out))
                    else:
                        reproducers.append(format_reproducer(case, cmp_res, by_case[case["id"]]))
                if args.fail_fast:
                    break
        if args.fail_fast and failures:
            break

    elapsed = round(time.monotonic() - started, 3)
    report = {
        "schema_version": 1,
        "command": "fuzz",
        "timestamp_utc": datetime.now(timezone.utc).isoformat(),
        "elapsed_seconds": elapsed,
        "metadata": {
            **meta,
            "seed": str(args.seed),
            "start_index": args.start_index,
            "target_cases": target_cases,
            "max_seconds": args.max_seconds,
            "batch_size": args.batch_size,
            "minimize": bool(args.minimize),
        },
        "summary": {
            "total": total_run,
            "passed": total_run - len(failures),
            "disagreements": len(failures),
            "diagnostic_code_diffs": diagnostic_code_diffs,
            "constructed_oracle": {
                **dict(oracle_counts),
                "excluded_fields": dict(oracle_exclusions),
            },
            "profiles": dict(profile_counts),
            "sql_dispositions": dict(sql_counts),
        },
        "disagreements": failures[: args.max_reproducers],
    }
    _write_out(Path(args.out_dir) if args.out_dir else None, report, reproducers)
    print(
        f"[fuzz] done in {elapsed}s: seed={args.seed} total={total_run} "
        f"passed={total_run - len(failures)} disagreements={len(failures)} "
        f"profiles={dict(profile_counts)} sql={dict(sql_counts)} "
        f"diagnostic_code_diffs={diagnostic_code_diffs}",
        flush=True,
    )
    return 0 if not failures else 1


def _cmd_replay(args: argparse.Namespace) -> int:
    if args.reproducer:
        case = read_reproducer(Path(args.reproducer).expanduser())
    else:
        if args.seed is None or args.case_index is None:
            raise RunnerConfigError("replay requires either --reproducer PATH or --seed SEED --case-index N")
        case = generate_case(args.seed, args.case_index)
    runners, ch_version, meta = _build_runners(args)

    print(
        f"[replay] ClickHouse {ch_version} | id={case['id']}"
        + (f" | seed={case.get('seed')} index={case.get('case_index')}" if "case_index" in case else "")
        + (f" | SEEDED_MISMATCH={args.seed_mismatch}" if args.seed_mismatch else ""),
        flush=True,
    )
    outputs = evaluate_all_runners([case], runners)[case["id"]]
    cmp_res = compare_case(case, outputs, strict_error_codes=args.strict_error_codes)
    reproducer = format_reproducer(case, cmp_res, outputs)

    if args.out_file:
        out_path = Path(args.out_file)
        out_path.parent.mkdir(parents=True, exist_ok=True)
        out_path.write_text(serialize_report(reproducer), encoding="utf-8")

    if cmp_res["passed"]:
        print(f"[replay] PASS {case['id']} (sql={cmp_res['sql_disposition']})", flush=True)
        return 0
    print(summarize_disagreement_line(case, cmp_res), flush=True)
    for diff in cmp_res["diffs"]:
        print(f"  - {diff}", flush=True)
    return 1


def _cmd_self_check(args: argparse.Namespace) -> int:
    """Verify baseline + prove benign seeded mismatches are caught and reproducible."""
    out_dir = Path(args.out_dir) if args.out_dir else None
    started = time.monotonic()

    # 1. Baseline check (golden suites if given, otherwise synthetic seed batch)
    if args.suites:
        baseline_cases, suite_paths = load_golden_suites(verify_suite_paths(args.suites))
        baseline_kind = "golden"
    else:
        baseline_cases = generate_batch(args.seed, 0, args.self_check_cases)
        suite_paths = []
        baseline_kind = "synthetic"
    base_runners, ch_version, base_meta = _build_runners(args, seed_mismatch_override=None)

    print(
        f"[self-check] ClickHouse {ch_version} | baseline={baseline_kind} ({len(baseline_cases)} cases)",
        flush=True,
    )
    base_outputs = evaluate_all_runners(baseline_cases, base_runners)
    base_failures: list[dict[str, Any]] = []
    passing_cases: list[dict[str, Any]] = []
    base_sql_counts: Counter[str] = Counter()
    for case in baseline_cases:
        cmp_res = compare_case(case, base_outputs[case["id"]], strict_error_codes=args.strict_error_codes)
        base_sql_counts[cmp_res["sql_disposition"]] += 1
        if cmp_res["passed"]:
            passing_cases.append(case)
        else:
            print(summarize_disagreement_line(case, cmp_res), flush=True)
            base_failures.append(cmp_res)

    print(
        f"[self-check] baseline result: total={len(baseline_cases)} "
        f"passed={len(passing_cases)} disagreements={len(base_failures)} "
        f"sql={dict(base_sql_counts)}",
        flush=True,
    )

    # 2. Seeded benign implementation mismatch checks strictly over baseline-passing
    # cases so each check proves PASS (clean) -> FAIL (seeded) -> IDENTICAL REPLAY FAIL.
    seeded_specs: list[tuple[str, str]]
    if args.seed_mismatch:
        seeded_specs = [_parse_seed_mismatch(args.seed_mismatch)]  # type: ignore[list-item]
    else:
        seeded_specs = [
            ("ts", "float_scale_ulp"),
            ("mesh", "int64_precision_loss"),
            ("sql", "status_drop_to_missing"),
            ("sql", "sql_unexpected_refusal"),
        ]

    # Pick one clean baseline-passing candidate per seeded mismatch mode so each
    # negative control runs quickly and deterministically against real runtimes.
    def pick_clean_candidate(mode: str) -> dict[str, Any] | None:
        for c in passing_cases:
            outs = base_outputs[c["id"]]
            sql_out = outs["sql"]
            if mode == "sql_unexpected_refusal":
                if sql_out.get("outcome") == "evaluated":
                    return c
                continue
            if sql_out.get("outcome") != "evaluated":
                continue
            res = outs["mesh"]["result"]
            if not res.get("matched"):
                continue
            fields = res.get("fields", {})
            if mode == "flip_match":
                return c
            if mode == "float_scale_ulp" and any(
                f.get("status") == "ok" and f.get("type") == "float" for f in fields.values()
            ):
                return c
            if mode == "int64_precision_loss" and any(
                f.get("status") == "ok" and f.get("type") == "int" for f in fields.values()
            ):
                return c
            if mode == "status_drop_to_missing" and any(
                f.get("status") == "dropped" for f in fields.values()
            ):
                return c
        return None

    seeded_reports: list[dict[str, Any]] = []
    reproducers: list[dict[str, Any]] = []
    all_seeded_caught = True
    for target_runtime, mode in seeded_specs:
        candidate = pick_clean_candidate(mode)
        if candidate is None:
            all_seeded_caught = False
            seeded_reports.append({
                "target": f"{target_runtime}:{mode}",
                "injected": False,
                "caught": False,
                "replayed": False,
                "reason": "no baseline-passing candidate case available for injection",
            })
            print(f"[self-check] FAIL seeded {target_runtime}:{mode}: no clean candidate", flush=True)
            continue

        # Run #1 with seeded mismatch
        seeded_runners, _, _ = _build_runners(args, seed_mismatch_override=(target_runtime, mode))
        wrapper = next(r for r in seeded_runners if isinstance(r, SeededMismatchRunner))
        seeded_outputs = evaluate_all_runners([candidate], seeded_runners)[candidate["id"]]
        cmp_first = compare_case(
            candidate,
            seeded_outputs,
            strict_error_codes=args.strict_error_codes,
        )
        caught = bool(wrapper.injected_case_ids) and (not cmp_first["passed"])

        # Run #2 independent replay via fresh runner processes on the saved reproducer case
        rep_doc = format_reproducer(candidate, cmp_first, seeded_outputs)
        reproducers.append(rep_doc)
        replay_runners, _, _ = _build_runners(args, seed_mismatch_override=(target_runtime, mode))
        replay_outputs = evaluate_all_runners([rep_doc["case"]], replay_runners)[candidate["id"]]
        cmp_replay = compare_case(
            rep_doc["case"],
            replay_outputs,
            strict_error_codes=args.strict_error_codes,
        )
        replayed = (not cmp_replay["passed"]) and (cmp_replay["diffs"] == cmp_first["diffs"])

        if not (caught and replayed):
            all_seeded_caught = False
        seeded_reports.append({
            "target": f"{target_runtime}:{mode}",
            "case_id": candidate["id"],
            "injected": bool(wrapper.injected_case_ids),
            "caught": caught,
            "replayed": replayed,
            "diffs": cmp_first["diffs"],
        })
        status_label = "CAUGHT+REPLAYED" if (caught and replayed) else "MISSED"
        print(
            f"[self-check] seeded {target_runtime}:{mode} -> {status_label} on {candidate['id']}: "
            f"{cmp_first['diffs'][0] if cmp_first['diffs'] else 'no diff'}",
            flush=True,
        )

    elapsed = round(time.monotonic() - started, 3)
    report = {
        "schema_version": 1,
        "command": "self-check",
        "timestamp_utc": datetime.now(timezone.utc).isoformat(),
        "elapsed_seconds": elapsed,
        "metadata": {**base_meta, "suites": suite_paths},
        "baseline": {
            "kind": baseline_kind,
            "total": len(baseline_cases),
            "passed": len(passing_cases),
            "disagreements": len(base_failures),
            "sql_dispositions": dict(base_sql_counts),
        },
        "seeded_checks": seeded_reports,
        "all_seeded_caught_and_replayed": all_seeded_caught,
    }
    _write_out(out_dir, report, reproducers)
    ok = (len(base_failures) == 0) and all_seeded_caught
    print(
        f"[self-check] finished in {elapsed}s: baseline_clean={len(base_failures) == 0} "
        f"all_seeded_caught={all_seeded_caught}",
        flush=True,
    )
    return 0 if ok else 1


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(
        prog="parser-diff",
        description="Bind T2.1.6 Differential Parser Conformance Harness (Mesh, TS, ClickHouse SQL).",
    )
    sub = parser.add_subparsers(dest="command", required=True)

    p_golden = sub.add_parser("golden", help="Compare golden vector suites across Mesh, TS, and SQL.")
    _add_runner_args(p_golden)
    p_golden.add_argument(
        "--suites",
        nargs="+",
        required=True,
        help="Explicit golden suite JSON file(s) or directory containing suite *.json files.",
    )
    p_golden.add_argument("--select", help="Run only golden vectors whose ID contains this substring.")
    p_golden.add_argument("--out-dir", help="Optional directory to write report.json and reproducers/.")
    p_golden.add_argument("--max-reproducers", type=int, default=25)
    p_golden.set_defaults(func=_cmd_golden)

    p_fuzz = sub.add_parser("fuzz", help="Run bounded, seed-replayable differential fuzzing.")
    _add_runner_args(p_fuzz)
    p_fuzz.add_argument("--seed", default="bind-t216-v1", help="Deterministic master seed.")
    p_fuzz.add_argument("--start-index", type=int, default=0, help="Starting case index (default: 0).")
    p_fuzz.add_argument(
        "--cases",
        type=int,
        default=100,
        help="Maximum synthetic cases to execute (0 = run until --max-seconds).",
    )
    p_fuzz.add_argument(
        "--max-seconds",
        type=float,
        default=0.0,
        help="Optional wall-clock budget in seconds (e.g. 600 for PR, 3600 for nightly).",
    )
    p_fuzz.add_argument("--batch-size", type=int, default=50, help="Cases per execution batch.")
    p_fuzz.add_argument("--fail-fast", action="store_true", help="Stop on first batch with a disagreement.")
    p_fuzz.add_argument(
        "--minimize",
        action="store_true",
        help="Deterministically shrink failing cases against the real runners before saving reproducers.",
    )
    p_fuzz.add_argument("--out-dir", help="Optional directory to write report.json and reproducers/.")
    p_fuzz.add_argument("--max-reproducers", type=int, default=25)
    p_fuzz.set_defaults(func=_cmd_fuzz)

    p_replay = sub.add_parser("replay", help="Replay a single case from a reproducer or (seed, case_index).")
    _add_runner_args(p_replay)
    p_replay.add_argument("--reproducer", help="Path to a saved reproducer JSON file.")
    p_replay.add_argument("--seed", help="Master seed for direct synthetic case regeneration.")
    p_replay.add_argument("--case-index", type=int, help="Exact case index for synthetic regeneration.")
    p_replay.add_argument("--out-file", help="Optional path to write updated replay reproducer JSON.")
    p_replay.set_defaults(func=_cmd_replay)

    p_self = sub.add_parser(
        "self-check",
        help="Verify baseline agreement and prove seeded benign mismatches are caught and replayable.",
    )
    _add_runner_args(p_self)
    p_self.add_argument(
        "--suites",
        nargs="+",
        help="Optional golden suites for baseline check (defaults to synthetic batch if omitted).",
    )
    p_self.add_argument("--seed", default="bind-t216-selfcheck-v1", help="Seed for synthetic baseline if --suites omitted.")
    p_self.add_argument(
        "--self-check-cases",
        type=int,
        default=40,
        help="Number of synthetic cases when --suites is omitted (default: 40).",
    )
    p_self.add_argument("--out-dir", help="Optional directory to write report.json and seeded reproducers.")
    p_self.set_defaults(func=_cmd_self_check)

    return parser


def main(argv: Sequence[str] | None = None) -> int:
    parser = build_parser()
    args = parser.parse_args(argv)
    try:
        return args.func(args)
    except (RunnerConfigError, RunnerExecutionError, ValidationError, PublicCheckoutError) as err:
        print(f"ERROR: {err}", file=sys.stderr)
        return 2


if __name__ == "__main__":
    raise SystemExit(main())
