#!/usr/bin/env python3
"""Verify the rendered staging chat route through pinned Envoy and a real Bind API."""

from contextlib import contextmanager
from http.client import HTTPResponse
import logging
import os
from pathlib import Path
import socket
import ssl
import subprocess
import sys
from tempfile import TemporaryDirectory
from threading import Thread
import time
from uuid import uuid4

from ansible.template import Templar
from websockets.exceptions import InvalidStatus
from websockets.sync.client import connect
from websockets.sync.server import serve
import yaml

from verify_clickhouse_logs_proxy import (
    CONFIG_ROOT, DEFAULT_ENVOY_IMAGE, ENVOY_TEMPLATE, gen_ca, gen_leaf, load_role_defaults,
    prepare_envoy_tls_dir, render_role_template, resolve_staging_vars, run_envoy_validate,
    trust_as_template,
)

ROOT = CONFIG_ROOT.parents[1]
sys.path.insert(0, str(ROOT / "services/api/chat/tests"))
import verify as chat  # noqa: E402


def docker_output(*args):
    return subprocess.check_output(["docker", *args], text=True, timeout=45).strip()


def prepare_tls(work, host):
    certs = work / "certs"
    certs.mkdir()
    internal_ca, _ = gen_ca(certs, "internal-ca", "Bind internal fixture")
    origin_ca, origin_key = gen_ca(certs, "origin-ca", "Bind origin fixture")
    aop_ca, aop_key = gen_ca(certs, "aop-ca", "Bind edge client fixture")
    cert, key = gen_leaf(certs, "origin", host, f"DNS:{host}", origin_ca, origin_key, eku="serverAuth")
    client, client_key = gen_leaf(certs, "client", "Bind test client", "DNS:client.example",
                                  aop_ca, aop_key, eku="clientAuth")
    tls = prepare_envoy_tls_dir(work, internal_ca, cert, key, aop_ca)
    context = ssl.create_default_context(cafile=str(origin_ca))
    context.load_cert_chain(client, client_key)
    return tls, context


def verify_render(loader, staging, work, image, tls):
    variants = ({}, {"a": 8291}, {"a": 8291, "b": 8292})
    tasks = yaml.safe_load((CONFIG_ROOT / "roles/bind_services/tasks/main.yml").read_text())
    slot_task, = [task for task in tasks
                  if task["name"] == "Render non-secret slot port configuration for api slots"]
    slot_template = trust_as_template(slot_task["ansible.builtin.copy"]["content"])
    for index, ports in enumerate(variants):
        extra = {"bind_services_api_chat_ws_ports": ports}
        rendered = render_role_template(loader, staging, "envoy", ENVOY_TEMPLATE, extra)
        path = work / f"envoy-staging-{index}.yaml"
        path.write_text(rendered)
        run_envoy_validate(image, path, tls)
        resources = yaml.safe_load(rendered)["static_resources"]
        cluster = next((item for item in resources["clusters"] if item["name"] == "bind_api_chat_ws"), None)
        if ports:
            assigned = cluster["load_assignment"]["endpoints"][0]["lb_endpoints"]
            endpoints = [entry["endpoint"]["address"]["socket_address"] for entry in assigned]
            assert endpoints == [{"address": "127.0.0.1", "port_value": port} for port in ports.values()]
        else:
            assert cluster is None
        for slot in ("a", "b"):
            templar = Templar(loader=loader, variables={
                **load_role_defaults("bind_services"), **staging, **extra, "item": slot,
            })
            env = dict(line.split("=", 1) for line in templar.template(slot_template).splitlines()
                       if line and not line.startswith("#"))
            assert env["BIND_CHAT_WS_PORT"] == str(ports.get(slot, ""))
            assert env["BIND_WS_LISTEN_ADDR"] == f"127.0.0.1:{staging['bind_services_api_ws_ports'][slot]}"
    print("PASS disabled, single-slot, and two-slot staging renders validate with cached Envoy", flush=True)


