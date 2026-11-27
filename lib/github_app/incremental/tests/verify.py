#!/usr/bin/env python3
"""Build the Mesh checkout driver and verify the complete loopback request log."""

import base64
import hashlib
import json
import os
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
import shutil
import subprocess
import tempfile
from threading import Thread
from urllib.parse import quote


BASE = "a" * 40
HEAD = "b" * 40
NEXT = "c" * 40
REPOSITORY = "/repos/fixture/project"
COMPARE = f"{REPOSITORY}/compare/{BASE}...{HEAD}"
NEXT_COMPARE = f"{REPOSITORY}/compare/{HEAD}...{NEXT}"
FILES = {
    "src/edit.ts": b"edited\n",
    "src/sp ace?#%é.swift": b"",
    "src/renamed.mjs": b"\x00\x01\xff\\",
}


def blob_sha(data):
    return hashlib.sha1(f"blob {len(data)}\0".encode() + data).hexdigest()


def change(path, status="modified", previous=None):
    row = {"filename": path, "status": status, "sha": blob_sha(FILES.get(path, b""))}
    if previous is not None:
        row["previous_filename"] = previous
    return row


def compare(files, *, base=BASE, head=HEAD, status="ahead", merge_base=None):
    return {
        "status": status,
        "base_commit": {"sha": base},
        "merge_base_commit": {"sha": merge_base or base},
        "commits": [{"sha": head}],
        "files": files,
    }


def contents(path, data, **fields):
    return {
        "path": path,
        "sha": blob_sha(data),
        "type": "file",
        "size": len(data),
        "encoding": "base64",
        "content": base64.encodebytes(data).decode().replace("\n", "\r\n"),
        **fields,
    }


def contents_target(path):
    return f"{REPOSITORY}/contents/{quote(path, safe='/')}?ref={HEAD}"


def set_up_parent(cache):
    source = cache / "9007199254740995" / BASE / "fixture-project-a" / "src"
    source.mkdir(parents=True)
    for name, data in {
        "edit.ts": b"before\n",
        "old.js": b"old name\n",
        "deleted.ts": b"deleted\n",
        "moved-out.ts": b"moved\n",
        "stable.ts": bytes([255]) * 70000,
        "empty.ts": b"",
    }.items():
        (source / name).write_bytes(data)
    (source.parent / "tsconfig.json").write_bytes(b"{}\n")
    return source


