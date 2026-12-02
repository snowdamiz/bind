"""Explicit pinned adapters for Mesh CLI, TypeScript CLI, and loopback ClickHouse SQL.

Every adapter requires explicit executable / endpoint paths (never guesses
unknown binaries or hits non-loopback databases) and validates all runner
outputs strictly without guessing field parse status.

When a runtime emits a malformed or out-of-contract result for a specific case
(for example, a signed 64-bit timestamp rounded outside int64 range, or a SQL
projection exposing an invalid status), that case is recorded as
``{"outcome": "invalid_output", ...}`` rather than aborting the entire batch so
every real runtime disagreement is captured with a full reproducer artifact.
"""

from __future__ import annotations

from concurrent.futures import ThreadPoolExecutor
from copy import deepcopy
from datetime import datetime, timedelta, timezone
from pathlib import Path
import os
import subprocess
import tempfile
from typing import Any, Sequence
from urllib.error import HTTPError, URLError
from urllib.parse import urlencode, urlsplit
from urllib.request import ProxyHandler, Request, build_opener

from public_checkout import load_public_core

load_public_core()

from canonical import (
    INT64_MAX,
    INT64_MIN,
    VALID_FIELD_STATUSES,
    ValidationError,
    dumps_lossless,
    loads_lossless,
    normalize_sql_compile_error,
    validate_float64_hex,
    validate_int64_str,
    validate_match_result,
)

from input_transport import input_json, sql_input, validated_input

# Mesh File.write_bytes has a hard 16 MiB (16,777,216 byte) output ceiling.
# Keeping each Mesh input chunk under 1.5 MiB and <= 256 cases keeps the
# serialized output safely below that limit even with 64 KiB boundary records.
DEFAULT_MESH_MAX_CASES_PER_BATCH = 256
DEFAULT_MESH_MAX_INPUT_BYTES = 1_500_000

DEFAULT_TS_MAX_CASES_PER_BATCH = 512
DEFAULT_SQL_MAX_ROWS_PER_QUERY = 64
DEFAULT_SQL_MAX_BYTES_PER_QUERY = 384_000

SEEDED_MISMATCH_MODES = frozenset({
    "float_scale_ulp",
    "int64_precision_loss",
    "flip_match",
    "status_drop_to_missing",
    "sql_unexpected_refusal",
})


class RunnerConfigError(RuntimeError):
    """Raised on invalid CLI path, non-loopback ClickHouse URL, or missing binary."""


class RunnerExecutionError(RuntimeError):
    """Raised when a runtime process or ClickHouse query fails unexpectedly."""


def _assert_executable(path: Path, label: str) -> Path:
    resolved = path.expanduser().resolve()
    if not resolved.is_file():
        raise RunnerConfigError(f"{label} does not exist: {resolved}")
    if not os.access(resolved, os.X_OK):
        raise RunnerConfigError(f"{label} is not executable: {resolved}")
    return resolved


def _assert_file(path: Path, label: str) -> Path:
    resolved = path.expanduser().resolve()
    if not resolved.is_file():
        raise RunnerConfigError(f"{label} does not exist: {resolved}")
    return resolved


def validate_loopback_clickhouse_url(url: str) -> str:
    """Enforce that the ClickHouse URL targets loopback HTTP only."""
    parsed = urlsplit(url)
    if parsed.scheme != "http" or parsed.hostname not in {"localhost", "127.0.0.1", "::1"}:
        raise RunnerConfigError(
            f"ClickHouse URL must use loopback HTTP (localhost/127.0.0.1/::1), got: {url!r}"
        )
    return url.rstrip("/")


def _vector_payload(case: dict[str, Any]) -> str:
    """Serialize the envelope, splicing only the validated source input."""
    fields = [
        '"id":' + dumps_lossless(case["id"]),
        '"spec":' + dumps_lossless(case["spec"]),
        '"input":' + input_json(case),
    ]
    if "context" in case and case["context"] is not None:
        fields.append('"context":' + dumps_lossless(case["context"]))
    return "{" + ",".join(fields) + "}"


