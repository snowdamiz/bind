#!/usr/bin/env python3
"""Build and exercise the standalone Mesh extractor with synthetic HTTP."""

import argparse
from dataclasses import dataclass
import gzip
import hashlib
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import io
import json
import os
from pathlib import Path
import random
import re
import shutil
import subprocess
import sys
import tarfile
import tempfile
from threading import Thread


PACKAGE = Path(__file__).resolve().parents[1]
REPOSITORY_ID = "9007199254740995"
OWNER = "fixture-owner"
REPO = "fixture.repo"
SHA = "a" * 40
ORIGIN = "https://codeload.github.com"
TARGET = f"/{OWNER}/{REPO}/legacy.tar.gz/{SHA}"
TOKEN = "disposable_private%2Fsignature=="
SIGNED = f"{TARGET}?token={TOKEN}"
SOURCE = b"export const valid = 1;\n"
TSCONFIG = b'{"compilerOptions":{"paths":{"@log/*":["./src/*"]}}}'
MIB = 1024 * 1024


@dataclass
class Reply:
    body: bytes | Path
    status: int = 200
    framing: str = "length"
    extra_headers: tuple = ()


def add_file(tar, path, content):
    entry = tarfile.TarInfo(path)
    entry.size = len(content)
    tar.addfile(entry, io.BytesIO(content))


def small_archive(outside):
    stream = io.BytesIO()
    with tarfile.open(fileobj=stream, mode="w", format=tarfile.USTAR_FORMAT) as tar:
        add_file(tar, "wrapper/src/app.ts", SOURCE)
        add_file(tar, "wrapper/tsconfig.json", TSCONFIG)
        add_file(tar, "wrapper/node_modules/dependency/tsconfig.json", b"{}")
        add_file(tar, "wrapper/other.json", b"{}")
        add_file(tar, "wrapper/node_modules/skipped.js", b"dependency")
        add_file(tar, "../outside.ts", b"outside")
        add_file(tar, str(outside), b"absolute")
        entry = tarfile.TarInfo("wrapper/linked.ts")
        entry.type = tarfile.SYMTYPE
        entry.linkname = str(outside)
        tar.addfile(entry)
    return gzip.compress(stream.getvalue(), mtime=0)


