#!/usr/bin/env python3
"""Connect once per client and verify the Mesh room stream through Envoy."""

import argparse
import asyncio
from dataclasses import asdict, dataclass
from datetime import datetime, timezone
import json
from pathlib import Path
import re
from time import monotonic_ns
from urllib.request import ProxyHandler, build_opener

from websockets.asyncio.client import ClientConnection, connect
from websockets.exceptions import ConnectionClosed, WebSocketException

FRAME = re.compile(r'\{"seq":([1-9][0-9]*)\}')
ACTIVE_UPGRADES = "http.gate.downstream_cx_upgrades_active"
TOTAL_UPGRADES = "http.gate.downstream_cx_upgrades_total"
UPSTREAM_ACTIVE = "cluster.mesh.upstream_cx_active"
STATS = (
    ACTIVE_UPGRADES,
    TOTAL_UPGRADES,
    UPSTREAM_ACTIVE,
    "cluster.mesh.upstream_cx_connect_fail",
    "cluster.mesh.upstream_cx_overflow",
    "cluster.mesh.upstream_rq_pending_overflow",
)
TIMEOUT = 15


@dataclass
class Result:
    id: int
    upgraded: bool = False
    ready: bool = False
    text_frames: int = 0
    payload_bytes: int = 0
    missing: int = 0
    sequence_errors: int = 0
    last_sequence: int | None = None
    last_frame_us: int | None = None
    max_frame_gap_us: int = 0
    dropped: bool = False
    close_code: int | None = None
    pong: bool = False
    error: str | None = None


def record_error(result: Result, stage: str, error: Exception) -> None:
    result.error = f"{stage}: {type(error).__name__}: {error}"
    if isinstance(error, ConnectionClosed):
        result.dropped = True
        result.close_code = error.rcvd.code if error.rcvd else 1006


async def open_client(url: str, result: Result) -> ClientConnection | None:
    socket = None
    try:
        socket = await connect(
            url, compression=None, proxy=None, open_timeout=TIMEOUT,
            ping_interval=None, close_timeout=3, max_size=65536,
        )
        result.upgraded = True
        result.ready = await asyncio.wait_for(socket.recv(), TIMEOUT) == "ready"
        if not result.ready:
            result.error = "subscribe: expected the Mesh ready message"
    except (OSError, TimeoutError, WebSocketException) as error:
        record_error(result, "subscribe", error)
    return socket


async def read_stream(
    socket: ClientConnection, result: Result, count: int, start_ns: int,
) -> None:
    seen = set()
    previous_us = 0
    try:
        for expected in range(1, count + 1):
            message = await asyncio.wait_for(socket.recv(), TIMEOUT)
            arrived_us = (monotonic_ns() - start_ns) // 1000
            result.max_frame_gap_us = max(result.max_frame_gap_us, arrived_us - previous_us)
            previous_us = arrived_us
            result.last_frame_us = arrived_us

            match = FRAME.fullmatch(message) if isinstance(message, str) else None
            sequence = int(match[1]) if match else None
            if isinstance(message, str):
                result.text_frames += 1
                result.payload_bytes += len(message.encode("utf-8"))
            if sequence is not None and sequence <= count:
                seen.add(sequence)
                result.last_sequence = sequence
            if sequence != expected:
                result.sequence_errors += 1
    except (OSError, TimeoutError, WebSocketException) as error:
        record_error(result, "stream", error)
    finally:
        result.missing = count - len(seen)


async def confirm_open(socket: ClientConnection, result: Result) -> None:
    try:
        await asyncio.wait_for(await socket.ping(), TIMEOUT)
        result.pong = True
    except (OSError, TimeoutError, WebSocketException) as error:
        record_error(result, "final ping", error)


def envoy_stats(admin: str, errors: list[str]) -> dict[str, int]:
    opener = build_opener(ProxyHandler({}))
    try:
        with opener.open(f"{admin}/stats?format=json", timeout=5) as response:
            values = {item["name"]: item["value"] for item in json.load(response)["stats"]
                      if "name" in item}
    except (OSError, ValueError, KeyError) as error:
        errors.append(f"{type(error).__name__}: {error}")
        return {}
    return {name: values.get(name, 0) for name in STATS}


