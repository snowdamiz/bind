#!/usr/bin/env python3
"""Run the terminal fence against a new loopback-only MinIO instance."""

import argparse
from contextlib import contextmanager
from hashlib import sha256
from http.client import HTTPConnection
from http.server import BaseHTTPRequestHandler, HTTPServer
import os
from pathlib import Path
import secrets
import socket
import subprocess
import sys
import tempfile
from threading import Thread
import time

from model import check_model


HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[2]
IMAGE = "cgr.dev/chainguard/minio@sha256:35c1d3c16b7c042cf841993813a59533ac5b05638bb0dde72ebef5af8c8104b0"
BUCKET = "bind-stream-fence"
BODY = b"bind\x00segment\xff"
HEX = BODY.hex()
TRANSPORT_UNKNOWN = "ERROR conditional PUT: outcome unknown (HTTP transport failed)"


def slot(prefix, index):
    return f"{prefix}{index:019d}.slot"


def require(actual, expected):
    if actual != expected:
        raise AssertionError(f"expected {expected!r}, got {actual!r}")


def exchange(host, method, path, headers=None, body=None):
    connection = HTTPConnection(host, timeout=5)
    try:
        connection.request(method, path, headers=headers or {}, body=body)
        response = connection.getresponse()
        response.read()
        return response.status
    finally:
        connection.close()


@contextmanager
def docker_minio(credentials):
    name = "bind-stream-fence-" + secrets.token_hex(8)
    try:
        subprocess.run([
            "docker", "run", "--detach", "--rm", "--name", name,
            "--publish", "127.0.0.1::9000", "--tmpfs", "/data:rw,mode=1777",
            "--env", "MINIO_ROOT_USER", "--env", "MINIO_ROOT_PASSWORD",
            "--env", "MINIO_BROWSER=off", IMAGE, "server", "/data",
        ], env=os.environ | credentials, check=True, stdout=subprocess.DEVNULL, timeout=60)
        host = subprocess.check_output(
            ["docker", "port", name, "9000/tcp"], text=True, timeout=10,
        ).strip()
        if not host.startswith("127.0.0.1:") or not host.removeprefix("127.0.0.1:").isdigit():
            raise RuntimeError(f"MinIO must use a single IPv4 loopback port, got {host!r}")
        yield host
    finally:
        prior_error = sys.exc_info()[0] is not None
        try:
            cleanup = subprocess.run(
                ["docker", "rm", "--force", name], capture_output=True, text=True, timeout=15,
            )
            if cleanup.returncode and "No such container" not in cleanup.stderr:
                raise RuntimeError(cleanup.stderr.strip())
        except (RuntimeError, subprocess.TimeoutExpired) as error:
            message = f"could not remove disposable MinIO container {name}: {error}"
            if not prior_error:
                raise RuntimeError(message) from error
            print(message, file=sys.stderr)


@contextmanager
def local_minio(binary, directory, credentials):
    with socket.socket() as listener:
        listener.bind(("127.0.0.1", 0))
        host = f"127.0.0.1:{listener.getsockname()[1]}"
    data, certs = directory / "minio", directory / "certs"
    data.mkdir()
    certs.mkdir()
    with subprocess.Popen([
        str(binary.resolve()), "server", "--address", host, "--console-address", "127.0.0.1:0",
        "--certs-dir", str(certs), "--quiet", str(data),
    ], env=credentials | {"PATH": os.defpath, "MINIO_BROWSER": "off", "MINIO_UPDATE": "off"},
       stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL) as server:
        try:
            yield host
        finally:
            if server.poll() is None:
                server.terminate()
                try:
                    server.wait(timeout=5)
                except subprocess.TimeoutExpired:
                    server.kill()
                    server.wait()


@contextmanager
def minio(directory, binary):
    access_key, secret = secrets.token_hex(12), secrets.token_hex(24)
    credentials = {"MINIO_ROOT_USER": access_key, "MINIO_ROOT_PASSWORD": secret}
    endpoint = docker_minio(credentials) if binary is None else local_minio(binary, directory, credentials)
    with endpoint as host:
        deadline = time.monotonic() + 15
        while time.monotonic() < deadline:
            try:
                if exchange(host, "GET", "/minio/health/ready") == 200:
                    break
            except OSError:
                pass
            time.sleep(0.1)
        else:
            raise RuntimeError("disposable MinIO readiness timed out")

        aws_env = {
            "PATH": os.environ.get("PATH", os.defpath),
            "HOME": str(directory),
            "AWS_CONFIG_FILE": os.devnull,
            "AWS_SHARED_CREDENTIALS_FILE": os.devnull,
            "AWS_EC2_METADATA_DISABLED": "true",
            "AWS_ACCESS_KEY_ID": access_key,
            "AWS_SECRET_ACCESS_KEY": secret,
        }

        def aws(operation, *args):
            subprocess.run([
                "aws", "--endpoint-url", f"http://{host}", "--region", "us-east-1", "--no-cli-pager",
                "s3api", operation, "--bucket", BUCKET, *args,
            ], env=aws_env, check=True, stdout=subprocess.DEVNULL, timeout=15)

        aws("create-bucket")
        yield host, access_key, secret, aws