def large_archive(path, mib):
    random_bytes = random.Random(1)
    hashes = {}
    with tarfile.open(path, "w:gz", compresslevel=1) as tar:
        for index in range(mib * 2):
            source = random_bytes.randbytes(MIB // 2)
            name = f"wrapper/src/source{index}.ts"
            add_file(tar, name, source)
            hashes[name] = hashlib.sha256(source).digest()
    return hashes


def request(location=ORIGIN + SIGNED, *, status="302", repository_id=REPOSITORY_ID,
            owner=OWNER, repo=REPO, sha=SHA):
    return f"{status}\n{repository_id}\n{owner}\n{repo}\n{sha}\n{location}\n".encode()


def split_rss(stderr):
    if sys.platform == "darwin":
        found = re.search(r"^\s*(\d+)\s+maximum resident set size$", stderr, re.M)
        assert found, stderr
        return int(found[1])
    found = re.search(r"^MESH_RSS_KIB=(\d+)$", stderr, re.M)
    assert found, stderr
    return int(found[1]) * 1024


def verify(work, fixture, production, large_mib=72):
    received = []
    reply = None

    class Stub(BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"

        def log_message(self, *_args):
            pass

        def do_GET(self):
            received.append((self.path, {key.lower(): value for key, value in self.headers.items()}))
            if reply is None or self.path == "/second":
                self.send_error(418)
                return
            body = reply.body
            size = len(body) if isinstance(body, bytes) else body.stat().st_size
            self.send_response(reply.status)
            self.send_header("Connection", "close")
            self.close_connection = True
            if reply.framing in ("length", "short"):
                self.send_header("Content-Length", str(size + (reply.framing == "short")))
            if reply.framing in ("chunked", "short-chunked", "short-trailer"):
                self.send_header("Transfer-Encoding", "chunked")
            for name, value in reply.extra_headers:
                self.send_header(name, value)
            self.end_headers()
            try:
                if isinstance(body, Path):
                    with body.open("rb") as source:
                        shutil.copyfileobj(source, self.wfile, length=16 * 1024)
                elif reply.framing in ("chunked", "short-chunked", "short-trailer"):
                    self.wfile.write(f"{size:x}\r\n".encode() + body + b"\r\n")
                    if reply.framing == "chunked":
                        self.wfile.write(b"0\r\n\r\n")
                    if reply.framing == "short-trailer":
                        self.wfile.write(b"0\r\n")
                else:
                    self.wfile.write(body)
            except (BrokenPipeError, ConnectionResetError):
                pass

    staging = work / "staging"
    staging.mkdir(mode=0o700)
    outside = work / "outside.ts"
    archive = small_archive(outside)
    with ThreadingHTTPServer(("127.0.0.1", 0), Stub) as server:
        thread = Thread(target=server.serve_forever)
        thread.start()
        proxy = f"http://127.0.0.1:{server.server_port}"
        env = {
            "BIND_TARBALL_FIXTURE_PORT": str(server.server_port),
            "HTTP_PROXY": proxy,
            "HTTPS_PROXY": proxy,
            "ALL_PROXY": proxy,
            "http_proxy": proxy,
        }

        def run(payload, *, response=None, path=None, error=None, binary=fixture, measure=False):
            nonlocal reply
            assert list(staging.iterdir()) == []
            received.clear()
            reply = response
            command = [binary, staging]
            if measure:
                timer = ["/usr/bin/time", "-l"] if sys.platform == "darwin" else [
                    "/usr/bin/time", "-f", "MESH_RSS_KIB=%M"
                ]
                command = timer + command
            result = subprocess.run(command, input=payload, env=env, capture_output=True, timeout=30)
            stdout, stderr = result.stdout.decode(), result.stderr.decode()
            assert TOKEN not in stdout + stderr and ORIGIN not in stdout + stderr, (stdout, stderr)
            assert [url for url, _ in received] == ([] if path is None else [path]), received
            for _, headers in received:
                assert not {"authorization", "cookie", "proxy-authorization", "referer"} & headers.keys()
                assert headers["accept-encoding"] == "identity"
                assert headers["user-agent"] == "bind-github-tarball/0.1"
            assert not outside.exists()
            if error:
                assert (result.returncode, stdout, stderr.strip()) == (1, "", error), (stdout, stderr)
                assert list(staging.iterdir()) == []
                return None, None
            assert result.returncode == 0 and (measure or not stderr), (stdout, stderr)
            assert len(stdout) < 160, stdout
            receipt = json.loads(stdout)
            directory = receipt["checkout_directory"]
            assert re.fullmatch(r"bind-checkout-[A-Za-z0-9]{6}", directory), receipt
            assert receipt == {"repository_id": REPOSITORY_ID, "commit_sha": SHA, "checkout_directory": directory}
            checkout = staging / directory
            assert list(staging.iterdir()) == [checkout] and checkout.stat().st_mode & 0o777 == 0o700
            return checkout, split_rss(stderr) if measure else None

        try:
            uppercase_names = f"/{OWNER.upper()}/{REPO.upper()}/legacy.tar.gz/{SHA}"
            for target, framing in [(SIGNED, "length"), (uppercase_names, "chunked")]:
                checkout, _ = run(request(ORIGIN + target), response=Reply(archive, framing=framing), path=target)
                assert sorted(p.relative_to(checkout).as_posix() for p in checkout.rglob("*")) == [
                    "wrapper", "wrapper/src", "wrapper/src/app.ts", "wrapper/tsconfig.json"
                ]
                assert (checkout / "wrapper/src/app.ts").read_bytes() == SOURCE
                assert (checkout / "wrapper/tsconfig.json").read_bytes() == TSCONFIG
                shutil.rmtree(checkout)

            bad_locations = [
                f"http://codeload.github.com{TARGET}", f"{proxy}{TARGET}", TARGET,
                f"//codeload.github.com{TARGET}", f"https://codeload.github.com:443{TARGET}",
                f"https://codeload.github.com.evil.invalid{TARGET}", f"https://codeload.github.com.{TARGET}",
                f"https://codeload.github.com@127.0.0.1{TARGET}", f"https://user@codeload.github.com{TARGET}",
                ORIGIN + TARGET.replace(OWNER, "another"), ORIGIN + TARGET.replace(REPO, "other"),
                ORIGIN + TARGET.replace("legacy.tar.gz", "tar.gz"), ORIGIN + TARGET.replace(SHA, "b" * 40),
                ORIGIN + TARGET[:-1], ORIGIN + TARGET + "/", ORIGIN + TARGET + "#fragment",
                ORIGIN + TARGET.replace(REPO, "../" + REPO), ORIGIN + TARGET.replace(REPO, f"{REPO}%2F.."),
                ORIGIN + TARGET.replace("/legacy", "\\legacy"), f"{ORIGIN}{TARGET}?token=",
                f"{ORIGIN}{SIGNED}&token=another", f"{ORIGIN}{TARGET}?other=outside", f"{ORIGIN}{TARGET}?token=%x0",
                f"{ORIGIN}{SIGNED}\r", f"{ORIGIN}{TARGET}?token=" + "b" * 4096,
            ]
            for location in bad_locations:
                run(request(location), error="TARBALL_LOCATION")
            run(request(proxy + TARGET), error="TARBALL_LOCATION", binary=production)
            for payload in [request(status="307"), request(repository_id="9223372036854775808"),
                            request(sha="0" * 40), request(repo=".."), request(owner="../x"),
                            request() + b"extra\n", b"x" * 4609, b"\xff"]:
                run(payload, error="TARBALL_INPUT")

            for status in (302, 307, 206, 404, 500):
                redirect = (("Location", proxy + "/second"),) if status in (302, 307) else ()
                run(request(), response=Reply(archive, status=status, extra_headers=redirect), path=SIGNED,
                    error="TARBALL_HTTP_STATUS")
            for framing in ("short", "short-chunked", "short-trailer"):
                run(request(), response=Reply(archive, framing=framing), path=SIGNED,
                    error="TARBALL_HTTP_STREAM")
            for response in [Reply(archive, framing="none"),
                             Reply(archive, framing="none", extra_headers=(("Content-Length", "4294967297"),)),
                             Reply(archive, extra_headers=(("Content-Encoding", "gzip"),)),
                             Reply(archive, extra_headers=(("Content-Range", "bytes 0-10/100"),))]:
                run(request(), response=response, path=SIGNED, error="TARBALL_HTTP_FRAMING")
            run(request(), response=Reply(archive[:-8]), path=SIGNED, error="ARCHIVE_GZIP_INCOMPLETE")
            corrupt = archive[:-8] + bytes([archive[-8] ^ 1]) + archive[-7:]
            run(request(), response=Reply(corrupt), path=SIGNED, error="ARCHIVE_GZIP_INVALID")

            sizes, peaks = [], []
            for mib in (8, large_mib):
                path = work / "stream.tar.gz"
                expected = large_archive(path, mib)
                sizes.append(path.stat().st_size)
                checkout, rss = run(request(), response=Reply(path), path=SIGNED, measure=True)
                actual = {p.relative_to(checkout).as_posix(): hashlib.sha256(p.read_bytes()).digest()
                          for p in checkout.rglob("*.ts")}
                assert actual == expected
                peaks.append(rss)
                shutil.rmtree(checkout)
                path.unlink()
            assert sizes[0] >= 8 * MIB and sizes[1] >= large_mib * MIB, sizes
            assert max(peaks) < 48 * MIB and peaks[1] - peaks[0] < 16 * MIB, (sizes, peaks)
            print(f"Streaming compressed bytes {sizes}, peak RSS bytes {peaks}")
            print("PASS T3.2.1 Mesh transport, archive and staging checks")
        finally:
            server.shutdown()
            thread.join()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--full-size", action="store_true", help="verify a 500 MiB archive")
    args = parser.parse_args()
    with tempfile.TemporaryDirectory(prefix="bind-tarball-gate-") as directory:
        work = Path(directory).resolve()
        production, fixture = work / "tarball", work / "tarball-fixture"
        for binary, mode in [(production, "0"), (fixture, "1")]:
            subprocess.run([PACKAGE / "build.sh", binary], check=True, timeout=240,
                           env=dict(os.environ, BIND_TARBALL_BUILD_FIXTURE=mode, TMPDIR=str(work)))
        verify(work, fixture, production, large_mib=500 if args.full_size else 72)


if __name__ == "__main__":
    main()