async def run(args: argparse.Namespace) -> bool:
    results = [Result(id=i, missing=args.seconds) for i in range(1, args.connections + 1)]
    sockets = []
    admin_errors = []
    started_at = None
    start_ns = None
    # Batch admission keeps the load focused on steady-state tunnels.
    try:
        for index in range(0, args.connections, 50):
            sockets.extend(await asyncio.gather(*(
                open_client(args.url, result) for result in results[index:index + 50]
            )))
        before = await asyncio.to_thread(envoy_stats, args.admin, admin_errors)
        print(f"Ready {sum(result.ready for result in results)}/{args.connections}", flush=True)
        if all(result.ready for result in results):
            started_at = datetime.now(timezone.utc).isoformat()
            start_ns = monotonic_ns()
            try:
                await asyncio.wait_for(sockets[0].send("start"), TIMEOUT)
            except (OSError, TimeoutError, WebSocketException) as error:
                record_error(results[0], "start", error)
            else:
                await asyncio.gather(*(
                    read_stream(socket, result, args.seconds, start_ns)
                    for socket, result in zip(sockets, results)
                ))
                await asyncio.gather(*(
                    confirm_open(socket, result) for socket, result in zip(sockets, results)
                    if not result.dropped
                ))
        after = await asyncio.to_thread(envoy_stats, args.admin, admin_errors)
    finally:
        await asyncio.gather(*(socket.close() for socket in sockets if socket is not None),
                             return_exceptions=True)

    published = [
        (int(match[1]), int(match[2]))
        for match in re.finditer(r"^published ([0-9]+) ([0-9]+)$",
                                 args.server_log.read_text(), re.MULTILINE)
    ]
    receipt_times = [result.last_frame_us for result in results if result.last_frame_us is not None]
    summary = {
        "connections_requested": args.connections,
        "connections_upgraded": sum(result.upgraded for result in results),
        "connections_ready": sum(result.ready for result in results),
        "connections_dropped": sum(result.dropped for result in results),
        "connections_final_pong": sum(result.pong for result in results),
        "connections_with_error": sum(result.error is not None for result in results),
        "seconds_requested": args.seconds,
        "started_at_utc": started_at,
        "earliest_last_frame_us": min(receipt_times, default=None),
        "latest_last_frame_us": max(receipt_times, default=None),
        "max_frame_gap_us": max(result.max_frame_gap_us for result in results),
        "text_frames_expected": args.connections * args.seconds,
        "text_frames_received": sum(result.text_frames for result in results),
        "payload_bytes_received": sum(result.payload_bytes for result in results),
        "missing_sequences": sum(result.missing for result in results),
        "sequence_errors": sum(result.sequence_errors for result in results),
        "mesh_published": len(published),
        "mesh_broadcast_failures": sum(failures for _, failures in published),
        "envoy_before": before,
        "envoy_after": after,
        "envoy_admin_errors": admin_errors,
    }
    summary["passed"] = (
        all(
            result.ready and result.pong and not result.error and not result.dropped
            and not result.missing and not result.sequence_errors
            and result.last_frame_us is not None and result.last_frame_us >= args.seconds * 1_000_000
            for result in results
        )
        and published == [(sequence, 0) for sequence in range(1, args.seconds + 1)]
        and all(
            sample.get(name) == args.connections
            for sample in (before, after)
            for name in (ACTIVE_UPGRADES, TOTAL_UPGRADES, UPSTREAM_ACTIVE)
        )
    )
    args.output.write_text(json.dumps({
        "summary": summary, "connections": [asdict(result) for result in results],
    }, indent=2) + "\n")
    print(json.dumps(summary, indent=2), flush=True)
    return summary["passed"]


def positive_int(value: str) -> int:
    number = int(value)
    if number < 1:
        raise argparse.ArgumentTypeError("expected at least 1")
    return number


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--url", required=True)
    parser.add_argument("--admin", required=True)
    parser.add_argument("--server-log", required=True, type=Path)
    parser.add_argument("--output", required=True, type=Path)
    parser.add_argument("--connections", default=1000, type=positive_int)
    parser.add_argument("--seconds", default=600, type=positive_int)
    raise SystemExit(0 if asyncio.run(run(parser.parse_args())) else 1)
