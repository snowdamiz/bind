#!/usr/bin/env python3
"""Replay the historical T0.3.2 corpus against one explicitly named Mesh matcher."""

import argparse
from collections import Counter
import hashlib
import os
import platform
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
# The original 60s CPU budget was too small even for five 20s target
# rounds on a saturated core. Bound slow runs without silently shortening
# them or mistaking budget exhaustion for a measured median.
WALL_BUDGET = 1_200
CPU_BUDGET = 900
SHARD_CPU_BUDGET = 25
ADDRESS_SPACE = 512 * 1024**2
EXPECTED_BYTES = 58_269_393
EXPECTED_SHA = "4eeeb4849d7aff7ff2633037543a7dc153af2d464c76fe3ffdf6a8d70242a9ea"
SMOKE_LINES = 100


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


def generate_corpus(directory, *, smoke=False):
    (directory / "templates.tsv").write_text("".join(template_rows()), encoding="utf-8")
    coverage = Counter()
    manifest = []
    shards = 1 if smoke else SHARDS
    rows_per_shard = SMOKE_LINES if smoke else LINES // SHARDS
    input_bytes = 0
    for shard in range(shards):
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
    if not smoke and coverage != expected_coverage:
        raise ValueError("corpus did not cover all 500 templates and 10,000 expected misses")
    checksum = hashlib.sha256(b"".join(bytes.fromhex(sha) for _, _, sha in manifest)).hexdigest()
    if not smoke and (input_bytes, checksum) != (EXPECTED_BYTES, EXPECTED_SHA):
        raise ValueError("full corpus differs from the historical corpus fingerprint")
    print(f"seed={SEED} templates={TEMPLATES} shards={shards} input_bytes={input_bytes} expected_sha256={checksum}", flush=True)
    return manifest


def child_limits(cpu):
    os.nice(10)
    resource.setrlimit(resource.RLIMIT_CORE, (0, 0))
    resource.setrlimit(resource.RLIMIT_CPU, (SHARD_CPU_BUDGET, SHARD_CPU_BUDGET + 1))
    if cpu is not None:
        os.sched_setaffinity(0, {cpu})
        resource.setrlimit(resource.RLIMIT_AS, (ADDRESS_SPACE, ADDRESS_SPACE))


def child_cpu_seconds(usage):
    return usage.ru_utime + usage.ru_stime


def run_shard(binary, directory, shard, cpu, timeout):
    env = {**os.environ, "MESH_SCHEDULER_MIN_WORKERS": "1", "MESH_SCHEDULER_MAX_WORKERS": "1"}
    return subprocess.run(
        [binary, directory, str(shard)],
        capture_output=True,
        text=True,
        timeout=timeout,
        env=env,
        preexec_fn=lambda: child_limits(cpu),
    )


def parse_shard(result, implementation, shard):
    parts = result.stdout.strip().split()
    if result.returncode or len(parts) != 7 or parts[0] != implementation:
        raise ValueError(
            f"{implementation} shard {shard} invalid response (exit={result.returncode}): "
            f"{result.stdout}{result.stderr}"
        )
    n, hits, absent, errors, nanos = map(int, parts[1:6])
    actual_sha = parts[6]
    if nanos <= 0 or any(value < 0 for value in (n, hits, absent, errors)):
        raise ValueError(f"{implementation} shard {shard} has invalid counts/timing: {result.stdout.strip()}")
    if len(actual_sha) != 64 or any(c not in "0123456789abcdef" for c in actual_sha):
        raise ValueError(f"{implementation} shard {shard} has invalid SHA-256")
    return n, hits, absent, errors, nanos, actual_sha


def checked_shard(result, implementation, shard, manifest_entry):
    n, hits, absent, errors, nanos, actual_sha = parse_shard(result, implementation, shard)
    expected_matches, expected_misses, expected_sha = manifest_entry
    if (n, hits, absent, errors, actual_sha) != (
        expected_matches + expected_misses, expected_matches, expected_misses, 0, expected_sha
    ):
        raise ValueError(f"{implementation} shard {shard} differs from the manifest: {result.stdout.strip()}")
    return n, hits, absent, nanos, actual_sha


def run_round(binary, directory, manifest, implementation, cpu, deadline, cpu_deadline):
    start = time.monotonic()
    before = resource.getrusage(resource.RUSAGE_CHILDREN)
    count = matches = misses = elapsed = 0
    digest = hashlib.sha256()
    for shard, entry in enumerate(manifest):
        remaining = deadline - time.monotonic()
        if remaining <= 0:
            raise TimeoutError(f"{WALL_BUDGET}s wall budget elapsed before shard {shard}")
        if child_cpu_seconds(resource.getrusage(resource.RUSAGE_CHILDREN)) >= cpu_deadline:
            raise TimeoutError(f"{CPU_BUDGET}s child CPU budget elapsed before shard {shard}")
        result = run_shard(binary, directory, shard, cpu, min(remaining, SHARD_TIMEOUT))
        n, hits, absent, nanos, actual_sha = checked_shard(result, implementation, shard, entry)
        if child_cpu_seconds(resource.getrusage(resource.RUSAGE_CHILDREN)) > cpu_deadline:
            raise TimeoutError(f"{CPU_BUDGET}s child CPU budget exhausted after shard {shard}")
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
        f"implementation={implementation} lines={count} matched={matches} missed={misses} errors=0 sha256={digest.hexdigest()} "
        f"match_s={elapsed / 1e9:.6f} lines_per_core_s={rate:.0f} "
        f"process_cpu_s={cpu_s:.3f} lines_per_process_cpu_s={count / cpu_s:.0f} "
        f"replay_wall_s={wall:.3f} peak_rss_mib={peak_mib:.1f}"
    )


