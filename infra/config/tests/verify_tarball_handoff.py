#!/usr/bin/env python3
"""Exercise the tarball handoff over private sockets without GitHub or host changes."""

import argparse
import errno
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import os
from pathlib import Path
import pwd
import re
import runpy
import socket
import stat
import subprocess
import sys
import tempfile
from threading import Thread
import time
import uuid


LAUNCHER = (Path(__file__).resolve().parents[1]
            / "roles/bind_services/files/tarball-handoff.py")
PYTHON = [sys.executable, "-I", "-S", "-B"]
REPOSITORY = "9007199254740995"
SHA = "a" * 40
TAINT = "disposable%2Fprivate-signature=="
CHECKOUT = "bind-checkout-Xy01az"


def request(mode="success"):
    return (f"302\n{REPOSITORY}\nowner\n{mode}\n{SHA}\n"
            f"https://codeload.github.com/owner/{mode}/legacy.tar.gz/{SHA}?token={TAINT}\n").encode()


FAKE = r'''
import json
import os
from pathlib import Path
import sys
import time

assert set(os.environ) <= {"LC_CTYPE", "__CF_USER_TEXT_ENCODING"}
stage = Path(sys.argv[1])
stage_stat = stage.stat()
lease = None
for fd in range(3, 128):
    try:
        entry = os.fstat(fd)
    except OSError:
        continue
    if (entry.st_dev, entry.st_ino) == (stage_stat.st_dev, stage_stat.st_ino):
        assert lease is None
        lease = fd
        continue
    if sys.platform == "linux" and os.readlink(f"/proc/self/fd/{fd}") in {
        "/run/rosetta/rosetta", os.path.realpath(sys.executable)
    }:
        continue
    raise AssertionError("unexpected inherited fd")

assert lease is not None
assert len(sys.argv) == 2 and stage == Path.cwd() and stage.is_absolute()
try:
    (stage.parents[2] / "trusted-credential").read_bytes()
except (FileNotFoundError, PermissionError):
    pass
else:
    raise AssertionError("trusted credential was readable")
status, repository, owner, mode, sha, location, end = sys.stdin.buffer.read().decode().split("\n")
assert status == "302" and owner == "owner" and end == ""
assert location.endswith("?token=" + TAINT)
assert TAINT not in sys.argv[1]
print(location, file=sys.stderr, flush=True)
checkout = stage / CHECKOUT
if mode == "symlink":
    checkout.symlink_to(stage.parent.parent / "outside", target_is_directory=True)
else:
    checkout.mkdir(mode=0o700)
    (checkout / "file.ts").write_text("export const fixture = 1;\n")
if mode in {"stall", "closed-stdout"}:
    (stage / "child-pid").write_text(str(os.getpid()))
    if mode == "closed-stdout":
        os.close(1)
    time.sleep(30)
if mode == "nonzero":
    sys.exit(9)
if mode == "overrun":
    print(location * 200, flush=True)
    time.sleep(30)
if mode == "extra":
    (stage / "partial").mkdir()
if mode == "leak":
    checkout = location
if mode == "wrong-repo":
    repository = "1"
if mode == "wrong-sha":
    sha = "b" * 40
if mode == "duplicate":
    print('{"repository_id": "1", "repository_id": "%s", "commit_sha": "%s", "checkout_directory": "%s"}'
          % (repository, sha, CHECKOUT))
    sys.exit(0)
print(json.dumps({"repository_id": repository, "commit_sha": sha,
                  "checkout_directory": str(Path(checkout).name)}))
'''


def fake_extractor(path):
    path.write_text(f"#!{sys.executable}\nTAINT = {TAINT!r}\nCHECKOUT = {CHECKOUT!r}\n" + FAKE)
    path.chmod(0o755)
    return path


def staging_root(root):
    root.mkdir(mode=0o700)
    attempts = root / ".tarball-attempts"
    attempts.mkdir(mode=0o700)
    return attempts