@contextmanager
def drop_put(target, key, kind="data", *, commit_first=False):
    """Lose the response, with a switch for when the original signed PUT arrives."""
    captured = []
    committed = []

    class Handler(BaseHTTPRequestHandler):
        def do_PUT(self):
            payload = self.rfile.read(int(self.headers.get("Content-Length", "0")))
            captured.append((self.path, dict(self.headers.items()), payload))
            if commit_first:
                committed.append(release())
            # The client gets EOF. A deferred request is still eligible to commit.
            self.close_connection = True

    def release():
        path, headers, payload = captured[0]
        return exchange(target, "PUT", path, headers, payload)

    with HTTPServer(("127.0.0.1", 0), Handler) as server:
        thread = Thread(target=server.serve_forever, daemon=True)
        thread.start()
        try:
            yield f"127.0.0.1:{server.server_port}", release, committed
        finally:
            server.shutdown()
            thread.join(timeout=5)
        require(len(captured), 1)
        path, headers, payload = captured[0]
        headers = {name.lower(): value for name, value in headers.items()}
        require(path, f"/{BUCKET}/{key}")
        require(headers.get("if-none-match"), "*")
        require(headers.get("x-amz-meta-bind-slot"), kind)
        require(headers.get("x-amz-meta-bind-sha256"), sha256(payload).hexdigest())
        require(
            headers["authorization"].split("SignedHeaders=", 1)[1].split(",", 1)[0],
            "host;if-none-match;x-amz-content-sha256;x-amz-date;"
            "x-amz-meta-bind-sha256;x-amz-meta-bind-slot;x-amz-meta-write-id",
        )


