#!/usr/bin/env python3
"""Host-wide atomic release executor (T0.4.5)."""
from __future__ import annotations

import argparse
import contextlib
import errno
import fcntl
import hashlib
import json
import math
import os
import re
import secrets
import select
import shutil
import socket
import subprocess
import sys
import tarfile
import tempfile
import time
import urllib.error
import urllib.request
from dataclasses import dataclass, field
from datetime import datetime, timezone
from pathlib import Path
from typing import Any, Iterator

from bind_deploy.contract import (SERVICES, UNIT, endpoints, json_load, manifest_identity, number, units)
from bind_deploy.live_metrics import workload_snapshot, workload_delta, validate_progress
from bind_deploy.authority import (
    Admission, AuthorityUnavailable, AuthorityUncertain, require_empty_result, state_binding, validate_cluster,
    validate_identity, validate_migration_receipt, validate_plan, validate_reservation, validate_snapshot,
)

EXIT_OK = 0
EXIT_ERROR = 1
EXIT_ROLLED_BACK = 2
EXIT_ROLLBACK_FAILED = 3
EXIT_LOCK_BUSY = 75

RELEASE_ID_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$")
SHA256_RE = re.compile(r"^[0-9a-f]{64}$")


def utc_now_iso() -> str:
    return datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%S.%fZ")


def validate_release_id(release_id: str) -> str:
    if not isinstance(release_id, str) or not RELEASE_ID_RE.fullmatch(release_id):
        raise ValueError(f"Invalid release_id {release_id!r}; must match {RELEASE_ID_RE.pattern}")
    return release_id


def sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as f:
        for chunk in iter(lambda: f.read(1024 * 1024), b""):
            h.update(chunk)
    return h.hexdigest()


def fsync_dir(path: Path) -> None:
    try:
        fd = os.open(str(path), os.O_RDONLY)
        try:
            os.fsync(fd)
        finally:
            os.close(fd)
    except OSError:
        raise


def atomic_write_json(path: Path, data: Any) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp_path = path.parent / f".{path.name}.tmp.{os.getpid()}.{secrets.token_hex(4)}"
    payload = json.dumps(data, indent=2, sort_keys=True) + "\n"
    try:
        with tmp_path.open("w", encoding="utf-8") as f:
            f.write(payload)
            f.flush()
            os.fsync(f.fileno())
        os.replace(tmp_path, path)
        fsync_dir(path.parent)
    finally:
        if tmp_path.exists():
            with contextlib.suppress(OSError):
                tmp_path.unlink()


def atomic_symlink(target: Path, link_path: Path) -> None:
    link_path.parent.mkdir(parents=True, exist_ok=True)
    tmp_link = link_path.parent / f".{link_path.name}.tmp.{os.getpid()}.{secrets.token_hex(4)}"
    try:
        os.symlink(str(target), str(tmp_link))
        os.replace(tmp_link, link_path)
        fsync_dir(link_path.parent)
    finally:
        if tmp_link.is_symlink() or tmp_link.exists():
            with contextlib.suppress(OSError):
                tmp_link.unlink()


def append_jsonl(path: Path, record: dict[str, Any]) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    if path.is_symlink():
        raise ValueError("Audit file may not be a symlink")
    line = json.dumps(record, sort_keys=True) + "\n"
    with path.open("a", encoding="utf-8") as f:
        f.write(line)
        f.flush()
        os.fsync(f.fileno())


class LockBusyError(RuntimeError):
    def __init__(self, message: str, holder: dict[str, Any] | None = None) -> None:
        super().__init__(message)
        self.holder = holder


@contextlib.contextmanager
def node_deploy_lock(
    state_dir: Path,
    operation: str,
    release_id: str | None = None,
    timeout_seconds: float = 300.0,
    poll_interval: float = 0.05,
) -> Iterator[dict[str, Any]]:
    """Acquire an exclusive node-local POSIX flock so concurrent deploys never interleave."""
    state_dir.mkdir(parents=True, exist_ok=True)
    lock_path = state_dir / "deploy.lock"
    info_path = state_dir / "deploy.lock.info"

    fd = os.open(str(lock_path), os.O_CREAT | os.O_RDWR | os.O_NOFOLLOW, 0o644)
    deadline = time.monotonic() + max(0.0, timeout_seconds)
    acquired = False
    try:
        while True:
            try:
                fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
                acquired = True
                break
            except OSError as exc:
                if exc.errno not in (errno.EACCES, errno.EAGAIN):
                    raise
                if time.monotonic() >= deadline:
                    holder: dict[str, Any] | None = None
                    if info_path.exists():
                        with contextlib.suppress(Exception):
                            holder = json.loads(info_path.read_text(encoding="utf-8"))
                    raise LockBusyError(
                        f"Timed out after {timeout_seconds:.1f}s waiting for node deploy lock {lock_path}",
                        holder=holder,
                    )
                time.sleep(min(poll_interval, max(0.01, deadline - time.monotonic())))

        holder_info = {
            "pid": os.getpid(),
            "hostname": socket.gethostname(),
            "operation": operation,
            "release_id": release_id,
            "acquired_at": utc_now_iso(),
        }
        atomic_write_json(info_path, holder_info)
        yield holder_info
    finally:
        if acquired:
            with contextlib.suppress(OSError):
                if info_path.exists():
                    info_path.unlink()
            with contextlib.suppress(OSError):
                fcntl.flock(fd, fcntl.LOCK_UN)
        os.close(fd)


@dataclass
class UnitStatus:
    unit: str
    active_state: str
    sub_state: str
    n_restarts: int
    main_pid: int
    exec_main_status: int

    @property
    def is_active(self) -> bool:
        return self.active_state == "active"

    def to_dict(self) -> dict[str, Any]:
        return {
            "unit": self.unit,
            "active_state": self.active_state,
            "sub_state": self.sub_state,
            "n_restarts": self.n_restarts,
            "main_pid": self.main_pid,
            "exec_main_status": self.exec_main_status,
        }


