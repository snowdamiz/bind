#!/usr/bin/env python3
"""One socket-activated GitHub tarball extraction under the sandbox UID."""

from contextlib import ExitStack, contextmanager
import fcntl
import json
import os
from pathlib import Path
import re
from selectors import EVENT_READ, PollSelector
import shutil
import signal
import socket
import stat
import subprocess
import sys
import time


ATTEMPTS = ".tarball-attempts"
RETIRED_PREFIX = ".expired-"
REQUEST_LIMIT = 4608
RECEIPT_LIMIT = 512
INPUT_SECONDS = 5
ATTEMPT_SECONDS = 135
REPLY_SECONDS = 1
INVOCATION_ID = re.compile(r"[0-9a-f]{32}")
CHECKOUT_NAME = re.compile(r"bind-checkout-[A-Za-z0-9]{6}")


class Failure(Exception):
    pass


def remaining(deadline):
    seconds = deadline - time.monotonic()
    if seconds <= 0:
        raise Failure("TARBALL_HANDOFF_TIMEOUT")
    return seconds


def read_bounded(fd, limit, deadline, overflow):
    data = bytearray()
    with PollSelector() as ready:
        ready.register(fd, EVENT_READ)
        while True:
            if not ready.select(remaining(deadline)):
                raise Failure("TARBALL_HANDOFF_TIMEOUT")
            chunk = os.read(fd, limit + 1 - len(data))
            if not chunk:
                return bytes(data)
            data.extend(chunk)
            if len(data) > limit:
                raise Failure(overflow)


def read_request(fd, deadline):
    data = read_bounded(fd, REQUEST_LIMIT, deadline, "TARBALL_HANDOFF_INPUT")
    fields = data.split(b"\n")
    if len(fields) != 7 or fields[0] != b"302" or fields[6] != b"":
        raise Failure("TARBALL_HANDOFF_INPUT")
    _, repository, owner, repo, sha, location, _ = fields
    if (
        not re.fullmatch(rb"[1-9][0-9]{0,18}", repository)
        or int(repository) > (1 << 63) - 1
        or not re.fullmatch(rb"[A-Za-z0-9-]{1,100}", owner)
        or not re.fullmatch(rb"[A-Za-z0-9._-]{1,100}", repo)
        or repo in (b".", b"..")
        or not re.fullmatch(rb"[0-9a-f]{40}", sha)
        or sha == b"0" * 40
        or not re.fullmatch(rb"[!-~]{1,4096}", location)
    ):
        raise Failure("TARBALL_HANDOFF_INPUT")
    # The pinned extractor validates the Location's origin, target and query.
    return data, repository.decode("ascii"), sha.decode("ascii")


def require_private_directory(path):
    info = path.lstat()
    if (
        not stat.S_ISDIR(info.st_mode)
        or stat.S_IMODE(info.st_mode) != 0o700
        or info.st_uid != os.geteuid()
    ):
        raise Failure("TARBALL_HANDOFF_STAGING")
    return info


def attempt_path(root, attempt_id):
    if not root.is_absolute() or not INVOCATION_ID.fullmatch(attempt_id):
        raise Failure("TARBALL_HANDOFF_STAGING")
    require_private_directory(root)
    attempts = root / ATTEMPTS
    require_private_directory(attempts)
    return attempts / attempt_id


