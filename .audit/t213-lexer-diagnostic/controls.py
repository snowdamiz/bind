"""Portable, deterministic negative controls for the receipt and raw-byte helper."""
import io
import json
import os
import resource
import subprocess
import sys
import tempfile
from pathlib import Path

from containment import (Budget, FILE, MANIFEST, META, Refusal, STATUS, STREAM, UPLOAD, atom, bounded_read,
                         collect, digest, encode, require, seal, terminal_row, read_boundary)

FIXTURE = Path(__file__).with_name("fixture.py").resolve()
EXPECTED = {"one": "exact", "two": "expected-refusal"}
ROWS = {k: terminal_row(v) for k, v in EXPECTED.items()}
CAPS = {"one.raw": META, "two.raw": META}


def rejected(fn, code):
    try:
        fn()
    except Refusal as exc:
        require(str(exc) == code, "wrong-refusal")
        return str(exc)
    raise Refusal("negative-control-accepted")


def ledger_controls(root):
    raw = root / "raw"
    raw.mkdir()
    (raw / "one.raw").write_bytes(b"a")
    (raw / "two.raw").write_bytes(b"b")
    marker = root / "failure.json"
    atom(marker, encode({"schema": 1, "qualification": False, "status": "hold"}, STATUS))

    def attempt(rows=ROWS, name="test", hook=None, partial=None):
        seal(raw, CAPS, rows, EXPECTED, root / (name + "-stage"), root / (name + "-published"),
             before_publish=hook, after_copy=partial)

    results = {}
    results["missing_phase"] = rejected(lambda: attempt({"one": ROWS["one"]}), "missing-phase")
    for state in ("refused", "skipped", "failed", "missing"):
        bad = {**ROWS, "two": {**ROWS["two"], "state": state}}
        results[state] = rejected(lambda: attempt(bad), "incomplete-phase")
    bad = {**ROWS, "two": {**ROWS["two"], "cleanup": "unverified"}}
    results["cleanup_unverified"] = rejected(lambda: attempt(bad), "incomplete-phase")
    (raw / "two.raw").unlink()
    results["missing_file"] = rejected(attempt, "missing-receipt")
    (raw / "two.raw").symlink_to(raw / "one.raw")
    results["symlink"] = rejected(attempt, "receipt-kind")
    (raw / "two.raw").unlink()
    # Oversized logical metadata must not be copied even if sparse.
    with (raw / "two.raw").open("xb") as file:
        file.truncate(META + 1)
    results["oversize"] = rejected(lambda: attempt(name="oversize"), "file-limit-or-kind")
    require(not (root / "oversize-stage" / "two.raw").exists(), "oversized-copy")
    (raw / "two.raw").write_bytes(b"b")
    (raw / "extra.raw").touch()
    results["extra_file"] = rejected(attempt, "unexpected-receipt")
    (raw / "extra.raw").unlink()

    # Terminate an ordinary first-party child inside private staging, before
    # rename. The only eligible upload is still the independent bounded marker.
    for phase in ("partial", "complete"):
        name = "interrupted-" + phase
        pid = os.fork()
        if pid == 0:
            try:
                attempt(name=name, **{("partial" if phase == "partial" else "hook"): lambda: os._exit(21)})
            finally:
                os._exit(22)
        _, wait = os.waitpid(pid, 0)
        require(os.waitstatus_to_exitcode(wait) == 21, "interruption-control")
        require((root / (name + "-stage") / "manifest.json").is_file() == (phase == "complete")
                and not (root / (name + "-published")).exists(), "partial-publication")
        results["interruption_" + phase] = {"rc": 21, "published": False,
                                           "marker_sha256": digest(bounded_read(marker, STATUS))}
    # Test logical aggregate reserve on an ordinary small sparse file, with a
    # generous per-file cap. Reserved status/manifest bytes cannot be borrowed.
    with (raw / "two.raw").open("wb") as file:
        file.truncate(UPLOAD - MANIFEST - STATUS)
    results["upload_reserve"] = rejected(
        lambda: seal(raw, {"one.raw": META, "two.raw": UPLOAD}, ROWS, EXPECTED,
                     root / "reserve-stage", root / "reserve-published"), "file-limit-or-kind")
    require(not (root / "reserve-stage" / "two.raw").exists(), "upload-reserve-copy")
    (raw / "two.raw").write_bytes(b"b")
    attempt(name="good")
    published = root / "good-published"
    m = json.loads(bounded_read(published / "manifest.json", 16 * 1024))
    require(set(m["files"]) == set(CAPS) | {"status.json"}, "manifest-inventory")
    for name, entry in m["files"].items():
        data = bounded_read(published / name, entry["bytes"])
        require(len(data) == entry["bytes"] and digest(data) == entry["sha256"], "manifest-hash")
    final_bytes = sum(p.stat().st_size for p in published.iterdir())
    require(final_bytes == m["payload_bytes"] + (published / "manifest.json").stat().st_size
            and final_bytes <= UPLOAD, "manifest-inclusive-cap")
    results["complete"] = m
    results["final_bytes"] = final_bytes
    return results