def _suite_prefix(chunk_idx: int) -> str:
    return ('{"schema_version":1,"suite":' + dumps_lossless(f"diff-chunk-{chunk_idx:04d}")
            + ',"context":{},"vectors":[')


def _suite_payload(chunk_idx: int, chunk: Sequence[dict[str, Any]]) -> str:
    return _suite_prefix(chunk_idx) + ",".join(map(_vector_payload, chunk)) + "]}"


def _chunk_cases(
    cases: Sequence[dict[str, Any]],
    *,
    max_cases: int,
    max_input_bytes: int,
) -> list[list[dict[str, Any]]]:
    chunks: list[list[dict[str, Any]]] = []
    current: list[dict[str, Any]] = []
    current_bytes = len(_suite_prefix(0).encode("utf-8")) + 2
    for case in cases:
        payload_bytes = len(_vector_payload(case).encode("utf-8"))
        if current and (
            len(current) >= max_cases or current_bytes + 1 + payload_bytes > max_input_bytes
        ):
            chunks.append(current)
            current = []
            current_bytes = len(_suite_prefix(len(chunks)).encode("utf-8")) + 2
        if current_bytes + bool(current) + payload_bytes > max_input_bytes:
            raise RunnerConfigError(f"vector {case['id']!r} exceeds input batch byte limit")
        current_bytes += bool(current) + payload_bytes
        current.append(case)
    if current:
        chunks.append(current)
    return chunks


class MeshRunner:
    """Executes cases through Bind's real compiled Mesh parser CLI (`lib/parser`)."""

    name = "mesh"

    def __init__(
        self,
        binary_path: str | Path,
        *,
        max_cases_per_batch: int = DEFAULT_MESH_MAX_CASES_PER_BATCH,
        max_input_bytes: int = DEFAULT_MESH_MAX_INPUT_BYTES,
        timeout_seconds: int = 120,
    ) -> None:
        self.binary_path = _assert_executable(Path(binary_path), "Mesh parser CLI")
        self.max_cases_per_batch = max_cases_per_batch
        self.max_input_bytes = max_input_bytes
        self.timeout_seconds = timeout_seconds

    def run_cases(self, cases: Sequence[dict[str, Any]]) -> dict[str, dict[str, Any]]:
        results: dict[str, dict[str, Any]] = {}
        chunks = _chunk_cases(
            cases,
            max_cases=self.max_cases_per_batch,
            max_input_bytes=self.max_input_bytes,
        )
        with tempfile.TemporaryDirectory(prefix="bind-diff-mesh-") as tmp_dir:
            tmp = Path(tmp_dir)
            for chunk_idx, chunk in enumerate(chunks):
                in_path = tmp / f"in-{chunk_idx}.json"
                out_path = tmp / f"out-{chunk_idx}.json"
                in_path.write_bytes(_suite_payload(chunk_idx, chunk).encode("utf-8"))
                proc = subprocess.run(
                    [str(self.binary_path), str(in_path), str(out_path)],
                    capture_output=True,
                    text=True,
                    timeout=self.timeout_seconds,
                    check=False,
                )
                if proc.returncode != 0:
                    raise RunnerExecutionError(
                        f"Mesh CLI failed (rc={proc.returncode}) on chunk {chunk_idx}: "
                        f"{(proc.stderr or proc.stdout).strip()[:800]}"
                    )
                raw = loads_lossless(out_path.read_text(encoding="utf-8"))
                if not isinstance(raw, dict) or not isinstance(raw.get("results"), list):
                    raise ValidationError("Mesh CLI output missing 'results' list")
                expected_ids = [c["id"] for c in chunk]
                seen_ids: list[str] = []
                for item in raw["results"]:
                    if not isinstance(item, dict) or "id" not in item or "result" not in item:
                        raise ValidationError("Mesh CLI entry missing 'id' or 'result'")
                    cid = item["id"]
                    if not isinstance(cid, str):
                        raise ValidationError("Mesh CLI entry 'id' must be str")
                    if cid in results:
                        raise ValidationError(f"Mesh CLI emitted duplicate id {cid!r}")
                    seen_ids.append(cid)
                    try:
                        validated = validate_match_result(item["result"], case_id=f"mesh:{cid}")
                        results[cid] = {"outcome": "evaluated", "result": validated}
                    except ValidationError as err:
                        results[cid] = {
                            "outcome": "invalid_output",
                            "error": str(err),
                            "raw_result": item["result"],
                        }
                if seen_ids != expected_ids:
                    raise ValidationError(
                        f"Mesh CLI result IDs mismatch on chunk {chunk_idx}: "
                        f"expected {len(expected_ids)} cases, got {len(seen_ids)}"
                    )
        return results


