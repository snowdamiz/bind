#!/usr/bin/env python3
"""Exercise the native repo.sync reader against HTTP loopback and disposable PostgreSQL."""
import json
import os
from pathlib import Path
import runpy
import shutil
import subprocess
import tempfile


HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[4]
DRIFT_FIXTURE = runpy.run_path(str(ROOT / "services/worker/drift/github/tests/verify.py"))
POSTGRES = DRIFT_FIXTURE["POSTGRES"]
LOOPBACK = DRIFT_FIXTURE["loopback"]
reply = DRIFT_FIXTURE["reply"]
MIGRATION = ROOT / "db/migrations/postgres/20261127001700_github_budget.up.sql"
NOW = 1_800_000_000_000
RESET = NOW + 1_800_000
INSTALLATION = 9007199254740993
REPO = 9007199254740995
META = f"/repositories/{REPO}"
BRANCH = f"{META}/git/ref/heads/main"
SHA = "b" * 40


def repository(**fields):
    return dict(id=REPO, full_name="Current-Owner/Renamed.repo", default_branch="main",
                private=True, archived=False, disabled=False) | fields


def reference(git_ref="refs/heads/main", **object_fields):
    return {"ref": git_ref, "object": dict(type="commit", sha=SHA) | object_fields}


def checked_case(binary, db, server, replies, *, output=None, error=None, **settings):
    server.calls = []
    server.replies = replies
    env = {**os.environ, "FIXTURE_ORIGIN": f"http://127.0.0.1:{server.server_port}",
           "FIXTURE_DB": db.url("bind_worker", "bind_test"), "FIXTURE_REF": "refs/heads/main",
           "FIXTURE_WRONG_INSTALLATION": "0", "FIXTURE_LOOSE_LIMIT": "0",
           "NO_PROXY": "127.0.0.1", "no_proxy": "127.0.0.1", **settings}
    result = subprocess.run([binary], env=env, capture_output=True, text=True, timeout=20)
    expected_calls = [item[0] for item in replies]
    assert server.calls == expected_calls, (result, server.calls, expected_calls)
    if error is None:
        assert (result.returncode, result.stdout.strip(), result.stderr) == (0, output, ""), result
    else:
        assert result.returncode != 0 and error in result.stderr and result.stdout == "", result


def verify_heads(binary, db, server):
    expected = f"HEAD {INSTALLATION} {REPO} Current-Owner/Renamed.repo"
    checked_case(binary, db, server, [reply(META, repository()), reply(BRANCH, reference())],
                 output=f"{expected} refs/heads/main refs/heads/main {SHA} private")
    tracked = "refs/heads/release/v2%+é#1"
    path = f"{META}/git/ref/heads/release/v2%25%2B%C3%A9%231"
    changed = "c" * 40
    checked_case(binary, db, server, [reply(META, repository(default_branch="trunk", private=False)),
                                     reply(path, reference(tracked, sha=changed))],
                 output=f"{expected} refs/heads/trunk {tracked} {changed} public", FIXTURE_REF=tracked)
    print("PASS current name and wide numeric scope, exact default and release refs, encoded bytes, provider SHA", flush=True)


