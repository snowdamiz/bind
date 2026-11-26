#!/usr/bin/env python3
"""Generate and check the T0.3.2 corpus, then time the Mesh matcher."""

import argparse
from collections import Counter
import hashlib
import os
from pathlib import Path
import resource
import statistics
import subprocess
import sys
import tempfile
import time

TEMPLATES = 500
LINES = 1_000_000
SHARDS = 20
SEED = 613_021
TARGET = 50_000
ROUNDS = 5
SHARD_TIMEOUT = 30
WALL_BUDGET = 600
CPU_BUDGET = 60
ADDRESS_SPACE = 512 * 1024**2


def template_rows():
    for family in range(TEMPLATES // 5):
        prefix = f"orders worker{family % 10} route{family // 10} order @word"
        for variant, suffix in enumerate((
            "result @int",
            "result @float",
            "result @word",
            "result retry",
            "message @until status @int done",
        ), 1):
            yield f"{family * 5 + variant}\t{prefix} {suffix}\n"


def generate_line(index):
    # The stride is coprime to 1M. Each group of 100 has one miss.
    row = (index * 31_337 + SEED) % LINES
    if row % 100 == 0:
        return f"unexpected event id={row}", "-", None

    hit = row - row // 100 - 1
    template, replica = hit % TEMPLATES, hit // TEMPLATES
    family, variant = divmod(template, 5)
    template_id = template + 1
    order = f"ord_{row}"
    prefix = f"orders worker{family % 10} route{family // 10} order={order}"
    expected = f"{template_id}\ts:{order}"
    amount = (row * 73) % 1_000_001 - 500_000

    if variant == 0:
        return f"{prefix} result={amount:+}", f"{expected}\ti:{amount}", template_id
    if variant == 1:
        amount = f"{amount}.5"
        return f"{prefix} result={amount}", f"{expected}\tf:{amount}", template_id
    if variant == 2:
        value = ("declined", "café", "queued", "skipped")[replica % 4]
        return f"{prefix} result={value}", f"{expected}\ts:{value}", template_id
    if variant == 3:
        return f"{prefix} result=retry", expected, template_id

    message = ("accepted", "picked up", "routed,  via cache", "retry after peer timeout")[replica % 4]
    if replica % 50 == 0:
        message = "status delayed by peer"
    status = 200 + row % 6
    return (
        f"{prefix}\tmessage={message} status={status} done",
        f"{expected}\ts:{message}\ti:{status}",
        template_id,
    )


def generate_corpus(directory):
    (directory / "templates.tsv").write_text("".join(template_rows()), encoding="utf-8")
    coverage = Counter()
    manifest = []
    rows_per_shard = LINES // SHARDS
    input_bytes = 0
    for shard in range(SHARDS):
        lines, expected = [], []
        for index in range(shard * rows_per_shard, (shard + 1) * rows_per_shard):
            line, result, template = generate_line(index)
            lines.append(line)
            expected.append(result)
            coverage[template] += 1
        body = ("\n".join(lines) + "\n").encode()
        gold = ("\n".join(expected) + "\n").encode()
        (directory / f"{shard}.log").write_bytes(body)
        (directory / f"{shard}.tsv").write_bytes(gold)
        misses = expected.count("-")
        manifest.append((rows_per_shard - misses, misses, hashlib.sha256(gold).hexdigest()))
        input_bytes += len(body)

    expected_coverage = {template: 1_980 for template in range(1, TEMPLATES + 1)}
    expected_coverage[None] = 10_000
    if coverage != expected_coverage:
        raise ValueError("corpus did not cover all 500 templates and 10,000 expected misses")
    checksum = hashlib.sha256(b"".join(bytes.fromhex(sha) for _, _, sha in manifest)).hexdigest()
    print(f"seed={SEED} templates={TEMPLATES} shards={SHARDS} input_bytes={input_bytes} expected_sha256={checksum}", flush=True)
    return manifest


def child_limits(cpu):
    os.nice(10)
    resource.setrlimit(resource.RLIMIT_CORE, (0, 0))
    resource.setrlimit(resource.RLIMIT_CPU, (4, 5))
    if cpu is not None:
        os.sched_setaffinity(0, {cpu})
        resource.setrlimit(resource.RLIMIT_AS, (ADDRESS_SPACE, ADDRESS_SPACE))


def child_cpu_seconds(usage):
    return usage.ru_utime + usage.ru_stime


def run_round(binary, directory, manifest, cpu, deadline, cpu_deadline):
    env = {**os.environ, "MESH_SCHEDULER_MIN_WORKERS": "1", "MESH_SCHEDULER_MAX_WORKERS": "1"}
    start = time.monotonic()
    before = resource.getrusage(resource.RUSAGE_CHILDREN)
    count = matches = misses = elapsed = 0
    digest = hashlib.sha256()
    for shard, (expected_matches, expected_misses, expected_sha) in enumerate(manifest):
        remaining = deadline - time.monotonic()
        if remaining <= 0:
            raise TimeoutError(f"{WALL_BUDGET}s wall budget elapsed before shard {shard}")
        if child_cpu_seconds(resource.getrusage(resource.RUSAGE_CHILDREN)) >= cpu_deadline:
            raise TimeoutError(f"{CPU_BUDGET}s child CPU budget elapsed before shard {shard}")
        result = subprocess.run(
            [binary, directory, str(shard)],
            capture_output=True,
            text=True,
            timeout=min(remaining, SHARD_TIMEOUT),
            env=env,
            preexec_fn=lambda: child_limits(cpu),
        )
        parts = result.stdout.strip().split()
        if result.returncode or len(parts) != 6:
            raise ValueError(f"shard {shard} exited {result.returncode}: {result.stdout}{result.stderr}")
        n, hits, absent, errors, nanos = map(int, parts[:5])
        actual_sha = parts[5]
        if (n, hits, absent, errors, actual_sha) != (
            expected_matches + expected_misses, expected_matches, expected_misses, 0, expected_sha
        ) or nanos <= 0:
            raise ValueError(f"shard {shard} differs from the manifest: {result.stdout.strip()}")
        count += n
        matches += hits
        misses += absent
        elapsed += nanos
        digest.update(bytes.fromhex(actual_sha))

    after = resource.getrusage(resource.RUSAGE_CHILDREN)
    cpu_s = child_cpu_seconds(after) - child_cpu_seconds(before)
    peak_mib = after.ru_maxrss / (1024**2 if sys.platform == "darwin" else 1024)
    wall = time.monotonic() - start
    rate = count * 1e9 / elapsed
    return rate, (
        f"lines={count} matched={matches} missed={misses} errors=0 sha256={digest.hexdigest()} "
        f"match_s={elapsed / 1e9:.6f} lines_per_core_s={rate:.0f} "
        f"process_cpu_s={cpu_s:.3f} lines_per_process_cpu_s={count / cpu_s:.0f} "
        f"replay_wall_s={wall:.3f} peak_rss_mib={peak_mib:.1f}"
    )


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("binary", type=Path, help="path to the optimized Mesh benchmark")
    parser.add_argument("--cpu", type=int, help="Linux CPU to use, defaulting to the first allowed CPU")
    parser.add_argument("--rounds", type=int, choices=range(1, ROUNDS + 1), default=ROUNDS)
    args = parser.parse_args()
    cpu = None
    if sys.platform == "linux":
        available = os.sched_getaffinity(0)
        cpu = min(available) if args.cpu is None else args.cpu
        if cpu not in available:
            parser.error(f"CPU {cpu} is outside the current affinity mask")
    elif sys.platform != "darwin" or args.cpu is not None:
        parser.error("use macOS or Linux, with --cpu on Linux only")

    print(f"platform={sys.platform} parser_threads=1 affinity_cpu={cpu} nice=10 target={TARGET}", flush=True)
    binary = args.binary.resolve(strict=True)
    deadline = time.monotonic() + WALL_BUDGET
    cpu_deadline = child_cpu_seconds(resource.getrusage(resource.RUSAGE_CHILDREN)) + CPU_BUDGET
    with tempfile.TemporaryDirectory(prefix="bind-loader-gate-") as temp:
        directory = Path(temp)
        manifest = generate_corpus(directory)
        rates = []
        for index in range(args.rounds):
            rate, report = run_round(binary, directory, manifest, cpu, deadline, cpu_deadline)
            rates.append(rate)
            print(f"run={index + 1} {report}", flush=True)
    median = statistics.median(rates)
    environment = "above-target" if median >= TARGET else "below-target"
    print(f"median={median:.0f} min={min(rates):.0f} max={max(rates):.0f} threshold={environment}")
    if cpu is None or args.rounds != ROUNDS:
        print("gate=environment-only")
        return 0
    print(f"single_core_threshold={'pass' if median >= TARGET else 'fail'}")
    return 0 if median >= TARGET else 1


if __name__ == "__main__":
    try:
        sys.exit(main())
    except (OSError, ValueError, subprocess.SubprocessError) as error:
        sys.exit(f"gate error: {error}")
