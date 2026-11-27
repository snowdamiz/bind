#!/usr/bin/env python3
"""Drive the compiled dashboard coordinator with pinned stores and a loopback model."""

from contextlib import contextmanager
from datetime import datetime, timezone
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import os
from pathlib import Path
import runpy
import shutil
import subprocess
from tempfile import TemporaryDirectory
from threading import Thread
import time

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[4]
DASHBOARD = HERE.parent.parent
PUBLICATION = runpy.run_path(str(DASHBOARD / "publication/tests/verify.py"))
FIRST = runpy.run_path(str(DASHBOARD / "first_events/tests/verify.py"))
SAVE = PUBLICATION["SAVE"]
EXECUTION = PUBLICATION["EXECUTION"]
DATABASE = PUBLICATION["DATABASE"]
OWNER = PUBLICATION["OWNER"]
MODEL = "deepseek/deepseek-v4.1-flash-1017"
KEY = "synthetic-dashboard-coordinator-credential"


def run_id(number):
    return f"405514a1-11e5-4e5a-8236-{number:012x}"


class Provider(BaseHTTPRequestHandler):
    def log_message(self, *_):
        pass

    def do_POST(self):
        request = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        assert self.path == "/api/v1/chat/completions"
        assert self.headers["Authorization"] == f"Bearer {KEY}"
        run = request["session_id"]
        prompt = json.loads(request["messages"][1]["content"])
        self.server.calls.append((run, prompt))
        schema = request["response_format"]["json_schema"]["schema"]
        props = schema["properties"]
        plan = {"run": props["run"]["enum"][0], "base_revision": props["base_revision"]["enum"][0], "ops": []}
        if not prompt["layout"]:
            chosen = self.server.choices.get(run, "ingestion_health")
            candidate, = [row for row in prompt["candidates"] if row["archetype"] == chosen]
            title = "Synthetic traffic" if run not in self.server.unsafe else "Contact fixture@example.test"
            plan["ops"] = [
                {"op": "add_page", "ref": "p1", "title": title, "icon": "overview"},
                {"op": "add_section", "page": "p1", "ref": "s1", "title": "Overview"},
                {"op": "add_item", "section": "s1", "candidate": candidate["id"],
                 "title": "Traffic over time", "size": "wide"},
            ]
        else:
            page = prompt["layout"][0]["id"]
            assert page == "page1", page
            plan["ops"] = [{"op": "set_text", "target": page, "title": "Traffic overview"}]
        body = json.dumps({
            "id": "synthetic-coordinator", "model": MODEL, "provider": "fixture/us",
            "choices": [{"finish_reason": "stop", "message": {"role": "assistant", "content": json.dumps(plan)}}],
            "usage": {"prompt_tokens": 18, "completion_tokens": 6, "cost": 0.000000004},
        }).encode()
        self.send_response(200)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)


@contextmanager
def provider():
    with ThreadingHTTPServer(("127.0.0.1", 0), Provider) as server:
        server.choices, server.unsafe, server.calls = {}, set(), []
        thread = Thread(target=server.serve_forever, daemon=True)
        thread.start()
        try:
            yield server
        finally:
            server.shutdown()
            thread.join(timeout=5)


def build(work, port):
    lib = work / "lib"
    lib.mkdir()
    for entry in (ROOT / "lib").iterdir():
        if entry.name != "llm":
            (lib / entry.name).symlink_to(entry, target_is_directory=entry.is_dir())
    shutil.copytree(ROOT / "lib/llm", lib / "llm", ignore=shutil.ignore_patterns("build", "__pycache__"))
    dispatch = lib / "llm/client/llm_client.mpl"
    source = dispatch.read_text()
    upstream = "https://us.openrouter.ai/api/v1/chat/completions"
    assert source.count(upstream) == 1
    dispatch.write_text(source.replace(upstream, f"http://127.0.0.1:{port}/api/v1/chat/completions"))
    dashboard = work / "services/worker/dashboard"
    shutil.copytree(DASHBOARD, dashboard, ignore=shutil.ignore_patterns("build", "__pycache__"))
    compiler = os.environ.get("MESHC", "meshc")
    binaries = work / "coordinator", work / "publication"
    for package, binary in zip(("coordinator", "publication"), binaries, strict=True):
        subprocess.run([compiler, "build", dashboard / package / "tests/mesh", "-o", binary],
                       check=True, timeout=180)
    return binaries


