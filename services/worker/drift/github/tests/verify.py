#!/usr/bin/env python3
"""Run the compiled drift reader against disposable PostgreSQL and loopback HTTP."""
from contextlib import contextmanager
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import os
from pathlib import Path
import runpy
import shutil
import subprocess
import tempfile
from threading import Thread


HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[4]
POSTGRES = runpy.run_path(str(ROOT / "db/tests/migrations/loader_metadata/verify.py"))["Postgres"]
MIGRATION = ROOT / "db/migrations/postgres/20261127001700_github_budget.up.sql"
NOW = 1_800_000_000_000
RESET = NOW + 1_800_000
INSTALLATION = 9007199254740993
REPO = 9007199254740995
FORK = 9007199254740997
HEAD, BASE, MERGE, NEW_HEAD = (digit * 40 for digit in "abcd")
ROUTE = f"/repositories/{REPO}"
PULL = f"{ROUTE}/pulls/42"
COMPARE = f"{ROUTE}/compare/{BASE}...{HEAD}?per_page=1&page=2"
COMPARE_FIRST_PAGE = COMPARE[:-1] + "1"


def files(page):
    return f"{PULL}/files?per_page=100&page={page}"


def metadata(count, *, head=HEAD, base=BASE, state="open", repo=REPO, number=42, base_ref="main", fork=FORK):
    return dict(number=number, state=state, changed_files=count,
                base=dict(sha=base, ref=base_ref, repo=dict(id=repo, full_name="fixture/project")),
                head=dict(sha=head, ref="changes", repo=None if fork is None else dict(id=fork)))


def compare(base=BASE, merge=MERGE, status="diverged", *, route="/repos/fixture/project", head=HEAD):
    return {"url": f"https://api.github.com{route}/compare/{BASE}...{head}",
            "base_commit": {"sha": base}, "merge_base_commit": {"sha": merge}, "status": status}


def rows(first, count):
    return [dict(filename=f"example/file-{index:04}.ts", status="modified")
            for index in range(first, first + count)]


def links(page, last, *, named=False):
    origin = "https://api.github.com"
    route = "/repos/fixture/project/pulls/42" if named else PULL
    query = "?page={}&per_page=100" if named else "?per_page=100&page={}"
    relations = []
    if page < last:
        relations.extend((("next", page + 1), ("last", last)))
    if page > 1:
        relations.extend((("first", 1), ("prev", page - 1)))
    header = ", ".join(f'<{origin}{route}/files{query.format(target)}>; rel="{relation}"'
                       for relation, target in relations)
    return {"Link": header} if header else {}


class FixtureHandler(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_GET(self):
        server = self.server
        server.calls.append(self.path)
        index = len(server.calls) - 1
        if index >= len(server.replies) or self.path != server.replies[index][0]:
            self.send_error(400)
            return
        _, status, body, headers = server.replies[index]
        encoded = body if isinstance(body, bytes) else json.dumps(body).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(encoded)))
        for name, value in headers.items():
            self.send_header(name, str(value))
        self.end_headers()
        try:
            self.wfile.write(encoded)
        except (BrokenPipeError, ConnectionResetError):
            pass  # The bounded HTTP client can close before reading an oversized body.


@contextmanager
def loopback():
    with ThreadingHTTPServer(("127.0.0.1", 0), FixtureHandler) as server:
        server.daemon_threads = False
        thread = Thread(target=server.serve_forever)
        thread.start()
        try:
            yield server
        finally:
            server.shutdown()
            thread.join()


def reply(path, body, status=200, **headers):
    return path, status, body, headers


def checked_case(binary, db, server, replies, *, output=None, error=None, recheck=False, expected_head=HEAD):
    server.calls = []
    server.replies = replies
    env = {**os.environ, "FIXTURE_ORIGIN": f"http://127.0.0.1:{server.server_port}",
           "FIXTURE_DB": db.url("bind_worker", "bind_test"), "FIXTURE_RECHECK": str(int(recheck)),
           "FIXTURE_EXPECTED_HEAD": expected_head or "", "NO_PROXY": "127.0.0.1", "no_proxy": "127.0.0.1"}
    result = subprocess.run([binary], env=env, capture_output=True, text=True, timeout=30)
    expected_calls = [item[0] for item in replies]
    assert server.calls == expected_calls, (result.returncode, result.stderr, server.calls, expected_calls)
    if error is None:
        assert (result.returncode, result.stdout.splitlines(), result.stderr) == (0, output, ""), result
    else:
        assert result.returncode != 0 and error in result.stderr and result.stdout == "", result


def header(count, merge=MERGE, fork=FORK, base=BASE):
    return f"CURRENT {HEAD} {base} {merge} {fork} {count}"


