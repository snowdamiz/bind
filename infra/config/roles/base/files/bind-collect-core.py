#!/usr/bin/python3 -I
"""Bounded kernel core pipe collector; also sweeps expired cores on the same store."""
import fcntl
import json
import os
import pwd
import re
import signal
import stat
import subprocess
import sys
import time
from contextlib import contextmanager
from pathlib import Path

DATA = Path("/srv/bind")
MAPPER = Path("/dev/mapper/bind-data")
CONFIG = Path("/etc/bind/core-collector.json")
GUARD = "/usr/local/sbin/bind-assert-encrypted-mount"
ENV = {"PATH": "/usr/sbin:/usr/bin:/sbin:/bin", "LC_ALL": "C"}
HOST_USERS = {
    "gateway": ("bind-gateway", "bind-loader"),
    "api": ("bind-api", "bind-worker", "bind-worker-sandbox"),
}
GIB = 1024 ** 3
MAX_CORE = 4 * GIB
MAX_TOTAL = 8 * GIB
MAX_FILES = 32
MIN_FREE = 2 * GIB
RETENTION = 7 * 24 * 60 * 60
CHUNK = 1024 * 1024
DIR_FLAGS = os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW | os.O_CLOEXEC


def require(condition, message):
    if not condition:
        raise ValueError(message)


def authorize(profile, uid, gid, dump_mode, *, lookup=pwd.getpwnam):
    if profile not in HOST_USERS or uid <= 0 or gid <= 0 or dump_mode != 1:
        return False
    for name in HOST_USERS[profile]:
        try:
            account = lookup(name)
        except KeyError:
            continue
        if (account.pw_uid, account.pw_gid) == (uid, gid):
            return True
    return False


def private_file(metadata, owner=(0, 0)):
    return (stat.S_ISREG(metadata.st_mode) and (metadata.st_uid, metadata.st_gid) == owner
            and stat.S_IMODE(metadata.st_mode) == 0o600 and metadata.st_nlink == 1)


def private_directory(metadata, device, owner=(0, 0), mode=0o700):
    require(stat.S_ISDIR(metadata.st_mode) and (metadata.st_uid, metadata.st_gid) == owner
            and stat.S_IMODE(metadata.st_mode) == mode and metadata.st_dev == device,
            "unsafe core directory or backing device")


def read_config():
    for path in (CONFIG.parent.parent, CONFIG.parent):
        metadata = path.lstat()
        require(stat.S_ISDIR(metadata.st_mode) and metadata.st_uid == 0 and not (metadata.st_mode & 0o022),
                "unsafe core collector configuration directory")
    with os.fdopen(os.open(CONFIG, os.O_RDONLY | os.O_NOFOLLOW | os.O_CLOEXEC | os.O_NONBLOCK), "rb") as stream:
        require(private_file(os.fstat(stream.fileno())), "unsafe core collector configuration")
        raw = stream.read(4097)
    require(len(raw) <= 4096, "core collector configuration too large")
    config = json.loads(raw)
    require(isinstance(config, dict) and set(config) == {"host_profile", "device", "uuid"}
            and all(isinstance(value, str) for value in config.values())
            and config["host_profile"] in HOST_USERS
            and re.fullmatch(r"/dev/disk/by-id/[A-Za-z0-9_.:+-]+", config["device"])
            and re.fullmatch(r"[0-9a-fA-F]{8}(?:-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}", config["uuid"]),
            "invalid core collector configuration")
    return config


