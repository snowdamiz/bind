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
OBJECT_BYTES = 8_000_000
ORDINAL_BYTES = 6
R2_COUNT = 1_000
OPERATIONS = ("PUT", "GET", "LIST")
R2_ENV = {
    "BIND_R2_ACCOUNT_ID",
    "BIND_R2_BUCKET",
    "BIND_R2_ACCESS_KEY_ID",
    "BIND_R2_SECRET_ACCESS_KEY",
}


class GateError(Exception):
    pass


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


@contextmanager
def minio_config(binary, directory):
    with socket.socket() as reserved:
        reserved.bind(("127.0.0.1", 0))
        host = f"127.0.0.1:{reserved.getsockname()[1]}"
    endpoint = f"http://{host}"
    access_key, secret = secrets.token_hex(12), secrets.token_hex(24)
    store = directory / "minio"
    store.mkdir()
    env = {
        "PATH": os.defpath,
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
            opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))
            for _ in range(100):
                if server.poll() is not None:
                    raise GateError("disposable MinIO exited during startup")
                try:
                    with opener.open(f"{endpoint}/minio/health/ready", timeout=1) as response:
                        if response.status == 200:
                            break
                except (urllib.error.URLError, TimeoutError):
                    time.sleep(0.1)
            else:
                raise GateError("disposable MinIO readiness timeout")

            bucket = "bind-objectstore-smoke"
            aws_env = {
                "PATH": os.environ.get("PATH", os.defpath),
                "HOME": str(directory),
                "AWS_CONFIG_FILE": os.devnull,
                "AWS_SHARED_CREDENTIALS_FILE": os.devnull,
                "AWS_EC2_METADATA_DISABLED": "true",
                "AWS_ACCESS_KEY_ID": access_key,
                "AWS_SECRET_ACCESS_KEY": secret,
            }
            create = subprocess.run(
                ["aws", "--endpoint-url", endpoint, "--region", "us-east-1", "--no-cli-pager",
                 "s3api", "create-bucket", "--bucket", bucket],
                env=aws_env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=30,
            )
            if create.returncode:
                raise GateError("failed to create the disposable MinIO bucket")
            yield {
                "BIND_OBJECTSTORE_HOST": host,
                "BIND_OBJECTSTORE_BUCKET": bucket,
                "BIND_OBJECTSTORE_REGION": "us-east-1",
                "BIND_OBJECTSTORE_ACCESS_KEY": access_key,
                "BIND_OBJECTSTORE_SECRET": secret,
                "BIND_OBJECTSTORE_TLS": "0",
            }
        finally:
            stop_process(server)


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


def report(args, prefix, count, samples, errors):
    complete = all(len(samples[op]) == count for op in OPERATIONS) and not errors
    mode = "Cloudflare R2 (us jurisdiction)" if args.r2 else "Disposable loopback MinIO smoke"
    outcome = ("PASS" if complete else "FAIL") + ("" if args.r2 else " (local smoke)")
    lines = [
        "# T0.3.4 signed object-store gate", "",
        f"- Run UTC: {datetime.now(timezone.utc).isoformat()}",
        f"- Target: {mode}",
        f"- Machine: {platform.system()} {platform.release()} {platform.machine()}",
        f"- Command: `{shlex.join(['python3', *sys.argv])}`",
        f"- Run prefix: `{prefix}`",
        f"- Workload: {count:,} objects × {OBJECT_BYTES:,} bytes",
        f"- Errors: {len(errors):,}",
        f"- Result: **{outcome}**", "",
        "| Operation | Successful | P50 | P99 |", "| --- | ---: | ---: | ---: |",
    ]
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
    parser.add_argument("--smoke-count", type=int, default=8, metavar="N", help="objects in the local MinIO smoke")
    parser.add_argument("--meshc", default="meshc", help="Mesh compiler executable")
    parser.add_argument("--report", type=Path, help="write the Markdown report to this path")
    args = parser.parse_args()
    if not args.r2 and not 1 <= args.smoke_count < R2_COUNT:
        parser.error("--smoke-count must be between 1 and 999")

    count = R2_COUNT if args.r2 else args.smoke_count
    prefix = f"bind-objectstore-gate/{secrets.token_hex(12)}/segments +%&?/café/"
    samples = {op: [] for op in OPERATIONS}
    errors = []
    try:
        config = r2_config() if args.r2 else None
        with tempfile.TemporaryDirectory(prefix="bind-objectstore-") as directory, ExitStack() as stack:
            directory = Path(directory)
            binary = directory / "gate"
            build_env = {name: value for name, value in os.environ.items() if name not in R2_ENV}
            subprocess.run(
                [args.meshc, "build", str(HERE), "--opt-level", "2", "--output", str(binary)],
                env=build_env, check=True, timeout=180,
            )
            if config is None:
                config = stack.enter_context(minio_config(args.minio, directory))
            config["BIND_OBJECTSTORE_PREFIX"] = prefix
            fixture = directory / "payload"
            fixture.write_bytes(secrets.token_bytes(OBJECT_BYTES - ORDINAL_BYTES))
            writer = stack.enter_context(worker(binary, {
                **config,
                "BIND_OBJECTSTORE_FIXTURE": str(fixture),
                "BIND_OBJECTSTORE_FIXTURE_SIZE": str(OBJECT_BYTES - ORDINAL_BYTES),
            }))
            observer = stack.enter_context(worker(binary, config))
            exercise(writer, observer, count, samples, errors)
    except GateError as error:
        errors.append(str(error))
    except (OSError, subprocess.SubprocessError):
        errors.append("gate subprocess or I/O failed")
    return report(args, prefix, count, samples, errors)


if __name__ == "__main__":
    raise SystemExit(main())
