"""Tune and compare actual native Mesh miners on the unchanged #40 corpus."""

import argparse
import hashlib
import json
import math
import os
import random
import re
import signal
import statistics
import subprocess
import sys
import time
from collections import defaultdict
from dataclasses import asdict
from pathlib import Path

from .corpus import DEFAULT_CALLSITES, DEFAULT_LINES, DEFAULT_SEED, generate, load_callsites
from .metrics import score
from .native_drain import finish
from .native_brain import (ARRIVAL_INTERVAL_NS, WINDOW_NS, BrainParameters, decode_assignments,
                           finish_brain, native_env, ndjson, prepare_arrivals, window_layout)

PROFILES = ("bare", "pino", "prefix")
SHUFFLE_SEEDS = (0, 1, 2, 3, 4)
TRAINING_REPOS = ("synthetic-node-demo",)
HELD_OUT_REPOS = ("synthetic-swift-demo", "synthetic-synthetic")
TRAINING_LINES = 1000
GA_TARGET = 0.85
FGA_TARGET = 0.60
SUMMARY_KEYS = ("GA", "PA", "FGA", "FTA", "jobs_per_template", "templates_per_cluster",
                "split_templates", "merged_clusters", "predicted_templates", "lines_per_second",
                "peak_rss_bytes", "wall_seconds", "cpu_seconds")


def split_sites(rows):
    """Fixed repo-disjoint split, independent of any benchmark outcomes."""
    seen = {row["repo_id"] for row in rows}
    expected = set(TRAINING_REPOS + HELD_OUT_REPOS)
    if seen != expected:
        raise ValueError(f"comparison expects pinned repo set {sorted(expected)}; got {sorted(seen)}")
    return {
        "training": [row for row in rows if row["repo_id"] in TRAINING_REPOS],
        "held_out": [row for row in rows if row["repo_id"] in HELD_OUT_REPOS],
        "full": rows,
    }


def permutation(corpus, profile, shuffle_seed):
    variant = f"mined/{profile}"
    records = list(corpus.inputs[variant])
    random.Random(shuffle_seed).shuffle(records)
    items, envelopes = prepare_arrivals(records, profile)
    windows, counts = window_layout(items)
    # Truth enters only the report/scorer, never the clock or native payload.
    by_template = defaultdict(set)
    by_id = {json.loads(item["id"]): windows[item["id"]] for item in items}
    for row in corpus.truth:
        by_template[row["template"]].add(by_id[row["id"]])
    crossing = sum(len(v) > 1 for v in by_template.values())
    incidence = sum(map(len, by_template.values()))
    return items, envelopes, {
        "shuffle_seed": shuffle_seed,
        "elapsed_arrival_seconds": (items[-1]["seen_ns"] - items[0]["seen_ns"]) / 1e9 if items else 0,
        "lines_per_window": counts,
        "truth_templates": len(by_template),
        "truth_templates_crossing_windows": crossing,
        "truth_template_window_incidence": incidence,
        # Mathematical limits for any window-local miner with no stitching,
        # NOT native metrics or alternate window-relative truth.
        "brain_exact_group_ceiling": len(by_template) - crossing,
        "brain_jobs_per_template_floor": incidence / len(by_template),
    }


def cost_scores(truth, predictions):
    # Incidence between exact gold groups and predicted groups: count each
    # distinct (template, cluster) pair once. This is a split/merge proxy,
    # not actual scheduled job count (thresholds/retries/dedup not modeled).
    template_by_id = {row["id"]: row["template"] for row in truth}
    by_template = defaultdict(set)
    by_cluster = defaultdict(set)
    for row in predictions:
        template, cluster = template_by_id[row["id"]], row["group"]
        by_template[template].add(cluster)
        by_cluster[cluster].add(template)
    incidence = sum(map(len, by_template.values()))
    return {
        "jobs_per_template": incidence / len(by_template),
        "templates_per_cluster": incidence / len(by_cluster),
        "split_templates": sum(len(v) > 1 for v in by_template.values()),
        "merged_clusters": sum(len(v) > 1 for v in by_cluster.values()),
    }


def parse_timing(stderr, platform):
    if platform == "linux":
        match = re.search(r"^BIND_NATIVE_TIME (\d+) ([\d.]+) ([\d.]+)$", stderr, re.M)
        if match:
            return int(match[1]) * 1024, float(match[2]) + float(match[3])
    elif platform == "darwin":
        rss = re.search(r"^\s*(\d+)\s+maximum resident set size\s*$", stderr, re.M)
        cpu = re.search(r"([\d.]+)\s+user\s+([\d.]+)\s+sys", stderr)
        if rss and cpu:
            return int(rss[1]), float(cpu[1]) + float(cpu[2])
    raise RuntimeError(f"missing native per-process time/RSS statistics: {stderr!r}")