def verify_unsafe_responses(binary, db, server):
    for invalid in ("main", "refs/tags/main", "refs/heads/", "refs/heads/a//b", "refs/heads/../a",
                    "refs/heads/a/.git", "refs/heads/a.lock/b", "refs/heads/a?query", "refs/heads/a\\b",
                    "refs/heads/a\x7fb", "refs/heads/" + "é" * 508):
        checked_case(binary, db, server, [], error="invalid GitHub repo sync target", FIXTURE_REF=invalid)
    checked_case(binary, db, server, [], error="invalid GitHub repo sync target", FIXTURE_WRONG_INSTALLATION="1")

    duplicate_id = json.dumps(repository()).replace(f'"id": {REPO}', f'"id": {REPO}, "id": {REPO}')
    metadata_cases = [
        (repository(id=REPO + 1), "repository ID mismatch"),
        (repository(id=str(REPO)), "repository ID mismatch"),
        (repository(id=float(REPO)), "repository ID mismatch"),
        (json.dumps(repository()).replace(f'"id": {REPO}', f'"id": {REPO}e0').encode(),
         "repository ID mismatch"),
        (duplicate_id.encode(), "duplicate GitHub repo sync field id"),
        (repository(full_name="attacker/../project"), "name or default branch"),
        (repository(full_name="team/."), "name or default branch"),
        (repository(default_branch="x//y"), "name or default branch"),
        (repository(archived="false"), "repository metadata"),
        ({}, "repo sync field id"),
        (b'{"id":', "repo sync JSON"),
        (b'"\xff"', "repo sync UTF-8"),
    ]
    for body, error in metadata_cases:
        checked_case(binary, db, server, [reply(META, body)], error=error)

    bad_branch = [
        (reference("refs/heads/main-old"), "branch ref mismatch"),
        (reference("refs/tags/main"), "branch ref mismatch"),
        (reference("refs/heads/Main"), "branch ref mismatch"),
        (reference(type="tag"), "branch commit"),
        (reference(sha="0" * 40), "branch commit"),
        (reference(sha="B" * 40), "branch commit"),
        (reference(sha=SHA[:39]), "branch commit"),
        ([reference()], "repo sync object"),
        (b'{"ref":"refs/heads/main","object":{"type":"commit","sha":"bad","sha":"' + SHA.encode() + b'"}}',
         "duplicate GitHub repo sync field sha"),
    ]
    metadata = reply(META, repository())
    for body, error in bad_branch:
        checked_case(binary, db, server, [metadata, reply(BRANCH, body)], error=error)
    for prefix, path, limit in (([], META, 262144), ([metadata], BRANCH, 32768)):
        checked_case(binary, db, server, [*prefix, reply(path, b" " * (limit + 1))], error="transport failed")
        checked_case(binary, db, server, [*prefix, reply(path, b" " * (limit + 1))],
                     error="exceeds byte limit", FIXTURE_LOOSE_LIMIT="1")
        checked_case(binary, db, server, [*prefix, reply(path, {}, 302, Location="/redirect-trap")], error="HTTP 302")
        checked_case(binary, db, server, [*prefix, reply(path, {}, 304)], error="HTTP 304")
    print("PASS invalid targets and inconsistent, malformed, oversized, and redirected responses fail closed", flush=True)


def verify_unavailable(binary, db, server):
    metadata = reply(META, repository())
    cases = [
        ([reply(META, repository(archived=True))], "ARCHIVED"),
        ([reply(META, repository(disabled=True))], "DISABLED"),
        ([reply(META, {}, 404)], "REPOSITORY NOT FOUND"),
        ([metadata, reply(BRANCH, {}, 404)], "BRANCH UNAVAILABLE 404"),
        ([metadata, reply(BRANCH, {}, 409)], "BRANCH UNAVAILABLE 409"),
        ([reply(META, {}, 401)], "ACCESS UNCERTAIN"),
    ]
    for replies, output in cases:
        checked_case(binary, db, server, replies, output=output)
    for prefix, path, status, message, headers, deadline in (
        ([], META, 403, "This installation has been suspended", {}, NOW + 240_000),
        ([metadata], BRANCH, 429, "secondary rate limit", {"Retry-After": 17}, NOW + 17_000),
        ([metadata], BRANCH, 403, "API rate limit exceeded", {"X-RateLimit-Reset": RESET // 1000}, RESET),
    ):
        db.query("TRUNCATE github_budget")
        checked_case(binary, db, server, [*prefix, reply(path, {"message": message}, status, **headers)],
                     output=f"RESCHEDULE {deadline}")
        checked_case(binary, db, server, [], output=f"RESCHEDULE {deadline}")
    db.query("TRUNCATE github_budget")
    checked_case(binary, db, server, [reply(META, repository(), **{
        "X-RateLimit-Remaining": 1000, "X-RateLimit-Reset": RESET // 1000,
    })], output=f"RESCHEDULE {RESET}")
    print("PASS typed unavailable outcomes, persisted 403/429 deadlines, and background budget floor", flush=True)


def main():
    with tempfile.TemporaryDirectory(prefix="bind-repo-sync-github-") as temp:
        work = Path(temp).resolve()
        for directory in ("lib/record", "lib/github_app/incremental", "services/worker/repo_maintenance",
                          "services/worker/repo_sync/github"):
            shutil.copytree(ROOT / directory, work / directory,
                            ignore=shutil.ignore_patterns(".build", "__pycache__"))
        subprocess.run([work / "services/worker/repo_maintenance/build-native.sh"], check=True, timeout=30)
        subprocess.run([work / "lib/github_app/incremental/blob/build-native.sh"], check=True, timeout=90)
        binary = work / "fixture"
        subprocess.run([os.environ.get("MESHC", "meshc"), "build", work / HERE.relative_to(ROOT) / "driver",
                        "--output", binary], cwd=work, check=True, timeout=90)
        with POSTGRES(work) as db, LOOPBACK() as server:
            db.query("CREATE ROLE bind_worker LOGIN", database="postgres")
            db.query("CREATE DATABASE bind_test", database="postgres")
            db.query(MIGRATION.read_text())
            verify_heads(binary, db, server)
            verify_unsafe_responses(binary, db, server)
            verify_unavailable(binary, db, server)


if __name__ == "__main__":
    main()
