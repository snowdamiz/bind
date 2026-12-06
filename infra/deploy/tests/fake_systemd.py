"""Disposable fake systemd supervisor & fake Bind HTTP service binaries for deploy testing.

Provides:
  - A real process-supervising daemon per simulated host that launches real executables
    from `<root_dir>/current/<binary>`, handles SIGTERM drain, tracks MainPID,
    ActiveState, SubState, ExecMainStatus, and NRestarts, and implements Restart=always.
  - A CLI shim (`fake-systemctl`) compatible with the systemctl commands used by
    `bind-node-apply` (`start`, `stop`, `is-active`, `show`, `reset-failed`).
  - A factory for fake Bind service binaries (`gateway`, `api`, `loader`, `worker`) that
    expose real loopback `/healthz`, `/readyz`, and Prometheus `/metrics` endpoints and
    support deterministic failure injection (crash on boot, unready `/readyz`, delayed
    crash during watch, elevated 5xx rate, elevated P99 latency).
"""

from __future__ import annotations

import json
import os
import signal
import socket
import subprocess
import sys
import threading
import time
from collections import deque
from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path
from typing import Any


def allocate_free_ports(count: int) -> list[int]:
    """Allocate `count` distinct ephemeral TCP ports on 127.0.0.1."""
    socks: list[socket.socket] = []
    ports: list[int] = []
    try:
        for _ in range(count):
            s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
            s.bind(("127.0.0.1", 0))
            ports.append(s.getsockname()[1])
            socks.append(s)
        return ports
    finally:
        for s in socks:
            s.close()