@contextmanager
def envoy(image, config, tls_dir):
    tag = "bind-chat-envoy-" + uuid4().hex[:12]
    try:
        docker_output("run", "-d", "--rm", "--pull", "never", "--name", tag, "-p", "127.0.0.1::443",
                      "-v", f"{config}:/etc/envoy/envoy.yaml:ro", "-v", f"{tls_dir}:/etc/bind/tls:ro",
                      image, "-c", "/etc/envoy/envoy.yaml", "--log-level", "warning", "--concurrency", "2")
        address = docker_output("port", tag, "443/tcp")
        yield int(address.rsplit(":", 1)[1])
    except Exception:
        logs = subprocess.run(["docker", "logs", tag], capture_output=True, text=True, timeout=15)
        print(logs.stdout[-5000:] + logs.stderr[-5000:], file=sys.stderr)
        raise
    finally:
        state = subprocess.run(["docker", "inspect", tag], capture_output=True, timeout=15)
        if state.returncode == 0:
            docker_output("stop", "-t", "2", tag)


def live_config(loader, staging, work, chat_port, http_port, legacy_port, bridge_address):
    ports = {"a": chat_port} if chat_port else {}
    rendered = render_role_template(loader, staging, "envoy", ENVOY_TEMPLATE, {
        "bind_app_origin": chat.ORIGIN,
        "envoy_api_instances": [{"name": "a", "http_port": http_port, "ws_port": legacy_port}],
        "bind_services_api_chat_ws_ports": ports,
    })
    cfg = yaml.safe_load(rendered)
    resources = cfg["static_resources"]
    resources["listeners"] = [listener for listener in resources["listeners"] if listener["name"] == "public_https"]
    public_clusters = {"bind_gateway", "bind_api", "bind_api_ws", "bind_api_chat_ws"}
    resources["clusters"] = [cluster for cluster in resources["clusters"] if cluster["name"] in public_clusters]
    for cluster in resources["clusters"]:
        if cluster["name"] in {"bind_api", "bind_api_ws", "bind_api_chat_ws"}:
            for endpoint in cluster["load_assignment"]["endpoints"][0]["lb_endpoints"]:
                endpoint["endpoint"]["address"]["socket_address"]["address"] = bridge_address
    path = work / ("envoy-enabled.yaml" if chat_port else "envoy-disabled.yaml")
    path.write_text(yaml.safe_dump(cfg))
    return path


def public_socket(port, host, context, path, *, origin=chat.ORIGIN, cookie=chat.OWNER_TOKEN, headers=()):
    raw = socket.create_connection(("127.0.0.1", port), timeout=3)
    if cookie:
        headers = [("Cookie", chat.cookie(cookie)), *headers]
    try:
        return connect(f"wss://{host}{path}", sock=raw, ssl=context, origin=origin, proxy=None,
                       additional_headers=headers, compression=None, open_timeout=3, close_timeout=2)
    except BaseException:
        raw.close()
        raise


def plain_status(port, host, context, path, origin=chat.ORIGIN):
    with socket.create_connection(("127.0.0.1", port), timeout=3) as raw:
        with context.wrap_socket(raw, server_hostname=host) as tls:
            tls.sendall(f"GET {path} HTTP/1.1\r\nHost: {host}\r\nOrigin: {origin}\r\nConnection: close\r\n\r\n".encode())
            with HTTPResponse(tls) as response:
                response.begin()
                return response.status


def expect_rejected(port, host, context, path, **options):
    try:
        with public_socket(port, host, context, path, **options):
            raise AssertionError("Envoy upgraded a denied request")
    except InvalidStatus as error:
        assert error.response.status_code == 403, error