def measure(binary, miner, payload, mask, parameters, timeout):
    # /usr/bin/time observes the native child alone, not Python's generator,
    # envelope parsing, projection, scorer or resident memory. Wall time
    # includes startup, NDJSON input/output and the native mining work.
    if sys.platform == "linux":
        time_args = ["-f", "BIND_NATIVE_TIME %M %U %S"]
    elif sys.platform == "darwin":
        time_args = ["-l"]
    else:
        raise RuntimeError(f"native RSS measurement is unsupported on {sys.platform}")
    command = ["/usr/bin/time", *time_args, str(binary.resolve())]
    load = os.getloadavg()[0]
    start = time.perf_counter()
    with subprocess.Popen(command, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                          encoding="utf-8", env={**native_env(mask, parameters), "LC_ALL": "C"},
                          start_new_session=True) as process:
        try:
            stdout, stderr = process.communicate(payload, timeout=timeout)
        except subprocess.TimeoutExpired as err:
            # Kill the timing wrapper AND its native child, not just time.
            os.killpg(process.pid, signal.SIGKILL)
            process.communicate()
            raise RuntimeError(f"native {miner} timed out after {timeout}s") from err
    seconds = time.perf_counter() - start
    if process.returncode:
        raise RuntimeError(f"native {miner} exited {process.returncode}: {stderr.strip() or '(no stderr)'}")
    rss, cpu_seconds = parse_timing(stderr, sys.platform)
    return decode_assignments(stdout), {
        "wall_seconds": seconds, "peak_rss_bytes": rss, "cpu_seconds": cpu_seconds,
        "load_1m": load, "time_stderr": stderr,
    }


def run(binary, miner, corpus, profile, items, envelopes, payload, mask, parameters, timeout):
    assignments, timing = measure(binary, miner, payload, mask, parameters, timeout)
    predictions = (finish_brain(items, envelopes, assignments) if miner == "brain"
                   else finish(envelopes, assignments))
    metrics = score(corpus.truth, predictions, f"mined/{profile}")
    return {
        **metrics, **cost_scores(corpus.truth, predictions), **timing,
        "lines_per_second": metrics["lines"] / timing["wall_seconds"],
        "meets_standalone_targets": metrics["GA"] >= GA_TARGET and metrics["FGA"] >= FGA_TARGET,
    }


def summarize(runs):
    result = {}
    for key in SUMMARY_KEYS:
        values = [row[key] for row in runs]
        result[key] = {"median": statistics.median(values), "min": min(values),
                       "max": max(values), "range": max(values) - min(values)}
    return result


def tune(binaries, corpus, timeout):
    # Tuning uses only the 1,000-line training corpus, bare, shuffle 0,
    # preserving the same fixed clock. Drain is the frozen #52 candidate.
    profile = "bare"
    items, envelopes, replay = permutation(corpus, profile, SHUFFLE_SEEDS[0])
    payload = ndjson(items)
    print("training bare drain", file=sys.stderr, flush=True)
    drain = run(binaries["drain"], "drain", corpus, profile, items, envelopes, payload,
                True, BrainParameters(), timeout)
    brain = []
    for weight in (25, 50, 75):
        for branches in (2, 3, 5):
            parameters = BrainParameters(weight, branches)
            print(f"training bare brain weight={weight} branches={branches}", file=sys.stderr, flush=True)
            result = run(binaries["brain"], "brain", corpus, profile, items, envelopes, payload,
                         True, parameters, timeout)
            brain.append({"parameters": asdict(parameters), **result})
    # Maximize FGA; if tied minimize splits' cost proxy, then maximize FTA;
    # final ties use the fixed ascending grid iteration, never throughput or
    # held-out scores. Freeze before inspecting any held-out/full results.
    best = max(brain, key=lambda row: (row["FGA"], -row["jobs_per_template"], row["FTA"]))
    return {"replay": replay, "drain": drain, "brain": brain, "selected": best["parameters"]}


