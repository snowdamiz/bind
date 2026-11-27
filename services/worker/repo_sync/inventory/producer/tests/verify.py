#!/usr/bin/env python3
"""Exercise the coverage producer with commit-pinned loopback and PostgreSQL."""

from contextlib import contextmanager
from hashlib import sha256
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import os
from pathlib import Path
import runpy
import shutil
import subprocess
from tempfile import TemporaryDirectory
from threading import Thread
from urllib.parse import quote


HERE = Path(__file__).resolve().parent
INVENTORY = runpy.run_path(str(HERE.parents[1] / "tests/verify.py"))
ROOT, DB, OWNER, NS = (INVENTORY[key] for key in ("ROOT", "DB", "OWNER", "NS"))
Q = INVENTORY["Q"]
SCOPE = INVENTORY["RUNS"]
CHECKOUT = runpy.run_path(str(ROOT / "lib/github_app/incremental/tests/verify.py"))
HEAD, TREE = "a" * 40, "b" * 40
COMMIT = f"/git/commits/{HEAD}"
TREE_PATH = f"/git/trees/{TREE}"
RECURSIVE = f"{TREE_PATH}?recursive=1"


def contents_target(path):
    return f"/contents/{quote(path, safe='/')}?ref={HEAD}"


def canonical_rows(entries):
    rows = []
    for entry in entries:
        path_hash = sha256(entry["path"].encode()).hexdigest()
        disposition = entry["reason"] if "reason" in entry else f"{entry['blob_sha']}:{entry['byte_size']}"
        rows.append(f"{path_hash}:{disposition}\n")
    return "".join(rows)


def fixture():
    retained = {
        "0-cached.js": b"console.log('cache');\r\n",
        "A.ts": b"console.log('upper');\r\n",
        "a.ts": b"console.log('pinned');\n",
        "empty.js": b"",
        "src-.ts": b"// before src/\n",
        "src/at-limit.ts": ("é" * 2000 + "\r\n").encode(),
        "src/at-size.ts": b"// byte limit!\n" * 34952 + b"// final",
        "src/final-cr.ts": ("e" * 2000 + "\r").encode(),
        "src/nested/a:b.js": b"// colon within a subtree\n",
        "src/nested/space ?#%é\nquote'.tsx": b"// pinned under a nested tree\n",
        "tsconfig.json": b"{}" + b" " * (1048576 - 2),
        "\ue000.ts": b"// private use comes first\n",
        "\U0001d11e.ts": b"// supplementary scalar comes second\n",
    }
    assert len(retained["src/at-size.ts"]) == 524288
    overlong = {
        "src/double-cr.ts": ("é" * 2000 + "\r\r\n").encode(),
        "src/long-line.ts": ("short\n" + "🎶" * 2001 + "\r\n").encode(),
        "src/no-cr.ts": ("é" * 2001).encode(),
    }
    entries, expected = [], []
    for path, data in (retained | overlong).items():
        blob = CHECKOUT["blob_sha"](data)
        mode = "100755" if path == "a.ts" else "100644"
        entries.append(dict(path=path, sha=blob, mode=mode, type="blob", size=len(data)))
        expected.append(
            dict(path=path, reason="line_too_long") if path in overlong
            else dict(path=path, blob_sha=blob, byte_size=len(data))
        )
    for path, size, reason in (
        (".ts", 5, "unsupported_path"),
        ("Package.swift", 524289, "file_too_large"),
        ("package.json", 1048577, "file_too_large"),
        ("src/large.ts", 524289, "file_too_large"),
        ("Node_Modules/pkg/tsconfig.json", 1048577, "ignored_directory"),
        ("src/unknown.TS", 5, "unsupported_path"),
    ):
        entries.append(dict(path=path, sha="c" * 40, mode="100644", type="blob", size=size))
        expected.append(dict(path=path, reason=reason))
    for path, mode, type_, reason in (
        ("linked.ts", "120000", "blob", "non_regular"),
        ("module.swift", "160000", "commit", "non_regular"),
        ("Node_Modules/link.ts", "120000", "blob", "ignored_directory"),
        ("shortcut.txt", "120000", "blob", "unsupported_path"),
    ):
        entries.append(dict(path=path, sha="d" * 40, mode=mode, type=type_))
        expected.append(dict(path=path, reason=reason))
    directories = sorted({str(parent) for entry in entries
                          for parent in Path(entry["path"]).parents if str(parent) != "."})
    for number, path in enumerate(directories, 1):
        entries.append(dict(path=path, sha=f"{number:040x}", mode="040000", type="tree"))
    return retained, overlong, entries, sorted(expected, key=lambda entry: entry["path"].encode())


