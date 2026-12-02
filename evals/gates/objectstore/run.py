#!/usr/bin/env python3
"""Build the Mesh worker and run the T0.3.4 object-store gate."""

import argparse
from contextlib import ExitStack, contextmanager
from datetime import datetime, timezone
import os
from pathlib import Path
import platform
import re
import secrets
import select
import shlex
import socket
import subprocess
import sys
import tempfile
import time
import urllib.error
import urllib.request


HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[2]
OBJECT_BYTES = 8_000_000
ORDINAL_BYTES = 6
R2_COUNT = 1_000
HOSTED_COUNT = 8
MINIO_IMAGE = "cgr.dev/chainguard/minio@sha256:35c1d3c16b7c042cf841993813a59533ac5b05638bb0dde72ebef5af8c8104b0"
OPERATIONS = ("PUT", "GET", "LIST")
R2_ENV = {
    "BIND_R2_ACCOUNT_ID",
    "BIND_R2_BUCKET",
    "BIND_R2_ACCESS_KEY_ID",
    "BIND_R2_SECRET_ACCESS_KEY",
}


class GateError(Exception):
    pass


def subprocess_failure(phase, error):
    # Exception strings can contain subprocess arguments, paths, or output.
    # Keep only a fixed phase and structured status, never raw exception data.
    details = [type(error).__name__]
    if isinstance(error, OSError) and isinstance(error.errno, int):
        details.append(f"errno={error.errno}")
    if isinstance(error, subprocess.CalledProcessError) and isinstance(error.returncode, int):
        details.append(f"exit={error.returncode}")
    return f"gate subprocess or I/O failed during {phase} ({', '.join(details)})"


@contextmanager
def subprocess_phase(phase):
    try:
        yield
    except (OSError, subprocess.SubprocessError) as error:
        raise GateError(subprocess_failure(phase, error)) from None


def r2_config():
    if any(not os.environ.get(name) for name in R2_ENV):
        raise GateError("missing BIND_R2_* environment configuration")
    account = os.environ["BIND_R2_ACCOUNT_ID"]
    if not re.fullmatch(r"[0-9a-f]{32}", account):
        raise GateError("invalid R2 account ID")
    return {
        "BIND_OBJECTSTORE_HOST": f"{account}.us.r2.cloudflarestorage.com",
        "BIND_OBJECTSTORE_BUCKET": os.environ["BIND_R2_BUCKET"],
        "BIND_OBJECTSTORE_REGION": "auto",
        "BIND_OBJECTSTORE_ACCESS_KEY": os.environ["BIND_R2_ACCESS_KEY_ID"],
        "BIND_OBJECTSTORE_SECRET": os.environ["BIND_R2_SECRET_ACCESS_KEY"],
        "BIND_OBJECTSTORE_TLS": "1",
    }


def stop_process(process):
    if process.poll() is None:
        process.terminate()
        try:
            process.wait(timeout=5)
        except subprocess.TimeoutExpired:
            process.kill()
            process.wait()


def recorded_mesh_pin():
    result = subprocess.run(
        ["git", "ls-tree", "HEAD", "--", "vendor/mesh"], cwd=ROOT,
        capture_output=True, text=True, check=True, timeout=10,
    )
    match = re.fullmatch(r"160000 commit ([0-9a-f]{40})\tvendor/mesh\n", result.stdout)
    if not match:
        raise GateError("missing recorded Mesh gitlink")
    return match[1]


def require_mesh_pin(meshc, pin, env):
    result = subprocess.run(
        [meshc, "--version"], cwd=ROOT, env=env,
        capture_output=True, text=True, check=True, timeout=15,
    )
    if f"(git {pin})" not in result.stdout:
        raise GateError("Mesh compiler source revision does not match the recorded gitlink")


def await_minio(host, alive):
    endpoint = f"http://{host}"
    opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))
    deadline = time.monotonic() + 30
    while time.monotonic() < deadline:
        if not alive():
            raise GateError("disposable MinIO exited during startup")
        try:
            with opener.open(f"{endpoint}/minio/health/ready", timeout=1) as response:
                if response.status == 200:
                    return
        except (urllib.error.URLError, TimeoutError, ConnectionResetError):
            time.sleep(0.1)
    raise GateError("disposable MinIO readiness timeout")