def compare(binaries, corpus_name, corpus, profile, parameters, timeout, *,
            mask=True, shuffle_seeds=SHUFFLE_SEEDS):
    runs = {"drain": [], "brain": []}
    replays = []
    for index, shuffle_seed in enumerate(shuffle_seeds):
        items, envelopes, replay = permutation(corpus, profile, shuffle_seed)
        replays.append(replay)
        # Same payload bytes for both actual native binaries, including
        # seen_ns (the unchanged Drain input reader ignores this field).
        payload = ndjson(items)
        order = ("drain", "brain") if index % 2 == 0 else ("brain", "drain")
        for miner in order:
            print(f"{corpus_name} {profile} mask={mask} shuffle={shuffle_seed} {miner}",
                  file=sys.stderr, flush=True)
            result = run(binaries[miner], miner, corpus, profile, items, envelopes, payload,
                         mask, parameters, timeout)
            runs[miner].append({"shuffle_seed": shuffle_seed, **result})
    return {"corpus": corpus_name, "profile": profile, "mask": mask, "replays": replays,
            "runs": runs, **{miner: summarize(rows) for miner, rows in runs.items()}}


def ship_decision(results, unmatched_rate=None, rate_evidence=None, *, seed=DEFAULT_SEED):
    # A missing run/profile/ablation must not accidentally qualify Brain.
    masked = [result for result in results if result["mask"]]
    expected = {(name, profile) for name in ("held_out", "full") for profile in PROFILES}
    complete = len(masked) == len(expected) and {(r["corpus"], r["profile"]) for r in masked} == expected
    complete = complete and all(
        [row["shuffle_seed"] for row in result["runs"][miner]] == list(SHUFFLE_SEEDS)
        for result in masked for miner in ("drain", "brain")
    )
    controls = [r for r in results if not r["mask"]]
    complete = complete and len(controls) == 1 and controls[0]["corpus"] == "held_out" and controls[0]["profile"] == "bare"
    complete = complete and all(
        [row["shuffle_seed"] for row in controls[0]["runs"][miner]] == [SHUFFLE_SEEDS[0]]
        for miner in ("drain", "brain")
    )
    benchmark_size = seed == DEFAULT_SEED and complete and all(
        row["lines"] >= DEFAULT_LINES for result in results
        for miner in ("brain", "drain") for row in result["runs"][miner]
    )
    checks = []
    for result in masked:
        brain, drain = result["brain"], result["drain"]
        gain = brain["FGA"]["median"] - drain["FGA"]["median"]
        # Stronger than either miner's individual range: require the gain
        # to exceed their combined range and 0.05, for every profile.
        variation = brain["FGA"]["range"] + drain["FGA"]["range"]
        costs_ok = all(b["jobs_per_template"] <= d["jobs_per_template"]
                       for b, d in zip(result["runs"]["brain"], result["runs"]["drain"]))
        checks.append({
            "corpus": result["corpus"], "profile": result["profile"],
            "median_fga_gain": gain, "brain_fga_range": brain["FGA"]["range"],
            "drain_fga_range": drain["FGA"]["range"], "combined_fga_range": variation,
            # Score fractions are exported as floats. Treat numerically
            # indistinguishable equality as failure for the strict rule.
            "fga_pass": (gain > 0.05 and not math.isclose(gain, 0.05, rel_tol=0, abs_tol=1e-12)
                         and gain > variation and not math.isclose(gain, variation, rel_tol=0, abs_tol=1e-12)),
            "jobs_pass": brain["jobs_per_template"]["median"] <= drain["jobs_per_template"]["median"] and costs_ok,
            "drain_standalone_targets_pass": all(r["meets_standalone_targets"] for r in result["runs"]["drain"]),
            "brain_standalone_targets_pass": all(r["meets_standalone_targets"] for r in result["runs"]["brain"]),
        })
    min_throughput = min((r["brain"]["lines_per_second"]["min"] for r in masked), default=None)
    rate_known = (unmatched_rate is not None and math.isfinite(unmatched_rate)
                  and unmatched_rate > 0 and bool(rate_evidence and rate_evidence.strip()))
    throughput_pass = bool(rate_known and min_throughput is not None and min_throughput >= unmatched_rate)
    quality_pass = benchmark_size and all(c["fga_pass"] and c["jobs_pass"] and c["brain_standalone_targets_pass"]
                                    for c in checks)
    qualifies = quality_pass and throughput_pass
    return {
        "ship": "brain" if qualifies else "drain",
        "brain_qualified": qualifies, "complete_replay": complete, "qualification_corpus_size_and_seed": benchmark_size,
        "quality_and_cost_pass": quality_pass,
        "checks": checks, "minimum_brain_lines_per_second": min_throughput,
        "measured_unmatched_lines_per_second": unmatched_rate,
        "unmatched_rate_evidence": rate_evidence, "throughput_pass": throughput_pass,
        "throughput_status": "pass" if throughput_pass else ("fail" if rate_known else "unqualified: no measured rate evidence"),
        "drain_standalone_targets_pass": benchmark_size and all(c["drain_standalone_targets_pass"] for c in checks),
    }