def read_reply(client):
    with client.makefile("rb") as reply:
        raw = reply.read(513)
    assert len(raw) <= 512 and raw.endswith(b"\n") and raw.count(b"\n") == 1
    assert TAINT.encode() not in raw
    return json.loads(raw)


def start(server, root, fake, attempt_id, *, fast=False, inherited_fd=None, **identity):
    env = dict(os.environ, INVOCATION_ID=attempt_id, PRIVATE_MARKER=TAINT,
               CREDENTIALS_DIRECTORY="/disposable-test-only")
    args = [str(LAUNCHER), "serve", str(root), str(fake)]
    if fast:
        # Shorten only test deadlines, using the same socket and extraction code.
        args = ["-c", "import runpy, sys, socket, pathlib; "
                "serve = runpy.run_path(sys.argv[1])['serve']; "
                "sys.exit(serve(socket.socket(fileno=0), pathlib.Path(sys.argv[3]), "
                "pathlib.Path(sys.argv[4]), sys.argv[5], input_seconds=0.3, attempt_seconds=0.8))",
                *args, attempt_id]
    return subprocess.Popen(PYTHON + args, stdin=server, stdout=subprocess.PIPE,
                            stderr=subprocess.PIPE, env=env,
                            pass_fds=() if inherited_fd is None else (inherited_fd,), **identity)


def finish(process, status):
    out, err = process.communicate(timeout=4)
    assert (process.returncode, out, err) == (status, b"", b"")


def exercise(root, extractor, data, expected, *, eof=True, fast=False, disconnect=False):
    attempt_id = uuid.uuid4().hex
    stage = root / ".tarball-attempts" / attempt_id
    client, server = socket.socketpair()
    with client, server, tempfile.TemporaryFile() as unrelated:
        unrelated.write(TAINT.encode())
        with start(server, root, extractor, attempt_id, fast=fast, inherited_fd=unrelated.fileno()) as process:
            server.close()
            client.settimeout(4)
            client.sendall(data)
            if disconnect:
                client.close()
            elif eof:
                client.shutdown(socket.SHUT_WR)
            if not disconnect:
                reply = read_reply(client)
                if expected:
                    assert reply == {"error": "TARBALL_HANDOFF_" + expected}
                else:
                    name = reply["checkout_directory"]
                    assert re.fullmatch(r"bind-checkout-[A-Za-z0-9]{6}", name)
                    assert reply == {"repository_id": REPOSITORY, "commit_sha": SHA,
                                     "attempt_id": attempt_id, "checkout_directory": name}, reply
            finish(process, int(bool(expected)))
    if expected:
        assert not stage.exists()
    else:
        assert stat.S_IMODE(stage.stat().st_mode) == 0o700
        assert stat.S_IMODE((stage / name).stat().st_mode) == 0o700
    return stage


def stop_post(root, attempt_id, result, code, status):
    subprocess.run(PYTHON + [str(LAUNCHER), "cleanup", str(root)], check=True,
                   env=dict(INVOCATION_ID=attempt_id, SERVICE_RESULT=result,
                            EXIT_CODE=code, EXIT_STATUS=status), timeout=4)


def crash_cleanup(root, fake, attempts):
    attempt_id = uuid.uuid4().hex
    stage = attempts / attempt_id
    client, server = socket.socketpair()
    with client, server, start(server, root, fake, attempt_id, fast=True) as process:
        server.close()
        client.sendall(request("stall"))
        client.shutdown(socket.SHUT_WR)
        pid_file = stage / "child-pid"
        deadline = time.monotonic() + 0.7
        while not pid_file.exists():
            assert time.monotonic() < deadline
            time.sleep(0.01)
        # Terminate the extractor through the launcher on its ordinary timeout.
        client.settimeout(4)
        child_pid = int(pid_file.read_text())
        assert read_reply(client) == {"error": "TARBALL_HANDOFF_TIMEOUT"}
        finish(process, 1)
        try:
            os.kill(child_pid, 0)
        except ProcessLookupError:
            pass
        else:
            raise AssertionError("extractor was not reaped")
    # Replay the stop hook with the layout and status left by a hard-killed unit.
    stage.mkdir(mode=0o700)
    (stage / CHECKOUT).mkdir(mode=0o700)
    stop_post(root, attempt_id, "signal", "killed", "KILL")
    stop_post(root, attempt_id, "signal", "killed", "KILL")
    assert not stage.exists()
    retired = attempts / (".expired-" + attempt_id)
    retired.mkdir(mode=0o700)
    (retired / CHECKOUT).mkdir(mode=0o700)
    stop_post(root, attempt_id, "signal", "killed", "KILL")
    assert not retired.exists()


