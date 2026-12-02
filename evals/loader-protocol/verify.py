#!/usr/bin/env python3
"""Run named controls, replay one seed, or check a consecutive seed interval."""
import argparse
from collections import Counter
from concurrent.futures import ProcessPoolExecutor
import hashlib
import json
from pathlib import Path
import sys

from oracle import Violation
from scenarios import BLOCKED_CASES, CASES, CONTROLS, Run, random_schedule


CRITICAL_COVERAGE = frozenset({
    "distinct-attempt-same-token",
    "dedup-suppressed-terminal-effect",
    "same-epoch-distinct-part-admitted",
    "duplicate-terminal-receipt-rejected",
    "stale-terminal-rejected-during-identical-retry",
    "mismatched-terminal-receipt-rejected",
    "stale-epoch-admission-rejected-without-predecessor",
    "stale-epoch-probe-rejected",
    "predecessor-terminal-receipt-accepted",
    "frozen-stale-terminal-receipt-rejected",
    "stale-incarnation-admission-rejected",
    "old-incarnation-terminal-receipt-rejected",
    "cache-rejected-after-late-admission",
    "cache-rejected-after-write-settlement",
    "cache-rejected-after-rollup-install",
    "cache-rejected-after-log-expiry",
    "cache-rejected-after-event-expiry",
    "cache-capture-fenced-unresolved-write",
    "same-epoch-part-probe-rejected",
    "changed-subset-admission-rejected",
    "metadata-first-mismatch-during-freeze",
    "metadata-recovery-repaired-observation-still-fenced",
    "metadata-exact-observation-during-freeze",
    "metadata-preexisting-slot-mismatch",
    "cache-current-authority-readable",
    "cache-publication-replaced-captured-identity",
    "cache-rejected-after-publication",
    "cache-rejected-after-restore",
    "cache-rejected-after-metadata-recovery",
    "cache-rejected-after-deletion",
    "base-mark-physical-mismatch-rejected",
    "base-finish-physical-mismatch-rejected",
    "metadata-preexisting-physical-mismatch",
    "restore-corrupt-retained-prefix-rejected",
    "restore-physical-mismatch-rejected",
    "ordinary-event-expiry",
    "unfinished-event-expiry",
    "unfinished-event-expiry-after-clean-rollup",
    "hard-cap-clamped-eligible-finish",
    "committed-log-expiry",
    "delete-pinned-generation-input",
    "expired-before-generation-open",
    "expired-pinned-input-published",
    "generation-chunk-refilled",
    "invalid-generation-membership-rejected",
    "live-finish-while-generation-pending",
    "mature-write-admitted",
    "nonempty-generation",
    "pinned-expiry-after-fill",
    "pinned-expiry-after-mark",
    "pinned-expiry-before-first-fill",
    "pinned-input-expires-while-pending",
    "restore-with-pending-generation",
    "rollup-install-fenced-unsettled-write",
    "snapshot-downgrade-after-implicit-pin-rejected",
    "snapshot-downgrade-rejected",
    "successive-correction-of-same-record",
    "unfinished-log-expiry",
    "unfinished-log-expiry-after-clean-rollup",
    "unpublished-snapshot-rejected",
    "metadata-atomic-finish-abort",
    "metadata-exact-recovery",
    "metadata-fail-closed",
    "metadata-fenced-ack",
    "metadata-fenced-claim",
    "metadata-fenced-finish",
    "metadata-fenced-install_restore",
    "metadata-fenced-janitor",
    "metadata-fenced-mark",
    "metadata-fenced-read_cached_result",
    "metadata-fenced-read_ledger",
    "metadata-fenced-read_watermark",
    "metadata-fenced-register",
    "metadata-fenced-reopen",
    "metadata-fenced-submit",
    "metadata-fenced-stale-rollup-packet",
    "metadata-late-settle_put",
    "metadata-late-settle_write",
    "metadata-lost-admission",
    "metadata-lost-deletion",
    "metadata-lost-deletion-no-row-reference",
    "metadata-lost-finish",
    "metadata-lost-owner-after-retirement",
    "metadata-lost-privacy-restriction",
    "metadata-lost-publication",
    "metadata-lost-registration-without-slot",
    "metadata-recovery-external-mismatch",
    "metadata-recovery-external-unverified",
    "metadata-recovery-fenced-inflight",
    "metadata-recovery-missing-evidence",
    "metadata-rollback-after-begin_generation",
    "metadata-rollback-after-begin_put",
    "metadata-rollback-after-begin_restore",
    "metadata-rollback-after-claim",
    "metadata-rollback-after-cutover",
    "metadata-rollback-after-delete",
    "metadata-rollback-after-expire_logs",
    "metadata-rollback-after-fill_generation",
    "metadata-rollback-after-finish",
    "metadata-rollback-after-install_restore",
    "metadata-rollback-after-install_rollups",
    "metadata-rollback-after-lose_lease",
    "metadata-rollback-after-mark",
    "metadata-rollback-after-mark_generation",
    "metadata-rollback-after-prepare",
    "metadata-rollback-after-read",
    "metadata-rollback-after-register",
    "metadata-rollback-after-restrict_privacy",
    "metadata-rollback-after-select",
    "metadata-rollback-after-settle_put",
    "metadata-rollback-after-settle_write",
    "metadata-rollback-after-submit",
    "metadata-unknown-boundary-consistent-image",
    "privacy-clean-rollup-invalidated",
    "privacy-current-pin-unverified",
    "privacy-expired-source",
    "privacy-fail-closed",
    "privacy-fenced-begin_generation",
    "privacy-fenced-begin_put",
    "privacy-fenced-cutover",
    "privacy-fenced-fill_generation",
    "privacy-fenced-finish",
    "privacy-fenced-inspect",
    "privacy-fenced-mark",
    "privacy-fenced-mark_generation",
    "privacy-fenced-prepare",
    "privacy-fenced-read_cached_result",
    "privacy-fenced-read_cached_rollup",
    "privacy-fenced-restore_generations",
    "privacy-fenced-submit",
    "privacy-late-write-hidden",
    "privacy-missing-provenance",
    "privacy-missing-required-source",
    "privacy-restricted-edge",
    "privacy-restricted-pending-generation",
    "privacy-restricted-unfinished-unit",
    "privacy-stale-rollup-packet-rejected",
    "privacy-superseded-restore-replay",
    "privacy-unknown-origin-excluded-at-open",
})
REQUIRED_PROFILES = frozenset(range(16))
SOURCE_FILES = ("decisions.py", "model.py", "oracle.py", "scenarios.py", "verify.py")