FAKE_BINARY_TEMPLATE = r'''#!/usr/bin/env python3
"""Fake Bind service binary generated for disposable deploy tests."""

from __future__ import annotations

import json
import os
import signal
import sys
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

RELEASE_ID = __RELEASE_ID__
SERVICE_NAME = __SERVICE_NAME__
BEHAVIOR = __BEHAVIOR__


def main() -> int:
    port = int(os.environ["BIND_TEST_PORT"])
    unit_name = os.environ.get("BIND_TEST_UNIT", SERVICE_NAME)
    drain_log = os.environ.get("BIND_TEST_DRAIN_LOG")
    mode = BEHAVIOR.get("mode", "healthy")

    if mode == "crash_on_boot":
        sys.stderr.write(f"[{unit_name} {RELEASE_ID}] deliberate boot crash\n")
        sys.stderr.flush()
        return int(BEHAVIOR.get("exit_code", 42))

    started_at = time.monotonic()
    state = {"draining": False, "metrics_calls": 0}

    class Handler(BaseHTTPRequestHandler):
        def log_message(self, fmt: str, *args: object) -> None:
            return

        def _send(self, code: int, body: str, ctype: str = "text/plain; charset=utf-8") -> None:
            raw = body.encode("utf-8")
            self.send_response(code)
            self.send_header("Content-Type", ctype)
            self.send_header("Content-Length", str(len(raw)))
            self.end_headers()
            self.wfile.write(raw)

        def do_GET(self) -> None:
            if self.path == "/healthz":
                if mode == "unhealthy":
                    self._send(500, "unhealthy\n")
                else:
                    self._send(200, json.dumps({"ok": True, "release": RELEASE_ID, "service": SERVICE_NAME}))
                return

            if self.path == "/readyz":
                if state["draining"]:
                    self._send(503, "draining\n")
                elif mode == "unready":
                    self._send(503, "not ready\n")
                elif mode == "delayed_unready" and (time.monotonic() - started_at) >= float(
                    BEHAVIOR.get("delay_seconds", 0.5)
                ):
                    self._send(503, "became unready during watch\n")
                else:
                    self._send(200, json.dumps({"ready": True, "release": RELEASE_ID, "service": SERVICE_NAME}))
                return

            if self.path == "/metrics":
                state["metrics_calls"] += 1
                calls = state["metrics_calls"]
                if mode == "watch_crash" and calls == 1:
                    # Baseline scrape succeeds, then process crashes immediately into the watch window
                    def _crash_now() -> None:
                        time.sleep(0.05)
                        os._exit(int(BEHAVIOR.get("exit_code", 137)))
                    threading.Thread(target=_crash_now, daemon=True).start()
                if mode == "high_5xx":
                    # First scrape is baseline (0 requests); subsequent scrapes report 20% 5xx rate
                    ok_cnt = 0 if calls <= 1 else 80 * (calls - 1)
                    err_cnt = 0 if calls <= 1 else 20 * (calls - 1)
                    body = (
                        "# TYPE bind_http_requests_total counter\n"
                        f'bind_http_requests_total{{service="{SERVICE_NAME}",status="200"}} {ok_cnt}\n'
                        f'bind_http_requests_total{{service="{SERVICE_NAME}",status="500"}} {err_cnt}\n'
                        f'bind_accept_latency_seconds_bucket{{le="0.1"}} {ok_cnt + err_cnt}\n'
                        f'bind_accept_latency_seconds_bucket{{le="+Inf"}} {ok_cnt + err_cnt}\n'
                    )
                elif mode == "high_latency":
                    # First scrape is baseline; subsequent scrapes push P99 above 2.0s
                    n = 0 if calls <= 1 else 100 * (calls - 1)
                    fast = 0 if calls <= 1 else 80 * (calls - 1)
                    slow = 0 if calls <= 1 else 90 * (calls - 1)
                    body = (
                        f'bind_http_requests_total{{status="200"}} {n}\n'
                        f'bind_http_requests_total{{status="500"}} 0\n'
                        "# TYPE bind_accept_latency_seconds histogram\n"
                        f'bind_accept_latency_seconds_bucket{{le="0.1"}} {fast}\n'
                        f'bind_accept_latency_seconds_bucket{{le="0.5"}} {fast}\n'
                        f'bind_accept_latency_seconds_bucket{{le="1.0"}} {slow}\n'
                        f'bind_accept_latency_seconds_bucket{{le="2.5"}} {n}\n'
                        f'bind_accept_latency_seconds_bucket{{le="+Inf"}} {n}\n'
                        f"bind_accept_latency_seconds_count {n}\n"
                    )
                else:
                    ok_cnt = 100 * calls
                    body = (
                        "# TYPE bind_http_requests_total counter\n"
                        f'bind_http_requests_total{{service="{SERVICE_NAME}",status="200"}} {ok_cnt}\n'
                        f'bind_http_requests_total{{service="{SERVICE_NAME}",status="500"}} 0\n'
                        "# TYPE bind_accept_latency_seconds histogram\n"
                        f'bind_accept_latency_seconds_bucket{{le="0.1"}} {ok_cnt}\n'
                        f'bind_accept_latency_seconds_bucket{{le="0.5"}} {ok_cnt}\n'
                        f'bind_accept_latency_seconds_bucket{{le="1.0"}} {ok_cnt}\n'
                        f'bind_accept_latency_seconds_bucket{{le="+Inf"}} {ok_cnt}\n'
                        f"bind_accept_latency_seconds_count {ok_cnt}\n"
                    )
                self._send(200, body)
                return

            self._send(404, "not found\n")

    server = ThreadingHTTPServer(("127.0.0.1", port), Handler)
    server.daemon_threads = True

    def on_sigterm(_signum: int, _frame: object) -> None:
        state["draining"] = True
        if drain_log:
            with open(drain_log, "a", encoding="utf-8") as f:
                f.write(
                    json.dumps(
                        {
                            "event": "sigterm_drain",
                            "unit": unit_name,
                            "release": RELEASE_ID,
                            "pid": os.getpid(),
                            "ts": time.time(),
                        }
                    )
                    + "\n"
                )
        drain_delay = float(BEHAVIOR.get("drain_delay_seconds", 0.05))
        if drain_delay > 0:
            time.sleep(drain_delay)
        threading.Thread(target=server.shutdown, daemon=True).start()

    signal.signal(signal.SIGTERM, on_sigterm)

    if mode == "delayed_crash":
        delay = float(BEHAVIOR.get("delay_seconds", 0.6))

        def crash_later() -> None:
            time.sleep(delay)
            os._exit(int(BEHAVIOR.get("exit_code", 137)))

        threading.Thread(target=crash_later, daemon=True).start()

    try:
        server.serve_forever(poll_interval=0.05)
    finally:
        server.server_close()
    return 0


if __name__ == "__main__":
    sys.exit(main())
'''


def write_fake_service_binaries(
    bin_dir: Path,
    release_id: str,
    behaviors: dict[str, dict[str, Any]] | None = None,
    services: tuple[str, ...] = ("gateway", "loader", "api", "worker"),
) -> None:
    """Create executable fake Bind binaries in `bin_dir` for the requested release."""
    bin_dir.mkdir(parents=True, exist_ok=True)
    behaviors = behaviors or {}
    for svc in services:
        beh = behaviors.get(svc, {"mode": "healthy"})
        code = (
            FAKE_BINARY_TEMPLATE.replace("__RELEASE_ID__", json.dumps(release_id))
            .replace("__SERVICE_NAME__", json.dumps(svc))
            .replace("__BEHAVIOR__", repr(beh))
        )
        p = bin_dir / svc
        p.write_text(code, encoding="utf-8")
        os.chmod(p, 0o755)