def single_uid(work):
    root = work / "checkouts"
    attempts = staging_root(root)
    fake = fake_extractor(work / "extractor")
    outside = root / "outside"
    outside.mkdir()
    (outside / "sentinel").touch()
    success = exercise(root, fake, request(), None)
    assert (success / CHECKOUT / "file.ts").read_bytes() == b"export const fixture = 1;\n"
    stop_post(root, success.name, "success", "exited", "0")
    assert success.exists()
    rejected = [request()[:-1], request() + request(), b"x" * 4609,
                request().replace(b"302", b"200"), request().replace(b"owner\n", b"owner\r\n"),
                request().replace(REPOSITORY.encode(), b"9223372036854775808"),
                request().replace(b"https:", b"htt\xffps:")]
    for data in rejected:
        exercise(root, fake, data, "INPUT")
    exercise(root, fake, request(), "TIMEOUT", eof=False, fast=True)
    for mode in ("wrong-repo", "wrong-sha", "symlink", "extra", "leak", "duplicate", "overrun"):
        exercise(root, fake, request(mode), "RECEIPT", fast=True)
    assert (outside / "sentinel").exists()
    exercise(root, fake, request("nonzero"), "EXTRACTOR")
    exercise(root, fake, request("closed-stdout"), "TIMEOUT", fast=True)
    exercise(root, fake, request(), "IO", disconnect=True)
    crash_cleanup(root, fake, attempts)
    assert set(attempts.iterdir()) == {success}
    print("PASS socket framing, taint containment, receipts, deadlines, reaping, and cleanup")