def binary_hash(path):
    digest = hashlib.sha256()
    with path.open("rb") as file:
        for block in iter(lambda: file.read(1 << 20), b""):
            digest.update(block)
    return digest.hexdigest()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--drain-binary", type=Path, required=True)
    parser.add_argument("--brain-binary", type=Path, required=True)
    parser.add_argument("--mode", choices=("all", "tune", "compare"), default="all")
    parser.add_argument("--seed", type=int, default=DEFAULT_SEED)
    parser.add_argument("--lines", type=int, default=DEFAULT_LINES,
                        help="held-out/full lines per replay (smaller runs are diagnostic only)")
    parser.add_argument("--weight", type=int, help="training-selected weight for --mode compare")
    parser.add_argument("--branches", type=int, help="training-selected threshold for --mode compare")
    parser.add_argument("--timeout", type=float, default=300, help="seconds per native subprocess")
    parser.add_argument("--unmatched-rate", type=float, help="measured required unmatched lines/s per project")
    parser.add_argument("--unmatched-rate-evidence", help="receipt identifying the measured rate")
    args = parser.parse_args()
    if args.mode == "compare" and (args.weight is None or args.branches is None):
        parser.error("--mode compare requires both frozen --weight and --branches from tuning")
    if args.mode != "compare" and (args.weight is not None or args.branches is not None):
        parser.error("explicit frozen parameters are only valid with --mode compare")
    if ((args.unmatched_rate is None) != (args.unmatched_rate_evidence is None)
            or args.unmatched_rate is not None and (not math.isfinite(args.unmatched_rate) or args.unmatched_rate <= 0
                                                     or not args.unmatched_rate_evidence.strip())):
        parser.error("provide a positive finite --unmatched-rate and its nonempty evidence together")
    if args.lines <= 0 or not math.isfinite(args.timeout) or args.timeout <= 0:
        parser.error("lines and timeout must be positive")
    binaries = {"drain": args.drain_binary.resolve(), "brain": args.brain_binary.resolve()}
    if binaries["drain"] == binaries["brain"]:
        parser.error("use distinct compiled Drain and Brain adapters")
    for miner, path in binaries.items():
        if not path.is_file() or not os.access(path, os.X_OK):
            parser.error(f"{miner} binary is missing or not executable: {path}")
    sites = split_sites(load_callsites(DEFAULT_CALLSITES))
    report = {
        "seed": args.seed, "training_lines": TRAINING_LINES, "comparison_lines": args.lines,
        "training_repos": TRAINING_REPOS, "held_out_repos": HELD_OUT_REPOS,
        "shuffle_seeds": SHUFFLE_SEEDS, "profiles": PROFILES, "arrival_interval_ns": ARRIVAL_INTERVAL_NS,
        "synthetic_unmatched_lines_per_second": 1e9 / ARRIVAL_INTERVAL_NS, "window_ns": WINDOW_NS,
        "platform": sys.platform, "mode": args.mode,
        "binaries": {miner: {"path": str(path), "sha256": binary_hash(path)} for miner, path in binaries.items()},
    }
    if args.mode != "compare":
        report["tuning"] = tune(binaries, generate(sites["training"], seed=args.seed, line_count=TRAINING_LINES),
                                args.timeout)
        parameters = BrainParameters(**report["tuning"]["selected"])
    else:
        parameters = BrainParameters(args.weight, args.branches)
    report["frozen_parameters"] = asdict(parameters)
    if args.mode != "tune":
        results = []
        for name in ("held_out", "full"):
            corpus = generate(sites[name], seed=args.seed, line_count=args.lines)
            for profile in PROFILES:
                results.append(compare(binaries, name, corpus, profile, parameters, args.timeout))
            if name == "held_out":
                results.append(compare(binaries, name, corpus, "bare", parameters, args.timeout,
                                       mask=False, shuffle_seeds=(SHUFFLE_SEEDS[0],)))
        report["results"] = results
        report["decision"] = ship_decision(results, args.unmatched_rate, args.unmatched_rate_evidence, seed=args.seed)
        decision = report["decision"]
        print(f"Replay complete; recommendation: {decision['ship']}; "
              f"Brain quality/cost pass: {decision['quality_and_cost_pass']}; "
              f"Brain throughput: {decision['throughput_status']}; "
              f"Drain standalone targets pass: {decision['drain_standalone_targets_pass']}",
              file=sys.stderr, flush=True)
    print(json.dumps(report, indent=2, allow_nan=False))


if __name__ == "__main__":
    main()