class ChildOutput:
    """Keep only the last 4 KiB of combined disposable child output."""

    def __init__(self, proc: subprocess.Popen[bytes]) -> None:
        self.proc = proc
        self._lock = threading.Lock()
        self._tail = b""
        self._total = 0
        self._complete = False
        self._reader = threading.Thread(target=self._read, daemon=True)
        self._reader.start()

    def _read(self) -> None:
        assert self.proc.stdout is not None
        with self.proc.stdout as stream:
            while chunk := stream.read1(4096):
                with self._lock:
                    self._total += len(chunk)
                    self._tail = (self._tail + chunk)[-4096:]
        with self._lock:
            self._complete = True

    def receipt(self) -> dict[str, Any]:
        rc = self.proc.poll()
        if rc is not None:
            # Finish draining exited children only during failure reporting,
            # never in the supervisor's startup or readiness path.
            self._reader.join(timeout=1)
        with self._lock:
            return {
                "pid": self.proc.pid,
                "exit_status": rc,
                "output_tail": self._tail.decode("utf-8", errors="replace"),
                "discarded_bytes": self._total - len(self._tail),
                "output_complete": self._complete,
            }


class FakeSystemdHost:
    """In-process threaded fake systemd supervisor for one simulated Bind host."""

    def __init__(
        self,
        name: str,
        root_dir: Path,
        unit_specs: dict[str, dict[str, Any]],
        restart_delay: float = 0.08,
        start_limit_burst: int = 5,
    ) -> None:
        self.name = name
        self.root_dir = root_dir
        self.unit_specs = unit_specs  # unit -> {exec_path, port, timeout_stop}
        self.restart_delay = restart_delay
        self.start_limit_burst = start_limit_burst

        self.root_dir.mkdir(parents=True, exist_ok=True)
        self.drain_log = self.root_dir / "drain-events.jsonl"
        self.event_log: list[dict[str, Any]] = []
        self.start_fail_for = set()

        self._lock = threading.Lock()
        self._stop_event = threading.Event()
        self._units: dict[str, dict[str, Any]] = {}
        self._children = {unit: deque(maxlen=16) for unit in unit_specs}
        self._child_counts = dict.fromkeys(unit_specs, 0)
        for unit in unit_specs:
            self._units[unit] = {
                "active_state": "inactive",
                "sub_state": "dead",
                "n_restarts": 0,
                "main_pid": 0,
                "exec_main_status": 0,
                "proc": None,
                "desired_running": False,
                "stopping": False,
            }

        self._server: HTTPServer | None = None
        self._control_port = 0
        self._server_thread: threading.Thread | None = None
        self._reaper_thread: threading.Thread | None = None
        self.systemctl_path = self.root_dir / "fake-systemctl"

    def failure_receipt(self) -> dict[str, Any]:
        # Snapshot before shutdown mutates state and removes the owned fixture.
        # Only synthetic unit/process metadata and generated child output, no env.
        with self._lock:
            events = list(self.event_log)
            units = {}
            for unit, u in self._units.items():
                history = [e for e in events if e["unit"] == unit]
                units[unit] = {
                    "port": self.unit_specs[unit]["port"],
                    "state": {k: v for k, v in u.items() if k != "proc"},
                    "events": history[-64:],
                    "omitted_events": max(0, len(history) - 64),
                    "omitted_children": self._child_counts[unit] - len(self._children[unit]),
                }
            children = {unit: list(history) for unit, history in self._children.items()}
        for unit, history in children.items():
            units[unit]["children"] = [child.receipt() for child in history]
        return {"control_port": self._control_port, "units": units}

    def _record(self, event: str, unit: str, **extra: Any) -> None:
        self.event_log.append({"ts": time.time(), "event": event, "unit": unit, **extra})

    def _spawn_locked(self, unit: str) -> None:
        spec = self.unit_specs[unit]
        exec_path = Path(spec["exec_path"])
        if not exec_path.exists():
            u = self._units[unit]
            u["active_state"] = "failed"
            u["sub_state"] = "failed"
            u["main_pid"] = 0
            u["exec_main_status"] = 203
            u["desired_running"] = False
            raise FileNotFoundError(f"ExecStart binary not found for {unit}: {exec_path}")

        env = os.environ.copy()
        env["BIND_TEST_PORT"] = str(spec["port"])
        env["BIND_TEST_UNIT"] = unit
        env["BIND_TEST_DRAIN_LOG"] = str(self.drain_log)
        u = self._units[unit]
        proc = subprocess.Popen(
            [sys.executable, str(exec_path)],
            env=env,
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
        )
        u["proc"] = proc
        u["active_state"] = "active"
        u["sub_state"] = "running"
        u["main_pid"] = proc.pid
        u["exec_main_status"] = 0
        capture = None
        try:
            capture = ChildOutput(proc)
            self._children[unit].append(capture)
            self._child_counts[unit] += 1
            self._record("spawn", unit, pid=proc.pid, exec_path=str(exec_path.resolve()))
        except Exception as exc:
            u["active_state"] = "failed"
            u["sub_state"] = "failed"
            u["desired_running"] = False
            # The process remains owned by stop/reaper/shutdown. If no reader
            # was started, this acquisition path still owns the output pipe.
            if capture is None:
                assert proc.stdout is not None
                proc.stdout.close()
            self._record("diagnostic_init_failed", unit, pid=proc.pid, error=type(exc).__name__)
            raise

    def _reaper_loop(self) -> None:
        while not self._stop_event.is_set():
            to_restart: list[str] = []
            with self._lock:
                for unit, u in self._units.items():
                    proc = u["proc"]
                    if proc is None:
                        continue
                    rc = proc.poll()
                    if rc is None:
                        continue
                    # Process exited!
                    u["proc"] = None
                    u["main_pid"] = 0
                    u["exec_main_status"] = rc
                    self._record("exit", unit, pid=proc.pid, rc=rc, desired_running=u["desired_running"])
                    if u["stopping"] or not u["desired_running"]:
                        u["active_state"] = "inactive"
                        u["sub_state"] = "dead"
                    else:
                        u["n_restarts"] += 1
                        if u["n_restarts"] >= self.start_limit_burst:
                            u["active_state"] = "failed"
                            u["sub_state"] = "failed"
                            u["desired_running"] = False
                            self._record("start_limit_hit", unit, n_restarts=u["n_restarts"])
                        else:
                            u["active_state"] = "activating"
                            u["sub_state"] = "auto-restart"
                            to_restart.append(unit)
            if to_restart:
                time.sleep(self.restart_delay)
                with self._lock:
                    for unit in to_restart:
                        u = self._units[unit]
                        if u["desired_running"] and not u["stopping"] and u["proc"] is None:
                            try:
                                self._spawn_locked(unit)
                                self._record("auto_restart", unit, n_restarts=u["n_restarts"])
                            except Exception:
                                pass
            else:
                time.sleep(0.03)

    def handle_command(self, cmd: str, unit: str) -> tuple[int, str, str]:
        if cmd == "list-units":
            with self._lock:
                rows = [f"{name} loaded {u['active_state']} {u['sub_state']} fixture"
                        for name, u in self._units.items()]
            return 0, "\n".join(rows) + "\n", ""
        if unit not in self._units:
            return 4, "", f"Unit {unit} could not be found.\n"

        if cmd == "reset-failed":
            with self._lock:
                u = self._units[unit]
                if u["active_state"] == "failed":
                    if u["proc"] is not None:
                        return 1, "", f"Unit {unit} still owns a failed process; stop it first\n"
                    u["active_state"] = "inactive"
                    u["sub_state"] = "dead"
                if not u["desired_running"]:
                    u["n_restarts"] = 0
            return 0, "", ""

        if cmd == "is-active":
            with self._lock:
                st = self._units[unit]["active_state"]
            return (0 if st == "active" else 3), st + "\n", ""

        if cmd == "show":
            with self._lock:
                u = self._units[unit]
                lines = [
                    f"ActiveState={u['active_state']}",
                    f"SubState={u['sub_state']}",
                    f"NRestarts={u['n_restarts']}",
                    f"MainPID={u['main_pid']}",
                    f"ExecMainStatus={u['exec_main_status']}",
                ]
            return 0, "\n".join(lines) + "\n", ""

        if cmd == "start":
            with self._lock:
                u = self._units[unit]
                if u["active_state"] == "active" and u["proc"] is not None and u["proc"].poll() is None:
                    return 0, "", ""
                if u["active_state"] == "failed":
                    return 1, "", f"Job for {unit} failed (StartLimitBurst); call reset-failed first\n"
                if (unit, Path(self.unit_specs[unit]["exec_path"]).resolve().parent.name) in self.start_fail_for:
                    return 1, "", "Injected start failure"
                u["desired_running"] = True
                u["stopping"] = False
                u["n_restarts"] = 0
                try:
                    self._spawn_locked(unit)
                except Exception as exc:
                    return 1, "", str(exc) + "\n"
            self._record("start", unit)
            return 0, "", ""

        if cmd == "stop":
            proc: subprocess.Popen[Any] | None = None
            timeout_stop = float(self.unit_specs[unit].get("timeout_stop", 5.0))
            with self._lock:
                u = self._units[unit]
                u["desired_running"] = False
                u["stopping"] = True
                proc = u["proc"]
            if proc is not None and proc.poll() is None:
                self._record("stop_sigterm", unit, pid=proc.pid)
                try:
                    proc.terminate()
                    proc.wait(timeout=timeout_stop)
                except subprocess.TimeoutExpired:
                    proc.kill()
                    proc.wait(timeout=5.0)
            with self._lock:
                u = self._units[unit]
                u["proc"] = None
                u["main_pid"] = 0
                if proc is not None:
                    u["exec_main_status"] = proc.returncode or 0
                u["active_state"] = "inactive"
                u["sub_state"] = "dead"
                u["stopping"] = False
            self._record("stopped", unit, pid=proc.pid if proc is not None else None,
                         rc=proc.returncode if proc is not None else None)
            return 0, "", ""

        return 1, "", f"Unsupported fake-systemctl command: {cmd}\n"

    def start(self) -> None:
        host_ref = self

        class ControlHandler(BaseHTTPRequestHandler):
            def log_message(self, fmt: str, *args: object) -> None:
                return

            def do_POST(self) -> None:
                length = int(self.headers.get("Content-Length", "0"))
                payload = json.loads(self.rfile.read(length).decode("utf-8"))
                rc, stdout, stderr = host_ref.handle_command(payload["cmd"], payload["unit"])
                resp = json.dumps({"rc": rc, "stdout": stdout, "stderr": stderr}).encode("utf-8")
                self.send_response(200)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(resp)))
                self.end_headers()
                self.wfile.write(resp)

        self._server = HTTPServer(("127.0.0.1", 0), ControlHandler)
        self._control_port = self._server.server_address[1]
        self._server_thread = threading.Thread(target=self._server.serve_forever, daemon=True)
        self._server_thread.start()
        self._reaper_thread = threading.Thread(target=self._reaper_loop, daemon=True)
        self._reaper_thread.start()

        shim = (
            "#!/bin/sh\n"
            f'exec "{sys.executable}" -S - "$@" << \x27PYEOF\x27\n'
            "import json, socket, sys\n"
            "args = sys.argv[1:]\n"
            "if not args: sys.exit(1)\n"
            "body = json.dumps({\x27cmd\x27: args[0], \x27unit\x27: args[-1]}).encode(\x27utf-8\x27)\n"
            "req = (\n"
            "    b\"POST / HTTP/1.1\\r\\n\"\n"
            "    b\"Host: 127.0.0.1\\r\\n\"\n"
            "    b\"Content-Type: application/json\\r\\n\"\n"
            "    b\"Connection: close\\r\\n\"\n"
            "    + f\"Content-Length: {len(body)}\\r\\n\\r\\n\".encode(\x27ascii\x27)\n"
            "    + body\n"
            ")\n"
            f"sock = socket.create_connection(('127.0.0.1', {self._control_port}), timeout=30)\n"
            "sock.sendall(req)\n"
            "chunks = []\n"
            "while True:\n"
            "    buf = sock.recv(65536)\n"
            "    if not buf: break\n"
            "    chunks.append(buf)\n"
            "sock.close()\n"
            "_, _, resp_body = b\"\".join(chunks).partition(b\"\\r\\n\\r\\n\")\n"
            "data = json.loads(resp_body.decode(\x27utf-8\x27))\n"
            "if data[\x27stdout\x27]: sys.stdout.write(data[\x27stdout\x27])\n"
            "if data[\x27stderr\x27]: sys.stderr.write(data[\x27stderr\x27])\n"
            "sys.exit(int(data[\x27rc\x27]))\n"
            "PYEOF\n"
        )
        self.systemctl_path.write_text(shim, encoding="utf-8")
        os.chmod(self.systemctl_path, 0o755)

    def shutdown(self) -> None:
        self._stop_event.set()
        for unit in list(self._units.keys()):
            self.handle_command("stop", unit)
        if self._server is not None:
            self._server.shutdown()
            self._server.server_close()
        if self._reaper_thread is not None:
            self._reaper_thread.join(timeout=2.0)
        if self._server_thread is not None:
            self._server_thread.join(timeout=2.0)
