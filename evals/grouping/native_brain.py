"""Truth-free Brain replay with the current native Drain wire/projection contract."""

import argparse
import json
import os
import subprocess
from dataclasses import dataclass
from pathlib import Path

from .native_drain import Envelope, finish, prepare

# A fixed synthetic project rate of 40 unmatched arrivals/s, regardless of
# corpus size, formatter, template, opaque ID or shuffle. This is not a
# measured production rate. Assign AFTER permuting the observed records.
ARRIVAL_INTERVAL_NS = 25_000_000
WINDOW_NS = 60_000_000_000


@dataclass(frozen=True)
class BrainParameters:
    weight: int = 75
    branches: int = 2

    def __post_init__(self):
        if type(self.weight) is not int or not 0 <= self.weight <= 100:
            raise ValueError("Brain weight must be an integer in 0..100")
        if type(self.branches) is not int or not 2 <= self.branches < 2**63:
            raise ValueError("Brain branch threshold must be an Int >= 2")


def prepare_arrivals(records: list[dict], profile: str) -> tuple[list[dict], dict[str, Envelope]]:
    items, envelopes = prepare(records, profile)
    for index, item in enumerate(items):
        item["seen_ns"] = index * ARRIVAL_INTERVAL_NS
    return items, envelopes


def window_layout(items: list[dict]) -> tuple[dict[str, int], list[int]]:
    """Expected half-open windows for reporting/checking, not clustering."""
    membership = {}
    counts = []
    first = previous = None
    for item in items:
        seen = item["seen_ns"]
        if type(seen) is not int or not 0 <= seen < 2**63 or (previous is not None and seen < previous):
            raise ValueError("seen_ns must be a nonnegative, nondecreasing Int")
        if first is None or seen - first >= WINDOW_NS:
            first = seen
            counts.append(0)
        counts[-1] += 1
        membership[item["id"]] = len(counts) - 1
        previous = seen
    return membership, counts


def native_env(mask: bool, parameters: BrainParameters) -> dict[str, str]:
    return {
        **os.environ,
        "BIND_MASKING": "on" if mask else "off",
        "BIND_BRAIN_WEIGHT": str(parameters.weight),
        "BIND_BRAIN_BRANCHES": str(parameters.branches),
    }


def ndjson(items: list[dict]) -> str:
    return "".join(json.dumps(item, ensure_ascii=False) + "\n" for item in items)


def decode_assignments(stdout: str) -> list[dict]:
    # Physical NDJSON lines, not splitlines (U+2028/U+2029 are legal in strings).
    return [json.loads(line) for line in stdout.split("\n") if line.strip()]


def finish_brain(items: list[dict], envelopes: dict[str, Envelope], assignments: list[dict]) -> list[dict]:
    # Use exactly the authoritative current Drain validator/projection. Brain
    # emits the same final pattern on each assignment, not online revisions.
    predictions = finish(envelopes, assignments)
    membership, _ = window_layout(items)
    groups = {}
    for row in assignments:
        group = row["group"]
        window = membership[row["id"]]
        if any(token["kind"] == "span" for token in row["pattern"]):
            raise ValueError("Brain is exact-width; native span is invalid")
        if group in groups:
            last_window, pattern = groups[group]
            if last_window != window:
                raise ValueError("Brain cluster reused across arrival windows")
            if pattern != row["pattern"]:
                raise ValueError("Brain cluster emitted different final patterns")
        else:
            groups[group] = (window, row["pattern"])
    return predictions


def predict(binary: Path, records: list[dict], profile: str, *, mask: bool = True,
            parameters: BrainParameters = BrainParameters(), timeout: float = 300) -> list[dict]:
    items, envelopes = prepare_arrivals(records, profile)
    result = subprocess.run([str(binary.resolve())], input=ndjson(items), encoding="utf-8",
                            env=native_env(mask, parameters), capture_output=True, timeout=timeout)
    if result.returncode:
        raise RuntimeError(f"native Brain exited {result.returncode}: {result.stderr.strip() or '(no stderr)'}")
    return finish_brain(items, envelopes, decode_assignments(result.stdout))


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--binary", type=Path, required=True)
    parser.add_argument("--input", type=Path, required=True)
    parser.add_argument("--profile", choices=("bare", "prefix", "pino"), required=True)
    parser.add_argument("--weight", type=int, default=75)
    parser.add_argument("--branches", type=int, default=2)
    parser.add_argument("--no-mask", action="store_true")
    parser.add_argument("--timeout", type=float, default=300)
    args = parser.parse_args()
    parameters = BrainParameters(args.weight, args.branches)
    with args.input.open(encoding="utf-8") as file:
        rows = [json.loads(line) for line in file if line.strip()]
    for prediction in predict(args.binary, rows, args.profile, mask=not args.no_mask,
                              parameters=parameters, timeout=args.timeout):
        print(json.dumps(prediction, ensure_ascii=False))


if __name__ == "__main__":
    main()