def verify_files(binary, db, server):
    current = metadata(101)
    first = rows(0, 100)
    first[0] = dict(filename="example/moved.ts", status="renamed", previous_filename="old/path.ts")
    second = [dict(filename="example/removed.ts", status="removed")]
    ordered = ["renamed example/moved.ts old/path.ts", *[f"modified {row['filename']} -" for row in first[1:]],
               "removed example/removed.ts -"]
    page_replies = [reply(PULL, current), reply(COMPARE, compare()),
                    reply(files(1), first, **links(1, 2)), reply(files(2), second, **links(2, 2, named=True))]
    for updated, recheck in ((current, "CURRENT"), (metadata(101, head=NEW_HEAD), "SUPERSEDED"),
                             (metadata(101, state="closed"), "CLOSED"), (metadata(101, base_ref="release"), "CHANGED"),
                             (metadata(101, base=NEW_HEAD), "CHANGED"), (metadata(100), "CHANGED")):
        checked_case(binary, db, server, [*page_replies, reply(PULL, current), reply(PULL, updated)],
                     output=[header(101), *ordered, f"RECHECK {recheck}"], recheck=True)
    for updated, expected in ((metadata(101, head=NEW_HEAD), "SUPERSEDED"),
                              (metadata(101, state="closed"), "CLOSED"),
                              (metadata(101, base_ref="release"), "CHANGED")):
        checked_case(binary, db, server, [*page_replies, reply(PULL, updated)], output=[expected])
    checked_case(binary, db, server, [reply(PULL, metadata(0, state="closed", fork=None))], output=["CLOSED"])
    checked_case(binary, db, server, [reply(PULL, metadata(0, head=NEW_HEAD))], output=["SUPERSEDED"])
    empty = metadata(0)
    for first, merge in ((reply(COMPARE_FIRST_PAGE, {}, 404), "-"),
                         (reply(COMPARE_FIRST_PAGE, compare(merge=HEAD, status="behind")), HEAD)):
        checked_case(binary, db, server, [reply(PULL, empty), reply(COMPARE, {}, 404), first,
                                         reply(files(1), []), reply(PULL, empty)], output=[header(0, merge)])
    equal = metadata(0, base=HEAD)
    checked_case(binary, db, server, [reply(PULL, equal), reply(files(1), []), reply(PULL, equal)],
                 output=[header(0, HEAD, base=HEAD)])
    jobs_head = metadata(0, head=NEW_HEAD, base=NEW_HEAD)
    jobs_pages = [reply(PULL, jobs_head), reply(files(1), [])]
    pinned = f"CURRENT {NEW_HEAD} {NEW_HEAD} {NEW_HEAD} {FORK} 0"
    checked_case(binary, db, server, [*jobs_pages, reply(PULL, jobs_head), reply(PULL, jobs_head)],
                 output=[pinned, "RECHECK CURRENT"], recheck=True, expected_head=None)
    checked_case(binary, db, server, [*jobs_pages, reply(PULL, equal)],
                 output=["SUPERSEDED"], expected_head=None)
    checked_case(binary, db, server, [*jobs_pages, reply(PULL, jobs_head), reply(PULL, equal)],
                 output=[pinned, "RECHECK SUPERSEDED"], recheck=True, expected_head=None)
    checked_case(binary, db, server, [], error="invalid GitHub drift pull identity", expected_head="x" * 40)

    largest = metadata(3000)
    checked_case(binary, db, server, [reply(PULL, largest), reply(COMPARE, compare(BASE, BASE, "ahead")),
                 *[reply(files(page), rows((page - 1) * 100, 100), **links(page, 30)) for page in range(1, 31)],
                 reply(PULL, largest)],
                 output=[header(3000, BASE), *[f"modified {row['filename']} -" for row in rows(0, 3000)]])
    print("PASS 3,000 files across 30 pages, rename, fork identity, and freshness checks", flush=True)