def exercise(binary, directory, minio_binary):
    with minio(directory, minio_binary) as (host, access_key, secret, aws):
        def check(expected, operation, prefix, cursor, *args, endpoint=host):
            result = subprocess.run(
                [str(binary), operation, prefix, str(cursor), *args],
                env={
                    "BIND_FENCE_HOST": endpoint,
                    "BIND_FENCE_ACCESS_KEY": access_key,
                    "BIND_FENCE_SECRET": secret,
                },
                capture_output=True, text=True, timeout=35,
            )
            require(
                (result.returncode, result.stdout.rstrip("\n"), result.stderr),
                (int(expected.startswith("ERROR")), expected, ""),
            )

        prefix = "loader-wins/"
        first = slot(prefix, 1)
        with drop_put(host, first) as (fault, release, _):
            check(TRANSPORT_UNKNOWN, "append", prefix, 0, "loader-race", HEX, endpoint=fault)
            check("ABSENT", "head", prefix, 1)
            check("END ", "list", prefix, 0)
            check(f"CLOSED {first}", "close", prefix, 0, "close-loader-race")
            check("RETAINED", "retire", prefix, 1)
            check("BODY ", "get", prefix, 1)
            check("OCCUPIED", "append", prefix, 0, "loader-race", HEX)
            require(release(), 412)
            check(f"CLOSED {first}", "close", prefix, 0, "loader-restart")
            check(f"END {first}", "list", prefix, 0)
            check("END ", "list", prefix, 1)
            check("ABSENT", "head", prefix, 2)
        print("PASS loader wins the slot; retry and delayed PUT cannot advance after cleanup")

        prefix = "retry-wins/"
        first, second = slot(prefix, 1), slot(prefix, 2)
        with drop_put(host, first) as (fault, release, _):
            check(TRANSPORT_UNKNOWN, "append", prefix, 0, "retry-race", HEX, endpoint=fault)
            check("APPENDED 1", "append", prefix, 0, "retry-race", HEX)
            check(f"DATA {first}", "close", prefix, 0, "close-retry-race")
            check(f"END {first}", "list", prefix, 0)
            check(f"BODY {HEX}", "get", prefix, 1)
            check(f"CLOSED {second}", "close", prefix, 1, "close-after-load")
            check(f"MORE {first}", "list", prefix, 0)
            check(f"END {second}", "list", prefix, 1)
            check("END ", "list", prefix, 2)
            check("RETIRED", "retire", prefix, 1)
            check("RETAINED", "retire", prefix, 1)
            check("BODY ", "get", prefix, 1)
            require(release(), 412)
            check("OCCUPIED", "append", prefix, 0, "retry-race", HEX)
            check(f"MORE {first}", "list", prefix, 0)
        print("PASS gateway retry wins; loader settles data before closing, and retirement retains the key")

        prefix = "original-wins/"
        with drop_put(host, slot(prefix, 1), commit_first=True) as (fault, _, committed):
            check(TRANSPORT_UNKNOWN, "append", prefix, 0, "original", HEX, endpoint=fault)
            require(committed, [200])
            check("RECONCILED 1", "append", prefix, 0, "original", HEX)
            check("OCCUPIED", "append", prefix, 0, "foreign", HEX)
            check("OCCUPIED", "append", prefix, 0, "original", "0001")
            check(f"BODY {HEX}", "get", prefix, 1)
            check("APPENDED 2", "append", prefix, 1, "after-original", "0001")
        third = slot(prefix, 3)
        with drop_put(host, third, "closed", commit_first=True) as (fault, _, committed):
            check(TRANSPORT_UNKNOWN, "close", prefix, 2, "lost-close", endpoint=fault)
            require(committed, [200])
            check(f"CLOSED {third}", "close", prefix, 2, "close-restart")
        print("PASS lost data and close acknowledgements reconcile; differing ID or digest cannot advance")

        fixture = directory / "wrong-body"
        fixture.write_bytes(b"wrong bytes")
        prefix = "metadata-is-insufficient/"
        aws("put-object", "--key", slot(prefix, 1), "--body", str(fixture), "--if-none-match", "*",
            "--metadata", f"bind-slot=data,write-id=original,bind-sha256={sha256(BODY).hexdigest()}")
        check("ERROR stream retry payload digest mismatch", "append", prefix, 0, "original", HEX)
        print("PASS matching retry metadata with different stored bytes cannot advance")

        prefix = "list-exact/"
        aws("put-object", "--key", slot("list-exact-neighbor/", 1), "--body", str(fixture))
        check("END ", "list", prefix, 0)
        aws("put-object", "--key", slot(prefix, 2), "--body", str(fixture))
        check(f"END {slot(prefix, 2)}", "list", prefix, 0)
        check("ERROR terminal LIST did not return exactly the close slot", "close", prefix, 0, "close-before-trailing")
        check(f"MORE {slot(prefix, 1)}", "list", prefix, 0)
        check(f"END {slot(prefix, 2)}", "list", prefix, 1)
        print("PASS exact prefix, exclusive cursor and truncation; a trailing key prevents stream end")

        for control in ("negative-read", "delete-sentinel", "delete-retired"):
            prefix = control + "/"
            first = slot(prefix, 1)
            with drop_put(host, first) as (fault, release, _):
                check(TRANSPORT_UNKNOWN, "append", prefix, 0, control, HEX, endpoint=fault)
                if control == "delete-sentinel":
                    check(f"CLOSED {first}", "close", prefix, 0, "removed-sentinel")
                    aws("delete-object", "--key", first)
                elif control == "delete-retired":
                    check("APPENDED 1", "append", prefix, 0, control, HEX)
                    check("RETIRED", "retire", prefix, 1)
                    aws("delete-object", "--key", first)
                check("ABSENT", "head", prefix, 1)
                check("END ", "list", prefix, 0)
                require(release(), 200)
                check(f"END {first}", "list", prefix, 0)
                check(f"BODY {HEX}", "get", prefix, 1)
            print(f"PASS {control} control reproduced late data appearing after an empty LIST")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--meshc", default="meshc", help="existing Mesh compiler executable")
    parser.add_argument("--minio", type=Path, help="local MinIO executable instead of the pinned Docker image")
    args = parser.parse_args()
    check_model()
    build = ROOT / ".build" / "stream-fence"
    build.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=build) as temp:
        directory = Path(temp)
        binary = directory / "worker"
        subprocess.run([args.meshc, "build", str(HERE), "-o", str(binary)], cwd=ROOT, check=True, timeout=120)
        exercise(binary, directory, args.minio)
    print("PASS disposable MinIO stream fence; live R2 was not exercised")


if __name__ == "__main__":
    main()