class SystemdClient:
    def __init__(self, systemctl_bin: str, *, live=False) -> None:
        self.systemctl_bin = systemctl_bin
        self.live = live

    def _run(self, args: list[str], timeout: float = 30.0) -> subprocess.CompletedProcess[str]:
        return subprocess.run(
            [self.systemctl_bin, *args],
            capture_output=True,
            text=True,
            timeout=timeout,
            check=False,
        )

    def show(self, unit: str) -> UnitStatus:
        proc = self._run(
            [
                "show",
                "-p",
                "ActiveState",
                "-p",
                "SubState",
                "-p",
                "NRestarts",
                "-p",
                "MainPID",
                "-p",
                "ExecMainStatus",
                unit,
            ],
            timeout=10.0,
        )
        if proc.returncode != 0:
            raise RuntimeError(f"systemctl show failed for {unit}")
        props: dict[str, str] = {}
        for line in proc.stdout.splitlines():
            if "=" in line:
                k, v = line.split("=", 1)
                props[k.strip()] = v.strip()

        def _as_int(key: str) -> int:
            return int(props[key])

        return UnitStatus(
            unit=unit,
            active_state=props["ActiveState"],
            sub_state=props["SubState"],
            n_restarts=_as_int("NRestarts"),
            main_pid=_as_int("MainPID"),
            exec_main_status=_as_int("ExecMainStatus"),
        )

    def running_units(self) -> set[str]:
        proc = self._run(["list-units", "--all", "--type=service", "--plain", "--no-legend"], timeout=10)
        if proc.returncode != 0:
            raise RuntimeError("Cannot enumerate active Bind units")
        running = set()
        for line in proc.stdout.splitlines():
            fields = line.split()
            if fields and UNIT.fullmatch(fields[0]):
                if len(fields) < 4:
                    raise ValueError("Malformed systemd unit list")
                if fields[2] not in ("inactive", "failed"):
                    running.add(fields[0])
        return running

    def reset_failed(self, unit: str, *, admission=None, identity=None) -> None:
        # Clear any prior StartLimitBurst / failed state before starting a fresh release (§15).
        self._mutate("reset-failed", "reset-unit-failed", unit, 10.0, admission, identity)

    def start(self, unit: str, timeout: float = 30.0, *, admission=None, identity=None) -> None:
        self.reset_failed(unit, admission=admission, identity=identity)
        self._mutate("start", "start-unit", unit, timeout, admission, identity)

    def stop(self, unit: str, timeout: float = 45.0, *, admission=None, identity=None) -> None:
        self._mutate("stop", "stop-unit", unit, timeout, admission, identity)

    def _mutate(self, command, step, unit, timeout, admission, identity):
        require_admission(not self.live, admission)
        def perform(_record=None):
            proc = self._run([command, unit], timeout=timeout)
            if proc.returncode != 0:
                raise RuntimeError(f"systemctl {command} {unit} failed (rc={proc.returncode}): "
                                   f"{(proc.stderr or proc.stdout).strip()}")
        if admission is None:
            perform()
        else:
            admission.run_effect(step, perform, require_empty_result, identity=identity, unit=unit)


class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *args, **kwargs):
        return None


_NO_PROXY_OPENER = urllib.request.build_opener(urllib.request.ProxyHandler({}), NoRedirect())


def http_get(url: str, timeout: float = 3.0) -> tuple[int, str, str | None]:
    """Perform a direct HTTP GET (bypassing proxy env vars) and return (status_code, body, error_message)."""
    req = urllib.request.Request(url, method="GET")
    try:
        with _NO_PROXY_OPENER.open(req, timeout=timeout) as resp:
            raw = resp.read(1024 * 1024 + 1)
            if len(raw) > 1024 * 1024:
                raise ValueError("Oversized health/metrics response")
            return resp.status, raw.decode("utf-8", errors="strict"), None
    except urllib.error.HTTPError as exc:
        body = ""
        with contextlib.suppress(Exception):
            body = exc.read().decode("utf-8", errors="replace")
        return exc.code, body, f"HTTP {exc.code}"
    except Exception as exc:
        return 0, "", str(exc)


# ---------------------------------------------------------------------------
# Prometheus text exposition parser for watch-window SLO evaluation (§15)
# ---------------------------------------------------------------------------

PROM_LINE_RE = re.compile(
    r"^([a-zA-Z_:][a-zA-Z0-9_:]*)(?:\{([^}]*)\})?\s+([+-]?(?:\d+(?:\.\d*)?|\.\d+)(?:[eE][+-]?\d+)?|[+-]?Inf|NaN)(?:\s+\d+)?$"
)
PROM_LABEL_RE = re.compile(r'([a-zA-Z_][a-zA-Z0-9_]*)="((?:\\.|[^"\\])*)"')


def parse_prometheus_text(text: str) -> list[tuple[str, dict[str, str], float]]:
    samples: list[tuple[str, dict[str, str], float]] = []
    for raw in text.splitlines():
        line = raw.strip()
        if not line or line.startswith("#"):
            continue
        m = PROM_LINE_RE.match(line)
        if not m:
            continue
        name, raw_labels, raw_val = m.group(1), m.group(2), m.group(3)
        try:
            val = float(raw_val)
        except ValueError:
            continue
        if not math.isfinite(val) or val < 0:
            continue
        labels: dict[str, str] = {}
        if raw_labels:
            for lm in PROM_LABEL_RE.finditer(raw_labels):
                labels[lm.group(1)] = lm.group(2).replace('\\"', '"').replace("\\\\", "\\")
        samples.append((name, labels, val))
    return samples


@dataclass
class MetricsSnapshot:
    total_requests: float = 0.0
    error_5xx_requests: float = 0.0
    has_request_metrics: bool = False
    latency_buckets: dict[float, float] = field(default_factory=dict)
    has_latency_metrics: bool = False


def extract_metrics_snapshot(
    text: str,
    http_requests_metrics: tuple[str, ...] = ("bind_http_requests_total", "http_requests_total"),
    latency_bucket_metrics: tuple[str, ...] = (
        "bind_accept_latency_seconds_bucket",
        "bind_http_request_duration_seconds_bucket",
    ),
) -> MetricsSnapshot:
    snap = MetricsSnapshot()
    samples = parse_prometheus_text(text)

    # Pick first matching request metric name present
    chosen_req: str | None = None
    for candidate in http_requests_metrics:
        if any(name == candidate for name, _, _ in samples):
            chosen_req = candidate
            break

    if chosen_req is not None:
        snap.has_request_metrics = True
        for name, labels, val in samples:
            if name != chosen_req:
                continue
            snap.total_requests += val
            status = labels.get("status", labels.get("code", ""))
            if not re.fullmatch(r"[1-5][0-9]{2}", status):
                raise ValueError("Request counter lacks a valid status label")
            if status.startswith("5"):
                snap.error_5xx_requests += val

    chosen_lat: str | None = None
    for candidate in latency_bucket_metrics:
        if any(name == candidate for name, _, _ in samples):
            chosen_lat = candidate
            break

    if chosen_lat is not None:
        snap.has_latency_metrics = True
        for name, labels, val in samples:
            if name != chosen_lat:
                continue
            le_raw = labels.get("le")
            if le_raw is None:
                continue
            le = math.inf if le_raw == "+Inf" else float(le_raw)
            if math.isnan(le) or le < 0:
                raise ValueError("Invalid latency bucket")
            snap.latency_buckets[le] = snap.latency_buckets.get(le, 0.0) + val

    return snap


