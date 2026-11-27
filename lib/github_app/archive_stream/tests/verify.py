#!/usr/bin/env python3
"""Exercise the compiled archive downloader against separate loopback origins."""

from contextlib import ExitStack
import base64
import gzip
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import io
import os
from pathlib import Path
import random
import select
import subprocess
import tarfile
import tempfile
import threading
import time


TESTS = Path(__file__).resolve().parent
ROOT = TESTS.parents[3]
SHA = "0123456789abcdef0123456789abcdef01234567"
API_PATH = f"/repos/owner/repo.name/tarball/{SHA}"
DOWNLOAD_PATH = f"/repos/owner/repo.name/tar.gz/{SHA}?token=disposable%2Fgrant+suffix"
MAIN = b'export const source = "' + base64.b64encode(random.Random(32).randbytes(90_000)) + b'"\n'
FILE = "repo-commit/src/main.ts"
CREDENTIALS = {
    "authorization": "Bearer disposable-initial-token",
    "cookie": "disposable-initial-session",
    "x-scoped-credential": "disposable-initial-header",
}


def archive_bytes():
    output = io.BytesIO()
    with tarfile.open(fileobj=output, mode="w") as tar:
        for name, contents in ((FILE, MAIN), ("repo-commit/vendor/skip.ts", b"excluded")):
            entry = tarfile.TarInfo(name)
            entry.size = len(contents)
            tar.addfile(entry, io.BytesIO(contents))
    return gzip.compress(output.getvalue(), mtime=0)


ARCHIVE = archive_bytes()


class Origin(ThreadingHTTPServer):
    def __init__(self, route):
        super().__init__(("127.0.0.1", 0), Handler)
        self.url = f"http://127.0.0.1:{self.server_port}"
        self.route = route
        self.requests = []
        self.errors = []

    def handle_error(self, request, client_address):
        self.errors.append("fixture request handler failed")

    def __enter__(self):
        self.thread = threading.Thread(target=self.serve_forever, kwargs={"poll_interval": 0.02})
        self.thread.start()
        return self

    def __exit__(self, *exception):
        self.shutdown()
        self.thread.join()
        super().__exit__(*exception)


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *_):
        pass

    def do_GET(self):
        headers = {name.lower(): value for name, value in self.headers.items()}
        self.server.requests.append((self.path, headers))
        self.server.route(self)

    def reply(self, status, body=b"", headers=None, missing_bytes=0):
        self.send_response(status)
        self.send_header("Content-Length", str(len(body) + missing_bytes))
        self.send_header("Connection", "close")
        for name, value in (headers or {}).items():
            self.send_header(name, value)
        self.end_headers()
        self.wfile.write(body)

    def chunked(self, body, *, completed, release=None):
        self.send_response(200)
        self.send_header("Transfer-Encoding", "chunked")
        self.send_header("Connection", "close")
        self.end_headers()
        for index in range(0, len(body), 4096):
            chunk = body[index:index + 4096]
            self.wfile.write(f"{len(chunk):x}\r\n".encode() + chunk + b"\r\n")
        if release is not None:
            assert release.wait(10), "fixture did not release the HTTP response"
        if completed:
            self.wfile.write(b"0\r\n\r\n")

    def close_delimited(self, body):
        self.send_response(200)
        self.send_header("Connection", "close")
        self.end_headers()
        self.wfile.write(body)


def run_case(executable, directory, name, download_reply, expected, *,
             location=lambda api, download: download.url + DOWNLOAD_PATH,
             api_status=302, api_requests=1, download_requests=1,
             wait_for_checkout=False, signal_cancel=False, abort_before_eof=False,
             repeats=1, extra_env=None):
    case_dir = directory / name
    scratch = case_dir / "scratch"
    scratch.mkdir(parents=True)
    cancel_signal = case_dir / "cancel"
    release = threading.Event()

    def serve_download(request):
        if request.path == DOWNLOAD_PATH:
            download_reply(request, release)
        else:
            request.reply(404)

    def serve_api(request):
        if request.path == API_PATH:
            if repeats > 1:
                assert not list(scratch.iterdir()), "previous download left a checkout"
            target = location(api, download)
            request.reply(api_status, headers={"Location": target} if target is not None else None)
        else:
            request.reply(404)

    with ExitStack() as fixture:
        download = fixture.enter_context(Origin(serve_download))
        api = fixture.enter_context(Origin(serve_api))
        env = dict(os.environ, BIND_ARCHIVE_API=api.url, BIND_ARCHIVE_DOWNLOAD=download.url,
                   BIND_ARCHIVE_SCRATCH=str(scratch))
        if signal_cancel:
            env["BIND_ARCHIVE_CANCEL_SIGNAL"] = str(cancel_signal)
        if repeats > 1:
            env["BIND_ARCHIVE_REPEAT"] = "1"
        env.update(extra_env or {})
        with subprocess.Popen([executable], env=env, stdout=subprocess.PIPE,
                              stderr=subprocess.PIPE, text=True) as process:
            try:
                if wait_for_checkout:
                    deadline = time.monotonic() + 4
                    while not any(path.read_bytes() == MAIN for path in scratch.glob(f"*/{FILE}")):
                        assert process.poll() is None, "download returned before extracting the fixture"
                        assert time.monotonic() < deadline, "archive was not extracted during the stream"
                        time.sleep(0.01)
                    assert not select.select([process.stdout], [], [], 0.15)[0], (
                        "download reported completion before the terminal HTTP chunk"
                    )
                if signal_cancel:
                    cancel_signal.touch()
                if not abort_before_eof:
                    release.set()
                stdout, stderr = process.communicate(timeout=4)
                assert process.returncode == 0 and not stderr, (process.returncode, stderr)
                lines = stdout.splitlines()
                if expected == "ok":
                    assert len(lines) == 1 and lines[0].startswith("ok "), lines
                    checkout = Path(lines[0][3:])
                    assert checkout.parent == scratch.resolve()
                    assert list(scratch.iterdir()) == [checkout]
                    assert list(path.relative_to(checkout).as_posix()
                                for path in checkout.rglob("*") if path.is_file()) == [FILE]
                    assert (checkout / FILE).read_bytes() == MAIN
                else:
                    assert lines == [f"err {expected}"] * repeats, lines
                    assert not list(scratch.iterdir()), "failed download left a checkout"
            finally:
                release.set()
                if process.poll() is None:
                    process.kill()
                    process.wait(timeout=5)

        assert not api.errors and not download.errors, (api.errors, download.errors)
        assert len(api.requests) == api_requests, api.requests
        assert len(download.requests) == download_requests, download.requests
        for path, headers in api.requests:
            assert path == API_PATH
            assert all(headers.get(key) == value for key, value in CREDENTIALS.items())
        for path, headers in download.requests:
            assert path == DOWNLOAD_PATH
            assert not (CREDENTIALS.keys() & headers.keys()), "download origin received API credentials"
            assert headers.get("accept-encoding") == "identity"
    print(f"PASS {name}", flush=True)


