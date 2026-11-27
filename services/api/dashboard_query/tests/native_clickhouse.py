"""Run the production storage DDL on a disposable native loopback server."""

from contextlib import contextmanager, closing
from pathlib import Path
import os
import runpy
import socket
import subprocess
import time
import xml.etree.ElementTree as ET

from verify_logs import CHClient, ROOT


def config(directory):
    with closing(socket.socket()) as http, closing(socket.socket()) as interserver, \
         closing(socket.socket()) as keeper, closing(socket.socket()) as raft:
        for listener in (http, interserver, keeper, raft):
            listener.bind(("127.0.0.1", 0))
        http, interserver, keeper, raft = (str(sock.getsockname()[1]) for sock in (http, interserver, keeper, raft))
    data_path = str(directory / "data") + "/"
    users = directory / "users.xml"
    users.write_text("""<clickhouse><profiles><default /></profiles><users><default>
      <password></password><networks><ip>127.0.0.1</ip></networks><profile>default</profile>
      <quota>default</quota><access_management>1</access_management>
    </default></users><quotas><default /></quotas></clickhouse>""")
    tree = ET.parse(ROOT / "evals/storage/config.d/bind.xml")
    root = tree.getroot()
    for node in root.iter():
        if node.text:
            node.text = node.text.replace("/var/lib/clickhouse/", data_path)
            node.text = {"9181": keeper, "9234": raft}.get(node.text, node.text)
    for name, value in {
        "http_port": http, "interserver_http_port": interserver, "interserver_http_host": "127.0.0.1",
        "listen_host": "127.0.0.1", "path": data_path, "users_config": str(users),
        "tmp_path": data_path + "tmp/", "user_files_path": data_path + "user_files/",
        "format_schema_path": data_path + "format_schemas/", "access_control_path": data_path + "access/",
        "background_buffer_flush_schedule_pool_size": "4", "background_message_broker_schedule_pool_size": "4",
        "background_schedule_pool_size": "12", "background_distributed_schedule_pool_size": "4",
    }.items():
        ET.SubElement(root, name).text = value
    logger = ET.SubElement(root, "logger")
    ET.SubElement(logger, "level").text = "warning"
    ET.SubElement(logger, "console").text = "true"
    query_log = ET.SubElement(root, "query_log")
    for name, value in {"database": "system", "table": "query_log", "flush_interval_milliseconds": "200"}.items():
        ET.SubElement(query_log, name).text = value
    path = directory / "config.xml"
    tree.write(path)
    return path, f"http://127.0.0.1:{http}"


@contextmanager
def native_clickhouse(directory):
    binary = Path(os.environ["CLICKHOUSE_BIN"]).resolve()
    path, endpoint = config(directory)
    log_path = directory / "clickhouse.log"
    with log_path.open("w") as log, subprocess.Popen(
        [binary, "server", "--config-file", path], cwd=directory, stdout=log, stderr=log
    ) as server:
        try:
            client = CHClient(endpoint, "default", "", timeout=3)
            deadline = time.monotonic() + 25
            while server.poll() is None and time.monotonic() < deadline:
                try:
                    client.execute("SELECT 1")
                    break
                except OSError:
                    time.sleep(0.15)
            else:
                raise RuntimeError(log_path.read_text()[-8000:])
            assert client.execute("SELECT version()") == "26.3.72.6"
            client.execute("CREATE DATABASE bind ENGINE Atomic")
            migrate = runpy.run_path(str(ROOT / "scripts/migrate"))
            migrate["migrate_clickhouse"](migrate["ClickHouse"](endpoint, "bind", "default", ""),
                                          migrate["read_migrations"]("clickhouse", migrate["CLICKHOUSE_FILENAME"]))
            yield client
        finally:
            if server.poll() is None:
                server.terminate()
                try:
                    server.wait(timeout=15)
                except subprocess.TimeoutExpired:
                    server.kill()
                    server.wait(timeout=5)