def compute_histogram_quantile(
    q: float,
    baseline_buckets: dict[float, float],
    current_buckets: dict[float, float],
) -> tuple[float | None, float]:
    """Compute Prometheus-style histogram_quantile over delta buckets. Returns (quantile, total_count)."""
    if set(baseline_buckets) != set(current_buckets) or math.inf not in current_buckets:
        raise ValueError("Latency histogram bucket set changed or lacks +Inf")
    all_les = sorted(current_buckets)
    if not all_les:
        return None, 0.0

    deltas: list[tuple[float, float]] = []
    for le in all_les:
        delta = current_buckets[le] - baseline_buckets[le]
        if delta < 0:
            raise ValueError("Latency counter reset")
        deltas.append((le, delta))

    # Ensure monotonic cumulative counts
    monotonic: list[tuple[float, float]] = []
    running_max = 0.0
    for le, cnt in deltas:
        if cnt < running_max:
            raise ValueError("Non-monotonic latency histogram")
        running_max = cnt
        monotonic.append((le, running_max))

    total = monotonic[-1][1]
    if total <= 0.0:
        return None, 0.0

    rank = q * total
    prev_le = 0.0
    prev_cnt = 0.0
    for le, cnt in monotonic:
        if cnt >= rank:
            if math.isinf(le):
                # Observation fell in +Inf bucket; return the highest finite upper bound
                return math.inf, total
            if cnt == prev_cnt:
                return le, total
            fraction = (rank - prev_cnt) / (cnt - prev_cnt)
            return prev_le + (le - prev_le) * fraction, total
        prev_le = le
        prev_cnt = cnt
    return prev_le, total



# Release install and independent qualification.

def verify_release_dir(path, rid):
    if path.is_symlink() or not path.is_dir():
        raise ValueError("Missing or nonregular release directory")
    if {p.name for p in path.iterdir()} != set(SERVICES) | {"release.json", "SHA256SUMS"}:
        raise ValueError("Unexpected release directory contents")
    for p in path.iterdir():
        if p.is_symlink() or not p.is_file():
            raise ValueError("Release contains nonregular file")
    raw = (path / "release.json").read_bytes()
    manifest = json_load(raw)
    identity = manifest_identity(manifest, hashlib.sha256(raw).hexdigest())
    if identity["release_id"] != rid:
        raise ValueError("Release id mismatch")
    sums = "".join(f"{identity['artifacts'][n]}  {n}\n" for n in SERVICES)
    if (path / "SHA256SUMS").read_text() != sums:
        raise ValueError("SHA256SUMS does not match release manifest")
    for name in SERVICES:
        p = path / name
        if (sha256_file(p) != identity["artifacts"][name] or
                p.stat().st_size != manifest["artifacts"][name]["size_bytes"] or
                not os.access(p, os.X_OK)):
            raise ValueError(f"Artifact verification failed: {name}")
    return identity


def safe_extract_tarball(tar_path, dest):
    allowed = set(SERVICES) | {"release.json", "SHA256SUMS"}
    seen = set()
    with tarfile.open(tar_path, "r:gz") as tf:
        for member in tf:
            name = member.name
            if name not in allowed or name in seen or not member.isfile():
                raise ValueError(f"Unsafe or duplicate release archive entry: {name!r}")
            if member.size > (1024**3 if name in SERVICES else 1024**2):
                raise ValueError("Oversized release archive entry")
            seen.add(name)
            with tf.extractfile(member) as src, (dest / name).open("xb") as out:
                shutil.copyfileobj(src, out)
                os.fchmod(out.fileno(), 0o755 if name in SERVICES else 0o644)
                out.flush()
                os.fsync(out.fileno())
    if seen != allowed:
        raise ValueError("Incomplete release archive")


def install_release(root, rid, tar, manifest_sha, synthetic, timeout, admission=None):
    require_admission(synthetic, admission)
    validate_release_id(rid)
    if not SHA256_RE.fullmatch(manifest_sha):
        raise ValueError("Missing expected manifest SHA-256")
    releases = root / "releases"
    with node_deploy_lock(root / "state", "install", rid, timeout):
        with contextlib.ExitStack() as stack:
            with effect(admission, "stage-release", release_id=rid, manifest_sha256=manifest_sha):
                releases.mkdir(exist_ok=True)
                if releases.is_symlink():
                    raise ValueError("Release root is a symlink")
                scratch = stack.enter_context(tempfile.TemporaryDirectory(prefix=".staging-", dir=releases))
                stage = Path(scratch) / "release"
                stage.mkdir()
                safe_extract_tarball(tar, stage)
            identity = verify_release_dir(stage, rid)
            if identity["manifest_sha256"] != manifest_sha:
                raise ValueError("Installed archive does not match expected release manifest")
            check_mode(identity, synthetic)
            if admission is not None and identity != admission.request["reservation"]["plan"]["identity"]:
                raise ValueError("Installed archive does not match reserved full release identity")
            final = releases / rid
            if final.exists() or final.is_symlink():
                if verify_release_dir(final, rid) != identity:
                    raise ValueError("Immutable release id already refers to different content")
            else:
                with effect(admission, "install-release", identity=identity):
                    fsync_dir(stage)
                    os.rename(stage, final)
                    fsync_dir(releases)
        with effect(admission, "install-audit", identity=identity):
            audit(root, "install", "succeeded", identity=identity)
        return {"ok": True, "identity": identity}


def check_mode(identity, synthetic):
    if identity["mode"] != ("synthetic" if synthetic else "candidate"):
        raise ValueError("Synthetic/candidate release mode mismatch")
    if not synthetic and identity["git_dirty"]:
        raise ValueError("Live activation of dirty source refused")


TRUST_ROOT = Path("/etc/bind/deploy-qualification")
MARKERS = (Path("/etc/bind/service-runtime-qualified"), Path("/etc/bind/native-tls-qualified"))
EVIDENCE = {"native_tls", "credential_runtime", "private_health_metrics",
            "origin_drain", "loader_lease_drain", "worker_jobs_drain",
            "previous_binary_schema_compatibility"}


def trusted_path(path):
    for item in (path, *path.parents):
        st = item.lstat()
        if item.is_symlink() or st.st_uid != 0 or st.st_mode & 0o022:
            raise ValueError(f"Unsafe live qualification path: {item}")
    return path


def trusted_file(path):
    """Out-of-band root-owned approval/hook, never supplied by the bundle or spec."""
    trusted_path(path)
    if not path.is_file():
        raise ValueError(f"Missing live qualification file: {path}")
    return path


def evidence_document(sha):
    path = trusted_file(TRUST_ROOT / "evidence" / (sha + ".json"))
    raw = path.read_bytes()
    if hashlib.sha256(raw).hexdigest() != sha:
        raise ValueError("Trusted evidence digest mismatch")
    return json_load(raw)


def release_tag_ref(ref):
    # A concrete Git tag ref, not a branch, wildcard or detached SHA.
    if not isinstance(ref, str) or not ref.startswith("refs/tags/"):
        return False
    tag = ref.removeprefix("refs/tags/")
    return (bool(tag) and not tag.endswith(".") and ".." not in tag and "@{" not in tag
            and not re.search(r"[\x00-\x20\x7f~^:?*\[\\]", tag)
            and all(part and not part.startswith(".") and not part.endswith(".lock")
                    for part in tag.split("/")))