class Gate:
    def __init__(self, db, endpoint, work, binaries, model):
        self.db, self.model = db, model
        self.endpoint = endpoint
        self.binary, publication = binaries
        self.publication = PUBLICATION["Gate"](db, publication, work, endpoint)
        directory = work / "credentials"
        directory.mkdir(mode=0o700)
        fixture_key = directory / "openrouter_api_key"
        fixture_key.touch(mode=0o600)
        fixture_key.write_text(KEY + "\n")
        self.credentials = directory

    def command(self, project, number, command, **override):
        env = dict(DB=self.db.url("bind_worker", "bind_test"), PROJECT=str(project), RUN=run_id(number),
                   ORG=self.publication.orgs[project], CLICKHOUSE=self.endpoint, COMMAND=command,
                   CREDENTIALS_DIRECTORY=str(self.credentials)) | override
        result = subprocess.run([self.binary], env=os.environ | env, text=True, capture_output=True, timeout=28)
        assert result.returncode == 0, (project, command, result.returncode, result.stdout, result.stderr,
                                        self.db.query(f"SELECT jsonb_array_length(stages) FROM dashboard_runs "
                                                      f"WHERE project_id = {project} AND id = '{run_id(number)}'"))
        return json.loads(result.stdout)

    def expect(self, status, project, number, command, **settings):
        result = self.command(project, number, command, **settings)
        assert result["status"] == status, (project, command, result)
        return result

    def admit(self, project, number, trigger="observed"):
        self.expect("admitted", project, number, "admit", TRIGGER=trigger)

    def stages(self, project, number):
        return json.loads(self.db.query(
            f"SELECT stages FROM dashboard_runs WHERE project_id = {project} AND id = '{run_id(number)}'"))

    def cutoff(self, number):
        return int(self.db.query(f"SELECT cutoff_ns FROM dashboard_runs WHERE id = '{run_id(number)}'"))

    def provider_calls(self, number):
        return [prompt for run, prompt in self.model.calls if run == run_id(number)]

    def event(self, project, seq, when_ns, ids=None):
        stamp = datetime.fromtimestamp(when_ns / 10**9, timezone.utc).strftime("%Y-%m-%d %H:%M:%S.%f")[:-3]
        value = dict(project_id=project, service="checkout", ts=stamp, rec_seq=seq, retention_days=396)
        table = "logs"
        if ids:
            table = "events"
            value.update(event_id=ids[0], template_id=ids[1], parser_version=1, i01=42, ingest_ts=stamp)
        self.clickhouse().execute(f"INSERT INTO bind.{table} FORMAT JSONEachRow\n" + json.dumps(value), user="save_seed")

    def clickhouse(self):
        return SAVE["CHClient"](self.endpoint, user="default", password="")


def seed(db):
    SAVE["seed_registry"](db)
    ids = EXECUTION["seed_parser"](db)
    db.query(f"""
        INSERT INTO organizations (slug, name)
        SELECT 'coordinator-' || n, 'Coordinator ' || n FROM generate_series(3, 9) AS n;
        INSERT INTO projects (org_id, slug, name)
        SELECT id, slug, name FROM organizations WHERE slug LIKE 'coordinator-%' ORDER BY slug;
        INSERT INTO users (id) VALUES ('{OWNER}');
        INSERT INTO memberships (org_id, user_id, role) SELECT id, '{OWNER}', 'owner' FROM organizations;
        INSERT INTO project_repositories (project_id, repo_id) VALUES (1, 13), (2, 13);
        INSERT INTO app_profiles (project_id, repo_id, source_hash, profile) VALUES
            (1, 13, repeat('a', 64),
             '{{"summary":"Checkout and order management","app_kind":"ecommerce",
               "business_model":"transactional","primary_entities":["order"]}}'),
            (2, 13, repeat('b', 64),
             '{{"summary":"Another project","app_kind":"other",
               "business_model":"unknown","primary_entities":[]}}');
        UPDATE llm_controls SET daily_limit_nusd = 50000, default_project_daily_nusd = 50000
        WHERE lane = 'background';
        INSERT INTO llm_purpose_limits VALUES ('dashboard.plan', 50000);
        INSERT INTO loader_raw_project_states (project_id, deleted) VALUES (3, false);
        INSERT INTO loader_raw_snapshots (version, projects)
        VALUES (1, '{{"3":{{"registry_empty":false,"logs_retention_days":30}}}}');
        INSERT INTO loader_hosted_project_policy (project_id, default_field_policy, no_repo) VALUES (3, true, true);
        INSERT INTO loader_shards (shard_id) VALUES (33);
        INSERT INTO loader_write_targets
          (incarnation, endpoint, server_uuid, database_name, replica_name, logs_path, events_path,
           reader_user, writer_user, qualification, frozen)
        VALUES ('{FIRST["LIVE_TARGET"]}', 'http://127.0.0.1:8123', '{FIRST["LIVE_TARGET"]}', 'default', 'fixture',
           '/fixture/logs', '/fixture/events', 'reader', 'writer', 'disposable PostgreSQL fixture', false);
        INSERT INTO loader_write_shards VALUES (33, '{FIRST["LIVE_TARGET"]}');

    """)
    return ids