def portable_captures():
    # Small direct writers only; no root, detached processes, mount, or cgroup.
    lane = Budget(20 * 1024)
    results = []
    for count in (12 * 1024, 12 * 1024):
        child = subprocess.Popen([sys.executable, "-I", "-B", str(FIXTURE), "direct", "1", str(count)],
                                 stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        try:
            reason, streams = collect([child], lane, 2 * FILE, 3)
        finally:
            if child.poll() is None:
                child.kill()
            child.wait(timeout=3)
            child.stdout.close()
            child.stderr.close()
        require(streams[(0, "stdout")] == b"x" * len(streams[(0, "stdout")])
                and streams[(0, "stderr")] == b"", "raw-prefix")
        results.append({"reason": reason, "bytes": len(streams[(0, "stdout")]), "used": lane.used})
    require(results == [{"reason": "exit", "bytes": 12288, "used": 12288},
                        {"reason": "lane-total-limit", "bytes": 8192, "used": 20480}], "lane-accounting")
    return results


def portable_concurrent():
    with tempfile.TemporaryDirectory() as directory:
        lane = Budget(40 * 1024)
        children = []
        try:
            for i in range(2):
                children.append(subprocess.Popen([sys.executable, "-I", "-B", str(FIXTURE), "pair",
                                                f"pair-{i}", str(i + 1), str(12 * 1024)],
                                                cwd=directory, stdout=subprocess.PIPE, stderr=subprocess.PIPE))
            import time
            end = time.monotonic() + 3
            while time.monotonic() < end and len(list(Path(directory).glob("pair-*"))) != 2:
                time.sleep(0.01)
            require(len(list(Path(directory).glob("pair-*"))) == 2
                    and all(p.poll() is None for p in children), "local-concurrency")
            (Path(directory) / "go").touch()
            reason, streams = collect(children, lane, 20 * 1024, 3)
        finally:
            for child in children:
                if child.poll() is None:
                    child.kill()
                child.wait(timeout=3)
                child.stdout.close()
                child.stderr.close()
        require(reason == "command-total-limit" and lane.used == 20 * 1024
                and sum(map(len, streams.values())) == lane.used
                and all(raw == b"x" * len(raw) for raw in streams.values()), "local-concurrency-accounting")
        return {"reason": reason, "used": lane.used, "concurrent_ready": 2}


def portable_reader():
    lane = Budget(2 * STREAM)
    body = io.BytesIO(b"b" * (STREAM + 1))
    reason, prefix = read_boundary(body, lane, STREAM)
    require(reason == "stream-limit" and body.tell() == STREAM + 1
            and prefix == b"b" * STREAM and lane.used == STREAM, "body-read")
    return {"reason": reason, "retained": len(prefix), "read": body.tell()}


def portable_fsize():
    # Darwin can demonstrate inherited per-file RLIMIT and actual nested temp
    # redirection only. Ordinary directory, not scratch capacity evidence.
    with tempfile.TemporaryDirectory() as directory:
        def limit():
            resource.setrlimit(resource.RLIMIT_FSIZE, (FILE, FILE))
        result = subprocess.run([sys.executable, "-I", "-B", str(FIXTURE), "nested", "stdout-over"],
                                cwd=directory, env={"TMPDIR": directory}, stdout=subprocess.PIPE,
                                stderr=subprocess.PIPE, preexec_fn=limit, timeout=5)
        require(result.returncode == 42 and result.stdout == b"o" * FILE
                and result.stderr == b"e" * FILE, "nested-fsize")
        return {"rc": result.returncode, "stdout": len(result.stdout), "stderr": len(result.stderr)}


if __name__ == "__main__":
    with tempfile.TemporaryDirectory() as directory:
        results = {"ledger": ledger_controls(Path(directory)),
                   "direct_lane": portable_captures(), "concurrent": portable_concurrent(),
                   "reader": portable_reader(), "nested_file": portable_fsize(),
                   "linux_mount_cgroup_qualified": False}
        print(json.dumps(results, sort_keys=True))
