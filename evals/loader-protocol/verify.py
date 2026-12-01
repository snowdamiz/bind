#!/usr/bin/env python3
"""Run named controls, replay one seed, or check a consecutive seed interval."""
import argparse
from collections import Counter
from concurrent.futures import ProcessPoolExecutor
import sys

from oracle import Violation
from scenarios import CASES, CONTROLS, Run, random_schedule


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
    if profiles.total() != count:
        raise AssertionError("seed campaign did not cover the requested interval")
    print(f"PASS {count:,} schedules, seeds [{start}, {start + count}), {checks:,} invariant checkpoints")
    print(f"Profiles: {dict(sorted(profiles.items()))}")
    print(f"Coverage (schedule count by observed condition): {dict(sorted(coverage.items()))}")
    print(f"Actions: {', '.join(sorted(actions))}")
    print(f"Interruptions (run count by boundary and fault): {dict(sorted(interruptions.items()))}")


def named(name=None, trace=False):
    cases = [name] if name else CASES
    for case in cases:
        scenario, size = CASES[case]
        run = Run(chunk_size=size, trace=trace)
        try:
            scenario(run)
            run.done()
        finally:
            if trace:
                show_trace(run)
        print(f"PASS {case} ({run.oracle.observed} invariant checkpoints)")
    print(f"PASS {len(cases)} named schedules")


def controls():
    baselines = set()
    for defect, (case, expected, detail) in CONTROLS.items():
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
            print(f"DETECTED {defect} at checkpoint {run.checkpoint}: {violation}")
        else:
            raise AssertionError(f"{case} did not detect {defect}")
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
        print(f"PASS seed={args.seed} profile={profile} ({run.oracle.observed} invariant checkpoints)")
    elif args.named:
        named(None if args.named is True else args.named, args.trace)
    elif args.controls:
        controls()
    else:
        campaign(args.start, args.schedules, args.jobs)


if __name__ == "__main__":
    main()
