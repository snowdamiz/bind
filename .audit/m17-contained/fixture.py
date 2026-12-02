"""Fixed, bounded, harmless Python fixtures. No user command input or services."""
import errno
import json
import os
import resource
import subprocess
import sys
import tempfile
import time
from pathlib import Path

K = 1024
FILE = 16 * K
INODES = 32
PYTHON = [sys.executable, "-I", "-B", str(Path(__file__).resolve())]


def write(fd, data):
    while data:
        n = os.write(fd, data[:4096])
        data = data[n:]


def emit(fd, count, byte):
    try:
        write(fd, byte * count)
    except OSError as exc:
        if exc.errno == errno.EFBIG:
            return 42
        if exc.errno == errno.ENOSPC:
            return 43
        raise
    return 0


def wait_for(path, seconds=3):
    end = time.monotonic() + seconds
    while not path.exists() and time.monotonic() < end:
        time.sleep(0.01)
    if not path.exists():
        raise RuntimeError("fixture ready timeout")


def nested(mode):
    # Actual nested redirection: both file descriptors are on the owned mount.
    with tempfile.NamedTemporaryFile(prefix="nested-out-", delete=False) as out, \
         tempfile.NamedTemporaryFile(prefix="nested-err-", delete=False) as err:
        result = subprocess.run(PYTHON + ["emit-nested", mode], stdout=out, stderr=err,
                                timeout=3, check=False)
        for file, fd in ((out, 1), (err, 2)):
            st = os.fstat(file.fileno())
            if st.st_size > FILE or st.st_dev != os.stat(".").st_dev:
                raise RuntimeError("nested file boundary")
            file.seek(0)
            write(fd, file.read(FILE + 1))
        return result.returncode


def detached():
    Path("detached.json").write_text(json.dumps({"pid": os.getpid(), "sid": os.getsid(0),
                                               "pgrp": os.getpgrp()}))
    time.sleep(15)


def main(args):
    case = args[0]
    if case == "direct":
        return emit(int(args[1]), int(args[2]), b"x")
    if case == "pair":
        Path(args[1]).touch(exist_ok=False)
        wait_for(Path("go"))
        return emit(int(args[2]), int(args[3]), b"x")
    if case == "emit-nested":
        mode = args[1]
        a = emit(1, FILE + (mode == "stdout-over"), b"o")
        b = emit(2, FILE + (mode == "stderr-over"), b"e")
        return a or b
    if case == "nested":
        return nested(args[1])
    if case == "dense":
        with open(args[1], "xb", buffering=0) as file:
            wait_for(Path("go"))
            try:
                for _ in range(FILE // 4096):
                    write(file.fileno(), b"d" * 4096)
                    time.sleep(0.005)
            except OSError as exc:
                if exc.errno == errno.ENOSPC:
                    return 43
                raise
        return 0
    if case == "sparse":
        for index in range(5):
            with open(f"sparse-{index}", "xb") as file:
                os.ftruncate(file.fileno(), FILE)
                try:
                    os.ftruncate(file.fileno(), FILE + 1)
                except OSError as exc:
                    if exc.errno != errno.EFBIG:
                        raise
                else:
                    return 1
        return 42
    if case == "inodes":
        for index in range(INODES + 2):
            try:
                Path(f"entry-{index}").touch(exist_ok=False)
            except OSError as exc:
                if exc.errno == errno.ENOSPC:
                    return 43
                raise
        return 1
    if case == "proof":
        with open("proof", "xb", buffering=0) as file:
            return emit(file.fileno(), FILE, b"p")
    if case == "detached":
        detached()
        return 0
    if case == "owner":
        child = subprocess.Popen(PYTHON + ["detached"], start_new_session=True,
                                 stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
                                 stderr=subprocess.DEVNULL)
        ready = Path("detached.json")
        wait_for(ready)
        # Parent waits for a complete child handshake, not merely file creation.
        end = time.monotonic() + 3
        while time.monotonic() < end:
            try:
                if json.loads(ready.read_text())["pid"] == child.pid:
                    break
            except (ValueError, KeyError):
                pass
            time.sleep(0.01)
        else:
            return 1
        mode = args[1]
        if mode == "overflow":
            emit(1, FILE + 1, b"x")
            time.sleep(10)
        elif mode == "timeout":
            time.sleep(10)
        elif mode == "failure":
            return 17
        return 0
    if case == "limits":
        print(json.dumps({"uid": os.getuid(), "gid": os.getgid(),
                          "groups": os.getgroups(), "fsize": resource.getrlimit(resource.RLIMIT_FSIZE),
                          "core": resource.getrlimit(resource.RLIMIT_CORE),
                          "tmpdir": tempfile.gettempdir(), "cwd": os.getcwd()}))
        return 0
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