def create_bucket(host, directory, access_key, secret):
    # Explicit loopback endpoint, disposable credentials and no shared AWS
    # configuration, proxy, account lookup or instance metadata access.
    if not re.fullmatch(r"127\.0\.0\.1:[0-9]+", host):
        raise GateError("disposable MinIO must bind IPv4 loopback")
    bucket = "bind-objectstore-smoke"
    aws_env = {
        "PATH": os.environ.get("PATH", os.defpath),
        "HOME": str(directory),
        "AWS_CONFIG_FILE": os.devnull,
        "AWS_SHARED_CREDENTIALS_FILE": os.devnull,
        "AWS_EC2_METADATA_DISABLED": "true",
        "AWS_ACCESS_KEY_ID": access_key,
        "AWS_SECRET_ACCESS_KEY": secret,
        "AWS_MAX_ATTEMPTS": "1",
    }
    create = subprocess.run(
        ["aws", "--endpoint-url", f"http://{host}", "--region", "us-east-1",
         "--no-cli-pager", "s3api", "create-bucket", "--bucket", bucket],
        env=aws_env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=30,
    )
    if create.returncode:
        raise GateError("failed to create the disposable MinIO bucket")
    return {
        "BIND_OBJECTSTORE_HOST": host,
        "BIND_OBJECTSTORE_BUCKET": bucket,
        "BIND_OBJECTSTORE_REGION": "us-east-1",
        "BIND_OBJECTSTORE_ACCESS_KEY": access_key,
        "BIND_OBJECTSTORE_SECRET": secret,
        "BIND_OBJECTSTORE_TLS": "0",
    }


@contextmanager
def minio_config(binary, directory):
    with socket.socket() as reserved:
        reserved.bind(("127.0.0.1", 0))
        host = f"127.0.0.1:{reserved.getsockname()[1]}"
    access_key, secret = secrets.token_hex(12), secrets.token_hex(24)
    store = directory / "minio"
    store.mkdir()
    env = {
        "PATH": os.environ.get("PATH", os.defpath),
        "HOME": str(directory),
        "MINIO_ROOT_USER": access_key,
        "MINIO_ROOT_PASSWORD": secret,
        "MINIO_BROWSER": "off",
    }
    with subprocess.Popen(
        [binary, "server", "--address", host, "--console-address", "127.0.0.1:0", "--quiet", str(store)],
        env=env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
    ) as server:
        try:
            await_minio(host, lambda: server.poll() is None)
            yield create_bucket(host, directory, access_key, secret)
        finally:
            stop_process(server)


@contextmanager
def hosted_minio_config(directory):
    # The hosted runner has a pre-pulled, digest-pinned image and local
    # Docker daemon. Never fetch images implicitly or reuse a bucket/volume.
    name = "bind-objectstore-" + secrets.token_hex(12)
    access_key, secret = secrets.token_hex(12), secrets.token_hex(24)
    env = {
        "PATH": os.environ.get("PATH", os.defpath),
        "HOME": str(directory),
        "MINIO_ROOT_USER": access_key,
        "MINIO_ROOT_PASSWORD": secret,
        "MINIO_BROWSER": "off",
    }
    # Explicit local daemon (not a user's configured remote Docker context).
    docker = ["docker", "--host", "unix:///var/run/docker.sock"]
    try:
        with subprocess_phase("disposable MinIO container startup"):
            subprocess.run([
                *docker, "run", "--pull=never", "--detach", "--rm", "--name", name,
                "--publish", "127.0.0.1::9000", "--tmpfs", "/data:rw,mode=1777,size=2g",
                "--env", "MINIO_ROOT_USER", "--env", "MINIO_ROOT_PASSWORD",
                "--env", "MINIO_BROWSER", MINIO_IMAGE, "server", "/data",
            ], env=env, check=True, stdout=subprocess.DEVNULL, timeout=30)
        with subprocess_phase("disposable MinIO port lookup"):
            host = subprocess.check_output(
                [*docker, "port", name, "9000/tcp"], env=env, text=True, timeout=10,
            ).strip()
        if not re.fullmatch(r"127\.0\.0\.1:[0-9]+", host):
            raise GateError("disposable MinIO must bind IPv4 loopback")
        with subprocess_phase("disposable MinIO readiness"):
            await_minio(host, lambda: True)
        with subprocess_phase("disposable bucket creation"):
            config = create_bucket(host, directory, access_key, secret)
        yield config
    finally:
        with subprocess_phase("disposable MinIO cleanup"):
            cleanup = subprocess.run(
                [*docker, "rm", "--force", name], env=env, capture_output=True,
                text=True, timeout=15,
            )
        if cleanup.returncode and "No such container" not in cleanup.stderr:
            raise GateError("disposable MinIO cleanup failed")


