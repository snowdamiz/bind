#!/usr/bin/env python3
"""Exercise the compiled maintenance paths using a private tree, fake time, and disposable PG."""
import argparse
from concurrent.futures import ThreadPoolExecutor
from contextlib import ExitStack, contextmanager
from http.client import HTTPConnection
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import fcntl
from itertools import count
import os
from pathlib import Path
import runpy
import select
import shutil
import socket
import subprocess
import sys
import tempfile
from threading import Barrier, Event, Thread
import time


HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[3]
POSTGRES = runpy.run_path(str(ROOT / "db/tests/migrations/loader_metadata/verify.py"))["Postgres"]
MIGRATION = ROOT / "db/migrations/postgres/20261127001700_github_budget"
NOW = 1_800_000_000_000
RESET = NOW + 1_800_000
CUTOFF = NOW - 86_400_000


@contextmanager
def held(args, env, expected):
    with subprocess.Popen(args, env=env, text=True, stdin=subprocess.PIPE,
                          stdout=subprocess.PIPE, stderr=subprocess.PIPE) as proc:
        try:
            if not select.select([proc.stdout], [], [], 10)[0]:
                raise AssertionError(f"fixture never reached {expected}")
            line = proc.stdout.readline().strip()
            assert line == expected, (line, expected, proc.stderr.read() if proc.poll() is not None else "")
            yield proc
        finally:
            if proc.poll() is None:
                proc.kill()


def release(proc, expected):
    out, err = proc.communicate("continue\n", timeout=10)
    assert (proc.returncode, out.strip(), err) == (0, expected, ""), (proc.returncode, out, err)


def run(args, env=None, *, expected, error=False):
    result = subprocess.run(args, env=env, capture_output=True, text=True, timeout=15)
    actual = result.stderr.strip() if error else result.stdout.strip()
    assert (result.returncode, actual) == (int(error), expected), result


def checkout(root, repo, sha, mtime_ns):
    path = root / str(repo) / sha
    path.mkdir(parents=True, mode=0o700)
    (path / "file").write_text("checkout content")
    os.utime(path, ns=(mtime_ns, mtime_ns))
    return path