def verify_resume_and_cutoff(gate, ids):
    project, number = 1, 11
    gate.model.choices[run_id(number)] = "throughput"
    gate.admit(project, number)
    cutoff = gate.cutoff(number)
    gate.event(project, 501, cutoff - 120_000_000_000)
    gate.event(project, 502, cutoff + 10_000_000, ids)
    gate.clickhouse().execute("CREATE USER coordinator_stats IDENTIFIED WITH no_password DEFAULT ROLE bind_field_stats_role")
    gate.expect("checkpointed", project, number, "plan", OBSERVE="sales", REPO="13", STATS_USER="coordinator_stats")
    assert gate.publication.counts(project) == (0, 0, 0)
    plan = gate.stages(project, number)
    assert len(plan) == 6 and plan[5]["model_output"], (plan, gate.provider_calls(number))
    assert plan[0]["profile"]["summary"] == "Checkout and order management", plan
    assert plan[1]["trigger"] == "first_structured_events", plan
    stats = gate.db.query(
        "SELECT cutoff_ns, event_count FROM field_stats_heads WHERE project_id=1 AND event_type_id='evt_Sales'")
    assert stats == f"{cutoff}|0", (cutoff, stats)
    prompt, = gate.provider_calls(number)
    assert prompt["profile"]["summary"] == plan[0]["profile"]["summary"]
    assert time.time_ns() > cutoff + 10_000_000
    gate.expect("checkpointed", project, number, "fill", LOAD_ERROR="permanent", MODEL="off")
    filled = gate.stages(project, number)
    assert len(filled) == 8 and filled[:6] == plan, filled
    drop, = filled[6]["dropped"]
    assert drop["reason"] in {"no_data", "all_zero"}, filled
    assert json.loads(filled[7]["fill"])["ingestion"], filled
    gate.expect("committed", project, number, "publish", LOAD_ERROR="permanent", MODEL="off")
    replay = gate.expect("replayed", project, number, "publish", LOAD_ERROR="permanent")
    assert replay["revision"] == 1 and len(gate.provider_calls(number)) == 1
    assert len(gate.stages(project, number)) == 9 and gate.cutoff(number) == cutoff
    item, = gate.publication.snapshot(project)["items"]
    assert item["provenance"]["archetype"] == "ingestion_health", item
    assert item["query"]["source"] == {"scope": "project"}, item
    assert gate.publication.counts(project) == (1, 0, 1)
    print("PASS committed stages resume across processes with one metered call, frozen statistics and scoped ingestion fill", flush=True)


def verify_lost_arrange_checkpoint(gate):
    project, number = 1, 111
    gate.admit(project, number, trigger="schema")
    gate.db.query(f"""
        CREATE FUNCTION fail_arrange_checkpoint() RETURNS trigger LANGUAGE plpgsql AS $$
        BEGIN
          IF NEW.id = '{run_id(number)}' AND jsonb_array_length(NEW.stages) = 6
             AND jsonb_array_length(OLD.stages) = 5 THEN
            RAISE EXCEPTION 'fixture arrange checkpoint failure';
          END IF;
          RETURN NEW;
        END $$;
        CREATE TRIGGER fail_arrange_checkpoint BEFORE UPDATE ON dashboard_runs
        FOR EACH ROW EXECUTE FUNCTION fail_arrange_checkpoint();
    """)
    gate.expect("retry", project, number, "plan")
    stages = gate.stages(project, number)
    calls = gate.provider_calls(number)
    assert len(stages) == 5 and len(calls) == 1, (stages, calls)
    assert gate.db.query(f"SELECT status FROM llm_calls WHERE run_id = '{run_id(number)}'") == "ok"
    gate.db.query("DROP TRIGGER fail_arrange_checkpoint ON dashboard_runs")
    gate.expect("checkpointed", project, number, "plan")
    assert len(gate.provider_calls(number)) == 1 and gate.stages(project, number)[5]["model_output"] is None
    gate.expect("committed", project, number, "publish")
    assert gate.publication.counts(project) == (1, 0, 2)
    print("PASS lost arrange checkpoint reuses its metering key and resumes with deterministic layout", flush=True)



