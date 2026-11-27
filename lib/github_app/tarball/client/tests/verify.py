#!/usr/bin/env python3
"""Run the pinned Mesh client against the launcher and synthetic Unix peers."""

from contextlib import contextmanager
import json
import os
from pathlib import Path
import runpy
import shutil
import socket
import subprocess
import tempfile
import time
import uuid


PACKAGE = Path(__file__).resolve().parents[1]
REPO = PACKAGE.parents[3]
LAUNCHER_GATE = REPO / "infra/config/tests/verify_tarball_handoff.py"
REPOSITORY = "9007199254740995"
SHA = "a" * 40
ATTEMPT = "0123456789abcdef0123456789abcdef"
CHECKOUT = "bind-checkout-Xy01az"
TAINT = b"disposable%2Fprivate-signature=="
VALID = {
    "checkout_directory": CHECKOUT,
    "commit_sha": SHA,
    "attempt_id": ATTEMPT,
    "repository_id": REPOSITORY,
}


def response(value):
    return json.dumps(value).encode("ascii") + b"\n"


def success(attempt):
    return f"{REPOSITORY} {SHA} {attempt} {CHECKOUT}\n".encode("ascii")


def run_build(work):
    package = work / PACKAGE.relative_to(REPO)
    shutil.copytree(PACKAGE, package, ignore=shutil.ignore_patterns(".build", "__pycache__"))
    shutil.copytree(REPO / "lib/record", work / "lib/record",
                    ignore=shutil.ignore_patterns(".build", "__pycache__"))
    subprocess.run([package / "build-native.sh"], check=True, timeout=30)
    binary = work / "client"
    subprocess.run([os.environ.get("MESHC", "meshc"), "build", package / "tests/driver",
                    "--output", binary], check=True, timeout=120)
    return binary


def start_client(binary, path, repo="success", scenario="normal"):
    return subprocess.Popen([binary, str(path), repo, scenario],
                            stdout=subprocess.PIPE, stderr=subprocess.PIPE)


@contextmanager
def accept_client(binary, path, repo="success", scenario="normal"):
    try:
        with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as listener:
            listener.bind(str(path))
            path.chmod(0o600)
            listener.listen(1)
            listener.settimeout(3)
            with start_client(binary, path, repo, scenario) as client:
                try:
                    peer, _ = listener.accept()
                    with peer:
                        peer.settimeout(3)
                        yield client, peer
                finally:
                    if client.poll() is None:
                        client.kill()
    finally:
        path.unlink(missing_ok=True)


def assert_client(client, *, output=b"", error=b""):
    out, err = client.communicate(timeout=3)
    assert TAINT not in out + err, "client output contained the synthetic signature"
    assert (client.returncode, out, err) == (int(bool(error)), output, error), (
        f"unexpected client output or status for expected error {error!r}"
    )


def read_request(peer, expected):
    with peer.makefile("rb") as stream:
        data = stream.read(4609)
    assert data == expected, "incorrect client request or write-half close"


def with_launcher(binary, work, helpers):
    root = work / "staging"
    attempts = helpers["staging_root"](root)
    extractor = helpers["fake_extractor"](work / "extractor")
    path = work / "launcher.sock"

    for repo, error in (("success", b""), ("wrong-repo", b"RECEIPT\n"),
                        ("wrong-sha", b"RECEIPT\n"), ("leak", b"RECEIPT\n"),
                        ("nonzero", b"EXTRACTOR\n"), ("stall", b"TIMEOUT\n")):
        attempt = uuid.uuid4().hex
        stage = attempts / attempt
        with accept_client(binary, path, repo) as (client, peer):
            with helpers["start"](peer, root, extractor, attempt, fast=repo == "stall") as launcher:
                peer.close()
                assert_client(client, output=b"" if error else success(attempt), error=error)
                helpers["finish"](launcher, int(bool(error)))
        if error:
            assert not stage.exists()
        else:
            assert (stage / CHECKOUT / "file.ts").read_bytes() == b"export const fixture = 1;\n"
    print("PASS pinned Mesh client through launcher with stub extractor")


