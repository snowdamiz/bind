#!/usr/bin/env python3
"""Construct/validate a single-gitlink Mesh bump without touching the checkout."""
import argparse
import json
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


def active_bump(pulls):
    """Find the one outstanding D19 candidate, including manually opened pins."""
    # The caller requests up to 100 open PRs. A full page is not proof of
    # completeness. Fail closed rather than opening a potentially second bump.
    if not isinstance(pulls, list) or len(pulls) >= 100:
        raise ValueError("Cannot establish the complete active bump inventory")
    active = []
    for pull in pulls:
        files = pull["files"]
        if not isinstance(files, list):
            raise ValueError("Missing PR file inventory")
        if pull["headRefName"].startswith("automation/mesh-pin/") or (
            [file["path"] for file in files] == [GITLINK]
        ):
            number = pull["number"]
            if type(number) is not int or number <= 0:
                raise ValueError("Invalid bump PR number")
            active.append((number, exact_sha(pull["headRefOid"])))
    if len(active) > 1:
        raise ValueError("Multiple active Mesh bump PRs; reconcile before proceeding")
    return active[0] if active else None


def validates_pr(base, head, number, metadata):
    """Bind forge PR metadata to both live Git refs, not merely branch names."""
    base, head = map(exact_sha, (base, head))
    if not number.isdecimal() or int(number) <= 0:
        raise ValueError("Invalid bump PR number")
    expected = {"number": int(number), "state": "OPEN", "headRefOid": head,
                "baseRefName": "main", "baseRefOid": base}
    if not isinstance(metadata, dict) or type(metadata.get("number")) is not int or metadata != expected:
        raise ValueError(f"PR metadata does not identify the exact tested base and head: expected {expected}, got {metadata}")
    main_ref, pull_ref = "refs/heads/main", f"refs/pull/{number}/head"
    advertised = git("ls-remote", "--refs", "origin", main_ref, pull_ref).splitlines()
    if sorted(advertised) != sorted([f"{base}\t{main_ref}", f"{head}\t{pull_ref}"]):
        raise ValueError("Live Git main or PR head differs from the exact tested base/head")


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
    sub.add_parser("active")
    pr = sub.add_parser("validate-pr")
    pr.add_argument("base")
    pr.add_argument("head")
    pr.add_argument("number")
    args = parser.parse_args()
    try:
        if args.action == "candidate":
            print(candidate(args.base, args.upstream))
        elif args.action == "validate":
            validates(args.base, args.head, args.upstream)
        elif args.action == "validate-pr":
            validates_pr(args.base, args.head, args.number, json.load(sys.stdin))
        else:
            active = active_bump(json.load(sys.stdin))
            if active:
                print(*active)
    except (ValueError, KeyError, TypeError, subprocess.CalledProcessError) as exc:
        print(f"Mesh bump: {exc}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