def tree_reply(entries, oid=TREE, *, truncated=False):
    return 200, dict(sha=oid, truncated=truncated, tree=entries)


@contextmanager
def loopback(replies):
    requests = []
    unexpected = []

    class Handler(BaseHTTPRequestHandler):
        def do_GET(self):
            requests.append(self.path)
            if self.path not in replies:
                unexpected.append(self.path)
            status, payload = replies.get(self.path, (418, {}))
            data = json.dumps(payload).encode()
            self.send_response(status)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            self.wfile.write(data)

        def log_message(self, *_):
            pass

    with ThreadingHTTPServer(("127.0.0.1", 0), Handler) as server:
        thread = Thread(target=server.serve_forever)
        thread.start()
        try:
            yield f"http://127.0.0.1:{server.server_port}", requests
        except AssertionError as error:
            if unexpected:
                error.add_note(f"Unexpected loopback GETs: {unexpected!r}")
            raise
        finally:
            server.shutdown()
            thread.join()


class Producer:
    def __init__(self, work, origin):
        self.binary = work / "producer-gate"
        self.tree_path = work / "tree.json"
        self.slices_path = work / "slices.json"
        self.env = dict(os.environ, GATE_CACHE=str(work / "checkouts"), GATE_ORIGIN=origin,
                        GATE_HEAD=HEAD, GATE_CONTEXT="", NO_PROXY="127.0.0.1", no_proxy="127.0.0.1")

    def run(self, command, *args, error=None, **env):
        result = subprocess.run(
            [self.binary, command, *map(str, args)], env=self.env | env, capture_output=True,
            text=True, timeout=20,
        )
        if error:
            assert result.returncode == 1 and error in result.stderr and not result.stdout, result
            return None
        assert result.returncode == 0 and not result.stderr, result
        return json.loads(result.stdout)

    def tree(self, command, *args, error=None):
        result = self.run(command, *args, error=error)
        if result is not None:
            self.tree_path.write_text(json.dumps(result))
        return result

    def page(self, start, size, **env):
        return self.run("page", self.tree_path, start, size, **env)

    def finish(self, pages, command="finish", **env):
        self.slices_path.write_text(json.dumps(dict(pages=pages)))
        return self.run(command, self.tree_path, self.slices_path, **env)


def collect_pages(producer, expected, max_entries, prior=(), **env):
    pages = list(prior)
    start = sum(page["entry_count"] for page in pages)
    while start < len(expected):
        page = producer.page(start, max_entries, **env)
        count = page["entry_count"]
        assert page["start"] == start and 1 <= count <= max_entries
        confirmed = expected[start:start + count]
        rows = canonical_rows(confirmed)
        assert page["rows"] == rows
        assert page["digest"] == sha256(rows.encode("ascii")).hexdigest()
        assert page["total_bytes"] == sum(entry.get("byte_size", 0) for entry in confirmed)
        pages.append(page)
        start += count
    assert start == len(expected)
    return pages


def retry_inventory(gate, context):
    first = json.loads(context)
    job = Q(first["id"])
    gate.db.query(f"UPDATE mesh_jobs.jobs SET lease_expires_at_ms = mesh_jobs.now_ms() - 1 WHERE id = {job}")
    gate.db.query(f"SELECT mesh_jobs.recover('{NS}', 10, '[\"github\"]')", OWNER)
    gate.db.query(f"""
        SELECT pg_sleep(greatest(scheduled_at_ms - mesh_jobs.now_ms(), 0) / 1000.0)
        FROM mesh_jobs.jobs WHERE namespace = '{NS}' AND id = {job}
    """, OWNER)
    context = gate.claim()
    retry = json.loads(context)
    assert retry["id"] == first["id"] and retry["attempt"] > first["attempt"]
    assert retry["effect_key"] == first["effect_key"]
    return context