def run_gate(binary, cache):
    class Stub(BaseHTTPRequestHandler):
        def do_GET(self):
            requests.append(self.path)
            status, payload = replies.get(self.path, (418, {}))
            body = payload if isinstance(payload, bytes) else json.dumps(payload).encode()
            self.send_response(status)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

        def log_message(self, *_args):
            pass

    requests = []
    replies = {}
    with ThreadingHTTPServer(("127.0.0.1", 0), Stub) as server:
        thread = Thread(target=server.serve_forever)
        thread.start()
        env = dict(
            os.environ,
            BIND_INCREMENTAL_ORIGIN=f"http://127.0.0.1:{server.server_port}",
            BIND_INCREMENTAL_CACHE=str(cache),
            NO_PROXY="127.0.0.1",
            no_proxy="127.0.0.1",
        )

        def run(mode, expected, fixtures):
            replies.clear()
            replies.update(fixtures)
            requests.clear()
            result = subprocess.run(
                [binary], env=dict(env, BIND_INCREMENTAL_CASE=mode),
                capture_output=True, text=True, timeout=15,
            )
            assert result.returncode == 0, (mode, result.returncode, result.stdout, result.stderr)
            assert result.stdout.strip() == expected, (mode, result.stdout, result.stderr)
            assert requests == list(fixtures), (mode, requests, list(fixtures))

        try:
            verify_git_trees(run)
            verified_path = f"{REPOSITORY}/contents/src/edit.ts?ref={BASE}"
            exact_file = contents("src/edit.ts", b"edited\n")
            run("verified-cache", "before", {})
            run("verified-fetch", "edited", {verified_path: (200, exact_file)})
            mismatch = "error contents response does not match the commit inventory"
            run("verified-wrong-size", mismatch, {verified_path: (200, exact_file)})
            run("verified-wrong-blob", mismatch, {
                verified_path: (200, contents("src/edit.ts", b"forged!", sha=exact_file["sha"])),
            })
            print("PASS inventory-bound cache reuse, commit-pinned recovery and exact blob and size checks")
            assert blob_sha(FILES["src/sp ace?#%é.swift"]) == "e69de29bb2d1d6434b8b29ae775ad8c2e48c5391"
            assert blob_sha(FILES["src/renamed.mjs"]) == "6eb4cdc2c67e98e0a3f54f27fe4a7478a3c76ed4"
            files = [
                change("src/edit.ts"),
                change("src/sp ace?#%é.swift", "added"),
                change("src/renamed.mjs", "renamed", "src/old.js"),
                change("src/deleted.ts", "removed"),
                change("Vendor/moved-out.ts", "renamed", "src/moved-out.ts"),
                *map(change, ["notes.txt", "node_modules/a.ts", ".BUILD/compile.js", "src/.ts",
                              "src/../escape.ts", "/outside.ts", "C:/outside.ts",
                              "src\\escape.ts", "src//empty.js", "src/./alias.ts", "src/zero\0.ts"]),
            ]
            primary = {
                COMPARE: (200, compare(files)),
                **{contents_target(path): (200, contents(path, data)) for path, data in FILES.items()},
            }
            run("three-fetch", "three-fetch", primary)
            print("PASS one compare and exactly three pinned contents GETs; excluded entries fetched zero times")
            config = b'{"compilerOptions":{"paths":{"@log/*":["./src/*"]}}}'
            run("tsconfig", "tsconfig", {
                COMPARE: (200, compare([dict(change("tsconfig.json"), sha=blob_sha(config)),
                                        change("node_modules/dependency/tsconfig.json"), change("other.json")])),
                contents_target("tsconfig.json"): (200, contents("tsconfig.json", config)),
            })
            print("PASS changed tsconfig.json is fetched at the pinned head and unrelated JSON stays excluded")
            run("chain", "chain", {**primary, NEXT_COMPARE: (200, compare([], base=HEAD, head=NEXT))})
            cold_path = "src/cold.ts"
            run("cold", "at the pinned head", {
                COMPARE: (200, compare([])),
                contents_target(cold_path): (200, contents(cold_path, b"at the pinned head")),
            })
            print("PASS native-layout parent reuse, tombstones, chained overlays, and pinned cache misses")

            run("forced", "forced", {})
            for status in ("behind", "diverged"):
                run(status, "non-fast-forward", {COMPARE: (200, compare([], status=status))})
            run("merge-base", "non-fast-forward", {COMPARE: (200, compare([], merge_base=NEXT))})
            run("missing-compare", "compare-unavailable", {COMPARE: (404, {})})
            excluded = [change(f"vendor/{i}.ts") for i in range(300)]
            removed = [change(f"src/{i}.ts", "removed") for i in range(201)]
            run("compare-cap", "compare-cap", {COMPARE: (200, compare([files[0]] + excluded[:299]))})
            run("source-cap", "source-cap", {COMPARE: (200, compare([files[0]] + removed[:200]))})
            run("cap-boundary", "updated 200", {COMPARE: (200, compare(removed[:200] + excluded[:99]))})
            print("PASS force-push, ancestry and cap fallbacks before contents requests")

            for mode in ("wrong-repo", "wrong-installation", "invalid-sha"):
                run(mode, "error incremental checkout requires matching repository scope and full commit SHAs", {})
            run("invalid-read", "error invalid checkout file identity", {})
            run("wrong-base", "error compare response does not match the pinned base commit",
                {COMPARE: (200, compare(files, base=NEXT))})
            run("wrong-head", "error compare response does not match the pinned head commit",
                {COMPARE: (200, compare(files, head=NEXT))})
            run("duplicate", "error duplicate compare filename", {COMPARE: (200, compare([files[0]] * 2))})
            run("wrong-blob", "contents-mismatch", {
                COMPARE: primary[COMPARE],
                contents_target("src/edit.ts"): (200, contents("src/edit.ts", b"wrong blob")),
            })
            verify_blob_identity(run, files, primary, cache)
            run("rate-limit", "error GitHub contents returned HTTP 429", {
                COMPARE: primary[COMPARE],
                contents_target("src/edit.ts"): primary[contents_target("src/edit.ts")],
                contents_target("src/sp ace?#%é.swift"): (429, {}),
            })
            run("three-fetch", "three-fetch", primary)
            print("PASS exact scope and SHA checks, mismatch handling, and retry after a partial fetch")

            omit = ["src/edit.ts", "src/old.js", "src/moved-out.ts"]
            max_file = contents(omit[0], bytes([255]) * 1048576)
            run("file-limit", "file-limit", {
                COMPARE: (200, compare([dict(files[0], sha=max_file["sha"])])),
                contents_target(omit[0]): (200, max_file),
            })
            run("omitted-content", "omitted-content", {
                COMPARE: (200, compare([change(path) for path in omit])),
                contents_target(omit[0]): (200, contents(omit[0], b"", sha=files[0]["sha"],
                                                        encoding="none", size=1048577)),
                contents_target(omit[1]): (200, contents(omit[1], b"", type="symlink")),
                contents_target(omit[2]): (200, contents(omit[2], b"", submodule_git_url="fixture")),
            })
            print("PASS 1 MiB contents retained; oversized and non-regular entries hide stale parent bytes")
        finally:
            server.shutdown()
            thread.join()