def campaign_outcomes(coverage, schedules):
    metadata = coverage.get("metadata-fail-closed", 0)
    privacy = coverage.get("privacy-fail-closed", 0)
    return {"drained": schedules - metadata - privacy,
            "metadata-blocked": metadata, "privacy-blocked": privacy}


def receipt(kind, **fields):
    # One deterministic, parseable line in the human-readable output. Hash
    # actual executed source bytes (also valid for an uncommitted checkout).
    # Neither git HEAD nor a Mesh pin implies these Python bytes were tested.
    root = Path(__file__).resolve().parent
    source = {name: hashlib.sha256((root / name).read_bytes()).hexdigest()
              for name in SOURCE_FILES}
    print("RECEIPT " + json.dumps({
        "schema_version": 1, "kind": kind, "python": sys.version.split()[0],
        "source_sha256": source, **fields,
    }, sort_keys=True, separators=(",", ":")))


def show_trace(run):
    for step, (action, args, kwargs) in enumerate(run.trace, 1):
        positional = ", ".join(map(repr, args))
        keywords = ", ".join(f"{key}={value!r}" for key, value in kwargs.items())
        print(f"{step:03d} {action}({', '.join(filter(None, (positional, keywords)))})", file=sys.stderr)


def replay(seed, trace=False):
    run = Run(seed=seed, trace=trace)
    try:
        profile = random_schedule(run)
    except Exception:
        print(f"failed seed={seed}; replay with --seed {seed} --trace", file=sys.stderr)
        if trace:
            show_trace(run)
        raise
    if trace:
        show_trace(run)
    return profile, run


def seed_range(bounds):
    start, stop = bounds
    profiles = Counter()
    interruptions = Counter()
    actions = set()
    coverage = Counter()
    checks = 0
    for seed in range(start, stop):
        profile, run = replay(seed)
        profiles[profile] += 1
        actions.update(run.boundaries)
        interruptions.update(run.interruptions)
        checks += run.oracle.observed
        coverage.update(run.oracle.coverage)
    return profiles, interruptions, actions, coverage, checks