def require_qualification(identity, spec, synthetic):
    check_mode(identity, synthetic)
    if synthetic:
        return
    policy = json_load(trusted_file(TRUST_ROOT / "host.json").read_text())
    binding = {k: spec[k] for k in ("host", "role", "slot", "health_bases")}
    if policy != binding:
        raise ValueError("Inventory does not match trusted host placement/health contract")
    receipt = json_load(trusted_file(TRUST_ROOT / (identity["manifest_sha256"] + ".json")).read_text())
    if receipt.get("identity") != identity or receipt.get("host") != binding:
        raise ValueError("Native qualification is stale or for different bytes/host")
    image = receipt.get("image", {})
    if (not re.fullmatch(r"ghcr\.io/snowdamiz/bind-build@sha256:[0-9a-f]{64}", image.get("reference", ""))
            or image.get("bind_sha") != identity["git_sha"]
            or image.get("mesh_commit") != identity["mesh_commit"]
            or not re.fullmatch(r"https://github\.com/snowdamiz/bind/actions/runs/[0-9]+", image.get("workflow_run", ""))
            or not SHA256_RE.fullmatch(image.get("artifact_attestation_sha256", ""))):
        raise ValueError("Missing trusted image/artifact provenance")
    provenance = evidence_document(image["artifact_attestation_sha256"])
    if provenance != {"identity": identity, "image": image["reference"],
                       "image_workflow_run": image["workflow_run"],
                       "workflow": ".github/workflows/mesh-build-image.yml",
                       "source_ref": "refs/heads/main", "conclusion": "success",
                       "release_artifacts_verified": True}:
        raise ValueError("Build-image provenance does not attest exact release bytes")
    # The main-branch compiler image is necessary but is not authorization to
    # deploy any build of that source. The separate trust-root document is
    # produced only after verification of an authorized tag and its CI build.
    release = receipt.get("release_tag", {})
    if (not isinstance(release, dict) or set(release) != {"ref", "workflow_run", "attestation_sha256"}
            or not release_tag_ref(release["ref"])
            or not isinstance(release["workflow_run"], str)
            or not re.fullmatch(r"https://github\.com/snowdamiz/bind/actions/runs/[0-9]+", release["workflow_run"])
            or release["workflow_run"] == image["workflow_run"]
            or not isinstance(release["attestation_sha256"], str)
            or not SHA256_RE.fullmatch(release["attestation_sha256"])):
        raise ValueError("Missing independent authorized release-tag provenance")
    tag_provenance = evidence_document(release["attestation_sha256"])
    if tag_provenance != {
            "repository": "snowdamiz/bind", "identity": identity, "source_ref": release["ref"],
            "tag_target_sha": identity["git_sha"], "tag_authorized": True,
            "release_workflow_run": release["workflow_run"], "conclusion": "success",
            "built_from_tag": True, "release_artifacts_verified": True,
            "image": image["reference"], "image_attestation_sha256": image["artifact_attestation_sha256"]}:
        raise ValueError("Release-tag provenance does not authorize exact release bytes and main image")
    if any(tag_provenance[key] is not True for key in ("tag_authorized", "built_from_tag", "release_artifacts_verified")):
        raise ValueError("Release-tag provenance lacks affirmative authorization/build evidence")
    checks = receipt.get("native_evidence", {})
    required = EVIDENCE - ({"worker_jobs_drain"} if spec["role"] == "gateway" else {"loader_lease_drain"})
    if (set(checks) != required or not all(isinstance(ref, str) and SHA256_RE.fullmatch(ref)
                                           for ref in checks.values())):
        raise ValueError("Missing release-specific native runtime/drain evidence")
    for check, sha in checks.items():
        if evidence_document(sha) != {"identity": identity, "host": binding,
                                      "check": check, "result": "pass"}:
            raise ValueError(f"Unqualified native evidence: {check}")
    hook = trusted_file(TRUST_ROOT / "host-gate")
    if not os.access(hook, os.X_OK):
        raise ValueError("Native drain/rejoin/migration hook is not executable")


def admission_correlation(admission):
    reservation = admission.request["reservation"]
    return {"cluster": reservation["cluster"], "reservation_id": reservation["reservation_id"],
            "fence": reservation["fence"], "admission_id": admission.record["admission_id"]}


def require_admission(synthetic, admission):
    if not synthetic and not isinstance(admission, Admission):
        raise AuthorityUnavailable("Live effect requires durable admission")


def effect(admission, step, **fields):
    return contextlib.nullcontext() if admission is None else admission.local_effect(step, **fields)


def authority_call(action, payload):
    """Fixed trusted adapter; no live fallback or caller-supplied command."""
    try:
        adapter = trusted_file(TRUST_ROOT / "cluster-authority")
        if not os.access(adapter, os.X_OK):
            raise ValueError("Adapter not executable")
    except (OSError, ValueError) as exc:
        raise AuthorityUnavailable("Durable cluster authority unavailable") from exc
    proc = subprocess.run([str(adapter)], input=json.dumps({"action": action, **payload}),
                          capture_output=True, text=True, timeout=60,
                          env={"PATH": "/usr/sbin:/usr/bin:/sbin:/bin", "LANG": "C"}, check=False)
    if proc.returncode:
        raise AuthorityUncertain(f"Durable authority did not confirm {action}")
    return json_load(proc.stdout)


def cluster_binding(policy):
    try:
        binding = json_load(trusted_file(TRUST_ROOT / "cluster.json").read_text())
    except (OSError, ValueError) as exc:
        raise AuthorityUnavailable("Trusted cluster incarnation binding unavailable") from exc
    return validate_cluster(binding, policy["role"])


def hold_live_reservation(policy, plan):
    cluster = cluster_binding(policy)
    validate_plan(plan)
    if plan["hosts"]["api"] != policy:
        raise ValueError("Reservation plan differs from trusted API placement")
    request = {"cluster": cluster, "host": policy, "plan": plan}
    try:
        result = authority_call("acquire", request)
    except AuthorityUnavailable:
        raise
    except Exception as exc:
        raise AuthorityUncertain("Cluster reservation acquire outcome uncertain") from exc
    if isinstance(result, dict) and result.get("code") == "LOCK_BUSY" and result.get("request") == request:
        raise LockBusyError("Durable cluster reservation busy")
    try:
        reservation = validate_reservation(result.get("reservation"), cluster)
        if (reservation["plan"] != plan or result.get("verified") is not True or
                result != {"request": request, "reservation": reservation, "verified": True}):
            raise ValueError("Invalid acquisition receipt")
    except Exception as exc:
        raise AuthorityUncertain("Cluster reservation acquire outcome uncertain") from exc
    print(json.dumps({"ok": True, "reservation": reservation}), flush=True)
    # EOF requests retirement; it is NOT evidence that admitted effects settled.
    # The authority must retain an unresolved admission even after host death.
    release = {"cluster": cluster, "host": policy, "reservation": reservation}
    try:
        # Authority-clock liveness, not a perpetual token derived from a
        # local PID. Expiry closes admission; it never clears unresolved work.
        while not select.select([sys.stdin.buffer], [], [], 5)[0]:
            renewed = authority_call("renew", release)
            if renewed.get("verified") is not True or renewed != {"request": release, "verified": True}:
                raise ValueError("Reservation renewal not verified")
        if sys.stdin.buffer.read(1):
            raise ValueError("Invalid reservation lifetime channel")
        retired = authority_call("release", release)
        if retired.get("verified") is not True or retired != {"request": release, "verified": True}:
            raise ValueError("Invalid retirement receipt")
    except Exception as exc:
        raise AuthorityUncertain("Cluster reservation liveness or retirement not confirmed") from exc


