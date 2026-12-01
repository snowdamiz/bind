"""Run a reference Drain baseline or generate/score separate corpus files."""

import argparse
import json
import random
from pathlib import Path

from .corpus import DEFAULT_CALLSITES, DEFAULT_LINES, DEFAULT_SEED, VARIANTS, generate, load_callsites, read_jsonl, write_corpus, write_jsonl
from .drain import predict
from .metrics import score

MINED = tuple(v for v in VARIANTS if v.startswith("mined/"))


def input_options(parser: argparse.ArgumentParser) -> None:
    parser.add_argument("--callsites", type=Path, default=DEFAULT_CALLSITES)
    parser.add_argument("--seed", type=int, default=DEFAULT_SEED)
    parser.add_argument("--lines", type=int, default=DEFAULT_LINES, help="logical lines per variant")


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="command")
    run = commands.add_parser("run", help="generate in memory and score Drain on the mined profiles")
    input_options(run)
    run.add_argument("--out", type=Path, help="also write corpus files and Drain predictions")
    run.add_argument("--no-mask", action="store_true")
    run.add_argument("--shuffle-seed", type=int, help="independent arrival order; preserves generated values")
    emit = commands.add_parser("generate", help="write corpus and separate ground truth")
    input_options(emit)
    emit.add_argument("--out", type=Path, required=True)
    assess = commands.add_parser("score", help="score external predictions against an emitted truth file")
    assess.add_argument("--truth", type=Path, required=True)
    assess.add_argument("--predictions", type=Path, required=True)
    assess.add_argument("--variant", choices=VARIANTS, required=True)

    args = parser.parse_args()
    if args.command is None:
        args = parser.parse_args(["run"])
    try:
        if args.command == "score":
            print(json.dumps(score(read_jsonl(args.truth), read_jsonl(args.predictions), args.variant), indent=2))
            return
        corpus = generate(load_callsites(args.callsites), seed=args.seed, line_count=args.lines)
        if args.out:
            write_corpus(corpus, args.out)
        if args.command == "generate":
            print(json.dumps(corpus.metadata, indent=2))
            return
        print(f"Reference Drain; seed={args.seed}; lines/profile={args.lines}; "
              f"templates={corpus.metadata['templates']}; mask={not args.no_mask}; shuffle={args.shuffle_seed}")
        print(f"Emitting CallSites covered: {corpus.metadata['emitted_callsites']}/{corpus.metadata['callsites']}")
        print(f"Injected next-literal collisions: {corpus.metadata['injected_collisions']}/"
              f"{corpus.metadata['hole_values']} hole values (target {corpus.metadata['collision_target']}; "
              f"eligible {corpus.metadata['eligible_hole_values']}; observed {corpus.metadata['observed_collisions']})")
        print("condition           GA       PA      FGA      FTA   groups   exact   exact+tokens")
        for variant in MINED:
            records = list(corpus.inputs[variant])
            if args.shuffle_seed is not None:
                random.Random(args.shuffle_seed).shuffle(records)
            predictions = predict(records, mask=not args.no_mask)
            result = score(corpus.truth, predictions, variant)
            if args.out:
                write_jsonl(args.out / ("drain-" + variant.replace("/", "-") + ".predictions.jsonl"), predictions)
            print(f"{variant:14s}  " + "  ".join(f"{result[k]:7.4f}" for k in ("GA", "PA", "FGA", "FTA")) +
                  f"  {result['predicted_templates']:7d} {result['exact_groups']:7d} {result['exact_templates']:14d}")
    except (OSError, ValueError, KeyError, TypeError) as err:
        parser.error(str(err))


if __name__ == "__main__":
    main()