class TsRunner:
    """Executes cases through `bind-oss/runtime-ts` compiled CLI (`dist/cli.js`)."""

    name = "ts"

    def __init__(
        self,
        cli_path: str | Path,
        *,
        node_bin: str = "node",
        max_cases_per_batch: int = DEFAULT_TS_MAX_CASES_PER_BATCH,
        timeout_seconds: int = 120,
    ) -> None:
        self.cli_path = _assert_file(Path(cli_path), "TypeScript runner CLI")
        self.node_bin = node_bin
        self.max_cases_per_batch = max_cases_per_batch
        self.timeout_seconds = timeout_seconds

    def run_cases(self, cases: Sequence[dict[str, Any]]) -> dict[str, dict[str, Any]]:
        results: dict[str, dict[str, Any]] = {}
        chunks = _chunk_cases(
            cases,
            max_cases=self.max_cases_per_batch,
            max_input_bytes=4_000_000,
        )
        with tempfile.TemporaryDirectory(prefix="bind-diff-ts-") as tmp_dir:
            tmp = Path(tmp_dir)
            for chunk_idx, chunk in enumerate(chunks):
                in_path = tmp / f"in-{chunk_idx}.json"
                out_path = tmp / f"out-{chunk_idx}.json"
                in_path.write_bytes(_suite_payload(chunk_idx, chunk).encode("utf-8"))
                proc = subprocess.run(
                    [
                        self.node_bin,
                        str(self.cli_path),
                        "--input",
                        str(in_path),
                        "--output",
                        str(out_path),
                        "--format",
                        "vector",
                    ],
                    capture_output=True,
                    text=True,
                    timeout=self.timeout_seconds,
                    check=False,
                )
                if proc.returncode != 0:
                    raise RunnerExecutionError(
                        f"TS CLI failed (rc={proc.returncode}) on chunk {chunk_idx}: "
                        f"{(proc.stderr or proc.stdout).strip()[:800]}"
                    )
                raw = loads_lossless(out_path.read_text(encoding="utf-8"))
                if not isinstance(raw, list):
                    raise ValidationError("TS CLI '--format vector' output must be a JSON array")
                expected_ids = [c["id"] for c in chunk]
                seen_ids: list[str] = []
                for item in raw:
                    if not isinstance(item, dict) or "id" not in item:
                        raise ValidationError("TS CLI entry missing 'id'")
                    cid = item["id"]
                    if not isinstance(cid, str):
                        raise ValidationError("TS CLI entry 'id' must be str")
                    if cid in results:
                        raise ValidationError(f"TS CLI emitted duplicate id {cid!r}")
                    seen_ids.append(cid)
                    match_obj = {k: v for k, v in item.items() if k != "id"}
                    try:
                        validated = validate_match_result(match_obj, case_id=f"ts:{cid}")
                        results[cid] = {"outcome": "evaluated", "result": validated}
                    except ValidationError as err:
                        results[cid] = {
                            "outcome": "invalid_output",
                            "error": str(err),
                            "raw_result": match_obj,
                        }
                if seen_ids != expected_ids:
                    raise ValidationError(
                        f"TS CLI result IDs mismatch on chunk {chunk_idx}: "
                        f"expected {len(expected_ids)} cases, got {len(seen_ids)}"
                    )
        return results


def _sql_string(value: str) -> str:
    return "unhex('" + value.encode("utf-8").hex() + "')"


def _utc_year_from_ms(epoch_ms: int) -> int:
    dt = datetime(1970, 1, 1, tzinfo=timezone.utc) + timedelta(milliseconds=epoch_ms)
    return dt.year