def main():
    meshc = os.environ.get("MESHC", "meshc")
    with tempfile.TemporaryDirectory(prefix="bind-archive-stream-") as temp:
        directory = Path(temp).resolve()
        executable = directory / "archive-stream"
        subprocess.run([meshc, "build", str(TESTS / "driver"), "-o", executable],
                       cwd=ROOT, check=True, timeout=90)

        def check(name, reply, expected, **controls):
            run_case(executable, directory, name, reply, expected, **controls)

        def unused(request, _):
            request.reply(500)

        def delayed(request, release):
            request.chunked(ARCHIVE, completed=True, release=release)

        check("fixed-length archive", lambda req, _: req.reply(200, ARCHIVE), "ok")
        check("extraction before clean chunked completion", delayed, "ok", wait_for_checkout=True)
        check("cancellation after complete gzip before HTTP EOF", delayed, "ARCHIVE_DOWNLOAD_CANCELLED",
              wait_for_checkout=True, signal_cancel=True, abort_before_eof=True)
        check("short Content-Length after complete gzip", lambda req, _: req.reply(200, ARCHIVE, missing_bytes=1),
              "ARCHIVE_DOWNLOAD_INTERRUPTED")
        check("missing terminal chunk after complete gzip", lambda req, _: req.chunked(ARCHIVE, completed=False),
              "ARCHIVE_DOWNLOAD_INTERRUPTED", repeats=34, api_requests=34, download_requests=34)
        check("connection close alone cannot finish the archive",
              lambda req, _: req.close_delimited(ARCHIVE), "ARCHIVE_DOWNLOAD_INTERRUPTED")
        check("HTTP completion with truncated gzip", lambda req, _: req.reply(200, ARCHIVE[:-8]),
              "ARCHIVE_GZIP_INCOMPLETE")
        check("native decoder stop wakes the waiter",
              lambda req, release: req.chunked(b"not gzip data", completed=False, release=release),
              "ARCHIVE_GZIP_INVALID", abort_before_eof=True)
        check("valid gzip under non-200", lambda req, _: req.reply(206, ARCHIVE), "ARCHIVE_DOWNLOAD_STATUS")
        check("second hop redirect", lambda req, _: req.reply(302, headers={"Location": "/extra"}),
              "ARCHIVE_DOWNLOAD_STATUS")
        check("wrong initial status", unused, "ARCHIVE_REDIRECT_STATUS", api_status=307, download_requests=0)
        for name, target in (
            ("missing Location", lambda api, download: None),
            ("relative Location", lambda api, download: DOWNLOAD_PATH),
            ("redirect to API origin", lambda api, download: api.url + DOWNLOAD_PATH),
            ("userinfo in Location", lambda api, download: download.url + "@127.0.0.1" + DOWNLOAD_PATH),
            ("backslash in Location", lambda api, download: download.url + "/\\redirect"),
            ("fragment in Location", lambda api, download: download.url + DOWNLOAD_PATH + "#extra"),
        ):
            check(name, unused, "ARCHIVE_REDIRECT_LOCATION", location=target, download_requests=0)
        check("non-commit ref", unused, "ARCHIVE_INVALID_REQUEST", api_requests=0, download_requests=0,
              extra_env={"BIND_ARCHIVE_SHA": "main"})
        check("dot-segment repository", unused, "ARCHIVE_INVALID_REQUEST", api_requests=0, download_requests=0,
              extra_env={"BIND_ARCHIVE_REPO": ".."})
        check("caller denies the initial request", unused, "ARCHIVE_REQUEST_DENIED",
              api_requests=0, download_requests=0, extra_env={"BIND_ARCHIVE_DENY": "1"})


if __name__ == "__main__":
    main()