def verify_walk(producer, replies, requests, entries):
    replies[RECURSIVE] = tree_reply([dict(path="phantom.ts")], truncated=True)
    tree = producer.tree("start")
    assert requests == [COMMIT, RECURSIVE]
    assert tree["root_sha"] == TREE and len(tree["pending"]) == 1 and tree["leaves"] == []
    producer.page(0, 1, error="requires a complete Git tree")
    producer.finish([], error="requires a complete Git tree")

    directory_oids = {"": TREE} | {row["path"]: row["sha"] for row in entries if row["type"] == "tree"}
    for directory, oid in directory_oids.items():
        children = [dict(row, path=Path(row["path"]).name) for row in reversed(entries)
                    if str(Path(row["path"]).parent) == (directory or ".")]
        replies[f"/git/trees/{oid}"] = tree_reply(children, oid)
    root_reply = replies[TREE_PATH]
    replies[TREE_PATH] = tree_reply([], truncated=True)
    producer.tree("advance", producer.tree_path, 1, error="direct Git tree is truncated")
    replies[TREE_PATH] = root_reply

    requests.clear()
    while tree["pending"]:
        target = f"/git/trees/{tree['pending'][0]['sha']}"
        previous = len(requests)
        tree = producer.tree("advance", producer.tree_path, 1)
        assert requests[previous:] == [target]
        if tree["pending"]:
            producer.finish([], error="requires a complete Git tree")
    assert len(requests) == len(directory_oids)
    assert tree["directory_count"] == len(directory_oids) - 1
    assert tree["installation_id"] == SCOPE["INSTALL"] and tree["repository_id"] == SCOPE["REPO"]
    return tree