def compiled_extractor(work):
    repo = LAUNCHER.parents[5]
    package = repo / "lib/github_app/tarball"
    fixture = runpy.run_path(str(package / "tests/verify.py"))
    work.mkdir()
    binary = work / "compiled"
    subprocess.run([package / "build.sh", binary], check=True, timeout=240,
                   env=dict(os.environ, BIND_TARBALL_BUILD_FIXTURE="1", TMPDIR=str(work)))
    root = work / "checkouts"
    attempts = staging_root(root)
    outside = work.parent / "outside.ts"
    archive = fixture["small_archive"](outside)
    received = []
    status = 200
    length = len(archive)

    class Provider(BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"

        def log_message(self, *_args):
            pass

        def do_GET(self):
            received.append((self.path, {name.lower() for name in self.headers.keys()}))
            self.send_response(status)
            self.send_header("Content-Length", str(length))
            self.send_header("Connection", "close")
            if status == 302:
                self.send_header("Location", "http://127.0.0.1:1/follow")
            self.end_headers()
            try:
                self.wfile.write(archive)
            except (BrokenPipeError, ConnectionResetError):
                pass

    with ThreadingHTTPServer(("127.0.0.1", 0), Provider) as provider:
        wrapper = work / "fixture-port"
        wrapper.write_text(f"#!{sys.executable}\nimport os, sys\n"
                           f"os.execve({str(binary)!r}, [{str(binary)!r}, sys.argv[1]], "
                           f"{{'BIND_TARBALL_FIXTURE_PORT': {str(provider.server_port)!r}}})\n")
        wrapper.chmod(0o755)
        thread = Thread(target=provider.serve_forever)
        thread.start()
        try:
            success = exercise(root, wrapper, request(), None)
            assert [file.read_bytes() for file in success.rglob("app.ts")] == [fixture["SOURCE"]]
            assert not outside.exists()
            exercise(root, wrapper, request().replace(b"codeload.github.com", b"127.0.0.1"), "EXTRACTOR")
            assert len(received) == 1
            status = 302
            exercise(root, wrapper, request(), "EXTRACTOR")
            status = 200
            length += 1
            exercise(root, wrapper, request(), "EXTRACTOR")
            path = f"/owner/success/legacy.tar.gz/{SHA}?token={TAINT}"
            assert [target for target, _ in received] == [path] * 3
            assert all(not {"authorization", "cookie", "referer", "proxy-authorization"} & headers
                       for _, headers in received)
            assert set(attempts.iterdir()) == {success}
        finally:
            provider.shutdown()
            thread.join()
    print("PASS compiled extractor through the socket with loopback HTTP, redirect and framing checks")


CONNECT = '''
import socket, sys
with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as client:
    client.settimeout(4)
    client.connect(sys.argv[1])
    client.sendall(sys.stdin.buffer.read())
    client.shutdown(socket.SHUT_WR)
    sys.stdout.buffer.write(client.makefile('rb').read(513))
'''


def distinct_uids(work):
    assert sys.platform == "linux" and os.geteuid() == 0
    trusted = pwd.getpwnam("daemon")
    sandbox = pwd.getpwnam("nobody")
    trusted_id = dict(user=trusted.pw_uid, group=trusted.pw_gid, extra_groups=[])
    sandbox_id = dict(user=sandbox.pw_uid, group=sandbox.pw_gid, extra_groups=[])
    work.chmod(0o755)
    root = work / "checkouts"
    attempts = staging_root(root)
    for path in (root, attempts):
        os.chown(path, sandbox.pw_uid, sandbox.pw_gid)
    credential = work / "trusted-credential"
    credential.write_bytes(b"synthetic-credential")
    credential.chmod(0o600)
    os.chown(credential, trusted.pw_uid, trusted.pw_gid)
    fake = fake_extractor(work / "extractor")
    socket_path = str(work / "trusted.sock")
    attempt_id = uuid.uuid4().hex
    with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as listener:
        listener.bind(socket_path)
        os.chown(socket_path, trusted.pw_uid, trusted.pw_gid)
        os.chmod(socket_path, 0o600)
        listener.listen()
        listener.settimeout(4)
        command = PYTHON + ["-c", CONNECT, socket_path]
        denied = subprocess.run(command, input=request(), capture_output=True, timeout=4, **sandbox_id)
        assert denied.returncode != 0 and f"[Errno {errno.EACCES}]".encode() in denied.stderr
        with subprocess.Popen(command, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                              stderr=subprocess.PIPE, **trusted_id) as client:
            server, _ = listener.accept()
            with server, start(server, root, fake, attempt_id, **sandbox_id) as process:
                server.close()
                receipt, err = client.communicate(request(), timeout=4)
                assert client.returncode == 0 and not err and TAINT.encode() not in receipt
                reply = json.loads(receipt)
                assert reply == {"repository_id": REPOSITORY, "commit_sha": SHA,
                                 "attempt_id": attempt_id, "checkout_directory": CHECKOUT}, reply
                finish(process, 0)
    stage = attempts / attempt_id
    assert all(path.stat().st_uid == sandbox.pw_uid for path in (stage, stage / CHECKOUT))
    denied = subprocess.run(PYTHON + ["-c", "import os, sys; os.listdir(sys.argv[1])", str(stage)],
                            capture_output=True, timeout=4, **trusted_id)
    assert denied.returncode != 0 and f"[Errno {errno.EACCES}]".encode() in denied.stderr
    print("PASS Linux socket DAC, separate launch UID, and sandbox-only staging")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    modes = parser.add_mutually_exclusive_group()
    modes.add_argument("--distinct-uids", action="store_true")
    modes.add_argument("--compiled", action="store_true")
    args = parser.parse_args()
    with tempfile.TemporaryDirectory(prefix="bind-handoff-") as tmp:
        work = Path(tmp).resolve()
        if args.distinct_uids:
            distinct_uids(work)
        else:
            single_uid(work)
            if args.compiled:
                compiled_extractor(work / "compiled-proof")