def await_proxy(port, host, context):
    deadline = time.monotonic() + 20
    observed = "no response"
    while time.monotonic() < deadline:
        try:
            observed = plain_status(port, host, context, "/v1/ws/chat/1")
            if observed == 403:
                return
        except OSError as error:
            observed = str(error)
        time.sleep(0.15)
    raise RuntimeError(f"Envoy did not serve its chat denial route: {observed}")


def verify_live(loader, staging, work, image, tls, context, api):
    host = staging["bind_api_host"]
    bridge_address = docker_output("run", "--rm", "--pull", "never", "--entrypoint", "/usr/bin/getent",
                                   image, "ahostsv4", "host.docker.internal").split()[0]
    logger = logging.getLogger("bind-envoy-legacy-fixture")
    logger.addHandler(logging.NullHandler())
    logger.propagate = False
    with chat.database(work) as (url, sql), serve(lambda ws: ws.send("legacy"), "127.0.0.1", 0, logger=logger) as legacy:
        thread = Thread(target=legacy.serve_forever, daemon=True)
        thread.start()
        try:
            chat.provision(sql)
            with chat.chat_api(work, api, url, assembled=True) as (chat_port, http_port):
                legacy_port = legacy.socket.getsockname()[1]
                disabled = live_config(loader, staging, work, None, http_port, legacy_port, bridge_address)
                with envoy(image, disabled, tls) as public_port:
                    await_proxy(public_port, host, context)
                    expect_rejected(public_port, host, context, "/v1/ws/chat/1")
                    with public_socket(public_port, host, context, "/v1/ws/legacy") as ws:
                        assert ws.recv(timeout=3) == "legacy"
                enabled = live_config(loader, staging, work, chat_port, http_port, legacy_port, bridge_address)
                with envoy(image, enabled, tls) as public_port:
                    await_proxy(public_port, host, context)
                    for options in ({"origin": "https://wrong.example"}, {"origin": None},
                                    {"headers": [("Origin", chat.ORIGIN)]}):
                        expect_rejected(public_port, host, context, "/v1/ws/chat/1", **options)
                    for path in ("/v1/ws/chat", "/v1/ws/chat/01", "/v1/ws/chat/1/extra"):
                        expect_rejected(public_port, host, context, path)
                    with public_socket(public_port, host, context, "/v1/ws/chat/1", cookie=chat.OTHER_TOKEN) as ws:
                        chat.closed(ws, 1008)
                    with public_socket(public_port, host, context, "/v1/ws/chat/1") as ws:
                        initial = chat.ask(str(uuid4()))
                        saved = chat.append(ws, initial)
                    with public_socket(public_port, host, context, "/v1/ws/chat/1") as ws:
                        frames, page = chat.replay(ws, saved["thread_id"], 0)
                        assert frames[0]["text"] == initial["text"] and page["next_seq"] == 2
                    with public_socket(public_port, host, context, "/v1/ws/legacy") as ws:
                        assert ws.recv(timeout=3) == "legacy"
                    assert plain_status(public_port, host, context, "/v1/admin/stats") == 404
            assert sql("-c", "SELECT count(*) FROM public.chat_messages") == "1"
        finally:
            legacy.shutdown()
            thread.join(timeout=5)
    print("PASS live mTLS Envoy chat upgrade and replay, Origin and tenant denial, legacy WS, and admin isolation", flush=True)


def main():
    image = os.environ.get("BIND_ENVOY_IMAGE", DEFAULT_ENVOY_IMAGE)
    with TemporaryDirectory(prefix="bind-chat-envoy-gate-") as raw:
        work = Path(raw)
        loader, inventory = resolve_staging_vars()
        staging = inventory["staging-app-01"]
        tls, context = prepare_tls(work, staging["bind_api_host"])
        verify_render(loader, staging, work, image, tls)
        api = work / "api"
        subprocess.run([os.environ.get("MESHC", "meshc"), "build", ROOT / "services/api", "-o", api],
                       check=True, timeout=120)
        verify_live(loader, staging, work, image, tls, context, api)


if __name__ == "__main__":
    main()
