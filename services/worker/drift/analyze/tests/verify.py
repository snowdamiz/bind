#!/usr/bin/env python3
"""Run the composed native drift attempt against private PostgreSQL and loopback HTTP."""
from contextlib import contextmanager
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import os
from pathlib import Path
import runpy
import shutil
import subprocess
from tempfile import TemporaryDirectory
from threading import Thread


HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[4]
DRIFT = HERE.parent.parent
INDEX = runpy.run_path(str(DRIFT / "index_read/tests/verify.py"))
REFERENCES = runpy.run_path(str(DRIFT / "references/tests/verify.py"))
ORG = INDEX["ORG"]
FOREIGN_ORG = INDEX["FOREIGN_ORG"]
MAX_ID = INDEX["MAX_ID"]
HEAD, BASE, MERGE, MOVED, UNCACHED_MERGE = (digit * 40 for digit in "abdef")
BLOB = INDEX["BLOB"]
BEFORE, AFTER, MISS, SILENT = (f"apps/checkout/{name}.ts" for name in ("old", "new", "uncached", "silent"))
PAID, PRICE = REFERENCES["PAID"], REFERENCES["PRICE"]
RENAMED = [dict(filename=AFTER, previous_filename=BEFORE, status="renamed")]
ADDED = [dict(filename=MISS, status="added")]
UNMAPPED = [dict(filename="docs/readme.md", status="modified")]


def site(number, *, with_amount=False, level=9):
    result = json.loads(INDEX["site"](number, "order was paid successfully"))
    result.update(level=level, skeleton_hash="20" if with_amount else "21")
    if with_amount:
        result["skeleton"] += [{"hole": 0}]
        result["holes"] = [{"n": 0, "expr": "order.amount", "type_hint": "int"}]
    return result


BASE_SITE = site(MAX_ID, with_amount=True)
HEAD_SITE = site("18446744073709551614", level=17)


def provision(db):
    INDEX["provision"](db)
    make_file = INDEX["index_file"]
    payload = REFERENCES["PAYLOAD"]
    base = make_file(db, BEFORE, payload([BASE_SITE]))
    head = make_file(db, AFTER, payload([HEAD_SITE]))
    decoy = int(INDEX["scoped"](db, f"""
        SELECT public.record_repo_file_index(71, 901, '{BEFORE}', '{'7' * 40}',
            decode('01', 'hex'), 2, 'ts', '[]'::jsonb);
    """))
    INDEX["publish"](db, MERGE, [base])
    INDEX["publish"](db, HEAD, [head, make_file(db, SILENT, payload([]))])
    INDEX["publish"](db, BASE, [decoy])
    INDEX["publish"](db, HEAD, [make_file(db, AFTER, payload([]), project=72)], project=72)
    spec = {
        "template": "tpl_Paid", "version": 1, "origin": "user", "status": "active",
        "match": {"kind": "text", "segments": [{"lit": "order was paid successfully"}, {"hole": "amount"}]},
        "source": {"kind": "callsite", "valid_from_commit": MERGE},
        "fields": [{"id": PRICE, "from": {"hole": "amount"}}], "tests": [],
    }
    template_id = db.query(f"""
        INSERT INTO public.services (project_id, repo_id, service_id, include_globs)
        VALUES (71, 901, 'checkout', ARRAY['apps/checkout/**']),
               (72, 901, 'checkout', ARRAY['apps/checkout/**']);
        INSERT INTO public.registry_event_types (project_id, id, name) VALUES (71, '{PAID}', 'Paid');
        INSERT INTO public.registry_fields (project_id, event_type_id, id, name, field_type, slot)
        VALUES (71, '{PAID}', '{PRICE}', 'Price', 'int', 'i01');
        INSERT INTO public.registry_templates (project_id, id, event_type_id, status, source, match_pattern)
        VALUES (71, 'tpl_Paid', '{PAID}', 'active', '{{"kind":"callsite"}}', {payload(spec["match"])});
        INSERT INTO public.registry_parser_specs (project_id, template_id, event_type_id, version, spec)
        VALUES (71, 'tpl_Paid', '{PAID}', 1, {payload(spec)}),
               (71, 'tpl_Paid', '{PAID}', 2, {payload(spec | {"version": 2, "fields": []})}),
               (71, 'tpl_Paid', '{PAID}', 3, {payload(spec | {"version": 3, "fields": [
                   {"id": "fld_Unregistered", "from": {"hole": "amount"}}]})});
        INSERT INTO public.registry_project_snapshots (project_id, bundle) VALUES (71, '{{}}');
        INSERT INTO public.registry_live_versions (project_id, template_id, parser_version, published_snapshot_version)
        SELECT project_id, 'tpl_Paid', 1, snapshot_version FROM public.registry_project_snapshots WHERE project_id = 71;
        INSERT INTO public.chat_code_template_sites (project_id, template_id, repo_id, file_index_id, site_id)
        VALUES (71, 'tpl_Paid', 901, {base}, '{MAX_ID}');
        SELECT storage_id FROM public.registry_templates WHERE (project_id, id) = (71, 'tpl_Paid');
    """)
    metric = REFERENCES["metric"]
    item = REFERENCES["item"]
    REFERENCES["publish"](db, 71, None, [item("Historical", metric(field=PRICE))])
    REFERENCES["publish"](db, 71, 1, [item("Amount", metric(field=PRICE)), item("Event", metric())])
    REFERENCES["rule"](db, 71, "Severity", 1, [metric(filters=[REFERENCES["SEVERITY"]])])
    db.query("ALTER ROLE bind_worker SET log_statement = 'all'")
    return template_id