def negative_control(binary, directory, manifest, implementation, cpu):
    """Alter just one expected integer; the compiled matcher must see the error."""
    path = directory / "0.tsv"
    original = path.read_text(encoding="utf-8")
    rows = original.splitlines()
    for index, row in enumerate(rows):
        fields = row.split("\t")
        if any(field.startswith("i:") for field in fields[1:]):
            position = next(i for i, field in enumerate(fields) if field.startswith("i:"))
            fields[position] = f"i:{int(fields[position][2:]) + 1}"
            rows[index] = "\t".join(fields)
            break
    else:
        raise ValueError("smoke fixture has no integer capture to corrupt")
    path.write_text("\n".join(rows) + "\n", encoding="utf-8")
    try:
        result = run_shard(binary, directory, 0, cpu, SHARD_TIMEOUT)
        n, hits, misses, errors, _, digest = parse_shard(result, implementation, 0)
        expected_hits, expected_misses, expected_sha = manifest[0]
        if (n, hits, misses, errors, digest) != (
            expected_hits + expected_misses, expected_hits, expected_misses, 1, expected_sha
        ):
            raise ValueError(f"negative control did not report precisely one error: {result.stdout.strip()}")
        try:
            checked_shard(result, implementation, 0, manifest[0])
        except ValueError:
            print(f"implementation={implementation} negative_control=pass errors=1 sha256={digest}", flush=True)
        else:
            raise ValueError("runner accepted a corrupt manifest")
    finally:
        path.write_text(original, encoding="utf-8")


def verdict(implementation, rates, qualifying_environment, smoke=False):
    median = statistics.median(rates)
    threshold = "above-target" if median >= TARGET else "below-target"
    print(
        f"implementation={implementation} median={median:.3f} min={min(rates):.3f} "
        f"max={max(rates):.3f} threshold={threshold}", flush=True
    )
    if smoke or len(rates) != ROUNDS:
        print(f"implementation={implementation} gate=development-only")
        return 0
    if not qualifying_environment:
        print(f"implementation={implementation} gate=environment-only (requires Linux x86-64 affinity)")
        return 1
    passed = median >= TARGET
    if implementation == "simple":
        print(f"implementation=simple gate=baseline-only single_core_threshold={'pass' if passed else 'fail'}")
    else:
        print(f"implementation=production gate={'pass' if passed else 'fail'} single_core_threshold={'pass' if passed else 'fail'}")
    return 0 if passed else 1


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("binary", type=Path, help="path to the Mesh benchmark built with --opt-level 2")
    parser.add_argument("--implementation", required=True, choices=("simple", "production"),
                        help="expected executable identity; the simple baseline cannot qualify production")
    parser.add_argument("--cpu", type=int, help="Linux CPU to use, defaulting to the first allowed CPU")
    parser.add_argument("--rounds", type=int, choices=range(1, ROUNDS + 1), default=None)
    parser.add_argument("--smoke", action="store_true", help="100 historical rows plus a corrupted manifest control; no throughput verdict")
    args = parser.parse_args()
    if args.smoke and args.rounds not in (None, 1):
        parser.error("--smoke requires one round")
    rounds = 1 if args.smoke else (args.rounds or ROUNDS)
    cpu = None
    if sys.platform == "linux":
        available = os.sched_getaffinity(0)
        cpu = min(available) if args.cpu is None else args.cpu
        if cpu not in available:
            parser.error(f"CPU {cpu} is outside the current affinity mask")
    elif sys.platform != "darwin" or args.cpu is not None:
        parser.error("use macOS or Linux, with --cpu on Linux only")

    arch = platform.machine()
    qualifying_environment = sys.platform == "linux" and arch == "x86_64" and cpu is not None
    print(f"implementation={args.implementation} platform={sys.platform} arch={arch} "
          f"parser_threads=1 affinity_cpu={cpu} nice=10 target={TARGET} rounds={rounds} smoke={args.smoke}", flush=True)
    binary = args.binary.resolve(strict=True)
    with binary.open("rb") as executable:
        sha = hashlib.file_digest(executable, "sha256").hexdigest()
    print(f"binary_sha256={sha} loadavg={os.getloadavg()}", flush=True)
    deadline = time.monotonic() + WALL_BUDGET
    cpu_deadline = child_cpu_seconds(resource.getrusage(resource.RUSAGE_CHILDREN)) + CPU_BUDGET
    with tempfile.TemporaryDirectory(prefix="bind-loader-gate-") as temp:
        directory = Path(temp)
        manifest = generate_corpus(directory, smoke=args.smoke)
        rates = []
        for index in range(rounds):
            rate, report = run_round(binary, directory, manifest, args.implementation, cpu, deadline, cpu_deadline)
            rates.append(rate)
            print(f"run={index + 1} {report}", flush=True)
        if args.smoke:
            negative_control(binary, directory, manifest, args.implementation, cpu)
    return verdict(args.implementation, rates, qualifying_environment, args.smoke)


if __name__ == "__main__":
    try:
        sys.exit(main())
    except (OSError, ValueError, subprocess.SubprocessError) as error:
        sys.exit(f"gate=error (no qualifying median): {error}")