@contextmanager
def lock_attempt(stage):
    fd = os.open(stage, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
    try:
        fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        opened = os.fstat(fd)
        current = require_private_directory(stage)
        if (opened.st_dev, opened.st_ino) != (current.st_dev, current.st_ino):
            raise Failure("TARBALL_HANDOFF_STAGING")
        yield fd
    finally:
        os.close(fd)


def extract(extractor, stage, stage_fd, data, deadline):
    if not extractor.is_absolute():
        raise Failure("TARBALL_HANDOFF_EXTRACTOR")
    # Buffer at most one validated request in a fresh anonymous socket. The
    # extractor receives EOF without sharing the caller's response channel.
    reader, writer = socket.socketpair()
    with reader:
        with writer:
            writer.settimeout(remaining(deadline))
            writer.sendall(data)
        child = subprocess.Popen(
            [str(extractor), str(stage)], cwd=stage, env={},
            stdin=reader, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
            close_fds=True, pass_fds=(stage_fd,), start_new_session=True,
        )
    with child.stdout:
        try:
            receipt = read_bounded(
                child.stdout.fileno(), RECEIPT_LIMIT, deadline, "TARBALL_HANDOFF_RECEIPT"
            )
            status = child.wait(timeout=remaining(deadline))
        except BaseException:
            # Keep the group ID reserved until the leader has been reaped.
            try:
                os.killpg(child.pid, signal.SIGKILL)
            except ProcessLookupError:
                pass
            child.wait()
            raise
    if status != 0:
        raise Failure("TARBALL_HANDOFF_EXTRACTOR")
    return receipt


def unique_object(pairs):
    result = dict(pairs)
    if len(result) != len(pairs):
        raise ValueError
    return result


def validate_receipt(raw, stage, repository, sha):
    try:
        if raw.count(b"\n") != 1 or not raw.endswith(b"\n"):
            raise ValueError
        receipt = json.loads(raw.decode("ascii"), object_pairs_hook=unique_object)
        name = receipt["checkout_directory"]
        if (
            set(receipt) != {"repository_id", "commit_sha", "checkout_directory"}
            or receipt["repository_id"] != repository
            or receipt["commit_sha"] != sha
            or not CHECKOUT_NAME.fullmatch(name)
        ):
            raise ValueError
        require_private_directory(stage)
        require_private_directory(stage / name)
        with os.scandir(stage) as entries:
            if next(entries).name != name or next(entries, None) is not None:
                raise ValueError
    except (OSError, ValueError, KeyError, TypeError, StopIteration, Failure):
        raise Failure("TARBALL_HANDOFF_RECEIPT") from None
    return {"repository_id": repository, "commit_sha": sha,
            "attempt_id": stage.name, "checkout_directory": name}


def respond(connection, payload, seconds):
    connection.settimeout(seconds)
    connection.sendall(json.dumps(payload, separators=(",", ":")).encode("ascii") + b"\n")


def discard_attempt(stage):
    retired = stage.with_name(RETIRED_PREFIX + stage.name)
    if os.path.lexists(retired):
        raise FileExistsError(retired)
    stage.rename(retired)
    shutil.rmtree(retired)


def cleanup_attempt(stage):
    try:
        with lock_attempt(stage):
            discard_attempt(stage)
    except FileNotFoundError:
        retired = stage.with_name(RETIRED_PREFIX + stage.name)
        with lock_attempt(retired):
            shutil.rmtree(retired)


def serve(connection, root, extractor, attempt_id, *,
          input_seconds=INPUT_SECONDS, attempt_seconds=ATTEMPT_SECONDS):
    start = time.monotonic()
    deadline = start + attempt_seconds
    with ExitStack() as locks:
        stage = None
        try:
            data, repository, sha = read_request(
                connection.fileno(), min(deadline, start + input_seconds)
            )
            candidate = attempt_path(root, attempt_id)
            candidate.mkdir(mode=0o700)
            stage_fd = locks.enter_context(lock_attempt(candidate))
            stage = candidate
            raw = extract(extractor, stage, stage_fd, data, deadline)
            receipt = validate_receipt(raw, stage, repository, sha)
            os.utime(stage_fd, None)
            respond(connection, receipt, min(REPLY_SECONDS, remaining(deadline)))
            return 0
        except Failure as error:
            code = str(error)
        except (subprocess.TimeoutExpired, TimeoutError):
            code = "TARBALL_HANDOFF_TIMEOUT"
        except OSError:
            code = "TARBALL_HANDOFF_IO"

        if stage is not None:
            try:
                discard_attempt(stage)
            except OSError:
                code = "TARBALL_HANDOFF_CLEANUP"
        try:
            respond(connection, {"error": code}, REPLY_SECONDS)
        except OSError:
            pass
        return 1


def main():
    os.umask(0o077)
    attempt_id = os.environ.get("INVOCATION_ID", "")
    match sys.argv[1:]:
        case ["serve", root, extractor]:
            with socket.socket(fileno=0) as connection:
                return serve(connection, Path(root), Path(extractor), attempt_id)
        case ["cleanup", root]:
            if (os.environ.get("SERVICE_RESULT"), os.environ.get("EXIT_CODE"),
                    os.environ.get("EXIT_STATUS")) != ("success", "exited", "0"):
                stage = attempt_path(Path(root), attempt_id)
                try:
                    cleanup_attempt(stage)
                except (FileNotFoundError, BlockingIOError):
                    # A competing cleanup owns the stage, or has already removed it.
                    pass
            return 0
        case _:
            return 2


if __name__ == "__main__":
    try:
        sys.exit(main())
    except (Failure, OSError):
        sys.exit(1)