def verify_failures(binary, db, server):
    one, many = metadata(1), metadata(101)
    bad_meta = [
        (metadata(1, repo=REPO + 1), "pull identity mismatch"),
        (metadata(1, number=43), "pull identity mismatch"),
        (metadata(1, state="unknown"), "invalid GitHub drift pull state"),
        (metadata(1, head="x" * 40), "invalid GitHub drift commit SHA"),
        (metadata(1, base="0" * 40), "invalid GitHub drift commit SHA"),
        (metadata(-1), "invalid GitHub drift changed-file count"),
        (metadata(3001), "file count exceeds 3000"),
        (b'{"number":42,"number":43,"base":' + json.dumps(one["base"]).encode() + b"}", "duplicate GitHub drift field"),
        (b"{truncated", "invalid GitHub drift JSON"),
        (b" " * (2 * 1024 * 1024 + 1), "GitHub drift transport failed"),
    ]
    for body, error in bad_meta:
        checked_case(binary, db, server, [reply(PULL, body)], error=error)
    checked_case(binary, db, server, [reply(PULL, {}, 302, Location="/unexpected")], error="GitHub drift HTTP 302")
    incomplete_compare = compare()
    del incomplete_compare["merge_base_commit"]
    for body, error in ((compare(NEW_HEAD), "compare base mismatch"),
                        (compare(route="/repos/fixture/other"), "compare identity mismatch"),
                        (compare(head=NEW_HEAD), "compare identity mismatch"),
                        (compare(merge=BASE), "inconsistent GitHub drift merge base"),
                        (incomplete_compare, "missing GitHub drift field merge_base_commit")):
        checked_case(binary, db, server, [reply(PULL, one), reply(COMPARE, body)], error=error)

    prefix = [reply(PULL, one), reply(COMPARE, compare())]
    for body, error in (({}, "invalid GitHub drift file page"), ([], "incomplete GitHub drift file page"),
                        (rows(0, 101), "incomplete GitHub drift file page"),
                        ([dict(filename="a", status="renamed")], "invalid GitHub drift previous filename"),
                        ([dict(filename="a", status="renamed", previous_filename="../old")], "invalid GitHub drift previous filename"),
                        ([dict(filename="../b", status="modified")], "invalid GitHub drift filename"),
                        ([dict(filename="a", status="future")], "invalid GitHub drift file status"),
                        (b" " * (8 * 1024 * 1024 + 1), "GitHub drift transport failed")):
        checked_case(binary, db, server, [*prefix, reply(files(1), body)], error=error)
    checked_case(binary, db, server, [*prefix, reply(files(1), rows(0, 1), **links(1, 2))],
                 error="inconsistent GitHub drift file link")
    prefix = [reply(PULL, many), reply(COMPARE, compare())]
    cross_repo = links(1, 2)["Link"].replace(str(REPO), str(REPO + 1))
    for page_links, error in (({}, "incomplete GitHub drift file links"),
                              ({"Link": cross_repo}, "inconsistent GitHub drift file link")):
        checked_case(binary, db, server, [*prefix, reply(files(1), rows(0, 100), **page_links)], error=error)
    checked_case(binary, db, server, [*prefix, reply(files(1), rows(0, 100), **links(1, 2)),
                                     reply(files(2), rows(99, 1), **links(2, 2))], error="duplicate GitHub drift filename")
    checked_case(binary, db, server, [reply(PULL, one), reply(COMPARE, compare()), reply(files(1), rows(0, 1)),
                                     reply(PULL, metadata(1, repo=REPO + 1))], error="pull identity mismatch")
    print("PASS malformed, oversized, incomplete, inconsistent, redirected, and wrong-repository responses fail closed", flush=True)


def verify_budget(binary, db, server):
    for status, headers, deadline in ((429, {"Retry-After": 17}, NOW + 17_000),
                                      (403, {"X-RateLimit-Reset": RESET // 1000}, RESET),
                                      (429, {}, NOW + 240_000)):
        db.query("TRUNCATE github_budget")
        checked_case(binary, db, server, [reply(PULL, metadata(1)), reply(COMPARE, compare()),
                                         reply(files(1), {}, status, **headers)], output=[f"RESCHEDULE {deadline}"])
        checked_case(binary, db, server, [], output=[f"RESCHEDULE {deadline}"])
    db.query("TRUNCATE github_budget")
    checked_case(binary, db, server, [reply(PULL, metadata(1), **{
        "X-RateLimit-Remaining": 1000, "X-RateLimit-Reset": RESET // 1000,
    })], output=[f"RESCHEDULE {RESET}"])
    persisted = db.query(f"SELECT remaining, reset_ms FROM github_budget WHERE installation_id = {INSTALLATION}")
    assert persisted == f"1000|{RESET}", persisted
    db.query("TRUNCATE github_budget")
    empty = metadata(0, base=HEAD)
    checked_case(binary, db, server, [reply(PULL, empty), reply(files(1), []), reply(PULL, empty),
                                     reply(PULL, {}, 429, **{"Retry-After": 5})],
                 output=[header(0, HEAD, base=HEAD), f"RECHECK RESCHEDULE {NOW + 5000}"], recheck=True)
    print("PASS existing attempt policy for 403 and 429, persisted retry windows, and the background floor", flush=True)


def build(work):
    for directory in ("lib/record", "lib/github_app/incremental", "services/worker/repo_maintenance",
                      "services/worker/drift/github"):
        shutil.copytree(ROOT / directory, work / directory,
                        ignore=shutil.ignore_patterns(".build", "__pycache__"))
    subprocess.run([work / "services/worker/repo_maintenance/build-native.sh"], check=True, timeout=30)
    subprocess.run([work / "lib/github_app/incremental/blob/build-native.sh"], check=True, timeout=90)
    binary = work / "fixture"
    subprocess.run([os.environ.get("MESHC", "meshc"), "build", work / HERE.relative_to(ROOT) / "driver",
                    "--output", binary], cwd=work, check=True, timeout=90)
    return binary


def main():
    with tempfile.TemporaryDirectory(prefix="bind-drift-github-") as temp:
        work = Path(temp).resolve()
        binary = build(work)
        with POSTGRES(work) as db, loopback() as server:
            db.query("CREATE ROLE bind_worker LOGIN", database="postgres")
            db.query("CREATE DATABASE bind_test", database="postgres")
            db.query(MIGRATION.read_text())
            verify_files(binary, db, server)
            verify_failures(binary, db, server)
            verify_budget(binary, db, server)


if __name__ == "__main__":
    main()
