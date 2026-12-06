#!/usr/bin/env python3
"""Snapshot runner capacity outside matcher execution; never run a workload."""

from datetime import datetime, timezone
import json
import os
from pathlib import Path
import platform
import sys


def read(path):
    try:
        return path.read_text().strip()
    except OSError:
        return None


def cpu_context(root, cpu):
    info = {}
    for block in (read(root / "proc/cpuinfo") or "").split("\n\n"):
        fields = dict(line.split(":", 1) for line in block.splitlines() if ":" in line)
        fields = {key.strip(): value.strip() for key, value in fields.items()}
        if fields.get("processor") == str(cpu):
            info = {key: fields[key] for key in (
                "vendor_id", "cpu family", "model", "model name", "stepping",
                "cpu MHz", "cache size", "physical id", "siblings", "core id", "cpu cores",
            ) if key in fields}
            break
    base = root / f"sys/devices/system/cpu/cpu{cpu}"
    stat = next((line.split()[1:] for line in (read(root / "proc/stat") or "").splitlines()
                 if line.startswith(f"cpu{cpu} ")), None)
    return {
        "cpuinfo": info,
        "topology": {key: read(base / "topology" / key) for key in (
            "physical_package_id", "die_id", "core_id", "thread_siblings_list",
            "core_siblings_list",
        )},
        "frequency_khz": {key: read(base / "cpufreq" / key) for key in (
            "scaling_cur_freq", "scaling_min_freq", "scaling_max_freq", "cpuinfo_max_freq",
        )},
        "proc_stat_ticks": dict(zip(
            ("user", "nice", "system", "idle", "iowait", "irq", "softirq", "steal", "guest", "guest_nice"),
            map(int, stat),
        )) if stat else None,
    }


def cgroup_context(root):
    # Ubuntu 24.04 uses cgroup v2. Resolve the current process's membership
    # against the mount root, including quotas/pressure inherited from ancestors.
    # Do not emit mount paths, cgroup names, or other process/environment data.
    membership = next((line.split(":", 2)[2] for line in
                       (read(root / "proc/self/cgroup") or "").splitlines()
                       if line.startswith("0::")), None)
    if membership is None:
        return {"status": "cgroup-v2-unavailable"}
    for line in (read(root / "proc/self/mountinfo") or "").splitlines():
        left, _, right = line.partition(" - ")
        if not right.startswith("cgroup2 "):
            continue
        fields = left.split()
        try:
            relative = Path(membership).relative_to(fields[3])
        except ValueError:
            continue
        mount = root / fields[4].lstrip("/")
        directory = mount / relative
        if not directory.is_dir():
            continue
        ancestors = []
        while True:
            ancestors.append({key: read(directory / key) for key in (
                "cpu.max", "cpu.max.burst", "cpu.weight", "cpu.stat",
                "cpu.pressure", "cpuset.cpus.effective",
            )})
            if directory == mount:
                break
            directory = directory.parent
        return {"status": "cgroup-v2", "leaf_to_mount_root": ancestors}
    return {"status": "cgroup-v2-mount-unresolved"}


def snapshot():
    report = {
        "utc": datetime.now(timezone.utc).isoformat(),
        "platform": sys.platform,
        "architecture": platform.machine(),
        "logical_cpus": os.cpu_count(),
        "loadavg": os.getloadavg(),
    }
    if sys.platform == "linux":
        root = Path("/")
        allowed = sorted(os.sched_getaffinity(0))
        cpu = min(allowed)
        report.update({
            "affinity_cpus": allowed,
            "matcher_default_affinity_cpu": cpu,
            "selected_cpu": cpu_context(root, cpu),
            "system_cpu_pressure": read(root / "proc/pressure/cpu"),
            "cgroup_cpu": cgroup_context(root),
        })
    else:
        report["linux_context"] = "unavailable"
    return report


if __name__ == "__main__":
    print(json.dumps(snapshot(), indent=2, sort_keys=True))
