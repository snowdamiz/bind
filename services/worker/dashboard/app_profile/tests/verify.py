#!/usr/bin/env python3
"""Run the app-profile producer and trusted worker against disposable local services."""

from collections import Counter
from contextlib import ExitStack, contextmanager
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import io
import json
import os
from pathlib import Path
import runpy
import shutil
import signal
import socket
import subprocess
import tarfile
from tempfile import TemporaryDirectory
from threading import Event, Thread
from time import monotonic, sleep
from urllib.request import urlopen

ROOT = Path(__file__).resolve().parents[5]
PROFILE = Path("services/worker/dashboard/app_profile")
METERING = runpy.run_path(str(ROOT / "lib/llm/metering/tests/verify.py"))
MIGRATE = runpy.run_path(str(ROOT / "scripts/migrate"))
MODEL = "deepseek/deepseek-v4.1-flash-1017"
NAMESPACE = "bind-app-profile"
KEY = "synthetic-app-profile-credential"
PROFILE_SQL = "SELECT profile::text FROM public.app_profiles WHERE project_id = 1 AND repo_id = 101"
SECRET = "profile-fixture@example.test"


def checkout_call(*args, **kwargs):
    return subprocess.check_output(args, text=True, timeout=15, **kwargs).strip()


def eventually(probe, description, timeout=15):
    deadline = monotonic() + timeout
    while monotonic() < deadline:
        if value := probe():
            return value
        sleep(0.04)
    raise AssertionError(f"Timed out waiting for {description}")


def sql_literal(value):
    return "'" + value.replace("'", "''") + "'"


def build(work, port):
    for name in ("lib/health", "lib/llm", "lib/record", "lib/redact", "lib/query",
                 "lib/github_app/incremental", "lib/github_app/redelivery", "lib/magiclink",
                 "lib/session", "services/worker/dashboard", "services/worker/notifications"):
        shutil.copytree(ROOT / name, work / name, ignore=shutil.ignore_patterns(".mesh", "__pycache__"))
    for name in ("main.mpl", "mesh.toml", "github_redelivery_service.mpl"):
        shutil.copy2(ROOT / "services/worker" / name, work / "services/worker" / name)
    rs256 = Path(os.environ.get("BIND_RS256_PACKAGE", ROOT / "native/mesh-rs256")).resolve()
    (work / "native").mkdir()
    (work / "native/mesh-rs256").symlink_to(rs256, target_is_directory=True)
    client = work / "lib/llm/client/llm_client.mpl"
    source = client.read_text()
    endpoint = "https://us.openrouter.ai/api/v1/chat/completions"
    assert source.count(endpoint) == 1
    client.write_text(source.replace(endpoint, f"http://127.0.0.1:{port}/api/v1/chat/completions"))
    compiler = os.environ.get("MESHC_BIN", "meshc")
    for package, output in ((work / "services/worker", work / "worker"),
                            (work / PROFILE / "tests/driver", work / "producer")):
        subprocess.run([compiler, "build", package, "-o", output], check=True, timeout=90)


def profile(summary="Checkout and order management for small online shops."):
    return {
        "summary": summary,
        "app_kind": "ecommerce",
        "business_model": "transactional",
        "primary_entities": ["customer", "order"],
    }


class Provider(BaseHTTPRequestHandler):
    def log_message(self, *_):
        pass

    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        assert self.path == "/api/v1/chat/completions"
        assert self.headers["Authorization"] == f"Bearer {KEY}"
        assert body["model"] == MODEL
        assert body["provider"] == {"only": ["fixture/us"], "zdr": True, "data_collection": "deny",
                                    "require_parameters": True, "allow_fallbacks": False}
        assert body["reasoning"] == {"effort": "low"}
        output_schema = body["response_format"]["json_schema"]
        assert output_schema["strict"] and output_schema["schema"]["additionalProperties"] is False
        assert sorted(output_schema["schema"]["required"]) == sorted(profile())
        assert "untrusted evidence" in body["messages"][0]["content"]
        evidence = json.loads(body["messages"][1]["content"])
        marker = evidence["readme"].splitlines()[0]
        self.server.calls.append((marker, evidence))
        self.server.counts[marker] += 1
        attempt = self.server.counts[marker]
        hold = self.server.holds.get((marker, attempt))
        if hold is not None:
            assert hold.wait(18), marker
        result = profile() if marker == "# Demo shop" else profile(f"{marker[2:]} handles checkout and orders.")
        if marker == "# Invalid then valid" and attempt == 1:
            result["unexpected"] = "reject the closed output"
        if marker == "# Expired lease":
            result = profile(f"Lease attempt {attempt} handles checkout and orders.")
        response = {
            "id": "synthetic-profile", "model": MODEL, "provider": "fixture/us",
            "choices": [{"finish_reason": "stop", "message": {"role": "assistant", "content": json.dumps(result)}}],
            "usage": {"prompt_tokens": 50, "completion_tokens": 20, "cost": 0.000000003},
        }
        payload = json.dumps(response).encode()
        self.send_response(200)
        self.send_header("Content-Length", str(len(payload)))
        self.end_headers()
        try:
            self.wfile.write(payload)
        except (BrokenPipeError, ConnectionResetError):
            pass