class SqlRunner:
    """Compiles specs via `lib/parser_sql` fixture and runs batched SELECTs on ClickHouse."""

    name = "sql"

    def __init__(
        self,
        compiler_binary: str | Path,
        clickhouse_url: str,
        *,
        max_rows_per_query: int = DEFAULT_SQL_MAX_ROWS_PER_QUERY,
        max_bytes_per_query: int = DEFAULT_SQL_MAX_BYTES_PER_QUERY,
        max_workers: int = 4,
        timeout_seconds: int = 30,
    ) -> None:
        self.compiler_binary = _assert_executable(Path(compiler_binary), "SQL compiler CLI")
        self.clickhouse_url = validate_loopback_clickhouse_url(clickhouse_url)
        self.max_rows_per_query = max_rows_per_query
        self.max_bytes_per_query = max_bytes_per_query
        self.max_workers = max_workers
        self.timeout_seconds = timeout_seconds
        self._plan_cache: dict[str, dict[str, Any]] = {}

    def _query(self, sql: str, params: dict[str, Any] | None = None) -> str:
        options: dict[str, Any] = {
            "readonly": 1,
            "max_execution_time": self.timeout_seconds,
            "max_threads": 2,
            "output_format_json_quote_64bit_integers": 1,
        }
        if params:
            options.update(params)
        url = self.clickhouse_url + "/?" + urlencode(options)
        req = Request(url, data=sql.encode("utf-8"))
        try:
            response = build_opener(ProxyHandler({})).open(req, timeout=self.timeout_seconds + 15)
            with response:
                return response.read().decode("utf-8")
        except HTTPError as err:
            body = err.read().decode("utf-8", errors="replace")[:1200]
            raise RunnerExecutionError(f"ClickHouse HTTP {err.code}: {body}") from err
        except (OSError, URLError) as err:
            raise RunnerExecutionError(f"ClickHouse request failed: {err}") from err

    def ping(self) -> str:
        """Verify ClickHouse connectivity and return its server version string."""
        return self._query("SELECT version()").strip()

    def _compile_specs(self, spec_strings: Sequence[str]) -> None:
        missing = [s for s in spec_strings if s not in self._plan_cache]
        if not missing:
            return
        with tempfile.TemporaryDirectory(prefix="bind-diff-sql-") as tmp_dir:
            specs_path = Path(tmp_dir) / "specs.json"
            specs_path.write_text(dumps_lossless(missing), encoding="utf-8")
            proc = subprocess.run(
                [str(self.compiler_binary), str(specs_path)],
                capture_output=True,
                text=True,
                timeout=120,
                check=False,
            )
            if proc.returncode != 0:
                raise RunnerExecutionError(
                    f"SQL compiler CLI failed (rc={proc.returncode}): "
                    f"{(proc.stderr or proc.stdout).strip()[:800]}"
                )
        lines = proc.stdout.splitlines()
        if len(lines) != len(missing):
            raise RunnerExecutionError(
                f"SQL compiler emitted {len(lines)} plans for {len(missing)} specs"
            )
        for spec_str, line in zip(missing, lines):
            plan = loads_lossless(line)
            if "fields" in plan:
                plan["fields"] = [loads_lossless(f) for f in plan["fields"]]
            self._plan_cache[spec_str] = plan

    def _decode_sql_row(self, cid: str, row: dict[str, Any], plan: dict[str, Any]) -> dict[str, Any]:
        raw_matched = row.get("matched")
        if isinstance(raw_matched, bool):
            matched = raw_matched
        elif isinstance(raw_matched, int) and raw_matched in (0, 1):
            matched = bool(raw_matched)
        else:
            raise ValidationError(f"sql:{cid}: invalid 'matched' projection {raw_matched!r}")

        if not matched:
            return {"outcome": "evaluated", "result": {"matched": False}}

        fields_out: dict[str, dict[str, Any]] = {}
        for idx, field in enumerate(plan["fields"]):
            status = row.get(f"s{idx}")
            value = row.get(f"v{idx}")
            detail = row.get(f"d{idx}")
            fname = field["name"]
            fkind = field["kind"]

            if not isinstance(status, str) or status not in VALID_FIELD_STATUSES:
                raise ValidationError(
                    f"sql:{cid}.{fname}: invalid explicit status {status!r} "
                    "(refusing to guess parse status)"
                )

            if status == "ok":
                if value is None:
                    raise ValidationError(
                        f"sql:{cid}.{fname}: status='ok' produced SQL NULL value"
                    )
                if detail is not None:
                    raise ValidationError(
                        f"sql:{cid}.{fname}: status='ok' exposed unexpected detail {detail!r}"
                    )
                if fkind == "json":
                    if not isinstance(value, str):
                        raise ValidationError(
                            f"sql:{cid}.{fname}: json projection must be str, got {type(value).__name__}"
                        )
                    parsed_val: Any = loads_lossless(value)
                elif fkind == "timestamp":
                    parsed_val = validate_int64_str(str(value))
                elif fkind == "int":
                    sval = str(value)
                    validate_int64_str(sval)
                    parsed_val = sval
                elif fkind == "float":
                    parsed_val = validate_float64_hex(value)
                elif fkind == "bool":
                    if not isinstance(value, bool):
                        raise ValidationError(
                            f"sql:{cid}.{fname}: bool projection must be bool, got {value!r}"
                        )
                    parsed_val = value
                elif fkind in ("string", "enum"):
                    if not isinstance(value, str):
                        raise ValidationError(
                            f"sql:{cid}.{fname}: {fkind} projection must be str, got {type(value).__name__}"
                        )
                    parsed_val = value
                else:
                    raise ValidationError(f"sql:{cid}.{fname}: unknown field kind {fkind!r}")
                fields_out[fname] = {"status": "ok", "type": fkind, "value": parsed_val}
            elif status == "redacted":
                if value is not None:
                    raise ValidationError(
                        f"sql:{cid}.{fname}: status='redacted' exposed typed value {value!r}"
                    )
                if not isinstance(detail, str) or not detail:
                    raise ValidationError(
                        f"sql:{cid}.{fname}: status='redacted' missing token detail"
                    )
                fields_out[fname] = {"status": "redacted", "token": detail}
            elif status == "parse_error":
                if value is not None:
                    raise ValidationError(
                        f"sql:{cid}.{fname}: status='parse_error' exposed typed value {value!r}"
                    )
                if not isinstance(detail, str) or not detail:
                    raise ValidationError(
                        f"sql:{cid}.{fname}: status='parse_error' missing code detail"
                    )
                fields_out[fname] = {"status": "parse_error", "code": detail}
            elif status in ("dropped", "missing"):
                if value is not None:
                    raise ValidationError(
                        f"sql:{cid}.{fname}: status={status!r} exposed typed value {value!r}"
                    )
                if detail is not None:
                    raise ValidationError(
                        f"sql:{cid}.{fname}: status={status!r} exposed unexpected detail {detail!r}"
                    )
                fields_out[fname] = {"status": status}

        validated = validate_match_result(
            {"matched": True, "fields": fields_out},
            case_id=f"sql:{cid}",
        )
        return {"outcome": "evaluated", "result": validated}

    def _eval_batch(
        self,
        plan: dict[str, Any],
        batch_cases: Sequence[dict[str, Any]],
        edge_key: str,
        server_key: str,
    ) -> dict[str, dict[str, Any]]:
        params: dict[str, Any] = {"param_bind_parser_spec": plan["spec_hex"]}
        if plan["uses_hash"]:
            params["param_bind_parser_edge"] = edge_key.encode("utf-8").hex()
            params["param_bind_parser_server"] = server_key.encode("utf-8").hex()

        projections = ["parser_row_id", plan["matched_sql"] + " AS matched"]
        for idx, field in enumerate(plan["fields"]):
            expr = field["value_sql"]
            if field["kind"] == "float":
                expr = f"lower(leftPad(hex(reinterpretAsUInt64({expr})), 16, '0'))"
            projections.extend([
                f"{field['status_sql']} AS s{idx}",
                f"{expr} AS v{idx}",
                f"{field['detail_sql']} AS d{idx}",
            ])

        tuple_literals: list[str] = []
        for row_idx, case in enumerate(batch_cases):
            data = case["input"]
            kind = data["kind"]
            body, args = sql_input(case)
            strings = data.get("strings", [])
            template = "CAST([" + ",".join(_sql_string(s) for s in strings) + "] AS Array(String))"
            ctx = case.get("context") or {}
            epoch_ms = int(ctx.get("reference_ts_ms", 0))
            year = _utc_year_from_ms(epoch_ms)
            keys = ctx.get("hmac_keys") or {}
            has_keys = bool(keys.get("edge") and keys.get("server"))
            tuple_literals.append(
                f"({row_idx}::Int64, {_sql_string(kind)}, {_sql_string(body)}, "
                f"{_sql_string(args)}, {template}, {year}::Int64, {str(has_keys).lower()})"
            )

        sql = (
            plan["with_sql"]
            + ",\nparser_input AS (SELECT arrayJoin(["
            + ",".join(tuple_literals)
            + "]) AS row_,"
            + " row_.1 AS parser_row_id, row_.2 AS parser_kind, row_.3 AS parser_body,"
            + " row_.4 AS parser_args, row_.5 AS parser_strings, row_.6 AS parser_year,"
            + " row_.7 AS parser_has_hash_keys)"
            + "\nSELECT "
            + ", ".join(projections)
            + "\nFROM "
            + plan["from_sql"]
            + "\nFORMAT JSONEachRow"
        )
        raw_out = self._query(sql, params)
        rows = [loads_lossless(line) for line in raw_out.splitlines() if line.strip()]
        if len(rows) != len(batch_cases):
            raise ValidationError(
                f"ClickHouse returned {len(rows)} rows for {len(batch_cases)} input cases"
            )

        out: dict[str, dict[str, Any]] = {}
        for row in rows:
            raw_row_id = row.get("parser_row_id")
            try:
                row_idx = int(raw_row_id)
            except (TypeError, ValueError) as err:
                raise ValidationError(f"invalid parser_row_id from ClickHouse: {raw_row_id!r}") from err
            if row_idx < 0 or row_idx >= len(batch_cases):
                raise ValidationError(f"out-of-range parser_row_id: {row_idx}")
            cid = batch_cases[row_idx]["id"]
            if cid in out:
                raise ValidationError(f"duplicate ClickHouse row for case {cid!r}")
            try:
                out[cid] = self._decode_sql_row(cid, row, plan)
            except ValidationError as err:
                out[cid] = {
                    "outcome": "invalid_output",
                    "error": str(err),
                    "raw_result": row,
                }
        return out

    def run_cases(self, cases: Sequence[dict[str, Any]]) -> dict[str, dict[str, Any]]:
        if not cases:
            return {}
        spec_for_case: dict[str, str] = {}
        unique_specs: list[str] = []
        seen_specs: set[str] = set()
        for case in cases:
            validated_input(case)
            spec_str = case.get("spec_json") or dumps_lossless(case["spec"])
            spec_for_case[case["id"]] = spec_str
            if spec_str not in seen_specs:
                seen_specs.add(spec_str)
                unique_specs.append(spec_str)

        self._compile_specs(unique_specs)

        results: dict[str, dict[str, Any]] = {}
        # Group compiled cases by (spec_str, edge_key, server_key) for batched SELECTs.
        grouped: dict[tuple[str, str, str], list[dict[str, Any]]] = {}
        for case in cases:
            spec_str = spec_for_case[case["id"]]
            plan = self._plan_cache[spec_str]
            if "error" in plan:
                results[case["id"]] = normalize_sql_compile_error(plan["error"])
                continue
            keys = (case.get("context") or {}).get("hmac_keys") or {}
            edge = keys.get("edge", "") if plan["uses_hash"] else ""
            server = keys.get("server", "") if plan["uses_hash"] else ""
            grouped.setdefault((spec_str, edge, server), []).append(case)

        tasks: list[tuple[dict[str, Any], list[dict[str, Any]], str, str]] = []
        for (spec_str, edge, server), group_cases in grouped.items():
            plan = self._plan_cache[spec_str]
            batch: list[dict[str, Any]] = []
            batch_bytes = 0
            for case in group_cases:
                est_bytes = len(input_json(case).encode("utf-8")) * 2 + 256
                if batch and (
                    len(batch) >= self.max_rows_per_query
                    or batch_bytes + est_bytes > self.max_bytes_per_query
                ):
                    tasks.append((plan, batch, edge, server))
                    batch = []
                    batch_bytes = 0
                batch.append(case)
                batch_bytes += est_bytes
            if batch:
                tasks.append((plan, batch, edge, server))

        if len(tasks) <= 1 or self.max_workers <= 1:
            for plan, batch, edge, server in tasks:
                results.update(self._eval_batch(plan, batch, edge, server))
        else:
            with ThreadPoolExecutor(max_workers=self.max_workers) as pool:
                futures = [
                    pool.submit(self._eval_batch, plan, batch, edge, server)
                    for plan, batch, edge, server in tasks
                ]
                for fut in futures:
                    results.update(fut.result())

        return results


