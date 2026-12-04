#!/usr/bin/env python3
"""Select a fixed, exhaustive partition of the verified public golden suites."""
import argparse
import os
from pathlib import Path
import subprocess
import sys

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "evals/parser-diff"))
from public_checkout import verify_suite_paths

# The assignment was balanced against the observed intervals for this exact
# suite tree. Any suite-tree change requires explicit partition review.
SUITE_TREE = "eb2727a64a59937dd354104f26d8b0cf69aa6963"
SHARD_IDS = ("gc-stress-a", "gc-stress-b", "gc-stress-c")
SHARDS = {
    "gc-stress-a": (
        "01-holes-word-int-float.json",
        "02-holes-uuid-hex-ip-time.json",
        "04-transforms-core.json",
    ),
    "gc-stress-b": (
        "08-structured-int64.json",
        "09-json-scalar-consumers.json",
    ),
    "gc-stress-c": (
        "03-holes-quoted-json-until-rest.json",
        "05-transforms-privacy-and-redaction.json",
        "06-matchers-object-and-args.json",
        "07-boundaries-unicode-adjacent-large.json",
        "10-float-text-and-json-spelling.json",
    ),
}


def partition(selector, suite_tree, available, shards=SHARDS):
    if suite_tree != SUITE_TREE:
        raise ValueError("stale GC stress suite tree; review the whole-suite assignment")
    if not isinstance(shards, dict) or set(shards) != set(SHARD_IDS) or selector not in SHARD_IDS:
        raise ValueError("invalid GC stress shard inventory or selector")
    if any(not isinstance(names, tuple) or not names or
           any(not isinstance(name, str) for name in names) for names in shards.values()):
        raise ValueError("invalid or empty GC stress shard assignment")
    assigned = [name for names in shards.values() for name in names]
    if (not available or len(set(available)) != len(available)
            or len(set(assigned)) != len(assigned) or set(assigned) != set(available)):
        raise ValueError("GC stress assignment must cover every pinned suite exactly once")
    return shards[selector]


def verified_inventory(suites: Path):
    if not suites.is_absolute() or suites.parts[-3:] != ("spec", "vectors", "suites"):
        raise ValueError("expected the absolute public spec/vectors/suites directory")
    root = suites.parents[2]
    # Verifies the public pin, complete tracked directory and every suite blob.
    paths = verify_suite_paths([suites], root=root)
    tree = subprocess.check_output(
        ["git", "-C", str(root), "rev-parse", "HEAD:spec/vectors/suites"], text=True,
        env=dict(os.environ, GIT_OPTIONAL_LOCKS="0", GIT_NO_REPLACE_OBJECTS="1"),
    ).strip()
    return tree, [path.name for path in paths]


def select(suites: Path, selector: str):
    tree, available = verified_inventory(suites)
    selected = partition(selector, tree, available)
    # Also bind the exact selected file paths to their tracked blobs.
    verify_suite_paths([suites / name for name in selected], root=suites.parents[2])
    return selected


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("suites", type=Path)
    parser.add_argument("selector", choices=SHARD_IDS)
    args = parser.parse_args()
    try:
        for name in select(args.suites, args.selector):
            print(name)
    except (OSError, ValueError, subprocess.CalledProcessError) as exc:
        print(f"GC stress suite partition: {exc}", file=sys.stderr)
        return 2
    return 0


if __name__ == "__main__":
    sys.exit(main())
