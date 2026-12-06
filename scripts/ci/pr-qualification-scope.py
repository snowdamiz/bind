#!/usr/bin/env python3
"""Classify the exact Git merge and PR-head changes using reviewed input scopes."""
import json
import os
from pathlib import Path
import re
import subprocess
import sys
from enum import IntEnum
from typing import NamedTuple


WORKFLOWS = (".github/workflows/mesh-laws.yml", ".github/workflows/parser-differential.yml")
PARSER_ROOTS = ("lib/parser", "lib/parser_sql", "lib/record")
PARSER_INPUTS = (*PARSER_ROOTS, "evals/parser-diff")
PARSER_MANIFESTS = {
    "lib/parser/mesh.toml": "d4bf4553097af5a456fd670e5604a542e6fc7aa5",
    "lib/parser/tests/consumer/mesh.toml": "a76abc932284b9f02d5015f167e009d128f31c3d",
    "lib/parser_sql/mesh.toml": "34478cce07a81527cee34b8d7360492a8d7eb393",
    "lib/parser_sql/tests/clickhouse/mesh.toml": "f357259a69fc3d7d295fb7df64d72587d4587ec9",
    "lib/record/mesh.toml": "f6f6084ba8cc7eaa746814237ae3cf2788c8dcd7",
}
LIGHT_FILES = {"README.md", "docs/brand.md", "docs/plan/21-task-breakdown.md", "web/README.md",
         "web/site/CREDITS.md", "web/index.html"}
WEB_ROOTS = (
    "web/src", "web/design", "web/site/src", "web/e2e", "web/site/e2e",
    "web/fixture", "web/public", "web/site/public",
)
DB_TEST_ROOTS = ("db/tests/migrations", "tests/migrations")
MESH_ROOTS = (
    "lib/github_app", "lib/health", "lib/indexing", "lib/magiclink", "lib/oauth",
    "lib/objectstore", "lib/otlp_retry", "lib/projects", "lib/query", "lib/redact",
    "lib/session", "services/api", "services/gateway", "services/loader",
    "services/worker", "templates", "evals/grouping", "evals/gates/jobs",
    "evals/gates/compression", "evals/gates/postgres", "evals/gates/objectstore",
)
MESH_SUFFIXES = {".mpl", ".law", ".md", ".json", ".txt", ".py", ".mjs", ".sql"}
WEB_SUFFIXES = {".ts", ".tsx", ".js", ".css", ".svg", ".astro", ".html", ".md",
                ".png", ".jpg", ".jpeg", ".webp", ".ico", ".woff", ".woff2"}
PARSER_SUFFIXES = MESH_SUFFIXES | {".toml"}
CONTROL_FILES = {"AGENTS.md", "CODEOWNERS", "package.json", "package-lock.json",
                 "npm-shrinkwrap.json", "composer.json", "requirements.txt"}
SHA = re.compile(r"[0-9a-f]{40}")
PATH = re.compile(r"[A-Za-z0-9_./-]+")


class Impact(IntEnum):
    LIGHT = 0
    MESH = 1
    PARSER = 2
    CRITICAL = 3


class Scope(NamedTuple):
    tier: str
    fuzz_seconds: int
    reason: str


def full(reason):
    return Scope("full", 600, reason)


def git(*args):
    return subprocess.check_output(["git", "--no-replace-objects", *args])


def under(path, roots):
    return any(path.startswith(root + "/") for root in roots)


def impact(path):
    if not PATH.fullmatch(path) or any(part.startswith(".") for part in path.split("/")):
        return Impact.CRITICAL
    name = Path(path).name
    if name in CONTROL_FILES or ".config." in name:
        return Impact.CRITICAL
    suffix = Path(path).suffix
    if path in LIGHT_FILES or (under(path, ("docs/gates",)) and suffix == ".md"):
        return Impact.LIGHT
    if under(path, WEB_ROOTS) and suffix in WEB_SUFFIXES:
        return Impact.LIGHT
    if re.fullmatch(r"db/migrations/postgres/[0-9]{14}_[a-z0-9_]+\.(up|down)\.sql", path):
        return Impact.LIGHT
    if re.fullmatch(r"db/migrations/clickhouse/[0-9]{14}_[a-z0-9_]+\.sql", path):
        return Impact.LIGHT
    if under(path, DB_TEST_ROOTS) and suffix in {".sql", ".py", ".json", ".md"}:
        return Impact.LIGHT
    if under(path, MESH_ROOTS) and (suffix in MESH_SUFFIXES or name == "mesh.toml"):
        return Impact.MESH
    if under(path, PARSER_INPUTS) and suffix in PARSER_SUFFIXES:
        return Impact.PARSER
    return Impact.CRITICAL


def paths_changed(before, after):
    raw = git("diff", "--raw", "-z", "--no-renames", "--no-abbrev", "--no-ext-diff",
              "--ignore-submodules=none", "--no-relative", before, after, "--")
    if not raw or not raw.endswith(b"\0"):
        raise ValueError("empty-diff")
    fields = raw[:-1].split(b"\0")
    if len(fields) % 2:
        raise ValueError("ambiguous-diff")
    for record, path in zip(fields[::2], fields[1::2]):
        old, new, old_sha, new_sha, status = record.decode("ascii").split(" ")
        modes = {"A": (":000000", "100644"), "D": (":100644", "000000"),
                 "M": (":100644", "100644")}
        if modes.get(status) != (old, new) or not SHA.fullmatch(old_sha) or not SHA.fullmatch(new_sha):
            yield Impact.CRITICAL
        else:
            yield impact(path.decode("ascii"))


