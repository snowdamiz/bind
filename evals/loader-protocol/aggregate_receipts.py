#!/usr/bin/env python3
"""Require one exact million-schedule qualification made from four real receipts."""
from collections import Counter
import hashlib
import json
from pathlib import Path
import subprocess
import sys

from verify import CRITICAL_COVERAGE, REQUIRED_PROFILES, SOURCE_FILES, campaign_outcomes
from scenarios import BLOCKED_CASES, CASES, CONTROLS

STARTS = (0, 250_000, 500_000, 750_000)
SHARD_SIZE = 250_000


def records(path):
    lines = path.read_text(encoding="utf-8").splitlines()
    if len(lines) < 3:
        raise ValueError(f"missing provenance: {path.name}")
    return lines[:3], [json.loads(line[8:]) for line in lines[3:] if line.startswith("RECEIPT ")]


def count(value, minimum=0, maximum=None):
    # bool is a subclass of int, and integral floats compare equal to ints.
    # Neither is an execution count in a JSON receipt.
    return (type(value) is int and value >= minimum
            and (maximum is None or value <= maximum))


def require_receipt(record, kind, source, python_version):
    if (not isinstance(record, dict) or not count(record.get("schema_version"), 1, 1)
            or record.get("kind") != kind
            or record.get("status") != "pass" or record.get("source_sha256") != source
            or not isinstance(python_version, str) or not python_version
            or record.get("python") != python_version):
        raise ValueError(f"invalid {kind} receipt or source provenance")