def validate_operation_scope(action, spec, policy):
    if action == "install":
        validate_release_id(spec["release_id"])
        if not SHA256_RE.fullmatch(spec["manifest_sha256"]):
            raise ValueError("Invalid admitted archive manifest")
        return
    if {k: spec[k] for k in policy} != policy:
        raise ValueError("Mutation host does not match trusted placement")
    if type(spec.get("expected_generation")) is not int:
        raise ValueError("Mutation requires a preflight generation")
    if action in ("apply", "migrate"):
        validate_identity(spec["identity"])
        snapshot = validate_snapshot(spec["cluster_snapshot"])
        if snapshot[policy["role"]]["generation"] != spec["expected_generation"]:
            raise ValueError("Snapshot generation differs from admitted node")
        if action == "apply":
            validate_migration_receipt(spec.get("migration_receipt"), spec["reservation"],
                                       spec["identity"], snapshot)
    elif action == "rollback":
        snapshot = validate_snapshot(spec["cluster_snapshot"])
        state = snapshot[policy["role"]]
        if state["generation"] != spec["expected_generation"] or not state["previous"]:
            raise ValueError("Rollback scope lacks its exact previous release")
        if spec.get("release_id") not in (None, state["previous"]["release_id"]):
            raise ValueError("Rollback release assertion differs from admitted target")


def require_admitted_state(admission, spec, state, target):
    if admission is None:
        return
    snapshot = spec["cluster_snapshot"]
    if snapshot[spec["role"]] != state_binding(state):
        raise ValueError("Actual host state differs from admitted active release snapshot")
    expected = state["previous"] if admission.request["operation"] == "rollback" else spec["identity"]
    if target != expected:
        raise ValueError("Actual mutation target differs from admitted target")
    validate_identity(target)
    admission.check("host-state", state=state_binding(state), target=target)


def migrate_live(spec, target, state, admission):
    if admission is None or spec["role"] != "api":
        raise ValueError("Live migration requires an admitted API operation")
    require_admitted_state(admission, spec, state, target)
    receipt = native_gate(spec, target, "migrate-forward-compatible", False,
                          previous=state["current"], migration={
                              "reservation": spec["reservation"],
                              "snapshot": spec["cluster_snapshot"],
                              "admission": admission.record}, admission=admission)
    receipt = validate_migration_receipt(receipt, spec["reservation"], target, spec["cluster_snapshot"])
    admission.check("migration-committed", receipt=receipt)
    return receipt


def native_gate(spec, identity, action, synthetic, previous=None, migration=None, admission=None):
    if synthetic:
        return
    if action != "preflight":
        require_admission(False, admission)
    require_qualification(identity, spec, synthetic)
    payload = {"action": action, "identity": identity, "previous": previous,
               "host": {k: spec[k] for k in ("host", "role", "slot", "health_bases")}}
    if admission is not None:
        payload["admission"] = admission.record
    if migration is not None:
        payload["migration"] = migration
    hook = trusted_file(TRUST_ROOT / "host-gate")
    def validate_result(result):
        if migration is None:
            require_empty_result(result)
        else:
            validate_migration_receipt(result, migration["reservation"], identity, migration["snapshot"])

    def perform(effect_record=None):
        request = payload if effect_record is None else {**payload, "effect": effect_record}
        proc = subprocess.run([str(hook)], input=json.dumps(request),
                              capture_output=True, text=True, timeout=600,
                              env={"PATH": "/usr/sbin:/usr/bin:/sbin:/bin", "LANG": "C"}, check=False)
        # The hook's exact reply is an observation, not durable settlement.
        if proc.returncode:
            raise RuntimeError(f"Trusted native host gate did not verify {action}")
        result = json_load(proc.stdout)
        if not isinstance(result, dict) or result.get("verified") is not True:
            raise RuntimeError(f"Trusted native host gate did not verify {action}")
        receipt = result.get("receipt") if migration is not None else None
        expected = {**request, "verified": True}
        if migration is not None:
            expected["receipt"] = receipt
        if result != expected:
            raise RuntimeError(f"Trusted native host gate did not verify exact {action} request")
        validate_result(receipt)
        return receipt

    if action == "preflight":
        return perform()
    return admission.run_effect(action, perform, validate_result, hook_request=payload)


def marker_switch(identity, synthetic, admission=None):
    require_admission(synthetic, admission)
    if synthetic:
        return
    for path in MARKERS:
        with effect(admission, "clear-marker", marker=path.name):
            if path.exists() or path.is_symlink():
                trusted_file(path)
                path.unlink()
                fsync_dir(path.parent)
    if identity:
        for path in MARKERS:
            with effect(admission, "write-marker", marker=path.name, identity=identity):
                atomic_write_json(path, identity)


def audit(root, action, outcome, **fields):
    append_jsonl(root / "state" / "deploy-log.jsonl",
                 {"timestamp": utc_now_iso(), "action": action, "outcome": outcome, **fields})


# Host state is one release and one exact active set. An interrupted transaction
# remains pending rather than accidentally treating a partial rollout as healthy.

def read_state(root):
    path = root / "state" / "state.json"
    if path.is_symlink():
        raise ValueError("Host state may not be a symlink")
    if not path.exists():
        return {"schema": 2, "generation": 0, "current": None, "previous": None, "placement": None}
    state = json_load(path.read_text())
    if state.get("schema") != 2 or type(state.get("generation")) is not int:
        raise ValueError("Unknown state schema")
    return state


def current_link(root):
    link = root / "current"
    if link.is_symlink():
        target = Path(os.readlink(link))
        if target.parent != root / "releases":
            raise ValueError("Current symlink points outside release directory")
        return validate_release_id(target.name)
    if link.exists():
        raise ValueError("Current path is not a symlink")
    return None