def verify_git_trees(run):
    root_sha, child_sha = "d" * 40, "e" * 40
    commit_route = f"{REPOSITORY}/git/commits/{HEAD}"
    root_route = f"{REPOSITORY}/git/trees/{root_sha}"
    recursive = root_route + "?recursive=1"
    child_route = f"{REPOSITORY}/git/trees/{child_sha}"
    commit = {commit_route: (200, {"sha": HEAD, "tree": {"sha": root_sha, "url": "https://ignored.invalid/"}})}
    source = {"path": "src", "type": "tree", "mode": "040000", "sha": child_sha}
    blob = {"path": "café.ts", "type": "blob", "mode": "100755", "size": 2, "sha": blob_sha(b"ok")}
    linked = dict(blob, path="linked.ts", mode="120000")
    submodule = dict(source, path="vendor", type="commit", mode="160000")

    def tree(rows, truncated=False, sha=root_sha):
        return {"sha": sha, "truncated": truncated, "tree": rows}

    file_result = f"src/café.ts file 2 {blob['sha']}"
    run("tree-recursive", f"linked.ts symlink {linked['sha']}\nsrc directory {child_sha}\n"
        f"{file_result}\nvendor submodule {child_sha}", {
            **commit,
            recursive: (200, tree([submodule, dict(blob, path="src/café.ts"), linked, source])),
        })
    run("tree-walk", file_result, {
        **commit,
        recursive: (200, tree([dict(blob, path="partial.ts")], truncated=True)),
        root_route: (200, tree([source])),
        child_route: (200, tree([blob], sha=child_sha)),
    })
    run("tree-direct", "truncated", {**commit, root_route: (200, tree([blob], truncated=True))})
    run("tree-direct", "", {**commit, root_route: (200, tree([]))})
    run("tree-invalid-sha", "error invalid GitHub tree commit", {})
    run("tree-recursive", "error GitHub commit SHA does not match the request", {
        commit_route: (200, {"sha": BASE, "tree": {"sha": root_sha}}),
    })
    for payload, error in [
        (tree([blob], sha=child_sha), "GitHub tree SHA does not match the request"),
        (tree([blob], truncated=0), "invalid GitHub tree truncation flag"),
        (tree([blob, blob]), "duplicate GitHub tree entry path"),
        (tree([dict(blob, path="nested/missing.ts")]), "GitHub tree entry has no parent directory"),
        (tree([dict(blob, path="../outside.ts")]), "invalid GitHub tree entry path"),
        (tree([dict(blob, mode="160000")]), "unsupported GitHub tree entry mode"),
        (tree([dict(blob, size=2.0)]), "invalid GitHub tree file size"),
        (tree([dict(blob, size=2**63)]), "invalid GitHub tree file size"),
        (f'{{"sha":"{root_sha}","truncated":true,"truncated":false,"tree":[]}}'.encode(),
         "missing or duplicate GitHub tree field truncated"),
    ]:
        run("tree-recursive", f"error {error}", {**commit, recursive: (200, payload)})
    run("tree-direct", "error invalid GitHub tree entry path", {
        **commit, root_route: (200, tree([dict(blob, path="src/child.ts")])),
    })
    run("tree-recursive", "error GitHub tree read returned HTTP 429", {**commit, recursive: (429, {})})
    files = [dict(blob, path=f"entry-{i}.ts") for i in range(10000)]
    run("tree-count", "10000", {**commit, recursive: (200, tree(files))})
    print("PASS pinned commit tree, recursive truncation fallback, exact nested paths and malformed reply rejection")


