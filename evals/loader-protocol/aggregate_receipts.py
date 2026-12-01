#!/usr/bin/env python3
"""Require one exact million-schedule qualification made from four real receipts."""
from collections import Counter
import hashlib
import json
from pathlib import Path
import subprocess
import sys

from verify import CRITICAL_COVERAGE, REQUIRED_PROFILES, SOURCE_FILES
from scenarios import CASES, CONTROLS

STARTS = (0, 250_000, 500_000, 750_000)
SHARD_SIZE = 250_000


def records(path):
    lines = path.read_text(encoding="utf-8").splitlines()
    if len(lines) < 3:
        raise ValueError(f"missing provenance: {path.name}")
    return lines[:3], [json.loads(line[8:]) for line in lines[3:] if line.startswith("RECEIPT ")]


def require_receipt(record, kind, source, python_version):
    if (record.get("schema_version") != 1 or record.get("kind") != kind
            or record.get("status") != "pass" or record.get("source_sha256") != source
            or record.get("python") != python_version):
        raise ValueError(f"invalid {kind} receipt or source provenance")


def aggregate(directory, commit, mesh, source):
    coverage = Counter()
    profiles = Counter()
    total = checkpoints = 0
    python = None
    shards = []
    for start in STARTS:
        provenance, values = records(directory / f"seed-{start}.txt")
        if provenance[:2] != [commit, mesh] or len(values) != 1:
            raise ValueError(f"unexpected shard provenance or receipt count: {start}")
        record = values[0]
        python = python or record["python"]
        if provenance[2] != f"Python {python}":
            raise ValueError(f"Python version mismatch: {start}")
        require_receipt(record, "campaign", source, python)
        if (record["start"], record["stop"], record["schedules"]) != (
                start, start + SHARD_SIZE, SHARD_SIZE):
            raise ValueError(f"wrong shard interval: {start}")
        if (record["missing_coverage"] or record["missing_profiles"]
                or set(record["critical_coverage"]) != CRITICAL_COVERAGE
                or set(record["required_profiles"]) != REQUIRED_PROFILES
                or set(map(int, record["profiles"])) != REQUIRED_PROFILES
                or sum(record["profiles"].values()) != SHARD_SIZE
                or any(record["profiles"][str(i)] <= 0 for i in REQUIRED_PROFILES)
                or any(record["coverage"].get(k, 0) <= 0 for k in CRITICAL_COVERAGE)
                or not isinstance(record["checkpoints"], int) or record["checkpoints"] <= 0):
            raise ValueError(f"critical coverage or accounting failed: {start}")
        coverage.update(record["coverage"])
        profiles.update(record["profiles"])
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
    if (named["schedules"] != len(CASES)
            or len(named["cases"]) != len(CASES)
            or {x["case"] for x in named["cases"]} != set(CASES)
            or sum(x["checkpoints"] for x in named["cases"]) != named["checkpoints"]
            or controls["controls"] != len(CONTROLS)
            or len(controls["detections"]) != len(CONTROLS)
            or {x["defect"] for x in controls["detections"]} != set(CONTROLS)
            or "PASS " not in (directory / "named-controls.txt").read_text()):
        raise ValueError("named or mutant coverage incomplete")
    return {"schema_version": 1, "status": "pass", "bind_commit": commit, "mesh_commit": mesh,
            "python": python, "source_sha256": source, "schedules": total,
            "checkpoints": checkpoints, "shards": shards, "coverage": dict(coverage),
            "profiles": dict(profiles), "named_schedules": named["schedules"],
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