def require_exact(systemd, expected):
    actual = systemd.running_units()
    if actual != set(expected):
        raise RuntimeError(f"Exact active set mismatch: expected {sorted(expected)}, found {sorted(actual)}")
    statuses = {unit: systemd.show(unit) for unit in expected}
    for unit, status in statuses.items():
        if not status.is_active or status.main_pid <= 0:
            raise RuntimeError(f"Expected running unit is not active: {unit}")
    return statuses


def verify_identity(root, identity):
    if not identity:
        return
    path = root / "releases" / validate_release_id(identity["release_id"])
    if verify_release_dir(path, identity["release_id"]) != identity:
        raise ValueError("Installed release identity differs from recorded release")
    if identity["mode"] == "candidate":
        trusted_path(path)
        for file in path.iterdir():
            trusted_file(file)


def validate_spec(spec, synthetic):
    if spec["host"] != spec["role"]:
        raise ValueError("Staging role/host mismatch")
    services = units(spec["role"], spec["slot"])
    eps = endpoints(spec["role"], spec["slot"], spec["health_bases"], synthetic)
    number(spec["startup_timeout"], .5, 600)
    number(spec["lock_timeout"], 0, 3600)
    number(spec["watch"]["seconds"], 0 if synthetic else 300)
    number(spec["watch"]["interval_seconds"], .02, 30)
    return services, eps


def preflight(root, systemd, spec, synthetic, action):
    if action not in ("apply", "rollback", "verify"):
        raise ValueError("Unknown preflight operation")
    services, eps = validate_spec(spec, synthetic)
    state = read_state(root)
    if state.get("pending"):
        raise ValueError("Interrupted/failed rollback requires operator recovery; state is pending")
    binding = {k: spec[k] for k in ("host", "role", "slot", "health_bases")}
    previous = state["current"]
    if state["placement"] is not None and state["placement"] != binding:
        raise ValueError("Inventory differs from recorded host placement")
    if current_link(root) != (previous or {}).get("release_id"):
        raise ValueError("Current symlink and committed host state disagree")
    if "expected_generation" in spec and spec["expected_generation"] != state["generation"]:
        raise ValueError("Stale rollout snapshot (generation changed)")
    # A manual rollback may recover an unhealthy/stopped current release,
    # but never an extra slot, unplaced shard or mismatched executable.
    if action == "rollback" and previous:
        running = systemd.running_units()
        if not running <= set(services):
            raise RuntimeError("Unexpected active unit; refusing rollback")
    else:
        require_exact(systemd, services if previous else {})
        running = set(services) if previous else set()
    if previous:
        verify_identity(root, previous)
        require_qualification(previous, spec, synthetic)
        if not synthetic:
            for path in MARKERS:
                if json_load(trusted_file(path).read_text()) != previous:
                    raise ValueError("Current qualification marker does not match current release")
            check_executables(root, systemd, {u: services[u] for u in running}, previous, synthetic)
    if action == "rollback":
        target = state["previous"]
        if not target or (spec.get("release_id") and target["release_id"] != spec["release_id"]):
            raise ValueError("Rollback target must be the recorded previous release")
    elif action == "apply":
        target = spec["identity"]
        if target == previous:
            raise ValueError("Release already active")
    else:
        target = previous
    if target:
        verify_identity(root, target)
        require_qualification(target, spec, synthetic)
        if action in ("apply", "rollback"):
            native_gate(spec, target, "preflight", synthetic, previous=previous)
    return state, target, services, eps


def check_executables(root, systemd, services, identity, synthetic):
    if synthetic:
        return
    for unit, binary in services.items():
        pid = systemd.show(unit).main_pid
        if pid <= 0:
            raise RuntimeError(f"Running unit {unit} lacks a verifiable PID")
        actual = Path(f"/proc/{pid}/exe").resolve(strict=True)
        expected = root / "releases" / identity["release_id"] / binary
        if actual != expected:
            raise RuntimeError(f"Unit {unit} is not executing selected release")


def check_http(unit, eps, timeout=2):
    for key in ("health_url", "ready_url"):
        code, _, _ = http_get(eps[unit][key], timeout=timeout)
        if code != 200:
            raise RuntimeError(f"{unit} {key} status={code}")


def drain(root, systemd, spec, services, eps, identity, synthetic, *, recovering=False, admission=None):
    require_admission(synthetic, admission)
    running = systemd.running_units()
    if not running <= set(services):
        raise RuntimeError("Unexpected active unit; refusing switch or rollback")
    if identity:
        native_gate(spec, identity, "drain", synthetic, admission=admission)
        origin = next(iter(services))
        if not synthetic and origin in running:
            code, _, _ = http_get(eps[origin]["ready_url"])
            if code != 503 and not (recovering and code == 0):
                raise RuntimeError("Origin did not prove readiness withdrawal before drain")
    # Origin first, then all background processes. Never start anything until
    # *every* placed unit has stopped and the opposite slot is inactive.
    for unit in services:
        # Also cancel failed/auto-restarting units, not just those currently active.
        if unit in running or recovering:
            systemd.stop(unit, timeout=150, admission=admission, identity=identity)
            status = systemd.show(unit)
            if status.main_pid or status.active_state != "inactive":
                raise RuntimeError(f"Unit did not stop: {unit}")
            if not recovering and status.exec_main_status != 0:
                raise RuntimeError(f"Unit did not drain cleanly: {unit}")
    require_exact(systemd, {})
    if identity:
        native_gate(spec, identity, "drained", synthetic, admission=admission)


def activate(root, systemd, spec, services, eps, identity, synthetic, admission, state, target):
    require_admission(synthetic, admission)
    require_exact(systemd, {})
    verify_identity(root, identity)
    require_qualification(identity, spec, synthetic)
    if not synthetic:
        # Durable schema compatibility is rechecked at activation, including
        # recovery of the old binary under the current (forward-only) schema.
        admission.activation(identity, state["current"], target, state, spec.get("migration_receipt"),
                             phase="activation")
    marker_switch(None, synthetic, admission)
    with effect(admission, "switch-link", identity=identity):
        atomic_symlink(root / "releases" / identity["release_id"], root / "current")
    marker_switch(identity, synthetic, admission)
    for unit in services:
        systemd.start(unit, timeout=spec["startup_timeout"], admission=admission, identity=identity)
    deadline = time.monotonic() + spec["startup_timeout"]
    baseline = {}
    streak = 0
    while True:
        try:
            statuses = require_exact(systemd, services)
            for unit, status in statuses.items():
                if status.n_restarts:
                    raise ValueError(f"{unit} restarted during startup")
                if unit in baseline and status.main_pid != baseline[unit]:
                    raise ValueError(f"{unit} PID changed during startup")
                baseline[unit] = status.main_pid
                check_http(unit, eps)
            streak += 1
            if streak >= 2:
                break
        except RuntimeError as exc:
            streak = 0
            if time.monotonic() >= deadline:
                raise RuntimeError(f"Readiness failed: {exc}") from exc
        if time.monotonic() >= deadline:
            raise RuntimeError("Readiness timed out")
        time.sleep(.07 if synthetic else .5)
    check_executables(root, systemd, services, identity, synthetic)
    native_gate(spec, identity, "rejoin", synthetic, admission=admission)
    return baseline