class FixtureHandler(BaseHTTPRequestHandler):
    def log_message(self, *_):
        pass

    def do_GET(self):
        server = self.server
        index = len(server.calls)
        server.calls.append(self.path)
        if index >= len(server.steps) or self.path != server.steps[index][0]:
            self.send_error(400)
            return
        _, status, body = server.steps[index]
        if callable(body):
            body = body()
        wire = json.dumps(body).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(wire)))
        self.end_headers()
        self.wfile.write(wire)


@contextmanager
def loopback():
    with ThreadingHTTPServer(("127.0.0.1", 0), FixtureHandler) as server:
        server.daemon_threads = False
        thread = Thread(target=server.serve_forever)
        thread.start()
        try:
            yield server
        finally:
            server.shutdown()
            thread.join()


def metadata(number, changes, *, head=HEAD, base=BASE, head_repo=901, state="open"):
    return dict(number=number, changed_files=len(changes), state=state,
                head=dict(sha=head, ref="changes", repo=None if head_repo is None else dict(id=head_repo)),
                base=dict(sha=base, ref="main", repo=dict(id=901, full_name="fixture/project")))


def snapshot(number, changes, *, head_repo=901, merge=MERGE):
    pull = f"/repositories/901/pulls/{number}"
    current = metadata(number, changes, head_repo=head_repo)
    compare = f"/compare/{BASE}...{HEAD}"
    compare_path = "/repositories/901" + compare + "?per_page=1&page="
    compare_steps = [(compare_path + "2", 200, {
        "status": "diverged",
        "url": "https://api.github.com/repositories/901" + compare,
        "base_commit": {"sha": BASE},
        "merge_base_commit": {"sha": merge},
    })] if merge is not None else [(compare_path + str(page), 404, {}) for page in (2, 1)]
    steps = [(pull, 200, current), *compare_steps, (pull + "/files?per_page=100&page=1", 200, changes),
             (pull, 200, current)]
    return steps, (pull, 200, current)


def source(side, source_id, commit, path, *, sites=(), response_commit=None, status=200):
    return (f"/fixture/source/701/901/{side}/{source_id}/{commit}/71/0/2/{path}", status,
            dict(commit=response_commit or commit, blob=BLOB, sites=list(sites)))


def run_case(db, binary, server, number, steps, expected, *, error=False, **options):
    server.steps = steps
    server.calls = []
    env = os.environ | dict(
        DRIFT_FIXTURE_DB=db.url("bind_worker", "bind_test"), DRIFT_FIXTURE_ORG=ORG,
        DRIFT_FIXTURE_ORIGIN=f"http://127.0.0.1:{server.server_port}", DRIFT_FIXTURE_PULL=str(number),
        NO_PROXY="127.0.0.1", no_proxy="127.0.0.1",
    ) | options
    result = subprocess.run([binary], env=env, text=True, capture_output=True, timeout=15)
    assert server.calls == [step[0] for step in steps], (server.calls, steps, result)
    if error:
        assert result.returncode != 0 and expected in result.stderr, result
    else:
        assert result.returncode == 0 and result.stdout.strip() == expected, result