@contextmanager
def worker(binary, config):
    with subprocess.Popen(
        [str(binary)], env=config, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
        stderr=subprocess.DEVNULL, text=True, encoding="utf-8",
    ) as process:
        try:
            if receive(process) != "READY":
                raise GateError("Mesh worker initialization failed")
            yield process
        finally:
            with subprocess_phase("Mesh worker cleanup"):
                process.stdin.close()
                try:
                    process.wait(timeout=5)
                except subprocess.TimeoutExpired:
                    stop_process(process)


def dispatch(process, operation, index):
    process.stdin.write(f"{operation} {index}\n")
    process.stdin.flush()


def receive(process):
    ready, _, _ = select.select([process.stdout], [], [], 45)
    if not ready:
        raise GateError("Mesh worker response timeout")
    line = process.stdout.readline()
    if not line:
        raise GateError("Mesh worker exited before replying")
    return line.rstrip("\n")


def collect(process, operation, index, samples, errors):
    line = receive(process)
    match = re.fullmatch(r"OK ([0-9]+)", line)
    if match:
        samples[operation].append(int(match[1]))
        return True
    # Only fixed diagnostics and a numeric HTTP status leave the worker protocol.
    if re.fullmatch(r"ERROR (?:PUT|GET|LIST): HTTP [1-5][0-9]{2}", line):
        reason = line.removeprefix("ERROR ")
    elif line in {
        "ERROR LIST did not return the just-acknowledged key first",
        "ERROR GET content mismatch",
        "ERROR invalid ListObjectsV2 response",
    }:
        reason = line.removeprefix("ERROR ")
    else:
        reason = "signed request failed"
    errors.append(f"{operation} {index} ({reason})")
    return False


def exercise(writer, observer, count, samples, errors):
    written = []
    dispatch(writer, "PUT", 1)
    for index in range(1, count + 1):
        succeeded = collect(writer, "PUT", index, samples, errors)
        if succeeded:
            written.append(index)
            dispatch(observer, "LIST", index)
        # Keep only one PUT in flight. The observer tests the preceding PUT
        # while the next one can run, without polling or retrying visibility.
        if index < count:
            dispatch(writer, "PUT", index + 1)
        if succeeded:
            collect(observer, "LIST", index, samples, errors)
    for index in written:
        dispatch(writer, "GET", index)
        collect(writer, "GET", index, samples, errors)


def percentile(samples, percentile_rank):
    if not samples:
        return "—"
    rank = (len(samples) * percentile_rank + 99) // 100
    return f"{sorted(samples)[rank - 1] / 1_000_000:.3f} ms"