def watch(root, systemd, spec, services, eps, identity, baseline, synthetic, seconds=None, admission=None):
    require_admission(synthetic, admission)
    def sample(unit):
        code, body, _ = http_get(eps[unit]["metrics_url"], timeout=2)
        if code != 200:
            raise RuntimeError(f"{unit} metrics status={code}")
        if not synthetic:
            role = services[unit]
            return workload_snapshot(body, role) if role in ("gateway", "api") else None
        m = extract_metrics_snapshot(body)
        if services[unit] in ("gateway", "api") and not m.has_request_metrics:
            raise ValueError(f"{unit} missing request metrics")
        if services[unit] == "gateway" and not m.has_latency_metrics:
            raise ValueError(f"{unit} missing accept latency metrics")
        return m

    initial = {u: sample(u) for u in services}
    previous_sample = dict(initial)
    deadline = time.monotonic() + (spec["watch"]["seconds"] if seconds is None else seconds)
    count = 0
    observed = {"requests": False, "latency": False}
    while True:
        if admission is not None:
            admission.check("watch", identity=identity)
        statuses = require_exact(systemd, services)
        check_executables(root, systemd, services, identity, synthetic)
        if current_link(root) != identity["release_id"]:
            raise RuntimeError("Current link changed during watch")
        for unit, status in statuses.items():
            if status.n_restarts or status.main_pid != baseline[unit]:
                raise RuntimeError(f"{unit} restarted or changed PID during watch")
            check_http(unit, eps)
            a, b = initial[unit], sample(unit)
            if not synthetic:
                if services[unit] == spec["role"]:
                    validate_progress(previous_sample[unit], b)
                    previous_sample[unit] = b
                    observed["requests"] = workload_delta(a, b, spec["role"], compute_histogram_quantile)
                    observed["latency"] = observed["requests"]
                continue
            if (a.has_request_metrics, a.has_latency_metrics) != (b.has_request_metrics, b.has_latency_metrics):
                raise RuntimeError(f"{unit} metrics disappeared during watch")
            total = b.total_requests - a.total_requests
            errors = b.error_5xx_requests - a.error_5xx_requests
            if not 0 <= errors <= total:
                raise RuntimeError(f"{unit} request counter reset or inconsistent")
            if services[unit] == spec["role"] and total >= 10:
                observed["requests"] = True
            if total >= 10 and errors / total > .05:
                raise RuntimeError(f"{unit} 5xx error rate exceeded 5%")
            if b.has_latency_metrics and services[unit] == "gateway":
                p99, n = compute_histogram_quantile(.99, a.latency_buckets, b.latency_buckets)
                if n >= 10:
                    observed["latency"] = True
                if n >= 10 and p99 >= 1:
                    raise RuntimeError(f"{unit} P99 latency exceeded 1s")
        count += 1
        if time.monotonic() >= deadline:
            if not synthetic and (not observed["requests"] or
                                  (spec["role"] == "gateway" and not observed["latency"])):
                raise RuntimeError("Insufficient live origin samples to verify watch SLOs")
            verify_identity(root, identity)
            return count
        time.sleep(min(spec["watch"]["interval_seconds"], max(0, deadline - time.monotonic())))


def switch(root, systemd, spec, synthetic, action, admission=None):
    require_admission(synthetic, admission)
    state, target, services, eps = preflight(root, systemd, spec, synthetic, action)
    require_admitted_state(admission, spec, state, target)
    old = state["current"]
    if admission is not None:
        admission.activation(target, old, target, state, spec.get("migration_receipt"),
                             phase="preparation")
    file = root / "state" / "state.json"
    pending = {**state, "pending": {"action": action, "target": target, "old": old}}
    if admission is not None:
        # Bind the journal to the durable operation; it cannot be reused by
        # another reservation or treated as settled on coordinator loss.
        pending["pending"]["admission"] = admission.record
    with effect(admission, "begin-switch", state=state_binding(state), target=target):
        atomic_write_json(file, pending)
    try:
        if not old:
            native_gate(spec, target, "drain-empty", synthetic, admission=admission)
        drain(root, systemd, spec, services, eps, old, synthetic, recovering=action == "rollback", admission=admission)
        baseline = activate(root, systemd, spec, services, eps, target, synthetic, admission, state, target)
        checks = watch(root, systemd, spec, services, eps, target, baseline, synthetic, admission=admission)
        committed = {"schema": 2, "generation": state["generation"] + 1,
                     "current": target, "previous": old,
                     "placement": {k: spec[k] for k in ("host", "role", "slot", "health_bases")}}
        if admission is not None:
            committed["last_admission"] = admission_correlation(admission)
        with effect(admission, "commit-switch", state=committed):
            audit(root, action, "verified", current=target, previous=old, checks=checks)
            atomic_write_json(file, committed)
        return EXIT_OK, {"ok": True, "state": committed, "watch_checks": checks, "outcome": "succeeded"}
    except AuthorityUncertain:
        # No automatic rollback or further effect under a lost admission.
        # Pending journal and durable admission require reconciliation.
        raise
    except Exception as failure:
        try:
            with effect(admission, "begin-recovery", state=pending):
                atomic_write_json(file, pending)
            # Re-verify prior bytes before touching the link. A failure here
            # leaves the journal pending and never declares rollback healthy.
            if old:
                verify_identity(root, old)
                require_qualification(old, spec, synthetic)
            active_identity = target if current_link(root) == target["release_id"] else old
            drain(root, systemd, spec, services, eps, active_identity, synthetic, recovering=True, admission=admission)
            if not old:
                marker_switch(None, synthetic, admission)
                with effect(admission, "remove-failed-link"):
                    if (root / "current").is_symlink():
                        (root / "current").unlink()
                        fsync_dir(root)
                raise RuntimeError("No prior healthy release; stopped failed first activation")
            baseline = activate(root, systemd, spec, services, eps, old, synthetic, admission, state, target)
            checks = watch(root, systemd, spec, services, eps, old, baseline, synthetic,
                           seconds=0 if synthetic else 300, admission=admission)
            restored = {**state, "generation": state["generation"] + 1}
            if admission is not None:
                restored["last_admission"] = admission_correlation(admission)
            with effect(admission, "commit-recovery", state=restored):
                audit(root, action, "rolled_back", reason=str(failure), current=old,
                      rejected=target, checks=checks)
                atomic_write_json(file, restored)
            return (EXIT_ROLLED_BACK if action == "apply" else EXIT_ROLLBACK_FAILED), {
                "ok": False, "outcome": "rolled_back", "reason": str(failure), "state": restored}
        except AuthorityUncertain:
            raise
        except Exception as rollback_failure:
            with contextlib.suppress(Exception):
                with effect(admission, "record-rollback-failure"):
                    audit(root, action, "rollback_failed", reason=str(failure),
                          rollback_error=str(rollback_failure), rejected=target)
            return EXIT_ROLLBACK_FAILED, {"ok": False, "outcome": "rollback_failed",
                                         "reason": str(failure), "rollback_error": str(rollback_failure)}