def campaign(start, count, jobs):
    # Keep batches bounded so a long run reports progress as workers finish.
    step = max(1, min(10_000, (count + jobs - 1) // jobs))
    ranges = [(offset, min(offset + step, start + count))
              for offset in range(start, start + count, step)]
    profiles = Counter()
    interruptions = Counter()
    actions = set()
    coverage = Counter()
    checks = 0
    with ProcessPoolExecutor(max_workers=jobs) as pool:
        results = pool.map(seed_range, ranges) if jobs > 1 else map(seed_range, ranges)
        for distribution, faults, boundaries, exercised, observed in results:
            profiles.update(distribution)
            interruptions.update(faults)
            actions.update(boundaries)
            checks += observed
            coverage.update(exercised)
            if profiles.total() % 100_000 == 0:
                print(f"{profiles.total():,} schedules checked", flush=True)
    missing_coverage = sorted(CRITICAL_COVERAGE - coverage.keys())
    missing_profiles = sorted(REQUIRED_PROFILES - profiles.keys())
    outcomes = campaign_outcomes(coverage, profiles.total())
    passed = (profiles.total() == count and not missing_coverage and not missing_profiles
              and all(value > 0 for value in outcomes.values()))
    receipt("campaign", status="pass" if passed else "fail",
            start=start, stop=start + count, schedules=profiles.total(),
            checkpoints=checks, profiles=dict(profiles), coverage=dict(coverage), outcomes=outcomes,
            critical_coverage=sorted(CRITICAL_COVERAGE), missing_coverage=missing_coverage,
            required_profiles=sorted(REQUIRED_PROFILES), missing_profiles=missing_profiles,
            actions=sorted(actions),
            interruptions=[{"boundary": boundary, "fault": fault, "schedules": total}
                           for (boundary, fault), total in sorted(interruptions.items())])
    if not passed:
        raise AssertionError(
            f"campaign did not meet interval/coverage gate: checked={profiles.total()}/{count}, "
            f"missing profiles={missing_profiles}, missing critical coverage={missing_coverage}"
        )
    print(f"PASS {count:,} schedules, seeds [{start}, {start + count}), {checks:,} invariant checkpoints")
    print(f"Outcomes: {outcomes}")
    print(f"Profiles: {dict(sorted(profiles.items()))}")
    print(f"Coverage (schedule count by observed condition): {dict(sorted(coverage.items()))}")
    print(f"Actions: {', '.join(sorted(actions))}")
    print(f"Interruptions (run count by boundary and fault): {dict(sorted(interruptions.items()))}")


def named(name=None, trace=False):
    cases = [name] if name else CASES
    results = []
    for case in cases:
        scenario, size = CASES[case]
        run = Run(chunk_size=size, trace=trace)
        try:
            scenario(run)
            run.done()
            if run.blocked != BLOCKED_CASES.get(case):
                raise AssertionError(f"{case} did not reach its required outcome")
        finally:
            if trace:
                show_trace(run)
        print(f"PASS {case} ({run.oracle.observed} invariant checkpoints)")
        results.append({"case": case, "checkpoints": run.oracle.observed,
                        "outcome": f"{run.blocked}-blocked" if run.blocked else "drained",
                        "coverage": sorted(run.oracle.coverage)})
    receipt("named", status="pass", schedules=len(cases), cases=results,
            checkpoints=sum(result["checkpoints"] for result in results))
    print(f"PASS {len(cases)} named schedules")


def controls():
    baselines = set()
    results = []
    for defect, (case, expected, detail, checkpoint) in CONTROLS.items():
        scenario, size = CASES[case]
        if case not in baselines:
            baseline = Run(chunk_size=size)
            scenario(baseline)
            baseline.done()
            baselines.add(case)
        run = Run(chunk_size=size, defect=defect)
        try:
            scenario(run)
            run.done()
        except Violation as violation:
            if violation.invariant != expected or not violation.detail.startswith(detail):
                raise
            if run.checkpoint != checkpoint:
                raise AssertionError(
                    f"{defect} detected at checkpoint {run.checkpoint}, expected {checkpoint}"
                ) from violation
            print(f"DETECTED {defect} at checkpoint {run.checkpoint}: {violation}")
            results.append({"defect": defect, "case": case, "invariant": violation.invariant,
                            "detail": violation.detail, "checkpoint": run.checkpoint,
                            "expected_invariant": expected, "expected_detail_prefix": detail})
        else:
            raise AssertionError(f"{case} did not detect {defect}")
    receipt("controls", status="pass", controls=len(results), detections=results,
            baseline_schedules=sorted(baselines))
    print(f"PASS {len(CONTROLS)} negative controls ({len(baselines)} passing baseline schedules)")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument("--named", nargs="?", const=True, choices=CASES)
    mode.add_argument("--controls", action="store_true")
    mode.add_argument("--seed", type=int)
    mode.add_argument("--schedules", type=int)
    parser.add_argument("--start", type=int, default=0)
    parser.add_argument("--jobs", type=int, default=1)
    parser.add_argument("--trace", action="store_true")
    args = parser.parse_args()
    if args.jobs < 1 or args.start < 0 or (args.schedules is not None and args.schedules < 1):
        parser.error("expected a nonnegative start seed and positive job and schedule counts")
    if args.seed is not None:
        profile, run = replay(args.seed, args.trace)
        receipt("seed", status="pass", seed=args.seed, profile=profile,
                checkpoints=run.oracle.observed, coverage=sorted(run.oracle.coverage),
                outcome=f"{run.blocked}-blocked" if run.blocked else "drained")
        print(f"PASS seed={args.seed} profile={profile} ({run.oracle.observed} invariant checkpoints)")
    elif args.named:
        named(None if args.named is True else args.named, args.trace)
    elif args.controls:
        controls()
    else:
        campaign(args.start, args.schedules, args.jobs)


if __name__ == "__main__":
    main()