def verify_blob_identity(run, files, primary, cache):
    good = "src/edit.ts"
    bad = "src/renamed.mjs"
    wrong = b"\x00\x01\xfe\\"
    claimed = files[2]["sha"]
    assert len(wrong) == len(FILES[bad]) and blob_sha(wrong) != claimed
    forged = contents(bad, wrong, sha=claimed)
    run("wrong-bytes", "contents-mismatch", {
        COMPARE: (200, compare([files[0], files[2], files[1]])),
        contents_target(good): primary[contents_target(good)],
        contents_target(bad): (200, forged),
    })
    assert not (cache / "9007199254740995" / HEAD).exists()
    cold_path = "src/cold.ts"
    run("cold-mismatch", "error contents response does not match the requested checkout file", {
        COMPARE: (200, compare([])),
        contents_target(cold_path): (200, dict(forged, path=cold_path)),
    })

    payload = contents(good, FILES[good])
    for malformed in (None, -1, 1.5, float(payload["size"]), str(payload["size"]), 2**63):
        run("size", "error invalid contents size", {
            COMPARE: (200, compare([files[0]])),
            contents_target(good): (200, dict(payload, size=malformed)),
        })
    run("size", "error invalid contents size", {
        COMPARE: (200, compare([files[0]])),
        contents_target(good): (200, {key: value for key, value in payload.items() if key != "size"}),
    })
    for delta in (-1, 1):
        run("size", "error contents length does not match its declared size", {
            COMPARE: (200, compare([files[0]])),
            contents_target(good): (200, dict(payload, size=payload["size"] + delta)),
        })
    print("PASS known empty and binary Git blobs; forged bytes and malformed sizes stopped before acceptance")


def main():
    package = Path(__file__).resolve().parents[1]
    with tempfile.TemporaryDirectory(prefix="bind-incremental-") as temporary:
        work = Path(temporary)
        incremental = work / "lib/github_app/incremental"
        ignore = shutil.ignore_patterns(".build", "build", "mesh.lock", "__pycache__")
        shutil.copytree(package, incremental, ignore=ignore)
        shutil.copytree(package.parents[1] / "record", work / "lib/record", ignore=ignore)
        subprocess.run([incremental / "blob/build-native.sh"], check=True, timeout=90)
        driver = incremental / "tests/driver"
        binary = work / "checkout-gate"
        cache = work / "checkouts"
        subprocess.run([os.environ.get("MESHC", "meshc"), "build", driver, "--output", binary], check=True)
        parent = set_up_parent(cache)
        before = {path.name: path.read_bytes() for path in parent.iterdir()}
        run_gate(binary, cache)
        assert {path.name: path.read_bytes() for path in parent.iterdir()} == before


if __name__ == "__main__":
    main()