def add_commands(parser, *, live):
    sub = parser.add_subparsers(dest="command", required=True)
    install = sub.add_parser("install")
    install.add_argument("--release-id", required=True)
    install.add_argument("--manifest-sha256", required=True)
    install.add_argument("--lock-timeout", type=float, default=300)
    if live:
        install.add_argument("--reservation", required=True)
    hold = sub.add_parser("hold-rollout")
    hold.add_argument("--lock-timeout", type=float, default=300)
    if live:
        hold.add_argument("--plan", required=True)
    for cmd in ("preflight", "apply", "rollback", "status", "verify", "migrate"):
        sub.add_parser(cmd)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    add_commands(parser, live=True)
    args = parser.parse_args()
    root = Path("/opt/bind")
    try:
        os.umask(0o022)
        if os.geteuid() != 0 or root.resolve() != root:
            raise ValueError("Live node requires fixed root and privileged pre-provisioned helper")
        policy = json_load(trusted_file(TRUST_ROOT / "host.json").read_text())
        if set(policy) != {"host", "role", "slot", "health_bases"}:
            raise ValueError("Invalid trusted host placement binding")
        trusted_path(root)
        validate_spec({**policy, "startup_timeout": 120, "lock_timeout": 0,
                       "watch": {"seconds": 300, "interval_seconds": 5}}, False)
    except Exception as exc:
        print(json.dumps({"ok": False, "error": str(exc), "code": "REFUSED"}))
        return EXIT_ERROR
    return execute(args, root, SystemdClient("/usr/bin/systemctl", live=True), synthetic=False, policy=policy)


def execute(args, root, systemd, *, synthetic, policy=None):
    admission = None
    try:
        for path in (root / "state", root / "releases", root / "state" / "coordinator"):
            if path.is_symlink() or (path.exists() and not path.is_dir()):
                raise ValueError("Deployment directories must be regular directories")
            if not synthetic and path.exists():
                trusted_path(path)
        if not synthetic:
            for path in (root / "state" / "state.json", root / "state" / "deploy-log.jsonl"):
                if path.exists() or path.is_symlink():
                    trusted_file(path)
        if args.command == "hold-rollout":
            number(args.lock_timeout, 0, 3600)
            if synthetic or policy["role"] != "api":
                raise ValueError("Live cluster reservation belongs to the api host")
            hold_live_reservation(policy, json_load(args.plan))
            return EXIT_OK

        command = args.command
        if command == "install":
            number(args.lock_timeout, 0, 3600)
            spec = {"release_id": args.release_id, "manifest_sha256": args.manifest_sha256}
            if not synthetic:
                spec["reservation"] = json_load(args.reservation)
        else:
            spec = json_load(sys.stdin.read())
            validate_spec(spec, synthetic)
            if not synthetic and {k: spec[k] for k in policy} != policy:
                raise ValueError("Inventory does not match trusted host placement/health contract")

        if not synthetic and command in ("install", "apply", "rollback", "migrate"):
            cluster = cluster_binding(policy)
            validate_operation_scope(command, spec, policy)
            reservation = validate_reservation(spec["reservation"], cluster)
            scope = {k: v for k, v in spec.items() if k != "reservation"}
            admission = Admission(authority_call, cluster, policy, reservation, command, scope)
        if command == "install":
            with contextlib.ExitStack() as stack:
                with effect(admission, "stage-upload"):
                    tar = stack.enter_context(tempfile.NamedTemporaryFile(prefix=".upload-", dir=root))
                    shutil.copyfileobj(sys.stdin.buffer, tar)
                    tar.flush()
                result = install_release(root, args.release_id, Path(tar.name),
                                         args.manifest_sha256, synthetic, args.lock_timeout, admission)
            code = EXIT_OK
        else:
            if admission is not None:
                admission.check("node-lock")
            with node_deploy_lock(root / "state", command, timeout_seconds=spec["lock_timeout"]):
                if command == "status":
                    state = read_state(root)
                    code, result = EXIT_OK, {"ok": True, "state": state,
                                              "current_link": current_link(root),
                                              "active_units": sorted(systemd.running_units())}
                elif command in ("apply", "rollback"):
                    if "expected_generation" not in spec:
                        raise ValueError("Mutation requires a preflight generation")
                    code, result = switch(root, systemd, spec, synthetic, command, admission)
                else:
                    action = spec.get("operation", "status") if command == "preflight" else command
                    if command == "migrate":
                        action = "apply"
                    state, target, services, eps = preflight(root, systemd, spec, synthetic, action)
                    if command == "verify":
                        if not target:
                            raise ValueError("No active release to verify")
                        for unit in services:
                            check_http(unit, eps)
                    code, result = EXIT_OK, {"ok": True, "state": state, "target": target,
                                              "active_units": sorted(systemd.running_units())}
                    if command == "migrate":
                        result["migration_receipt"] = migrate_live(spec, target, state, admission)
        if admission is not None:
            if code in (EXIT_OK, EXIT_ROLLED_BACK):
                admission.finish("verified" if code == EXIT_OK else "rolled_back", result)
            else:
                print(json.dumps({**result, "ok": False, "code": "AUTHORITY_UNCERTAIN",
                                  "error": "Nonterminal mutation; durable admission remains unresolved"}))
                return EXIT_ROLLBACK_FAILED
        print(json.dumps(result, sort_keys=True))
        return code
    except AuthorityUncertain as exc:
        print(json.dumps({"ok": False, "error": str(exc), "code": "AUTHORITY_UNCERTAIN"}))
        return EXIT_ROLLBACK_FAILED
    except Exception as exc:
        if admission is not None:
            if admission.effects:
                print(json.dumps({"ok": False, "error": str(exc), "code": "AUTHORITY_UNCERTAIN"}))
                return EXIT_ROLLBACK_FAILED
            try:
                admission.finish("refused-before-effects", {"error": str(exc)})
            except AuthorityUncertain as lost:
                print(json.dumps({"ok": False, "error": str(lost), "code": "AUTHORITY_UNCERTAIN"}))
                return EXIT_ROLLBACK_FAILED
        if isinstance(exc, LockBusyError):
            print(json.dumps({"ok": False, "error": str(exc), "lock_holder": exc.holder, "code": "LOCK_BUSY"}))
            return EXIT_LOCK_BUSY
        code = "AUTHORITY_UNAVAILABLE" if isinstance(exc, AuthorityUnavailable) else "REFUSED"
        print(json.dumps({"ok": False, "error": str(exc), "error_type": type(exc).__name__, "code": code}))
        return EXIT_ERROR