def report(args, prefix, count, samples, errors, pin, compiler_verified):
    complete = all(len(samples[op]) == count for op in OPERATIONS) and not errors
    if args.r2:
        complete = complete and count == R2_COUNT
    elif args.hosted_smoke:
        complete = complete and count == HOSTED_COUNT
    mode = (
        "Cloudflare R2 (us jurisdiction)" if args.r2 else
        "Hosted bounded loopback MinIO smoke" if args.hosted_smoke else
        "Disposable loopback MinIO smoke"
    )
    complete = complete and compiler_verified
    outcome = ("PASS" if complete else "FAIL") + ("" if args.r2 else " (local smoke)")
    lines = [
        "# Signed object-store bulk gate (T0.3.4 component)", "",
        f"- Run UTC: {datetime.now(timezone.utc).isoformat()}",
        f"- Target: {mode}",
        f"- Machine: {platform.system()} {platform.release()} {platform.machine()}",
        f"- Recorded Mesh commit: `{pin or 'unavailable'}`",
        f"- Compiler source identity matched: {'yes' if compiler_verified else 'no'}",
        f"- Command: `{shlex.join(['python3', *sys.argv])}`",
        f"- Run prefix: `{prefix}`",
        f"- Workload: {count:,} objects × {OBJECT_BYTES:,} bytes",
        f"- Errors: {len(errors):,}",
        f"- Bulk PUT/LIST/GET result: **{outcome}**",
        "- Full T0.3.4 acceptance: **PENDING** — this gate does not qualify conditional writes, "
        "exact-key confirmation, or close-sentinel and retirement-marker fencing against delayed appends.", "",
        "| Operation | Successful | P50 | P99 |", "| --- | ---: | ---: | ---: |",
    ]
    if args.hosted_smoke:
        lines.insert(5, f"- MinIO image: `{MINIO_IMAGE}`")
    for op in OPERATIONS:
        data = samples[op]
        lines.append(f"| {op} | {len(data):,} | {percentile(data, 50)} | {percentile(data, 99)} |")
    if errors:
        lines.extend(["", *(f"- {error}" for error in errors[:10])])
    if not args.r2:
        lines.extend(["", "Live US-jurisdiction R2 acceptance remains pending."])
    text = "\n".join(lines) + "\n"
    print(text, end="")
    if args.report:
        args.report.parent.mkdir(parents=True, exist_ok=True)
        args.report.write_text(text, encoding="utf-8")
    return 0 if complete else 1


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    target = parser.add_mutually_exclusive_group(required=True)
    target.add_argument("--r2", action="store_true", help="run all 1,000 objects against a disposable US R2 bucket")
    target.add_argument("--minio", metavar="BINARY", help="start a disposable loopback MinIO server")
    target.add_argument("--hosted-smoke", action="store_true",
                        help="fixed eight-object fixture with a pre-pulled pinned local Docker MinIO image")
    parser.add_argument("--smoke-count", type=int, metavar="N", help="objects in the --minio smoke (default 8)")
    parser.add_argument("--meshc", default="meshc", help="Mesh compiler executable")
    parser.add_argument("--report", type=Path, help="write the Markdown report to this path")
    args = parser.parse_args()
    if args.smoke_count is not None and not args.minio:
        parser.error("--smoke-count is only valid with --minio")
    if args.smoke_count is not None and not 1 <= args.smoke_count < R2_COUNT:
        parser.error("--smoke-count must be between 1 and 999")

    count = R2_COUNT if args.r2 else (args.smoke_count or HOSTED_COUNT)
    prefix = f"bind-objectstore-gate/{secrets.token_hex(12)}/segments +%&?/café/"
    samples = {op: [] for op in OPERATIONS}
    errors = []
    pin = None
    compiler_verified = False
    phase = "gate configuration"
    try:
        if args.hosted_smoke and any(name in os.environ for name in R2_ENV):
            raise GateError("hosted smoke must not receive R2 credentials or account configuration")
        config = r2_config() if args.r2 else None
        phase = "gate temporary workspace"
        with tempfile.TemporaryDirectory(prefix="bind-objectstore-") as directory, ExitStack() as stack:
            directory = Path(directory)
            binary = directory / "gate"
            build_env = {name: value for name, value in os.environ.items() if name not in R2_ENV}
            phase = "recorded Mesh gitlink lookup"
            pin = recorded_mesh_pin()
            phase = "Mesh compiler version check"
            require_mesh_pin(args.meshc, pin, build_env)
            compiler_verified = True
            phase = "Mesh worker compilation"
            subprocess.run(
                [args.meshc, "build", str(HERE), "--opt-level", "2", "--output", str(binary)],
                env=build_env, check=True, timeout=180,
            )
            if config is None:
                phase = "disposable MinIO setup"
                fixture_store = hosted_minio_config(directory) if args.hosted_smoke else minio_config(args.minio, directory)
                config = stack.enter_context(fixture_store)
            config["BIND_OBJECTSTORE_PREFIX"] = prefix
            phase = "synthetic payload preparation"
            fixture = directory / "payload"
            fixture.write_bytes(secrets.token_bytes(OBJECT_BYTES - ORDINAL_BYTES))
            phase = "Mesh writer startup"
            writer = stack.enter_context(worker(binary, {
                **config,
                "BIND_OBJECTSTORE_FIXTURE": str(fixture),
                "BIND_OBJECTSTORE_FIXTURE_SIZE": str(OBJECT_BYTES - ORDINAL_BYTES),
            }))
            phase = "Mesh observer startup"
            observer = stack.enter_context(worker(binary, config))
            phase = "bulk worker exercise"
            exercise(writer, observer, count, samples, errors)
            phase = "gate resource cleanup"
    except GateError as error:
        errors.append(str(error))
    except (OSError, subprocess.SubprocessError) as error:
        errors.append(subprocess_failure(phase, error))
    return report(args, prefix, count, samples, errors, pin, compiler_verified)


if __name__ == "__main__":
    raise SystemExit(main())