def verify_producer(work, gate):
    run = gate.next("observe-producer", HEAD)
    revision = run["revision"]
    authority = gate.env(GATE_REVISION=str(revision), GATE_CONTEXT=gate.phase(revision))
    retained, overlong, entries, expected = fixture()
    fetched = retained | overlong
    checkout = work / "checkouts" / str(SCOPE["REPO"]) / HEAD
    checkout.mkdir(parents=True)
    (checkout / "0-cached.js").write_bytes(fetched.pop("0-cached.js"))
    (checkout / "empty.js").write_bytes(fetched.pop("empty.js"))
    (checkout / "src").mkdir()
    (checkout / "src/final-cr.ts").write_bytes(b"x" * len(fetched["src/final-cr.ts"]))
    replies = {COMMIT: (200, dict(sha=HEAD, tree=dict(sha=TREE)))}
    replies.update({contents_target(path): (200, CHECKOUT["contents"](path, data))
                    for path, data in fetched.items()})
    expected_fetches = [contents_target(row["path"]) for row in expected if row["path"] in fetched]

    with loopback(replies) as (origin, requests):
        producer = Producer(work, origin)
        direct = verify_walk(producer, replies, requests, entries)
        assert [row["path"] for row in direct["leaves"]] == [row["path"] for row in expected]
        requests.clear()
        producer.page(0, 1, GATE_HEAD="e" * 40, error="checkout does not match the Git tree commit")
        assert not requests

        path = contents_target("A.ts")
        exact = replies[path]
        for reply, error in [
            ((404, {}), "HTTP 404"),
            ((200, CHECKOUT["contents"]("A.ts", b"z" * len(retained["A.ts"]),
                                        sha=CHECKOUT["blob_sha"](retained["A.ts"]))),
             "does not match the commit inventory"),
        ]:
            replies[path] = reply
            requests.clear()
            producer.page(0, 200, error=error, **authority)
            assert requests == [path]
            producer.finish([], "seal", error="do not cover the Git tree", **authority)
            assert gate.inventory("read", revision) is None
            assert gate.db.query(
                f"SELECT count(*) FROM public.repo_sync_inventory_entries WHERE revision = {revision}"
            ) == "0"
        replies[path] = exact
        print("PASS missing and same-length forged bytes leave the inventory unsealed", flush=True)

        requests.clear()
        first = collect_pages(producer, expected[:4], 4, **authority)
        authority["GATE_CONTEXT"] = retry_inventory(gate, authority["GATE_CONTEXT"])
        pages = collect_pages(producer, expected, 4, prior=first, **authority)
        assert requests == expected_fetches
        assert len(pages) > 1
        producer.finish(pages[:-1], "seal", error="do not cover the Git tree", **authority)
        producer.finish(pages[::-1], error="invalid repo.sync coverage slice")
        producer.finish([pages[0] | {"rows": ""}, *pages[1:]], error="invalid repo.sync coverage slice")
        sealed = producer.finish(pages, "seal", **authority)
        assert sealed == INVENTORY["seal_for"](run, expected, 1)
        assert gate.inventory("read", revision) == sealed
        persisted = gate.inventory("page", revision, sealed["inventory_digest"], 0)
        assert [row["path"] for row in persisted] == [entry["path"] for entry in expected]
        assert next(row for row in persisted if row["path"] == "tsconfig.json") == dict(
            ordinal=next(i for i, row in enumerate(expected, 1) if row["path"] == "tsconfig.json"),
            path="tsconfig.json", blob_sha=CHECKOUT["blob_sha"](retained["tsconfig.json"]),
            byte_size=1048576, kind="context", reason=None, chunk_no=None,
        )
        assert "tsconfig.json" not in [row["path"] for row in
                                       gate.inventory("chunk", revision, sealed["inventory_digest"], 1)]
        print("PASS exact PostgreSQL receipt across Jobs lease recovery, UTF-8 ordinals and source/auxiliary limits",
              flush=True)

        replies[RECURSIVE] = tree_reply(list(reversed(entries)))
        requests.clear()
        assert producer.tree("start") == direct
        assert requests == [COMMIT, RECURSIVE]
        requests.clear()
        alternate = collect_pages(producer, expected, 200)
        assert requests == expected_fetches and len(alternate) == 1
        assert producer.finish(alternate) == producer.finish(pages) == dict(
            entry_count=sealed["entry_count"], total_bytes=sealed["total_bytes"], digest=sealed["coverage_digest"],
        )
        print("PASS fresh Mesh processes reproduce one digest across page sizes and both tree walks", flush=True)

        replies[RECURSIVE] = tree_reply([])
        assert producer.tree("start")["leaves"] == []
        assert producer.finish([]) == dict(entry_count=0, total_bytes=0, digest=sha256(b"").hexdigest())


def main():
    with TemporaryDirectory(prefix="bind-coverage-producer-") as temp:
        work = Path(temp)
        ignore = shutil.ignore_patterns(".mesh", ".build", "build", "mesh.lock", "__pycache__")
        for package in ("services/worker/repo_sync", "lib/github_app/incremental", "lib/record"):
            shutil.copytree(ROOT / package, work / package, ignore=ignore)
        subprocess.run([work / "lib/github_app/incremental/blob/build-native.sh"], check=True, timeout=90)
        staged = work / "services/worker/repo_sync"
        compiler = os.environ.get("MESHC", "meshc")
        for project, name in (
            ("tests/run", "runs"), ("inventory/tests/driver", "inventory-gate"),
            ("inventory/producer/tests/driver", "producer-gate"),
        ):
            subprocess.run([compiler, "build", staged / project, "--output", work / name],
                           check=True, timeout=120)
        with DB["POSTGRES"](work) as db:
            version = db.query("SHOW server_version", database="postgres")
            assert version.startswith("17."), version
            INVENTORY["migrate"](db)
            gate = INVENTORY["Gate"](db, work / "runs", work / "inventory-gate")
            assert gate.call("migrate") == "migrated"
            db.query(f"INSERT INTO mesh_jobs.queues (namespace, name, concurrency) VALUES ('{NS}', 'github', 40)",
                     OWNER)
            verify_producer(work, gate)
            print(f"PASS coverage producer on PostgreSQL {version}", flush=True)


if __name__ == "__main__":
    main()