def with_synthetic_peer(binary, path, request):
    good = response(VALID)
    longest = good[:-1].ljust(511, b" ") + b"\n"
    with accept_client(binary, path) as (client, peer):
        read_request(peer, request)
        peer.sendall(longest[:11])
        time.sleep(0.02)
        peer.sendall(longest[11:])
        peer.shutdown(socket.SHUT_WR)
        assert_client(client, output=success(ATTEMPT))

    for label, packet in (
        ("empty", b""),
        ("truncated", good[:30]),
        ("missing LF", good[:-1]),
        ("two frames", good + good),
        ("trailer", good + b" "),
        ("oversized", longest[:-1] + b" \n"),
        ("invalid UTF-8", b"\xff\n"),
        ("wrong repository", response(dict(VALID, repository_id="9007199254740996"))),
        ("numeric repository", response(dict(VALID, repository_id=int(REPOSITORY)))),
        ("stale commit", response(dict(VALID, commit_sha="b" * 40))),
        ("path in attempt ID", response(dict(VALID, attempt_id="../" + ATTEMPT))),
        ("uppercase attempt ID", response(dict(VALID, attempt_id=ATTEMPT.upper()))),
        ("path in checkout", response(dict(VALID, checkout_directory="../" + CHECKOUT))),
        ("NUL in checkout", response(dict(VALID, checkout_directory=CHECKOUT + "\0"))),
        ("duplicate key", good[:-2] + b', "attempt_id": "duplicate"}\n'),
        ("escaped duplicate key", good[:-2] + b', "\\u0061ttempt_id": "duplicate"}\n'),
        ("unknown field", response(dict(VALID, extra="discard"))),
        ("echoed location", response({"error": request.splitlines()[5].decode("ascii")})),
        ("echoed request", request),
        ("extra key with known error", response({"error": "TARBALL_HANDOFF_INPUT", "detail": "x"})),
        ("unknown error", response({"error": "TARBALL_HANDOFF_UNKNOWN"})),
    ):
        with accept_client(binary, path, scenario=label) as (client, peer):
            read_request(peer, request)
            peer.sendall(packet)
            peer.shutdown(socket.SHUT_WR)
            assert_client(client, error=b"invalid-receipt\n")

    for code in ("INPUT", "TIMEOUT", "EXTRACTOR", "RECEIPT", "IO", "CLEANUP", "STAGING"):
        with accept_client(binary, path) as (client, peer):
            read_request(peer, request)
            peer.sendall(response({"error": f"TARBALL_HANDOFF_{code}"}))
            peer.shutdown(socket.SHUT_WR)
            assert_client(client, error=code.encode("ascii") + b"\n")

    for scenario, packet in (("read-budget", good[:11]), ("total-budget", good)):
        with accept_client(binary, path, scenario=scenario) as (client, peer):
            read_request(peer, request)
            peer.sendall(packet)
            assert_client(client, error=b"socket-timeout\n")

    print("PASS fragmented receipts, closed schema, taint, identity, and read and total deadlines")


def rejected_inputs(binary, path):
    with start_client(binary, path) as client:
        assert_client(client, error=b"socket-io\n")
    with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as listener:
        listener.bind(str(path))
        listener.listen(1)
        listener.setblocking(False)
        for repo, scenario, expected in (
            ("success", "invalid-config", b"invalid-config\n"),
            ("success", "invalid-location", b"invalid-request\n"),
            ("success", "oversized-location", b"invalid-request\n"),
            ("success", "invalid-owner", b"invalid-request\n"),
            ("success", "invalid-id", b"invalid-request\n"),
            ("success", "invalid-sha", b"invalid-request\n"),
            ("..", "normal", b"invalid-request\n"),
            ("a" * 101, "normal", b"invalid-request\n"),
        ):
            with start_client(binary, path, repo, scenario) as client:
                assert_client(client, error=expected)
        try:
            connection, _ = listener.accept()
        except BlockingIOError:
            pass
        else:
            connection.close()
            raise AssertionError("rejected input opened a socket")
    print("PASS invalid input opens no connection and missing socket returns a fixed error")


def main():
    helpers = runpy.run_path(str(LAUNCHER_GATE))
    with tempfile.TemporaryDirectory(prefix="bind-tarball-client-", dir="/tmp") as temp:
        work = Path(temp).resolve()
        binary = run_build(work)
        with_launcher(binary, work, helpers)
        with_synthetic_peer(binary, work / "peer.sock", helpers["request"]())
        rejected_inputs(binary, work / "missing.sock")


if __name__ == "__main__":
    main()
