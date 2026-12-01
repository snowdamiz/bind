"""Score native Mesh replay using the authoritative T2.6.3 generator/scorer."""

import argparse
import json
import random
import sys
from pathlib import Path

from .corpus import DEFAULT_CALLSITES, DEFAULT_LINES, DEFAULT_SEED, generate, load_callsites, write_jsonl
from .metrics import score
from .native_drain import predict

GA_TARGET = 0.85
FGA_TARGET = 0.60


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--binary", type=Path, required=True)
    parser.add_argument("--callsites", type=Path, default=DEFAULT_CALLSITES)
    parser.add_argument("--seed", type=int, default=DEFAULT_SEED)
    parser.add_argument("--lines", type=int, default=DEFAULT_LINES)
    parser.add_argument("--profile", choices=("bare", "pino", "prefix"), action="append")
    parser.add_argument("--shuffle-seed", type=int, action="append")
    parser.add_argument("--no-mask", action="store_true")
    parser.add_argument("--timeout", type=float, default=300)
    parser.add_argument("--out", type=Path, help="also write scores and predictions")
    parser.add_argument("--check-targets", action="store_true", help="fail if GA or FGA misses the standalone target")
    args = parser.parse_args()
    corpus = generate(load_callsites(args.callsites), seed=args.seed, line_count=args.lines)
    if args.out:
        args.out.mkdir(parents=True, exist_ok=True)
    results = []
    for shuffle in args.shuffle_seed or [None]:
        for profile in args.profile or ("bare", "pino", "prefix"):
            variant = f"mined/{profile}"
            records = list(corpus.inputs[variant])
            if shuffle is not None:
                random.Random(shuffle).shuffle(records)
            # Runtime receives only rendered records; truth stays here.
            predictions = predict(args.binary, records, profile, mask=not args.no_mask, timeout=args.timeout)
            metrics = score(corpus.truth, predictions, variant)
            passed = metrics["GA"] >= GA_TARGET and metrics["FGA"] >= FGA_TARGET
            result = {"variant": variant, "shuffle_seed": shuffle, "mask": not args.no_mask,
                      "seed": args.seed, **metrics, "meets_targets": passed}
            results.append(result)
            print(json.dumps(result), flush=True)
            if args.out:
                name = f"drain-{profile}-shuffle-{shuffle}-mask-{not args.no_mask}.predictions.jsonl"
                write_jsonl(args.out / name, predictions)
    if args.out:
        write_jsonl(args.out / "scores.jsonl", results)
    if args.check_targets and not all(result["meets_targets"] for result in results):
        print("Native Drain missed at least one T2.3.1 target (GA >= 0.85 and FGA >= 0.60).", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