@contextmanager
def local_provider():
    with ThreadingHTTPServer(("127.0.0.1", 0), Provider) as server:
        server.calls, server.counts, server.holds = [], Counter(), {}
        thread = Thread(target=server.serve_forever, daemon=True)
        thread.start()
        try:
            yield server
        finally:
            for hold in server.holds.values():
                hold.set()
            server.shutdown()
            thread.join(5)


class Gate:
    def __init__(self, db, work, provider):
        self.db, self.work, self.provider = db, work, provider
        self.repo = work / "demo"
        self.checkouts = work / "checkouts"
        self.git_env = {**os.environ, "GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": os.devnull}
        credentials = work / "credentials"
        credentials.mkdir(mode=0o700)
        key = credentials / "openrouter_api_key"
        key.touch(mode=0o600)
        key.write_text(KEY + "\n")
        url_file = credentials / "database"
        url_file.touch(mode=0o600)
        url_file.write_text(db.url("bind_worker", "bind_test") + "\n")
        self.env = {**os.environ, "CREDENTIALS_DIRECTORY": str(credentials),
                    "BIND_WORKER_ROLE": "trusted", "GATE_CHECKOUTS": str(self.checkouts),
                    "BIND_GITHUB_REDELIVERY_ENABLED": "",
                    "GATE_DATABASE_URL": db.url("bind_worker", "bind_test"),
                    "BIND_FIELD_STATS_PROJECTS_FILE": "",
                    "BIND_APP_PROFILE_DATABASE_URL_FILE": str(url_file),
                    "BIND_APP_PROFILE_FAST_ENDPOINTS": "fixture/us", "BIND_APP_PROFILE_RESERVED_NUSD": "100",
                    "NO_PROXY": "127.0.0.1", "no_proxy": "127.0.0.1"}
        self.repo.mkdir()
        self.git("init", "-q")
        for path in ("app/orders/[id]/page.tsx", "app/(shop)/page.tsx",
                     "app/api/checkout/route.ts", "app/secrets/.env/page.tsx", "src/unrelated.ts"):
            self.write(path, "export const dynamic = 'force-static';\n")
        for n in range(103):
            self.write(f"app/zzz-{n:03}/page.tsx", "export const dynamic = 'force-static';\n")
        self.write("package.json", json.dumps({
            "name": "demo-shop", "description": "Checkout and orders",
            "dependencies": {"stripe": "1.0.0", "next": "15.3.0"}, "scripts": {"postinstall": "fixture-executable"},
            "private_config": "excluded-manifest-value",
        }))
        self.write("Package.swift", """// swift-tools-version: 6.0
import PackageDescription
let package = Package(
    name: "DemoShop",
    dependencies: [.package(url: "https://github.com/demo/shop-sdk.git", from: "1.0.0")]
)
""")
        self.write("README.md", f"# Demo shop\nCheckout, orders and customers. Contact {SECRET}.\n"
                                + "é" * 6_000 + "excluded-readme-tail")
        self.initial = self.commit("demo shop")
        self.migrate()

    def git(self, *args):
        return checkout_call("git", "-C", self.repo, "-c", "core.hooksPath=/dev/null",
                             "-c", "commit.gpgsign=false", "-c", "user.name=Bind fixture",
                             "-c", "user.email=fixture@example.test", *args, env=self.git_env)

    def write(self, path, text):
        target = self.repo / path
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_text(text)

    def commit(self, message):
        self.git("add", "-A")
        self.git("commit", "-qm", message)
        return self.git("rev-parse", "HEAD")

    def migrate(self):
        meter = METERING["Gate"](self.db)
        meter.initialize()
        meter.configure()
        self.db.query("INSERT INTO public.llm_purpose_limits VALUES ('dashboard.app_profile', 50000)", "bind_migrator")
        pairs = [pair for pair in MIGRATE["postgres_pairs"]() if
                 pair[0].filename <= "20261127064500_app_profiles.up.sql"]
        url = self.db.url("bind_migrator", "bind_test")
        MIGRATE["migrate_postgres"](url, pairs)
        MIGRATE["migrate_postgres"](url, pairs)
        self.produce("migrate", env={"GATE_DATABASE_URL": self.db.url("bind_test_admin", "bind_test")})
        subprocess.run([*self.db.psql("bind_test_admin", "bind_test"),
                        "-v", "producer=bind_worker", "-v", "worker=bind_worker",
                        "-v", "operator=bind_test_admin", "-v", "inspector=bind_test_admin",
                        "-f", ROOT / "vendor/mesh/scripts/fixtures/jobs-role-grants.sql"], check=True, timeout=15)
        self.db.query("INSERT INTO public.project_repositories VALUES (1, 101), (1, 102), (2, 101)")

    def produce(self, *args, env=None):
        return checkout_call(self.work / "producer", *map(str, args), env={**self.env, **(env or {})})

    def stage(self, sha, *, project=1, repo=101, cursor=None, fallback=False, action="observe"):
        cursor = cursor or self.produce("begin", project, repo)
        return self.produce(action, project, repo, cursor, repo, sha,
                            env={"GATE_EXPECT_FALLBACK": "yes" if fallback else ""})

    def snapshot(self, sha, *, repo=101, routes=True):
        directory = self.checkouts / str(repo) / sha
        directory.mkdir(parents=True)
        archive = subprocess.check_output(["git", "-C", self.repo, "archive", sha], env=self.git_env, timeout=15)
        with tarfile.open(fileobj=io.BytesIO(archive)) as stream:
            stream.extractall(directory, filter="data")
        ids = []
        if routes:
            entries = self.git("ls-tree", "-r", sha).splitlines()
            for entry in entries:
                attributes, path = entry.split("\t", 1)
                if not path.endswith((".ts", ".tsx")):
                    continue
                blob = attributes.split()[2]
                ids.append(f"public.record_repo_file_index(1,{repo},{sql_literal(path)},"
                           f"'{blob}',decode('ab', 'hex'),2,'{'tsx' if path.endswith('x') else 'ts'}','[]'::jsonb)")
        self.db.query(f"""SET LOCAL bind.project_id = '1';
            INSERT INTO public.repo_snapshots VALUES (1,{repo},'{sha}',2,ARRAY[{','.join(ids)}]::bigint[])
        """, "bind_worker")

    @contextmanager
    def worker(self, suffix):
        with socket.socket() as probe:
            probe.bind(("127.0.0.1", 0))
            port = probe.getsockname()[1]
        log = self.work / f"worker-{suffix}.log"
        with log.open("w") as out:
            runner = subprocess.Popen([self.work / "worker"], stdout=out, stderr=out,
                                      env={**self.env, "HTTP_PORT": str(port)}, start_new_session=True)
            try:
                def ready():
                    if runner.poll() is not None:
                        raise AssertionError(log.read_text())
                    try:
                        with urlopen(f"http://127.0.0.1:{port}/healthz", timeout=0.5) as response:
                            return json.load(response) == {"status": "ok", "name": "worker"}
                    except OSError:
                        return False
                eventually(ready, "trusted worker health")
                yield
            except BaseException:
                print(log.read_text(), flush=True)
                raise
            finally:
                if runner.poll() is None:
                    runner.terminate()
                    try:
                        runner.wait(8)
                    except subprocess.TimeoutExpired:
                        os.killpg(runner.pid, signal.SIGKILL)
                        runner.wait(5)

    def jobs(self):
        return int(self.db.query(f"SELECT count(*) FROM mesh_jobs.jobs WHERE namespace = '{NAMESPACE}'"))

    def wait_idle(self):
        eventually(lambda: self.db.query(f"""
          SELECT count(*) FROM mesh_jobs.jobs WHERE namespace = '{NAMESPACE}'
          AND state NOT IN ('completed', 'discarded', 'cancelled')
        """) == "0", "all app profile jobs to settle")

    def wait_profile(self, expected):
        eventually(lambda: json.loads(self.db.query(PROFILE_SQL) or "null") == expected, "profile publish")

    def publish_readme(self, name):
        self.write("README.md", f"# {name}\nCheckout and orders for small shops.\n")
        sha = self.commit(name)
        self.snapshot(sha)
        return sha

    def verify(self, active):
        self.snapshot(self.initial)
        assert self.produce("begin", 1, 103) == "unlinked"
        cursor = self.produce("begin", 1, 101)
        assert self.stage(self.initial, cursor=cursor) == "queued"
        assert self.stage(self.initial, cursor=cursor) == "superseded"
        assert self.stage(self.initial) == "reused"
        assert self.jobs() == 1 and self.provider.calls == []
        initial_evidence = self.db.query("SELECT evidence FROM app_profile_sources WHERE repo_id = 101")
        assert "checkout" in initial_evidence.lower() and SECRET not in initial_evidence

        active.enter_context(self.worker("one"))
        self.wait_profile(profile())
        self.wait_idle()
        assert self.provider.counts["# Demo shop"] == 1
        evidence = self.provider.calls[0][1]
        assert len(evidence["readme"]) <= 6000 and evidence["readme"].endswith("é")
        assert SECRET not in evidence["readme"] and "<email>" in evidence["readme"]
        assert "excluded-readme-tail" not in evidence["readme"]
        assert evidence["package_json"] == {
            "name": "demo-shop", "description": "Checkout and orders", "dependencies": ["next", "stripe"]}
        assert evidence["package_swift"] == {"name": "DemoShop", "description": "", "dependencies": ["shop-sdk"]}
        assert len(evidence["routes"]) == 100
        assert set(["/", "/orders/:param", "/api/checkout"]).issubset(evidence["routes"])
        assert all("secrets" not in route and "unrelated" not in route for route in evidence["routes"])
        assert self.db.query("SELECT evidence IS NULL FROM app_profile_sources WHERE repo_id = 101") == "t"
        print("PASS real demo Git tree, closed fast profile, bounded README, manifest metadata, indexed routes and guard", flush=True)

        assert self.stage(self.initial) == "reused"
        self.write("app/extra/page.tsx", "export const dynamic = 'force-static';\n")
        route_only = self.commit("route only change")
        self.snapshot(route_only)
        assert self.stage(route_only) == "reused"
        assert self.jobs() == 1 and len(self.provider.calls) == 1
        readme = self.repo / "README.md"
        readme.write_text(readme.read_text() + "changed after the prompt prefix")
        readme_tail = self.commit("README tail change")
        self.snapshot(readme_tail)
        assert self.stage(readme_tail) == "queued"
        self.wait_idle()
        assert self.provider.counts["# Demo shop"] == 2
        (self.repo / "package.json").write_text((self.repo / "package.json").read_text().replace("1.0.0", "1.0.1"))
        manifest_only = self.commit("dependency version change")
        self.snapshot(manifest_only)
        assert self.stage(manifest_only) == "queued"
        self.wait_idle()
        assert self.provider.counts["# Demo shop"] == 3
        print("PASS repeated and route-only inputs had no dispatch. Full README and manifest changes dispatched.", flush=True)

        self.snapshot(self.initial, repo=102, routes=False)
        assert self.stage(self.initial, repo=102, fallback=True) == "queued"
        self.wait_idle()
        assert self.provider.counts["# Demo shop"] == 4
        paths = self.provider.calls[-1][1]["routes"]
        assert len(paths) == 46 and paths[:2] == ["/subscriptions", "/workspaces"], paths
        assert "/customers/12345" not in paths and not any("?" in path for path in paths)
        assert self.db.query("SELECT count(*) FROM app_profiles") == "2"
        assert self.db.query("SET LOCAL bind.project_id = '2'; SELECT count(*) FROM app_profiles", "bind_worker") == "0"
        print("PASS per-repository reuse, tenant RLS, and bounded safe path fallback", flush=True)

        recover = self.publish_readme("Invalid then valid")
        assert self.stage(recover) == "queued"
        self.wait_profile(profile("Invalid then valid handles checkout and orders."))
        self.wait_idle()
        assert self.provider.counts["# Invalid then valid"] == 2
        assert self.db.query("""SELECT string_agg(status, ',' ORDER BY turn) FROM llm_calls WHERE run_id =
            (SELECT run_id FROM app_profile_sources WHERE project_id = 1 AND repo_id = 101)""") == "invalid_json,ok"
        print("PASS closed decoder rejected the extra property and one durable retry published", flush=True)

        self.db.query(f"UPDATE mesh_jobs.queues SET concurrency = 2 WHERE namespace = '{NAMESPACE}' AND name = 'app_profile'")
        active.enter_context(self.worker("two"))
        old = self.publish_readme("Superseded response")
        self.provider.holds[("# Superseded response", 1)] = Event()
        old_cursor = self.produce("begin", 1, 101)
        assert self.stage(old) == "queued"
        eventually(lambda: self.provider.counts["# Superseded response"] == 1, "older provider response held")
        newest = self.publish_readme("Newest source")
        assert self.stage(newest) == "queued"
        expected = profile("Newest source handles checkout and orders.")
        self.wait_profile(expected)
        assert self.stage(old, cursor=old_cursor) == "superseded"
        self.provider.holds[("# Superseded response", 1)].set()
        self.wait_idle()
        assert json.loads(self.db.query(PROFILE_SQL)) == expected
        print("PASS held older reply could not replace a newer source already published by the second worker", flush=True)

        expiring = self.publish_readme("Expired lease")
        first = self.provider.holds[("# Expired lease", 1)] = Event()
        second = self.provider.holds[("# Expired lease", 2)] = Event()
        assert self.stage(expiring) == "queued"
        eventually(lambda: self.provider.counts["# Expired lease"] == 1, "first lease held")
        assert self.db.query(f"""UPDATE mesh_jobs.jobs SET lease_expires_at_ms = mesh_jobs.now_ms() - 1
            WHERE namespace = '{NAMESPACE}' AND state = 'executing' RETURNING id::text""")
        first.set()
        eventually(lambda: self.provider.counts["# Expired lease"] == 2, "recovered lease held")
        assert json.loads(self.db.query(PROFILE_SQL)) == expected
        second.set()
        expected = profile("Lease attempt 2 handles checkout and orders.")
        self.wait_profile(expected)
        self.wait_idle()
        print("PASS an expired lease could not publish and the recovered Jobs attempt could", flush=True)

        cancelled = self.publish_readme("Cancelled lease")
        self.provider.holds[("# Cancelled lease", 1)] = Event()
        assert self.stage(cancelled) == "queued"
        eventually(lambda: self.provider.counts["# Cancelled lease"] == 1, "claimed cancelled lease job")
        assert self.db.query(f"""UPDATE mesh_jobs.jobs SET cancel_requested_at_ms = mesh_jobs.now_ms()
            WHERE namespace = '{NAMESPACE}' AND state = 'executing'
            RETURNING id::text""")
        self.provider.holds[("# Cancelled lease", 1)].set()
        self.wait_idle()
        assert json.loads(self.db.query(PROFILE_SQL)) == expected
        assert self.db.query(f"SELECT count(*) FROM mesh_jobs.jobs WHERE namespace = '{NAMESPACE}' AND state = 'cancelled'") == "1"
        print("PASS cancelled Jobs lease could not publish its held reply", flush=True)

        unlink_cursor = self.produce("begin", 1, 101)
        self.db.query("DELETE FROM public.project_repositories WHERE project_id = 1 AND repo_id = 101")
        assert self.db.query(PROFILE_SQL) == "" and self.produce("begin", 1, 101) == "unlinked"
        self.db.query("INSERT INTO public.project_repositories VALUES (1, 101)")
        assert self.produce("begin", 1, 101) != unlink_cursor
        assert self.stage(newest, cursor=unlink_cursor) == "superseded"

        assert self.stage(self.initial, repo=102, fallback=True, action="disable") == "reused"
        assert self.db.query("SELECT count(*) FROM app_profiles") == "0"
        assert self.db.query("SELECT count(*) FROM app_profile_sources WHERE evidence IS NOT NULL") == "0"
        assert self.db.query("SELECT bool_and(tier = 'fast') FROM llm_calls WHERE purpose = 'dashboard.app_profile'") == "t"
        assert sum(self.provider.counts.values()) == 11, self.provider.counts
        print("PASS unlink cascaded the profile, relink fenced the old cursor, and opt-out removed derived evidence", flush=True)


def main():
    with TemporaryDirectory(prefix="bind-app-profile-gate-") as directory, local_provider() as provider:
        work = Path(directory)
        build(work, provider.server_port)
        with METERING["POSTGRES"](work) as db, ExitStack() as active:
            Gate(db, work, provider).verify(active)


if __name__ == "__main__":
    main()
