#!/usr/bin/env python3
"""Construct/validate a single-gitlink Mesh bump without touching the checkout."""
import argparse
import os
import re
import subprocess
import sys
import tempfile

HEX = re.compile(r"^[0-9a-f]{40}$")
GITLINK = "vendor/mesh"


def git(*args, env=None):
    return subprocess.check_output(["git", *args], text=True, env=env).strip()


def exact_sha(value):
    if not HEX.fullmatch(value):
        raise ValueError(f"Expected full Git SHA, got {value!r}")
    return value


def pin(commit):
    entry = git("ls-tree", commit, "--", GITLINK)
    match = re.fullmatch(r"160000 commit ([0-9a-f]{40})\tvendor/mesh", entry)
    if not match:
        raise ValueError(f"{commit} does not contain an exact Mesh gitlink")
    return match.group(1)


def validates(base, head, upstream):
    base, head, upstream = map(exact_sha, (base, head, upstream))
    if git("rev-list", "--parents", "-n", "1", head).split() != [head, base]:
        raise ValueError("Bump head must be a single direct child of the tested base")
    if git("diff-tree", "-r", "--no-commit-id", "--name-status", base, head) != f"M\t{GITLINK}":
        raise ValueError("A scheduled bump must modify only the Mesh gitlink")
    if pin(head) != upstream or pin(base) == upstream:
        raise ValueError("Bump source does not match the requested new Mesh pin")


def candidate(base, upstream):
    base, upstream = map(exact_sha, (base, upstream))
    if pin(base) == upstream:
        raise ValueError("The base already records the requested pin")
    # A disposable index is sufficient; there's no need to clone or check out
    # the submodule just to write its Git object ID into a parent tree.
    with tempfile.TemporaryDirectory(prefix="bind-mesh-pin-") as temp:
        env = dict(os.environ, GIT_INDEX_FILE=os.path.join(temp, "index"))
        git("read-tree", base, env=env)
        git("update-index", "--cacheinfo", f"160000,{upstream},{GITLINK}", env=env)
        tree = git("write-tree", env=env)
        head = git("commit-tree", tree, "-p", base, "-m", f"chore: bump Mesh to {upstream}", env=env)
    validates(base, head, upstream)
    return head


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(dest="action", required=True)
    create = sub.add_parser("candidate")
    create.add_argument("base")
    create.add_argument("upstream")
    verify = sub.add_parser("validate")
    verify.add_argument("base")
    verify.add_argument("head")
    verify.add_argument("upstream")
    args = parser.parse_args()
    try:
        if args.action == "candidate":
            print(candidate(args.base, args.upstream))
        else:
            validates(args.base, args.head, args.upstream)
    except (ValueError, subprocess.CalledProcessError) as exc:
        print(f"Mesh bump: {exc}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