def stored(db, number):
    raw = db.query(f"""
        SELECT json_build_object('id', r.id, 'head', r.head_sha, 'base', r.base_sha, 'merge', r.merge_base_sha,
                                 'epoch', r.deletion_epoch, 'findings', r.findings)
        FROM public.drift_reports r JOIN public.drift_report_pulls p
          ON (p.project_id, p.repo_id, p.pull_number, p.published_report_id) =
             (r.project_id, r.repo_id, r.pull_number, r.id)
        WHERE (r.project_id, r.repo_id, r.pull_number) = (71, 901, {number})
    """)
    if not raw:
        assert db.query(f"SELECT count(*) FROM public.drift_reports WHERE pull_number = {number}") == "0"
        return None
    return json.loads(raw)


def verify(db, binary, server):
    template = provision(db)
    steps, final = snapshot(42, RENAMED)
    run_case(db, binary, server, 42, steps + [final], "published 1 0")
    run_case(db, binary, server, 42, steps + [final], "replayed 1 0")
    report = stored(db, 42)
    assert {key: report[key] for key in ("id", "head", "base", "merge", "epoch")} == dict(
        id=1, head=HEAD, base=BASE, merge=MERGE, epoch=0), report
    removed, severity = report["findings"]
    assert removed == dict(kind="field_removed", level="breaking", base_site_id=MAX_ID,
                           head_site_id=HEAD_SITE["site_id"], base_hole=0, head_hole=None, template_id=template,
                           event_type_id=PAID, field_id=PRICE, pii_class=None, item_ids=["itm_Amount"],
                           alert_rule_ids=[]), removed
    assert severity["kind"] == "severity_changed" and severity["level"] == "warning", severity
    assert severity["item_ids"] == ["itm_Amount", "itm_Event"] and severity["alert_rule_ids"] == ["alr_Severity"], severity
    print("PASS exact-index rename, durable receipt and replay, live field/item and severity-alert impact", flush=True)

    def publish_versions(*versions):
        db.query("DELETE FROM public.registry_live_versions WHERE (project_id, template_id) = (71, 'tpl_Paid')")
        for version in versions:
            db.query(f"""
                INSERT INTO public.registry_live_versions (project_id, template_id, parser_version, published_snapshot_version)
                SELECT project_id, 'tpl_Paid', {version}, snapshot_version
                FROM public.registry_project_snapshots WHERE project_id = 71
            """)

    for number, versions, expected_event in ((43, (1, 2), None), (44, (2,), PAID)):
        publish_versions(*versions)
        steps, final = snapshot(number, RENAMED)
        run_case(db, binary, server, number, steps + [final], f"published {number - 41} 0")
        removed = stored(db, number)["findings"][0]
        assert removed["level"] == "warning" and removed["field_id"] is None
        assert removed["item_ids"] is None and removed["alert_rule_ids"] is None, removed
        assert removed["event_type_id"] == expected_event
    publish_versions(3)
    steps, _ = snapshot(57, RENAMED)
    run_case(db, binary, server, 57, steps, "live drift references unavailable", error=True)
    assert stored(db, 57) is None
    publish_versions(1)
    print("PASS ambiguous publications and missing field bindings stay unknown, and invalid live references stop publication", flush=True)

    steps, final = snapshot(45, ADDED)
    miss = source("head", 901, HEAD, MISS, status=404)
    run_case(db, binary, server, 45, steps + [miss], "source unavailable")
    assert stored(db, 45) is None
    run_case(db, binary, server, 45, steps + [source("head", 901, HEAD, MISS, response_commit=MOVED)],
             "source index pin mismatch", error=True)
    run_case(db, binary, server, 45, steps + [source("head", 901, HEAD, MISS, status=429)],
             "reschedule 1800000005000")
    run_case(db, binary, server, 45, steps + [source("head", 901, HEAD, MISS), final], "published 4 0")
    assert stored(db, 45)["findings"] == []
    steps, final = snapshot(46, RENAMED, merge=UNCACHED_MERGE)
    run_case(db, binary, server, 46, steps + [source("base", 901, UNCACHED_MERGE, BEFORE, sites=[BASE_SITE]), final],
             "published 5 0")
    assert stored(db, 46)["findings"][0]["level"] == "warning"
    steps, _ = snapshot(47, RENAMED, merge=None)
    run_case(db, binary, server, 47, steps, "merge base unavailable")
    assert stored(db, 47) is None
    print("PASS pinned head path and base manifest misses, unavailable evidence, pin mismatch, and source retry", flush=True)

    steps, final = snapshot(48, RENAMED, head_repo=990)
    run_case(db, binary, server, 48, steps, "fork ignored", DRIFT_FIXTURE_FORKS="ignore")
    fork = source("fork", 990, HEAD, AFTER, sites=[BASE_SITE])
    run_case(db, binary, server, 48, steps + [fork, final], "published 6 0")
    assert stored(db, 48)["findings"] == []
    steps, _ = snapshot(49, RENAMED, head_repo=None)
    run_case(db, binary, server, 49, steps, "head repository unavailable")
    assert stored(db, 49) is None
    print("PASS fork ignore and deterministic fork pin even with a same-SHA origin manifest", flush=True)

    steps, final = snapshot(50, UNMAPPED, merge=None)
    log = db.work / "postgres.log"
    before = log.stat().st_size
    run_case(db, binary, server, 50, steps + [final], "published 7 0")
    with log.open("rb") as statements:
        statements.seek(before)
        empty_reads = statements.read().decode()
    assert "drift_report_publish" in empty_reads
    assert all(marker not in empty_reads for marker in ("WITH manifest AS MATERIALIZED", "chat_code_template_sites",
                                                         "registry_event_types", "dashboard_revisions", "alert_rules"))
    assert stored(db, 50)["findings"] == [] and stored(db, 50)["merge"] is None
    steps, _ = snapshot(51, RENAMED)
    run_case(db, binary, server, 51, steps, "authority unavailable", DRIFT_FIXTURE_ORG=FOREIGN_ORG)
    assert stored(db, 51) is None
    print("PASS mapped-empty receipt with zero source, index or registry/reference reads and tenant denial", flush=True)

    for number, change, expected in ((52, {"head": MOVED}, "head changed"), (53, {"base": MOVED}, "pull changed"),
                                     (54, {"state": "closed"}, "closed")):
        steps, final = snapshot(number, RENAMED)
        run_case(db, binary, server, number, steps + [(final[0], 200, metadata(number, RENAMED, **change))], expected)
        assert stored(db, number) is None

    def delete_before_publication():
        INDEX["scoped"](db, """SELECT public.deletion_append_request(71, gen_random_uuid(),
                    '{"kind":"record_ids"}', ARRAY[123]::public.event_rec_seq[]);""")
        return metadata(55, RENAMED)

    steps, final = snapshot(55, RENAMED)
    run_case(db, binary, server, 55, steps + [(final[0], 200, delete_before_publication)],
             "publication authority changed")
    assert stored(db, 55) is None
    run_case(db, binary, server, 55, steps + [final], "published 8 1")
    assert stored(db, 55)["epoch"] == 1
    print("PASS final head, base, closed-pull and deletion fences, and retry uses the new deletion epoch", flush=True)

    REFERENCES["publish"](db, 71, 2, [REFERENCES["item"]("Event", REFERENCES["metric"]())])
    steps, final = snapshot(56, RENAMED)
    run_case(db, binary, server, 56, steps + [final], "published 9 1")
    removed = stored(db, 56)["findings"][0]
    assert (removed["field_id"], removed["level"]) == (PRICE, "warning"), removed
    assert removed["item_ids"] == removed["alert_rule_ids"] == [], removed
    print("PASS resolved zero field references store empty lists after the live dashboard head moves", flush=True)

    steps, final = snapshot(58, [dict(filename=SILENT, status="added")])
    run_case(db, binary, server, 58, steps + [final], "published 10 1")
    assert stored(db, 58)["merge"] == MERGE and stored(db, 58)["findings"] == []
    print("PASS published zero-call index needs no source fallback", flush=True)


def build(work):
    packages = (
        "lib/record", "lib/redact", "lib/miner", "lib/github_app/incremental", "lib/indexing/service_paths",
        "services/worker/repo_maintenance", "services/worker/drift",
    )
    for directory in packages:
        shutil.copytree(ROOT / directory, work / directory,
                        ignore=shutil.ignore_patterns(".build", "__pycache__", "mesh.lock"))
    subprocess.run([work / "services/worker/repo_maintenance/build-native.sh"], check=True, timeout=30)
    subprocess.run([work / "lib/github_app/incremental/blob/build-native.sh"], check=True, timeout=90)
    binary = work / "gate"
    subprocess.run([os.environ.get("MESHC", "meshc"), "build", work / HERE.relative_to(ROOT) / "driver",
                    "-o", binary], cwd=work, check=True, timeout=120)
    return binary


def main():
    with TemporaryDirectory(prefix="bind-drift-composed-") as directory:
        work = Path(directory).resolve()
        binary = build(work)
        with INDEX["Postgres"](work) as db, loopback() as server:
            verify(db, binary, server)


if __name__ == "__main__":
    main()
