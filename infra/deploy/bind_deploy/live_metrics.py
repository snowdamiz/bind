"""Live watch inputs use the planned origin workload, not generic HTTP totals."""
from __future__ import annotations

from dataclasses import dataclass
import math
import re

INGEST_ROUTES = {"/v1/batch", "/otlp/v1/logs"}
REQUEST = "bind_http_requests_total"
LATENCY = "bind_accept_latency_seconds_bucket"
SAMPLE = re.compile(r'([a-zA-Z_:][a-zA-Z0-9_:]*)\{([^{}]*)\}\s+([0-9]+(?:\.[0-9]+)?(?:[eE][+-]?[0-9]+)?)')
LABEL = re.compile(r'([a-zA-Z_][a-zA-Z0-9_]*)="([^"\\]*)"')


@dataclass
class Workload:
    requests: dict
    buckets: dict


def workload_snapshot(text, role):
    requests, buckets = {}, {}
    names = {REQUEST, LATENCY} if role == "gateway" else {REQUEST}
    for line in text.splitlines():
        line = line.strip()
        name = re.split(r"[{\s]", line, maxsplit=1)[0]
        if name not in names:
            continue
        match = SAMPLE.fullmatch(line)
        if not match:
            raise ValueError(f"Malformed scoped {name} sample")
        _, raw, value = match.groups()
        items = [LABEL.fullmatch(part) for part in raw.split(",")]
        if any(item is None for item in items):
            raise ValueError("Malformed workload metric labels")
        labels = dict(item.groups() for item in items)
        key = "status" if name == REQUEST else "le"
        if len(labels) != len(items) or set(labels) != {"service", "route", key}:
            raise ValueError("Metric requires exact service, route and status/bucket labels")
        if labels["service"] != role:
            raise ValueError("Metric belongs to a different workload service")
        route = labels["route"]
        if role == "gateway" and route not in INGEST_ROUTES:
            continue
        if role == "api" and not route.startswith("/v1/"):
            # The live API watch is based on its versioned application routes,
            # not health, metrics or the gateway's ingest routes.
            continue
        if role == "api" and route in INGEST_ROUTES:
            raise ValueError("API metric claims an ingest route")
        count = float(value)
        if not math.isfinite(count) or count < 0 or not count.is_integer():
            raise ValueError("Invalid workload counter")
        if name == REQUEST:
            if not re.fullmatch(r"[1-5][0-9]{2}", labels["status"]):
                raise ValueError("Invalid HTTP status label")
            series = (route, labels["status"])
            table = requests
        else:
            raw_le = labels["le"]
            le = math.inf if raw_le == "+Inf" else float(raw_le)
            if le < 0 or (raw_le != "+Inf" and not math.isfinite(le)):
                raise ValueError("Invalid accept latency bucket")
            series = (route, le)
            table = buckets
        if series in table:
            raise ValueError("Duplicate workload metric series")
        table[series] = count
    routes = {route for route, _ in requests}
    if not routes or (role == "gateway" and routes != INGEST_ROUTES):
        raise ValueError("Missing scoped origin request route metrics")
    if role == "gateway":
        if {route for route, _ in buckets} != INGEST_ROUTES:
            raise ValueError("Missing ingest accept latency route metrics")
        for route in routes:
            if (route, "200") not in requests or (route, "500") not in requests:
                raise ValueError("Missing ingest success or error counter")
            histogram = {le: n for (r, le), n in buckets.items() if r == route}
            if not {1.0, math.inf} <= set(histogram):
                raise ValueError("Accept latency histogram lacks one-second or +Inf boundary")
            values = [histogram[le] for le in sorted(histogram)]
            if values != sorted(values) or histogram[math.inf] != requests[(route, "200")]:
                raise ValueError("Accept latency must describe successful ingest requests")
    return Workload(requests, buckets)


def validate_progress(before, after):
    if set(before.requests) != set(after.requests) or set(before.buckets) != set(after.buckets):
        raise ValueError("Scoped workload series changed during watch")
    delta = {key: after.requests[key] - value for key, value in before.requests.items()}
    if any(n < 0 for n in delta.values()):
        raise ValueError("Scoped workload counter reset")
    bucket_delta = {key: after.buckets[key] - n for key, n in before.buckets.items()}
    if any(n < 0 for n in bucket_delta.values()):
        raise ValueError("Scoped latency counter reset")
    for route in {r for r, _ in bucket_delta}:
        histogram = {le: n for (r, le), n in bucket_delta.items() if r == route}
        values = [histogram[le] for le in sorted(histogram)]
        if values != sorted(values) or histogram.get(math.inf) != delta.get((route, "200")):
            raise ValueError("Inconsistent adjacent scoped accept latency histogram")
    return delta


def workload_delta(before, after, role, quantile):
    delta = validate_progress(before, after)
    routes = INGEST_ROUTES if role == "gateway" else {r for r, _ in delta}
    observed = True
    for route in routes:
        counts = {status: n for (r, status), n in delta.items() if r == route}
        total = sum(counts.values())
        errors = sum(n for status, n in counts.items() if status.startswith("5"))
        if total >= 10 and errors / total > .05:
            raise RuntimeError(f"{route} 5xx error rate exceeded 5%")
        if role == "gateway":
            a = {le: n for (r, le), n in before.buckets.items() if r == route}
            b = {le: n for (r, le), n in after.buckets.items() if r == route}
            p99, n = quantile(.99, a, b)
            if n != counts["200"]:
                raise ValueError("Accept latency sample count differs from successful ingest requests")
            if n >= 10 and p99 >= 1:
                raise RuntimeError(f"{route} P99 latency exceeded 1s")
            observed = observed and total >= 10 and n >= 10
        else:
            observed = observed and total >= 10
    return observed