@contextmanager
def locked_directory(path):
    fd = os.open(path, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
    try:
        fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        yield fd
    finally:
        os.close(fd)


def verify_sweep(bin_path, work):
    root = work / "checkouts"
    root.mkdir(mode=0o700)
    outside = work / "outside"
    outside.mkdir()
    old_time = CUTOFF * 1_000_000 - 1
    old = checkout(root, 1, "a" * 40, old_time)
    active = checkout(root, 1, "b" * 40, old_time)
    fresh = checkout(root, 1, "c" * 40, CUTOFF * 1_000_000)
    newer = checkout(root, 1, "d" * 40, CUTOFF * 1_000_000 + 1)
    other = checkout(outside, 1, "e" * 40, old_time)
    ignored = checkout(root, 3, "unsafe", old_time)
    tomb = checkout(root, 3, ".expired-" + "e" * 40, NOW * 1_000_000)
    extra = [checkout(root, 4 + index % 11, f"{index:040x}", old_time) for index in range(500)]
    root_alias = work / "alias"
    root_alias.symlink_to(root, target_is_directory=True)
    (root / "2").symlink_to(outside / "1", target_is_directory=True)
    (root / "1" / ("f" * 40)).symlink_to(other, target_is_directory=True)
    (old / "external").symlink_to(other, target_is_directory=True)
    (old / "-rf").mkdir()
    (old / "-rf" / "--").write_text("literal positional arguments")
    deep = old.joinpath(*(["d"] * 160))
    deep.mkdir(parents=True)
    (deep / "file").write_text("deep archive path")
    os.utime(old, ns=(old_time, old_time))
    args = [bin_path, "sweep", root, str(NOW)]
    run([bin_path, "sweep", root_alias, str(NOW)], expected="checkout sweep could not complete", error=True)
    run([bin_path, "hold", root, "1", "f" * 40], expected="MISS")
    run([bin_path, "hold", root, "2", "e" * 40], expected="MISS")
    run([bin_path, "hold", root, "1", "../" + fresh.name], expected="checkout admission failed", error=True)
    with held([bin_path, "hold", root, "1", active.name], None, f"HELD {active}") as attempt:
        run(args, expected=f"REMOVED {len(extra) + 2}")
        assert not old.exists() and not tomb.exists() and all(not path.exists() for path in extra)
        assert all(path.is_dir() for path in [active, fresh, newer, other, ignored])
        assert (root / "1" / ("f" * 40)).is_symlink() and (root / "2").is_symlink()
        assert (other / "file").read_text() == "checkout content"
        release(attempt, "READ checkout content")
    run(args, expected="REMOVED 1")
    run(args, expected="REMOVED 0")
    assert not active.exists() and all(path.is_dir() for path in [fresh, newer, other, ignored])
    abandoned = checkout(root, 1, "b" * 40, old_time)
    with held([bin_path, "hold", root, "1", abandoned.name], None, f"HELD {abandoned}") as attempt:
        attempt.kill()
        attempt.wait(timeout=5)
    run(args, expected="REMOVED 1")
    assert not abandoned.exists()
    print("PASS checkout sweep, strict 24h cutoff, active lease, and symlink boundaries", flush=True)


def verify_stage_sweep(binary, work):
    root = work / "stage-expiry"
    root.mkdir(mode=0o700)
    attempts = root / ".tarball-attempts"
    attempts.mkdir(mode=0o700)
    outside = work / "stage-expiry-outside"
    outside.mkdir(mode=0o700)
    (outside / "keep").write_text("outside")
    cutoff_ns = CUTOFF * 1_000_000
    directory = "bind-checkout-Ab012z"

    def stage(name, time_ns):
        attempt = attempts / name
        attempt.mkdir(mode=0o700)
        tree = attempt / directory
        tree.mkdir(mode=0o700)
        (tree / "src.ts").write_text("fixture")
        os.utime(attempt, ns=(time_ns, time_ns))
        return attempt

    old = stage("a" * 32, cutoff_ns - 1)
    active = stage("b" * 32, cutoff_ns - 1)
    boundary = stage("c" * 32, cutoff_ns)
    tombstone = stage(".expired-" + "d" * 32, NOW * 1_000_000)
    unknown = stage("E" * 32, cutoff_ns - 1)
    linked = attempts / ("f" * 32)
    linked.symlink_to(outside, target_is_directory=True)
    (old / directory / "link").symlink_to(outside, target_is_directory=True)
    os.utime(old, ns=(cutoff_ns - 1, cutoff_ns - 1))

    args = [binary, "sweep", root, str(NOW)]
    admit = admission_args(binary, root, "1", "a" * 40, active.name, directory)
    with ExitStack() as processes:
        with locked_directory(active) as lease:
            # The extractor's inherited lease stays live after the launcher closes its copy.
            child = processes.enter_context(subprocess.Popen(
                [sys.executable, "-I", "-S", "-B", "-c", "import sys; sys.stdin.buffer.read()"],
                stdin=subprocess.PIPE, pass_fds=(lease,),
            ))
        try:
            run(admit, expected="RETRY")
            run(args, expected="REMOVED 2")
            assert not old.exists() and not tombstone.exists()
            assert active.is_dir()
        finally:
            if child.poll() is None:
                child.kill()
    run(args, expected="REMOVED 1")
    run(admit, expected="RESTAGE")
    run(args, expected="REMOVED 0")
    assert set(attempts.iterdir()) == {boundary, unknown, linked}
    assert (outside / "keep").read_text() == "outside"
    print("PASS strict staging expiry, active lease, tombstone replay, and restaging", flush=True)


def verify_eviction(bin_path, work):
    root = work / "eviction"
    root.mkdir(mode=0o700)
    repo = "9007199254740992"
    max_repo = "9223372036854775807"
    now = NOW * 1_000_000
    fresh = checkout(root, repo, "a" * 40, now)
    active = checkout(root, repo, "b" * 40, now)
    unrelated = checkout(root, "9007199254740993", fresh.name, now)
    highest = checkout(root, max_repo, fresh.name, now)
    outside = checkout(work / "outside-eviction", repo, fresh.name, now)
    ignored = checkout(root, repo, ".stage-a", now)
    (fresh / "nested").mkdir()
    (fresh / "nested" / "link").symlink_to(outside, target_is_directory=True)
    os.link(outside / "file", fresh / "hard-link")
    args = [bin_path, "evict", root]
    invalid = "invalid checkout repository ID"
    failed = "checkout eviction could not complete"
    for value in ("", "0", "+1", "-1", "01", f"0{repo}", f" {repo}", f"{repo}\n",
                  f"../{repo}", f"{repo}/.", "１", "9223372036854775808", "9" * 30):
        run([*args, value], expected=invalid, error=True)
    run([bin_path, "evict-nul", root, repo], expected=invalid, error=True)
    assert all(path.is_dir() for path in [fresh, active, unrelated, highest, outside, ignored])

    alias = work / "eviction-alias"
    alias.symlink_to(root, target_is_directory=True)
    run([bin_path, "evict", alias, repo], expected=failed, error=True)
    ancestor_alias = work / "ancestor-alias"
    ancestor_alias.symlink_to(work, target_is_directory=True)
    run([bin_path, "evict", ancestor_alias / root.name, repo], expected=failed, error=True)
    (root / "2").symlink_to(outside.parent, target_is_directory=True)
    run([*args, "2"], expected=failed, error=True)
    assert (root / "2").is_symlink()
    run([*args, "3"], expected="EVICTED")

    with locked_directory(root):
        run([*args, repo], expected="RETRY")
        run([bin_path, "sweep", root, str(NOW)], expected="checkout sweep already running", error=True)
        assert fresh.is_dir() and active.is_dir()
    with held([bin_path, "hold", root, repo, active.name], None, f"HELD {active}") as reader:
        run([*args, repo], expected="RETRY")
        assert active.is_dir()
        release(reader, "READ checkout content")
    run([*args, repo], expected="EVICTED")
    run([*args, repo], expected="EVICTED")
    assert not fresh.exists() and not active.exists()
    assert all((path / "file").read_text() == "checkout content"
               for path in [unrelated, highest, outside, ignored])
    run([*args, max_repo], expected="EVICTED")
    assert not highest.exists() and unrelated.is_dir()

    live = checkout(root, repo, "c" * 40, now)
    tomb = checkout(root, repo, ".expired-" + live.name, now)
    with locked_directory(tomb):
        run([*args, repo], expected="RETRY")
        assert live.is_dir() and tomb.is_dir()
    run([*args, repo], expected="EVICTED")
    assert not live.exists() and not tomb.exists()

    live = checkout(root, repo, "d" * 40, now)
    blocked = live / "blocked"
    blocked.mkdir()
    (blocked / "file").write_text("unfinished")
    blocked.chmod(0o500)
    tomb = live.with_name(".expired-" + live.name)
    try:
        run([*args, repo], expected=failed, error=True)
        assert not live.exists() and (tomb / "blocked" / "file").is_file()
        run([bin_path, "hold", root, repo, live.name], expected="MISS")
    finally:
        (tomb / "blocked" if tomb.exists() else blocked).chmod(0o700)
    run([*args, repo], expected="EVICTED")
    assert not tomb.exists()

    live = checkout(root, repo, "e" * 40, now)
    linked_names = [live.with_name("f" * 40), live.with_name(".expired-" + live.name)]
    for link in linked_names:
        link.symlink_to(outside, target_is_directory=True)
    with locked_directory(live):
        run([*args, repo], expected="RETRY")
    run([*args, repo], expected=failed, error=True)
    assert live.is_dir() and all(link.is_symlink() for link in linked_names)
    for link in linked_names:
        link.unlink()
    upper = checkout(root, repo, "A" * 40, now)
    run([*args, repo], expected=failed, error=True)
    assert upper.is_dir()
    shutil.rmtree(upper)
    run([*args, repo], expected="EVICTED")
    assert not live.exists()
    assert all((path / "file").read_text() == "checkout content"
               for path in [unrelated, outside, ignored])
    print("PASS immediate exact-repo eviction, durable retry signals, tombstone replay, and no-follow boundaries",
          flush=True)


def admission_args(binary, root, repo, sha, attempt, directory, *, receipt_repo=None, receipt_sha=None):
    return [binary, "admit", root, repo, sha, repo if receipt_repo is None else receipt_repo,
            sha if receipt_sha is None else receipt_sha, attempt, directory]


def verify_admission(binary, work):
    root = work / "admission"
    root.mkdir(mode=0o700)
    attempts = root / ".tarball-attempts"
    attempts.mkdir(mode=0o700)
    outside = work / "admission-outside"
    outside.mkdir(mode=0o700)
    sentinel = outside / "file"
    sentinel.write_text("outside")
    sentinel.chmod(0o600)
    repo, sha, name = "9007199254740993", "a" * 40, "bind-checkout-Ab012z"
    target = root / repo / sha
    invalid = "invalid staged tarball receipt"
    mismatch = "staged tarball receipt does not match the authorized target"
    failed = "staged tarball admission could not complete"

    def stage(index, contents):
        attempt = attempts / f"{index:032x}"
        attempt.mkdir(mode=0o700)
        tree = attempt / name
        tree.mkdir(mode=0o700)
        (tree / "file").write_text(contents)
        (tree / "file").chmod(0o600)
        return tree, admission_args(binary, root, repo, sha, attempt.name, tree.name)

    first, admit = stage(10, "first")
    other, compete = stage(11, "other")
    old_ns = 1_000_000_000
    for tree in (first, other):
        os.utime(tree, ns=(old_ns, old_ns))
    for offset, value, message in (
        (5, "9007199254740992", mismatch), (5, "0" + repo, mismatch),
        (6, "b" * 40, mismatch), (7, "../" + first.parent.name, invalid),
        (7, first.parent.name.upper(), invalid), (8, "../" + first.name, invalid),
        (8, first.name + "/", invalid),
    ):
        bad = admit.copy()
        bad[offset] = value
        run(bad, expected=message, error=True)
    for zero_or_upper in ("0" * 40, sha.upper()):
        run(admission_args(binary, root, repo, zero_or_upper, first.parent.name, first.name),
            expected=invalid, error=True)
    run([binary, "admit-nul", root, repo, sha, first.parent.name, first.name], expected=invalid, error=True)
    assert not target.parent.exists()
    with locked_directory(root):
        run(admit, expected="RETRY")
        assert first.is_dir() and other.is_dir() and not target.parent.exists()

    start = Barrier(2)

    def publish(args):
        start.wait(timeout=5)
        deadline = time.monotonic() + 10
        while time.monotonic() < deadline:
            proc = subprocess.run(args, capture_output=True, text=True, timeout=5, check=True)
            assert not proc.stderr
            result = proc.stdout.strip()
            if result != "RETRY":
                return result
            time.sleep(0.01)
        raise AssertionError("publication stayed busy")

    inodes = [first.stat().st_ino, other.stat().st_ino]
    with ThreadPoolExecutor(max_workers=2) as pool:
        outcomes = list(pool.map(publish, [admit, compete]))
    assert sorted(outcomes) == ["AVAILABLE", "PUBLISHED"]
    winner = outcomes.index("PUBLISHED")
    contents = ["first", "other"][winner]
    assert target.stat().st_ino == inodes[winner]
    assert (target / "file").read_text() == contents
    assert target.stat().st_mtime_ns > old_ns
    assert not list(attempts.iterdir())
    assert not (root / "9007199254740992").exists()
    run(admit, expected="AVAILABLE")

    # The empty attempt is the state left after a successful rename, before rmdir.
    first.parent.mkdir(mode=0o700)
    run(admit, expected="AVAILABLE")
    assert not first.parent.exists()
    duplicate, duplicate_args = stage(12, "cleanup")
    with held([binary, "hold", root, repo, sha], None, f"HELD {target}") as reader:
        run(duplicate_args, expected="AVAILABLE")
        assert not duplicate.parent.exists() and target.stat().st_ino == inodes[winner]
        run([binary, "evict", root, repo], expected="RETRY")
        sweep_after_expiry = target.stat().st_mtime_ns // 1_000_000 + 86_400_001
        run([binary, "sweep", root, str(sweep_after_expiry)], expected="REMOVED 0")
        release(reader, f"READ {contents}")
    run([binary, "sweep", root, str(sweep_after_expiry)], expected="REMOVED 1")
    run(admit, expected="RESTAGE")

    # An interrupted loser can still contain a partially deleted tree after
    # eviction. A cleanup error must never reintroduce it as a cache hit.
    interrupted, replay = stage(13, "partial")
    discard = interrupted.with_name(".discarded-" + interrupted.name)
    interrupted.rename(discard)
    blocked = discard / "blocked"
    blocked.mkdir(mode=0o700)
    (blocked / "file").write_text("unfinished")
    blocked.chmod(0o500)
    try:
        if os.geteuid() != 0:
            run(replay, expected=failed, error=True)
            assert discard.is_dir() and not target.exists()
    finally:
        blocked.chmod(0o700)
    run(replay, expected="RESTAGE")
    assert not discard.parent.exists() and not target.exists()

    source, check = stage(14, "preserve")
    for directory in (root, attempts, source.parent, source, target.parent):
        mode = directory.stat().st_mode & 0o777
        directory.chmod(0o777)
        try:
            run(check, expected=failed, error=True)
        finally:
            directory.chmod(mode)
    for location in (root, attempts, source.parent, source, target.parent, target):
        backup = location.with_name(location.name + "-held")
        exists = location.exists()
        if exists:
            location.rename(backup)
        location.symlink_to(outside, target_is_directory=True)
        try:
            run(check, expected=failed, error=True)
        finally:
            location.unlink()
            if exists:
                backup.rename(location)
    for make in (lambda p: p.symlink_to(sentinel), lambda p: p.symlink_to(outside, target_is_directory=True),
                 lambda p: os.link(sentinel, p), os.mkfifo):
        entry = source / "bad"
        make(entry)
        try:
            run(check, expected=failed, error=True)
        finally:
            entry.unlink()
    extra = source.with_name("extra")
    extra.mkdir(mode=0o700)
    run(check, expected=failed, error=True)
    extra.rmdir()
    lower = source.with_name(source.name.lower())
    source.rename(lower)
    run(check, expected=failed, error=True)
    lower.rename(source)
    upper = target.with_name(sha.upper())
    upper.mkdir(mode=0o700)
    if target.exists():  # Case-insensitive filesystem.
        run(check, expected=failed, error=True)
    upper.rmdir()
    assert (source / "file").read_text() == "preserve" and sentinel.read_text() == "outside"
    assert not target.exists()
    run(check, expected="PUBLISHED")
    run([binary, "evict", root, repo], expected="EVICTED")
    assert not target.exists() and not list(attempts.iterdir())
    print("PASS staged admission scope, concurrent no-clobber publication, leases, expiry, eviction, and replay",
          flush=True)


def verify_archive_admission(binary, work):
    work.mkdir()
    launcher = runpy.run_path(str(ROOT / "infra/config/tests/verify_tarball_handoff.py"))
    package = ROOT / "lib/github_app/tarball"
    archive_fixture = runpy.run_path(str(package / "tests/verify.py"))
    client_fixture = runpy.run_path(str(package / "client/tests/verify.py"))
    client_binary = client_fixture["run_build"](work / "client-fixture")
    extractor = work / "extractor"
    subprocess.run([package / "build.sh", extractor], check=True, timeout=300,
                   env=dict(os.environ, BIND_TARBALL_BUILD_FIXTURE="1", TMPDIR=str(work)))
    root = work / "cache"
    attempts = launcher["staging_root"](root)
    outside = work / "outside.ts"
    archive = archive_fixture["small_archive"](outside)
    requests = []
    download_started = Event()
    release_download = Event()

    class Provider(BaseHTTPRequestHandler):
        def log_message(self, *_args):
            pass

        def do_GET(self):
            requests.append(self.path)
            download_started.set()
            if not release_download.wait(10):
                self.send_error(503)
                return
            self.send_response(200)
            self.send_header("Content-Length", str(len(archive)))
            self.end_headers()
            self.wfile.write(archive)

    with ThreadingHTTPServer(("127.0.0.1", 0), Provider) as provider:
        wrapper = work / "with-fixture-port"
        wrapper.write_text(f"#!{sys.executable}\nimport os, sys\n"
                           f"os.execve({str(extractor)!r}, [{str(extractor)!r}, sys.argv[1]], "
                           f"{{'BIND_TARBALL_FIXTURE_PORT': {str(provider.server_port)!r}}})\n")
        wrapper.chmod(0o755)
        thread = Thread(target=provider.serve_forever)
        thread.start()
        try:
            attempt = "a" * 32
            path = work / "launcher.sock"
            with client_fixture["accept_client"](client_binary, path) as (client, peer):
                with launcher["start"](peer, root, wrapper, attempt) as process:
                    peer.close()
                    try:
                        assert download_started.wait(5)
                        run([binary, "sweep", root, str(NOW)], expected="REMOVED 0")
                        assert (attempts / attempt).is_dir()
                    finally:
                        release_download.set()
                    stdout, stderr = client.communicate(timeout=15)
                    assert client.returncode == 0 and not stderr, (client.returncode, stderr)
                    assert client_fixture["TAINT"] not in stdout
                    receipt_repo, receipt_sha, receipt_attempt, directory = stdout.decode("ascii").strip().split()
                    launcher["finish"](process, 0)
        finally:
            provider.shutdown()
            thread.join()
    repo, sha = launcher["REPOSITORY"], launcher["SHA"]
    assert (receipt_repo, receipt_sha, receipt_attempt) == (repo, sha, attempt)
    assert requests == [f"/owner/success/legacy.tar.gz/{sha}?token=disposable%2Fprivate-signature=="]
    tree = attempts / receipt_attempt / directory
    run([binary, "hold", root, repo, sha], expected="MISS")
    run(admission_args(binary, root, repo, sha, receipt_attempt, directory,
                       receipt_repo=receipt_repo, receipt_sha=receipt_sha),
        expected="PUBLISHED")
    admitted = root / repo / sha
    assert {p.relative_to(admitted).as_posix(): p.read_bytes() for p in admitted.rglob("*") if p.is_file()} == {
        "wrapper/src/app.ts": archive_fixture["SOURCE"], "wrapper/tsconfig.json": archive_fixture["TSCONFIG"],
    }
    assert not tree.exists() and not list(attempts.iterdir()) and not outside.exists()
    print("PASS pinned Mesh socket client, launcher, streamed tarball extraction, and native admission",
          flush=True)


def verify_budget(bin_path, work, db):
    db.query("CREATE ROLE bind_worker LOGIN; CREATE ROLE bind_observer LOGIN", database="postgres")
    db.query("CREATE DATABASE bind_test", database="postgres")
    db.query(Path(f"{MIGRATION}.up.sql").read_text())
    db.query("SELECT * FROM public.github_budget", "bind_observer", error="42501")
    ids = count()
    base_env = {**os.environ, "FIXTURE_DB": db.url("bind_worker", "bind_test")}

    def attempt(installation, n=1, tier="background", now=NOW, **options):
        clock = work / f"clock-{next(ids)}"
        clock.write_text("0")
        return ([bin_path, "attempt", str(installation), tier, str(n), clock, str(now)],
                {**base_env, **{key: str(value) for key, value in options.items()}})

    def budget(installation):
        return db.query(f"SELECT remaining, reset_ms, retry_ms FROM public.github_budget "
                        f"WHERE installation_id = {installation}")

    def seed(installation, remaining, reset=RESET):
        db.query("INSERT INTO public.github_budget (installation_id, remaining, reset_ms, reported_remaining) "
                 f"VALUES ({installation}, {remaining}, {reset}, {remaining})")

    run([bin_path, "policy", str(NOW)], expected="POLICY")
    seed(1, 1001)
    with ThreadPoolExecutor(max_workers=4) as pool:
        requests = [pool.submit(subprocess.run, args, env=env, text=True, capture_output=True, timeout=15)
                    for args, env in [attempt(1) for _ in range(4)]]
        outcomes = [future.result() for future in requests]
    assert all(result.returncode == 0 for result in outcomes), outcomes
    assert sorted(result.stdout.strip() for result in outcomes) == [
        "CALL 0\nDONE 1", *[f"DEFER {RESET}"] * 3
    ], outcomes
    assert budget(1) == f"1000|{RESET}|0"
    seed(2, 101)
    run(*attempt(2, 2, "interactive"), expected=f"CALL 0\nDEFER {RESET}")
    assert budget(2) == f"100|{RESET}|0"
    run(*attempt(2, tier="interactive", now=RESET), expected="CALL 0\nDONE 1")

    with ExitStack() as stack:
        holders = [stack.enter_context(held(*attempt(3, HOLD_CALL=0), "CALL 0")) for _ in range(4)]
        run(*attempt(3), expected=f"DEFER {NOW + 1000}")
        run(*attempt(4), expected="CALL 0\nDONE 1")
        killed = holders.pop()
        killed.kill()
        killed.wait(timeout=5)
        deadline = time.monotonic() + 5
        while db.query("SELECT count(*) FROM pg_stat_activity WHERE usename = 'bind_worker'") != "3":
            if time.monotonic() >= deadline:
                raise AssertionError("postgres still holds the dead attempt's session")
            time.sleep(0.01)
        run(*attempt(3), expected="CALL 0\nDONE 1")
        for proc in holders:
            release(proc, "DONE 1")
    assert budget(3) == f"4995|{NOW + 3600000}|0"
    print("PASS four installation slots, process-death release, and atomic budget floors", flush=True)

    ready = work / "ready"
    args, env = attempt(5, 27, REMAINING=3100, RESET=RESET // 1000, HOLD_CALL=25, HOLD_SIGNAL=ready)
    with subprocess.Popen(args, env=env, text=True, stdin=subprocess.PIPE,
                          stdout=subprocess.PIPE, stderr=subprocess.PIPE) as proc:
        try:
            deadline = time.monotonic() + 15
            while not ready.is_file():
                if proc.poll() is not None or time.monotonic() >= deadline:
                    raise AssertionError("attempt did not reach its 26th call")
                time.sleep(0.01)
            assert budget(5) == f"3075|{RESET}|0"
            assert db.query("SELECT reported_remaining FROM public.github_budget WHERE installation_id = 5") == "3100"
            release(proc, "\n".join([*(f"CALL {index * 100}" for index in range(27)), "DONE 27"]))
        finally:
            if proc.poll() is None:
                proc.kill()
    assert budget(5) == f"3074|{RESET}|0"
    seed(6, 1001)
    run(*attempt(6, 3, HTTP_STATUS=304), expected="CALL 0\nCALL 100\nCALL 200\nDONE 3")
    assert budget(6) == f"1001|{RESET}|0"
    run(*attempt(7, 2, REMAINING=2500, RESET=RESET // 1000, FAIL_CALL=1),
        expected="stub transport failed", error=True)
    assert budget(7) == f"2500|{RESET}|0"
    run(*attempt(8, 3, HTTP_STATUS=429, RETRY=17, REMAINING=3900, RESET=RESET // 1000),
        expected=f"CALL 0\nDEFER {NOW + 17000}")
    assert budget(8) == f"3900|{RESET}|{NOW + 17000}"
    run(*attempt(8, tier="interactive", now=NOW + 16999), expected=f"DEFER {NOW + 17000}")
    run(*attempt(8, now=NOW + 17000), expected="CALL 0\nDONE 1")
    run(*attempt(9, 2, HTTP_STATUS=403, RESET=RESET // 1000), expected=f"CALL 0\nDEFER {RESET}")
    run(*attempt(10, 2, HTTP_STATUS=429, FAILED=3), expected=f"CALL 0\nDEFER {NOW + 480000}")
    run(*attempt(11, 2, tier="interactive", REMAINING=1000, RESET=RESET // 1000),
        expected="CALL 0\nCALL 100\nDONE 2")
    run(*attempt(11, 2), expected=f"DEFER {RESET}")
    run(*attempt(12, 2, REMAINING=12300, RESET=RESET // 1000), expected="CALL 0\nCALL 100\nDONE 2")
    assert budget(12) == f"12298|{RESET}|0"
    seed(13, 1500)
    run(*attempt(13, HTTP_STATUS=429, REMAINING=5, RESET=(RESET - 1000) // 1000, RETRY=10),
        expected=f"CALL 0\nDEFER {NOW + 10000}")
    assert budget(13) == f"1499|{RESET}|{NOW + 10000}"
    print("PASS fake-clock pacing, header publication and 304, reset, Retry-After, and backoff", flush=True)
    db.query(Path(f"{MIGRATION}.down.sql").read_text())
    assert db.query("SELECT to_regclass('public.github_budget') IS NULL") == "t"


@contextmanager
def worker_process(binary, role, root):
    with socket.socket() as reserved:
        reserved.bind(("127.0.0.1", 0))
        port = reserved.getsockname()[1]
    env = {key: value for key, value in os.environ.items() if not key.startswith("BIND_")}
    env.update(BIND_WORKER_ROLE=role, BIND_SANDBOX_CHECKOUT_DIR=str(root), HTTP_PORT=str(port))
    with subprocess.Popen([binary], env=env, text=True,
                          stdout=subprocess.PIPE, stderr=subprocess.PIPE) as proc:
        try:
            deadline = time.monotonic() + 10
            while time.monotonic() < deadline and proc.poll() is None:
                conn = HTTPConnection("127.0.0.1", port, timeout=1)
                try:
                    conn.request("GET", "/healthz")
                    with conn.getresponse() as response:
                        assert response.status == 200
                        assert response.read() == b'{"status":"ok","name":"worker"}'
                    break
                except OSError:
                    time.sleep(0.05)
                finally:
                    conn.close()
            else:
                raise AssertionError("checkout sweep worker did not become healthy")
            yield proc
            proc.terminate()
            stdout, stderr = proc.communicate(timeout=5)
            assert proc.returncode == 0, (stdout, stderr)
            if role != "sandbox":
                assert "repo.sweep" not in stdout + stderr
        finally:
            if proc.poll() is None:
                proc.kill()
                proc.wait(timeout=5)


def verify_sandbox_worker(worker, fixture, work):
    root = work / "sandbox-checkouts"
    root.mkdir(mode=0o700)
    now = time.time_ns()
    expired = now - 90_000_000_000_000
    old = checkout(root, 1, "a" * 40, expired)
    fresh = checkout(root, 1, "b" * 40, now)
    leased = checkout(root, 2, "c" * 40, expired)

    with worker_process(worker, "trusted", root):
        assert old.is_dir()
    with held([fixture, "hold", root, "2", leased.name], None, f"HELD {leased}") as reader:
        with worker_process(worker, "sandbox", root) as sandbox:
            assert select.select([sandbox.stdout], [], [], 10)[0], "missing startup sweep"
            assert sandbox.stdout.readline().strip() == "repo.sweep removed 1 checkouts"
            assert not old.exists() and fresh.is_dir() and leased.is_dir()
        release(reader, "READ checkout content")
    with worker_process(worker, "sandbox", root) as sandbox:
        assert select.select([sandbox.stdout], [], [], 10)[0], "missing restart sweep"
        assert sandbox.stdout.readline().strip() == "repo.sweep removed 1 checkouts"
        assert fresh.is_dir() and not leased.exists()
    print("PASS deployed sandbox startup and restart sweep, active lease protection, and clean shutdown", flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--worker", action="store_true", help="also verify the deployed sandbox worker entrypoint")
    parser.add_argument("--tarball", action="store_true", help="also verify admission of a real launcher stage")
    args = parser.parse_args()
    # The USTAR fixture includes an absolute link target limited to 100 bytes.
    with tempfile.TemporaryDirectory(prefix="bind-repo-maintenance-", dir="/tmp" if args.tarball else None) as temp:
        work = Path(temp).resolve()
        compiler = os.environ.get("MESHC", "meshc")
        ignore = shutil.ignore_patterns(".build", ".mesh", "mesh.lock", "__pycache__")
        if args.worker:
            stage = runpy.run_path(str(ROOT / "services/worker/tests/fixture_sources.py"))["stage_worker_sources"]
            package = stage(ROOT, work) / "repo_maintenance"
        else:
            package = work / "repo_maintenance"
            shutil.copytree(HERE.parent, package, ignore=ignore)
            subprocess.run([package / "build-native.sh"], check=True, timeout=30)
        binary = work / "fixture"
        subprocess.run([compiler, "build", package / "tests", "--output", binary], check=True, timeout=60)
        verify_sweep(binary, work)
        verify_stage_sweep(binary, work)
        verify_eviction(binary, work)
        verify_admission(binary, work)
        if args.tarball:
            verify_archive_admission(binary, work / "archive-admission")
        sweep = work / "repo-sweep"
        subprocess.run([compiler, "build", package / "sweep", "--output", sweep], check=True, timeout=60)
        root = work / "scheduled"
        root.mkdir(mode=0o700)
        old = checkout(root, 1, "a" * 40, time.time_ns() - 90_000_000_000_000)
        with held([sweep, "--hourly", root], None, "repo.sweep removed 1 checkouts") as launched:
            assert launched.poll() is None and not old.exists()
            launched.terminate()
            assert launched.wait(timeout=5) == 0
        print("PASS worker-local hourly runner's initial sweep", flush=True)
        if args.worker:
            worker = work / "worker"
            subprocess.run([compiler, "build", package.parent, "--output", worker], check=True, timeout=120)
            verify_sandbox_worker(worker, binary, work)
        with POSTGRES(work) as db:
            verify_budget(binary, work, db)


if __name__ == "__main__":
    main()