def parser_contract(commit):
    # The reviewed manifests enumerate the closure: record, parser, SQL, and
    # their two nested fixtures. Unknown manifests or locks invalidate it.
    seen = {}
    if git("ls-tree", "-z", commit, "--", "mesh.toml", "mesh.lock", "lib/mesh.toml", "lib/mesh.lock",
           "evals/mesh.toml", "evals/mesh.lock"):
        return False
    for row in git("ls-tree", "-r", "-z", commit, "--", *PARSER_INPUTS).split(b"\0"):
        if not row:
            continue
        entry, path = row.decode("ascii").split("\t", 1)
        mode, kind, blob = entry.split(" ")
        if mode not in ("100644", "100755") or kind != "blob":
            return False
        if Path(path).name in ("mesh.toml", "mesh.lock"):
            seen[path] = blob
    return seen == PARSER_MANIFESTS


def unique_object(pairs):
    result = {}
    for key, value in pairs:
        if key in result:
            raise ValueError("duplicate-event-key")
        result[key] = value
    return result


def log_pr_sha_identity(pr, env):
    try:
        def field(mapping, key):
            if key not in mapping:
                return "missing"
            value = mapping[key]
            if value is None:
                return "null"
            return value if isinstance(value, str) and SHA.fullmatch(value) else "invalid"

        line = ("scope-pr-sha-identity event_base_sha={} event_head_sha={} event_merge_commit_sha={} "
                "scope_base_sha={} github_sha={}\n").format(
            field(pr["base"], "sha"), field(pr["head"], "sha"), field(pr, "merge_commit_sha"),
            field(env, "SCOPE_BASE_SHA"), field(env, "GITHUB_SHA"))
        os.write(2, line.encode("ascii"))
    except Exception:
        # Best-effort diagnostics must not change the decision or exit status.
        pass


def classify(env):
    workflow = env["SCOPE_WORKFLOW"]
    repo = env["GITHUB_REPOSITORY"]
    ref = env["GITHUB_REF"]
    if (workflow not in WORKFLOWS or not re.fullmatch(r"[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+", repo)
            or env["GITHUB_EVENT_NAME"] != "pull_request"
            or env["SCOPE_CHECKOUT_REF"] or env["SCOPE_BASELINE_REF"]
            or env["GITHUB_WORKFLOW_REF"] != f"{repo}/{workflow}@{ref}"):
        return full("not-own-direct-pr")
    event = json.loads(Path(env["GITHUB_EVENT_PATH"]).read_text(), object_pairs_hook=unique_object)
    pr = event["pull_request"]
    number = event["number"]
    if (type(number) is not int or number < 1 or type(pr["number"]) is not int or pr["number"] != number
            or ref != f"refs/pull/{number}/merge"
            or event["action"] not in ("opened", "synchronize", "reopened", "labeled", "unlabeled")
            or pr["base"]["repo"]["full_name"] != repo):
        return full("unverified-pr-metadata")
    labels = pr["labels"]
    if not isinstance(labels, list) or any(not isinstance(label["name"], str) or not label["name"]
                                           for label in labels):
        return full("unverified-pr-labels")
    if any(label["name"].casefold() in {"law-change", "parser-full-qualification"} for label in labels):
        return full("force-label")
    base, head, merge = pr["base"]["sha"], pr["head"]["sha"], env["GITHUB_SHA"]
    log_pr_sha_identity(pr, env)
    if (base != env["SCOPE_BASE_SHA"] or not all(SHA.fullmatch(sha) for sha in (base, head, merge))
            or len({base, head, merge}) != 3 or pr.get("merge_commit_sha", merge) not in (None, merge)):
        return full("unverified-pr-shas")
    if git("rev-parse", "--is-shallow-repository") != b"false\n":
        return full("shallow-history")
    if git("rev-parse", "HEAD").decode().strip() != merge:
        return full("checkout-mismatch")
    parents = git("rev-list", "--parents", "-n", "1", merge).decode().split()
    if parents != [merge, base, head]:
        return full("merge-parent-mismatch")
    ancestors = git("merge-base", "--all", base, head).decode().split()
    if len(ancestors) != 1 or ancestors[0] == head:
        return full("ambiguous-merge-base")
    level = max(*paths_changed(base, merge), *paths_changed(ancestors[0], head))
    if level == Impact.CRITICAL:
        return full("critical-or-unknown-path")
    if not all(parser_contract(commit) for commit in (base, merge, head)):
        return full("unverified-parser-dependency-closure")
    return {
        Impact.LIGHT: Scope("light", 600, "isolated-non-mesh-paths"),
        Impact.MESH: Scope("mesh", 600, "non-parser-mesh-paths"),
        Impact.PARSER: Scope("full", 180, "parser-input-paths"),
    }[level]


if __name__ == "__main__":
    try:
        scope = classify(os.environ)
    except (KeyError, TypeError, AttributeError, ValueError, OSError, subprocess.CalledProcessError):
        scope = full("unverified-git-or-event")
    print("|".join(map(str, scope)))