def aggregate(directory, commit, mesh, source):
    coverage = Counter()
    profiles = Counter()
    outcomes = Counter()
    total = checkpoints = 0
    python = None
    shards = []
    for start in STARTS:
        provenance, values = records(directory / f"seed-{start}.txt")
        if provenance[:2] != [commit, mesh] or len(values) != 1:
            raise ValueError(f"unexpected shard provenance or receipt count: {start}")
        record = values[0]
        python = python or (record.get("python") if isinstance(record, dict) else None)
        if provenance[2] != f"Python {python}":
            raise ValueError(f"Python version mismatch: {start}")
        require_receipt(record, "campaign", source, python)
        if (not count(record.get("start"), start, start)
                or not count(record.get("stop"), start + SHARD_SIZE, start + SHARD_SIZE)
                or not count(record.get("schedules"), SHARD_SIZE, SHARD_SIZE)):
            raise ValueError(f"wrong shard interval: {start}")
        shard_profiles = record.get("profiles")
        shard_coverage = record.get("coverage")
        required_profiles = record.get("required_profiles")
        if (record.get("missing_coverage") != [] or record.get("missing_profiles") != []
                or record.get("critical_coverage") != sorted(CRITICAL_COVERAGE)
                or required_profiles != sorted(REQUIRED_PROFILES)
                or any(type(i) is not int for i in required_profiles)
                or not isinstance(shard_profiles, dict)
                or set(shard_profiles) != {str(i) for i in REQUIRED_PROFILES}
                or not all(count(n, 1, SHARD_SIZE) for n in shard_profiles.values())
                or sum(shard_profiles.values()) != SHARD_SIZE
                or not isinstance(shard_coverage, dict)
                or not all(count(n, 0, SHARD_SIZE) for n in shard_coverage.values())
                or not all(shard_coverage.get(k, 0) > 0 for k in CRITICAL_COVERAGE)
                or not count(record.get("checkpoints"), SHARD_SIZE)):
            raise ValueError(f"critical coverage or accounting failed: {start}")
        shard_outcomes = record.get("outcomes")
        if (not isinstance(shard_outcomes, dict)
                or shard_outcomes != campaign_outcomes(shard_coverage, SHARD_SIZE)
                or not all(count(n, 1, SHARD_SIZE) for n in shard_outcomes.values())):
            raise ValueError(f"blocked/drained outcome accounting failed: {start}")
        outcomes.update(shard_outcomes)
        # Boundary/fault counts are also per-schedule, not per-action.
        interruptions = record.get("interruptions", [])
        if (not isinstance(interruptions, list)
                or not all(isinstance(item, dict) and count(item.get("schedules"), 0, SHARD_SIZE)
                           for item in interruptions)):
            raise ValueError(f"invalid interruption counts: {start}")
        coverage.update(shard_coverage)
        profiles.update(shard_profiles)
        total += record["schedules"]
        checkpoints += record["checkpoints"]
        shards.append({"start": start, "stop": record["stop"], "checkpoints": record["checkpoints"]})
    if total != 1_000_000:
        raise ValueError("campaign did not contain one million distinct seeds")
    provenance, values = records(directory / "named-controls.txt")
    if provenance != [commit, mesh, f"Python {python}"] or len(values) != 2:
        raise ValueError("named/control provenance mismatch")
    named, controls = values
    require_receipt(named, "named", source, python)
    require_receipt(controls, "controls", source, python)
    cases = named.get("cases")
    detections = controls.get("detections")
    if (not count(named.get("schedules"), len(CASES), len(CASES))
            or not isinstance(cases, list) or len(cases) != len(CASES)
            or not all(isinstance(x, dict) and isinstance(x.get("case"), str)
                       and count(x.get("checkpoints"), 1) for x in cases)
            or {x["case"] for x in cases} != set(CASES)
            or not count(named.get("checkpoints"), len(CASES))
            or sum(x["checkpoints"] for x in cases) != named["checkpoints"]
            or not count(controls.get("controls"), len(CONTROLS), len(CONTROLS))
            or not isinstance(detections, list) or len(detections) != len(CONTROLS)
            or not all(isinstance(x, dict) and isinstance(x.get("defect"), str) for x in detections)
            or {x["defect"] for x in detections} != set(CONTROLS)
            or controls.get("baseline_schedules") != sorted({c[0] for c in CONTROLS.values()})
            or "PASS " not in (directory / "named-controls.txt").read_text()):
        raise ValueError("named or mutant coverage incomplete")
    for case in cases:
        blocked = BLOCKED_CASES.get(case["case"])
        expected = f"{blocked}-blocked" if blocked else "drained"
        if case.get("outcome") != expected:
            raise ValueError(f"wrong named outcome: {case['case']}")
    for detection in detections:
        case, invariant, detail, checkpoint = CONTROLS[detection["defect"]]
        if (detection.get("case") != case
                or not count(detection.get("invariant"), invariant, invariant)
                or not count(detection.get("expected_invariant"), invariant, invariant)
                or detection.get("expected_detail_prefix") != detail
                or not isinstance(detection.get("detail"), str)
                or not detection["detail"].startswith(detail)
                or not count(detection.get("checkpoint"), checkpoint, checkpoint)):
            raise ValueError(f"unexpected control detection: {detection['defect']}")
    return {"schema_version": 1, "status": "pass", "bind_commit": commit, "mesh_commit": mesh,
            "python": python, "source_sha256": source, "schedules": total,
            "checkpoints": checkpoints, "shards": shards, "coverage": dict(coverage),
            "profiles": dict(profiles), "outcomes": dict(outcomes), "named_schedules": named["schedules"],
            "controls": controls["controls"]}


def main():
    if len(sys.argv) != 3:
        raise SystemExit("usage: aggregate_receipts.py RECEIPT_DIR SUMMARY_JSON")
    root = Path(__file__).resolve().parent
    source = {name: hashlib.sha256((root / name).read_bytes()).hexdigest() for name in SOURCE_FILES}
    revision = lambda ref: subprocess.check_output(["git", "rev-parse", ref], text=True).strip()
    report = aggregate(Path(sys.argv[1]), revision("HEAD"), revision("HEAD:vendor/mesh"), source)
    output = json.dumps(report, indent=2, sort_keys=True) + "\n"
    Path(sys.argv[2]).write_text(output, encoding="utf-8")
    print(output, end="")


if __name__ == "__main__":
    main()