def verify_acceptance(gate):
    project, number = 2, 22
    gate.publication.policy(project, "suggest_only")
    gate.admit(project, number)
    gate.event(project, 601, gate.cutoff(number) - 120_000_000_000)
    result = gate.expect("committed", project, number, "publish", REPO="13")
    assert result["revision"] == 0 and result["evidence"]["mode"] == "suggest", result
    assert result["evidence"]["applied_patches"] == [] and result["evidence"]["suggested"] == 1, result
    assert gate.publication.counts(project) == (0, 1, 1)
    offer, = gate.publication.inbox(project)
    assert offer["expected_revision"] is None
    assert gate.publication.accept(project, run_id(number), offer) == {"status": "accepted", "revision": "1"}
    assert gate.publication.counts(project) == (1, 1, 1)
    print("PASS unseeded suggest-only remains revision-free until acceptance", flush=True)


def verify_authority(gate):
    project, number = 3, 33
    gate.expect("not_due", project, number, "admit")
    first = FIRST["Gate"](gate.db, gate.binary)
    first.publish(project, "Sample")
    unit = first.prepare(33, [(project, 1, 1)])
    first.finish(unit)
    first.first_ns(unit, minutes=11)
    gate.admit(project, number, trigger="first")
    gate.expect("replay", project, number, "admit")
    gate.event(project, 701, gate.cutoff(number) - 120_000_000_000)
    gate.expect("checkpointed", project, number, "fill")
    gate.publication.policy(project, "suggest_only")
    gate.publication.policy(project, "automatic")
    result = gate.expect("committed", project, number, "publish")
    assert result["evidence"]["mode"] == "suggest" and gate.publication.counts(project) == (0, 1, 1), result

    gate.admit(4, 44)
    cutoff = gate.cutoff(44)
    gate.event(4, 801, cutoff + 10_000_000)
    gate.event(5, 802, cutoff - 120_000_000_000)
    result = gate.expect("committed", 4, 44, "publish")
    assert result["revision"] == 0 and gate.publication.counts(4) == (0, 0, 1), result
    assert gate.stages(4, 44)[6]["dropped"]

    gate.admit(5, 55)
    gate.expect("checkpointed", 5, 55, "plan")
    gate.publication.policy(5, "off")
    gate.expect("policy_off", 5, 55, "publish")
    assert gate.publication.counts(5) == (0, 0, 0)

    gate.admit(6, 66, trigger="schema")
    gate.expect("checkpointed", 6, 66, "plan")
    gate.db.query("INSERT INTO registry_event_types (project_id,id,name) VALUES (6,'evt_Change','Structure change')")
    stopped = gate.expect("stopped", 6, 66, "publish")
    assert stopped["reason"] == "registry_changed"
    assert gate.publication.counts(6) == (0, 0, 0)
    print("PASS first-events admission replay, policy epoch downgrade, off, stale registry and tenant/cutoff isolation", flush=True)


def verify_failures(gate):
    gate.admit(7, 77)
    gate.event(7, 901, gate.cutoff(77) - 120_000_000_000)
    gate.expect("retry", 7, 77, "publish", LOAD_ERROR="transient")
    assert len(gate.stages(7, 77)) == 2 and not gate.provider_calls(77)
    gate.model.unsafe.add(run_id(77))
    result = gate.expect("committed", 7, 77, "publish")
    assert result["revision"] == 1
    assert gate.stages(7, 77)[5]["model_output"] is None and len(gate.provider_calls(77)) == 1
    assert "fixture@example.test" not in json.dumps(gate.stages(7, 77))

    gate.admit(8, 88)
    gate.expect("permanent", 8, 88, "publish", LOAD_ERROR="permanent")
    gate.expect("abandoned", 8, 88, "publish")
    assert gate.publication.counts(8) == (0, 0, 0)

    gate.admit(9, 99)
    gate.expect("checkpointed", 9, 99, "plan")
    assert gate.publication.save(9) == "1"
    gate.expect("stale_revision", 9, 99, "publish")
    assert len(gate.stages(9, 99)) == 6 and gate.publication.counts(9) == (1, 0, 0)
    print("PASS retryable source errors release, permanent failures abandon, unsafe model output falls back, and stale heads stop", flush=True)


def main():
    now = datetime.now(timezone.utc)
    with TemporaryDirectory(prefix="bind-dashboard-coordinator-") as directory, provider() as model:
        work = Path(directory)
        binaries = build(work, model.server_port)
        with DATABASE["PinnedPostgres"]() as db, SAVE["clickhouse"](now) as endpoint:
            print("PostgreSQL", db.query("SHOW server_version", database="postgres"), flush=True)
            ids = seed(db)
            gate = Gate(db, endpoint, work, binaries, model)
            gate.clickhouse().execute("TRUNCATE TABLE bind.events")
            verify_resume_and_cutoff(gate, ids)
            verify_lost_arrange_checkpoint(gate)
            verify_acceptance(gate)
            verify_authority(gate)
            verify_failures(gate)


if __name__ == "__main__":
    main()