class SeededMismatchRunner:
    """Opt-in wrapper that injects one deterministic benign mismatch into a runner.

    Used strictly for harness verification (``--seed-mismatch`` / ``self-check``)
    to prove that the comparer catches runtime disagreements without modifying
    production parser code.
    """

    def __init__(self, inner: Any, mode: str) -> None:
        if mode not in SEEDED_MISMATCH_MODES:
            raise RunnerConfigError(
                f"unknown seeded mismatch mode {mode!r}; expected one of {sorted(SEEDED_MISMATCH_MODES)}"
            )
        if mode == "sql_unexpected_refusal" and inner.name != "sql":
            raise RunnerConfigError("sql_unexpected_refusal can only target the 'sql' runner")
        self.inner = inner
        self.name = inner.name
        self.mode = mode
        self.injected_case_ids: list[str] = []

    def run_cases(self, cases: Sequence[dict[str, Any]]) -> dict[str, dict[str, Any]]:
        raw = self.inner.run_cases(cases)
        mutated = deepcopy(raw)
        if self.injected_case_ids:
            # Already injected on an earlier batch; keep mutation bounded and deterministic.
            return mutated

        for case in cases:
            cid = case["id"]
            entry = mutated.get(cid)
            if not entry:
                continue

            if self.mode == "sql_unexpected_refusal":
                if entry.get("outcome") == "evaluated":
                    mutated[cid] = normalize_sql_compile_error(
                        "seeded_unexpected_refusal: deliberately injected SQL refusal"
                    )
                    self.injected_case_ids.append(cid)
                    break
                continue

            if entry.get("outcome") != "evaluated":
                continue
            res = entry["result"]
            if not res.get("matched"):
                continue

            if self.mode == "flip_match":
                entry["result"] = {"matched": False}
                self.injected_case_ids.append(cid)
                break

            fields = res.get("fields", {})
            if self.mode == "float_scale_ulp":
                for fname in sorted(fields.keys()):
                    fval = fields[fname]
                    if fval.get("status") == "ok" and fval.get("type") == "float":
                        bits = int(fval["value"], 16) ^ 1
                        fval["value"] = f"{bits:016x}"
                        self.injected_case_ids.append(cid)
                        return mutated

            elif self.mode == "int64_precision_loss":
                for fname in sorted(fields.keys()):
                    fval = fields[fname]
                    if fval.get("status") == "ok" and fval.get("type") == "int":
                        orig = int(fval["value"])
                        if abs(orig) > (1 << 53):
                            rounded = int(float(orig))
                            if INT64_MIN <= rounded <= INT64_MAX and rounded != orig:
                                corrupted = rounded
                            else:
                                corrupted = orig - 1023 if orig > 0 else orig + 1024
                        else:
                            corrupted = orig + 1 if orig < INT64_MAX else orig - 1
                        fval["value"] = str(corrupted)
                        self.injected_case_ids.append(cid)
                        return mutated

            elif self.mode == "status_drop_to_missing":
                for fname in sorted(fields.keys()):
                    fval = fields[fname]
                    if fval.get("status") == "dropped":
                        fields[fname] = {"status": "missing"}
                        self.injected_case_ids.append(cid)
                        return mutated

        return mutated