@contextmanager
def checked_store(config, *, owner=(0, 0)):
    # Hold the directory descriptors throughout the operation. Check both
    # against the verified mapper, not merely the pathname or mountpoint.
    mount_fd = os.open(DATA, DIR_FLAGS)
    try:
        subprocess.run([GUARD, str(DATA), MAPPER.name, config["device"], config["uuid"]],
                       env=ENV, check=True, timeout=5, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        mapper = MAPPER.stat()
        require(stat.S_ISBLK(mapper.st_mode), "not an approved block device")
        private_directory(os.fstat(mount_fd), mapper.st_rdev, owner, mode=0o755)
        directory_fd = os.open("coredumps", DIR_FLAGS, dir_fd=mount_fd)
        try:
            private_directory(os.fstat(directory_fd), mapper.st_rdev, owner)
            # Cleanup and collection share one lock on the actual directory.
            fcntl.flock(directory_fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
            yield directory_fd
        finally:
            os.close(directory_fd)
    finally:
        os.close(mount_fd)


def records(directory_fd, owner):
    device = os.fstat(directory_fd).st_dev
    with os.scandir(directory_fd) as entries:
        for entry in entries:
            metadata = entry.stat(follow_symlinks=False)
            require((entry.name.startswith("core.") or entry.name.startswith(".partial.bind."))
                    and metadata.st_dev == device and private_file(metadata, owner),
                    "unrecognized or unsafe core store entry")
            yield entry.name, metadata


def expire(directory_fd, now, *, owner=(0, 0)):
    # Validate all entries before removing anything; never follow links.
    for name, metadata in list(records(directory_fd, owner)):
        if metadata.st_mtime <= now - RETENTION:
            os.unlink(name, dir_fd=directory_fd)


def collect(directory_fd, stream, uid, pid, timestamp, *, owner=(0, 0),
            max_core=MAX_CORE, max_total=MAX_TOTAL, max_files=MAX_FILES, min_free=MIN_FREE):
    count = size = 0
    for _, metadata in records(directory_fd, owner):
        count += 1
        size += metadata.st_size
        if count >= max_files or size >= max_total:
            return False
    volume = os.fstatvfs(directory_fd)
    budget = min(max_core, max_total - size, volume.f_bavail * volume.f_frsize - min_free)
    if budget <= 0:
        return False
    name = f"core.bind.{uid}.{pid}.{timestamp}"
    partial = f".partial.bind.{uid}.{pid}.{timestamp}"
    try:
        os.stat(name, dir_fd=directory_fd, follow_symlinks=False)
    except FileNotFoundError:
        pass
    else:
        return False
    fd = os.open(partial, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW | os.O_CLOEXEC,
                 0o600, dir_fd=directory_fd)
    published = False
    try:
        with os.fdopen(fd, "wb") as output:
            written = 0
            while data := stream.read(min(CHUNK, budget - written + 1)):
                if len(data) > budget - written:
                    return False
                output.write(data)
                written += len(data)
            if not written:
                return False
            output.flush()
            os.fsync(output.fileno())
        # All root collector operations are serialized, and the directory
        # is inaccessible to the crashing process. Publish complete dumps only.
        os.rename(partial, name, src_dir_fd=directory_fd, dst_dir_fd=directory_fd)
        published = True
        return True
    finally:
        if not published:
            os.unlink(partial, dir_fd=directory_fd)


def timed_out(_signum, _frame):
    raise TimeoutError("core collection deadline")


def main():
    if os.geteuid() != 0:
        return 1
    os.umask(0o077)
    signal.signal(signal.SIGALRM, timed_out)
    signal.alarm(60)
    try:
        config = read_config()
        if sys.argv[1:] == ["--cleanup"]:
            with checked_store(config) as directory:
                expire(directory, time.time())
            return 0
        # Only fixed numeric kernel arguments; no executable name or path.
        require(len(sys.argv) == 6 and all(re.fullmatch(r"[0-9]{1,19}", v) for v in sys.argv[1:]),
                "invalid core collector arguments")
        uid, gid, pid, timestamp, dump_mode = map(int, sys.argv[1:])
        if not authorize(config["host_profile"], uid, gid, dump_mode) or pid <= 0 or timestamp <= 0:
            return 0
        with checked_store(config) as directory:
            expire(directory, time.time())
            if not collect(directory, sys.stdin.buffer, uid, pid, timestamp):
                print("Bind core omitted by bounded collection policy", file=sys.stderr)
        return 0
    except (OSError, ValueError, subprocess.SubprocessError):
        # No dump bytes or exception details enter logs.
        print("Bind core collection or cleanup refused", file=sys.stderr)
        return 1
    finally:
        signal.alarm(0)


if __name__ == "__main__":
    sys.exit(main())
