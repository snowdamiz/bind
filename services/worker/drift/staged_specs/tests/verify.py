#!/usr/bin/env python3
"""Exercise the compiled staging worker with real PostgreSQL and Git fixtures."""

from concurrent.futures import ThreadPoolExecutor
from dataclasses import dataclass, replace
import json
import os
from pathlib import Path
import runpy
import shutil
import subprocess
from tempfile import TemporaryDirectory
import time


HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[4]
DB = runpy.run_path(str(ROOT / "db/tests/migrations/event_visibility/verify.py"))
MIGRATION = "20261127154053_drift_staged_specs"
MAX = 2**64 - 1
PATH = "src/orders.ts"
TTL = 14 * 24 * 60 * 60


@dataclass(frozen=True)
class Scope:
    org: str = "00000000-0000-0000-0000-000000000001"
    project: int = 1
    repo: int = 901
    service: str = "orders"
    epoch: int = 0

    def args(self):
        return self.org, str(self.project), str(self.repo), self.service, str(self.epoch)


@dataclass(frozen=True)
class Pin:
    commit: str
    blob: str
    site: int
    line: int
    path: str = PATH
    skeleton_hash: int = MAX
    extractor: int = 2

    def args(self):
        return (self.commit, str(self.extractor), self.path, self.blob, str(self.site),
                str(self.skeleton_hash))


@dataclass(frozen=True)
class Report:
    number: int
    base: str
    report_id: int

    def args(self):
        return str(self.number), self.base, str(self.report_id)


def git_squash(work):
    repo = work / "repository"
    repo.mkdir()

    def git(*args):
        return subprocess.check_output(["git", "-C", repo, "-c", "core.hooksPath=/dev/null",
                                        "-c", "user.name=Fixture", "-c", "user.email=fixture@example.com",
                                        "-c", "commit.gpgsign=false", *args], text=True).strip()

    git("init", "-q", "-b", "main")
    source = repo / PATH
    source.parent.mkdir()
    initial = "// baseline\n\nfunction recordOrder() {\n\n\n\n\n  logger.info(\"order pending\");\n}\n"
    source.write_text(initial)
    git("add", PATH)
    git("commit", "-qm", "base")
    base = git("rev-parse", "HEAD")
    git("switch", "-qc", "topic")
    revised = initial.replace('"order pending"', '`order paid ${amount}`')
    source.write_text(revised)
    git("commit", "-qam", "change the log statement")
    (repo / "topic.txt").write_text("another topic commit\n")
    git("add", "topic.txt")
    git("commit", "-qm", "extend topic")
    head = Pin(git("rev-parse", "HEAD"), git("rev-parse", f"HEAD:{PATH}"), MAX - 1, 8)
    git("switch", "-q", "main")
    source.write_text(initial.replace("// baseline", "// main\n// branch change"))
    git("commit", "-qam", "advance main")
    pre_squash = git("rev-parse", "HEAD")
    git("merge", "--squash", "topic")
    git("commit", "-qm", "land the topic by squash")
    landed = Pin(git("rev-parse", "HEAD"), git("rev-parse", f"HEAD:{PATH}"), MAX - 2, 9)
    assert git("rev-parse", "HEAD^") == pre_squash and git("rev-list", "--parents", "-1", "HEAD").count(" ") == 1
    assert git("merge-base", head.commit, landed.commit) == base
    assert head.commit != landed.commit and head.blob != landed.blob
    assert git("show", f"{landed.commit}:{PATH}").splitlines()[landed.line - 1] == revised.splitlines()[head.line - 1]
    return head, landed, base


def pattern(prefix="order paid "):
    return [{"lit": prefix}, {"hole": "amount", "class": "int"}]


def draft(pin, *, template="tpl_Orders", version=7, prefix="order paid "):
    return {
        "spec_version": 1, "template": template, "event": "order.paid", "version": version,
        "status": "provisional", "origin": "agent",
        "source": {"kind": "callsite", "repo": "github.com/fixture/repo", "path": pin.path,
                   "line": pin.line, "symbol": "recordOrder", "logger": "logger.info"},
        "match": {"kind": "text", "segments": pattern(prefix)},
        "fields": [{"id": "fld_Amount", "name": "amount", "from": {"hole": "amount"},
                    "type": "int", "semantic": "count"}],
        "tests": [{"line": prefix + "25", "expect": {"amount": 25}}],
    }


def fact(pin, *, prefix="order paid "):
    return dict(site_id=str(pin.site), line=pin.line, end_line=pin.line, column=3,
                symbol="recordOrder", logger="logger.info", sink_chain=[], recognized_by="bound",
                level=9, kind="text", skeleton=[{"lit": prefix}, {"hole": 0}],
                holes=[{"n": 0, "expr": "amount", "type_hint": "int"}], payload_keys=[],
                skeleton_hash=str(pin.skeleton_hash), completeness="full", flags=[])


def finding(pin):
    return dict(kind="reworded", level="info", head_site_id=str(pin.site), base_site_id="1",
                base_hole=None, head_hole=None, template_id=None, event_type_id=None, field_id=None,
                pii_class=None, item_ids=None, alert_rule_ids=None)


class Fixture:
    def __init__(self, db, worker):
        self.db = db
        self.worker = worker

    def call(self, command, scope, pin, args=(), *, error=None, discard=False):
        result = subprocess.run(
            [self.worker, command, *scope.args(), *pin.args(), *args],
            env={**os.environ, "BIND_DRIFT_STAGED_PG": self.db.url("bind_worker", "bind_test")},
            text=True, capture_output=True, timeout=12,
        )
        if error:
            assert result.returncode == 1 and error in result.stdout, result
            assert "fixture-secret-marker" not in result.stdout + result.stderr, result
        else:
            assert result.returncode == 0, result
        return None if discard else result.stdout.strip()

    def stage(self, scope, pin, report, raw=None, **kwargs):
        raw = json.dumps(draft(pin)) if raw is None else raw
        return self.call("stage", scope, pin, (*report.args(), raw), **kwargs)

    def land(self, scope, pin):
        return self.call("land", scope, pin)

    def close(self, scope, pin, report, closed):
        return self.call("close", scope, pin, (*report.args(), str(closed)))

    def scoped(self, scope, sql):
        org = DB["sql_text"](scope.org)
        return self.db.query(f"SET LOCAL bind.org_id = {org}; SET LOCAL bind.project_id = '{scope.project}'; {sql}",
                             "bind_worker")

    def begin(self, scope, pin, base, number):
        p = scope
        return self.scoped(p, f"SELECT attempt_id FROM public.drift_report_begin("
                              f"{p.project}, {p.repo}, {number}, '{pin.commit}', '{base}')")

    def report(self, scope, pin, base, *, number=42, facts=None):
        token = self.begin(scope, pin, base, number)
        facts = DB["payload"]([finding(pin)] if facts is None else facts)
        p = scope
        published = self.scoped(p, f"""
            SELECT report_id FROM public.drift_report_publish({p.project}, {p.repo}, {number},
               '{token}', {p.epoch}, '{pin.commit}', '{base}', '{base}', {facts})
        """)
        return Report(number, base, int(published))

    def index(self, scope, pin, sites=None, *, resolve="01"):
        sites = DB["payload"]([fact(pin)] if sites is None else sites)
        path = DB["sql_text"](pin.path)
        return int(self.scoped(scope, f"""
            SELECT public.record_repo_file_index({scope.project}, {scope.repo}, {path}, '{pin.blob}',
                decode('{resolve}', 'hex'), {pin.extractor}, 'ts', {sites})
        """))

    def manifest(self, scope, pin, files):
        self.scoped(scope, f"""
            INSERT INTO public.repo_snapshots (project_id, repo_id, commit_sha, extractor_version, file_index_ids)
            VALUES ({scope.project}, {scope.repo}, '{pin.commit}', {pin.extractor}, ARRAY{files}::bigint[])
        """)

    def held_write(self, sql, waiting, role="bind_test_admin"):
        # Release the writer only after PostgreSQL confirms the Mesh transaction is waiting.
        with subprocess.Popen(self.db.psql(role, "bind_test"), stdin=subprocess.PIPE,
                              stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True) as owner:
            try:
                owner.stdin.write(f"BEGIN;\n{sql};\n\\echo LOCKED\n")
                owner.stdin.flush()
                for line in owner.stdout:
                    if line.strip() == "LOCKED":
                        break
                else:
                    raise AssertionError(owner.stderr.read())
                with ThreadPoolExecutor(max_workers=1) as workers:
                    waiter = workers.submit(waiting)
                    try:
                        deadline = time.monotonic() + 2
                        while time.monotonic() < deadline:
                            if self.db.query("""
                                SELECT EXISTS (SELECT FROM pg_stat_activity
                                  WHERE usename = 'bind_worker' AND query LIKE '%drift_staged_scope(%'
                                    AND cardinality(pg_blocking_pids(pid)) > 0)
                            """) == "t":
                                break
                            assert not waiter.done(), waiter.result()
                            time.sleep(0.01)
                        else:
                            raise AssertionError("staging worker did not wait for the database writer")
                    finally:
                        owner.stdin.write("COMMIT;\n\\q\n")
                        owner.stdin.flush()
                        assert owner.wait(timeout=5) == 0, owner.stderr.read()
                    return waiter.result(timeout=5)
            finally:
                if owner.poll() is None:
                    owner.kill()


def registry_state(db):
    tables = ("registry_event_types", "registry_templates", "registry_fields", "registry_parser_specs",
              "registry_live_versions", "registry_project_snapshots")
    return tuple(db.query(f"SELECT coalesce(jsonb_agg(to_jsonb(r) ORDER BY to_jsonb(r)), '[]') FROM public.{table} r")
                 for table in tables)


def verify_match_kinds(f, scope, base):
    for number, kind in enumerate(("args", "object"), start=11):
        head = Pin(f"{number:040x}", f"{2 * number:040x}", number, 4, f"src/{kind}.ts", number)
        landed = replace(head, commit=f"{3 * number:040x}", blob=f"{4 * number:040x}", site=number + 10)
        head_fact, landed_fact = fact(head), fact(landed)
        raw = draft(head)
        if kind == "args":
            raw["match"] = {"kind": kind, "strings": ["order paid ", ""]}
            raw["fields"][0]["from"] = {"arg": 0}
            raw["tests"] = [{"args": [25], "expect": {"amount": 25}}]
        else:
            raw["match"] = {"kind": kind, "shape": ["msg", "currency"],
                            "message": {"path": "msg", "segments": pattern()}}
            raw["tests"] = [{"object": {"msg": "order paid 25", "currency": "USD"}, "expect": {"amount": 25}}]
            for entry in (head_fact, landed_fact):
                entry["payload_keys"] = [{"key": "currency", "expr": "currency", "type_hint": "String"}]
        head_fact["kind"] = landed_fact["kind"] = kind
        f.manifest(scope, head, [f.index(scope, head, [head_fact])])
        f.manifest(scope, landed, [f.index(scope, landed, [landed_fact])])
        report = f.report(scope, head, base, number=number)
        assert f.stage(scope, head, report, json.dumps(raw)).startswith("stored ")
        landing = f.land(scope, landed)
        assert landing.startswith("{"), (kind, landing)
        assert json.loads(landing)["raw"] == json.dumps(raw)
    print("PASS indexed args and structured object message correspondence", flush=True)


def verify(db, f, head, landed, base):
    one = Scope()
    two = replace(one, project=2, org="00000000-0000-0000-0000-000000000002")
    foreign_repo = replace(one, repo=902, service="foreign")
    other_service = replace(one, service="shared")
    initial_registry = registry_state(db)
    db.query("""
        INSERT INTO public.project_repositories VALUES (1, 901), (1, 902), (2, 901);
        INSERT INTO public.services (project_id, service_id, repo_id, include_globs, exclude_globs)
        VALUES (1, 'orders', 901, ARRAY['src/**'], ARRAY['src/private/**']),
               (1, 'shared', 901, ARRAY['src/**'], '{}'),
               (1, 'other', 901, ARRAY['other/**'], '{}'),
               (1, 'foreign', 902, ARRAY['src/**'], '{}'),
               (2, 'orders', 901, ARRAY['src/**'], '{}');
    """)
    report = f.report(one, head, base)
    report_two = f.report(two, head, base)
    report_foreign = f.report(foreign_repo, head, base)
    head_file = f.index(one, head)
    neighbor = replace(landed, site=MAX - 3, skeleton_hash=MAX - 1)
    landed_file = f.index(one, landed, [fact(landed), fact(neighbor, prefix="neighbor ")])
    assert f.stage(one, head, report) == "unavailable"
    f.manifest(one, head, [head_file])
    assert f.stage(one, head, replace(report, report_id=report_two.report_id)) == "unavailable"
    assert f.stage(one, head, replace(report, base="b" * 40)) == "unavailable"
    assert f.stage(one, head, f.report(one, head, base, number=10, facts=[])) == "unavailable"
    assert f.stage(replace(one, org=two.org), head, report) == "unavailable"
    assert f.stage(replace(one, epoch=1), head, report) == "unavailable"
    assert f.stage(replace(one, service="other"), head, report) == "unavailable"
    assert f.stage(replace(one, service="foreign"), head, report) == "unavailable"
    assert f.stage(foreign_repo, head, report_foreign) == "unavailable"
    assert f.stage(one, replace(head, blob="a" * 40), report) == "unavailable"
    assert f.stage(one, replace(head, site=MAX), report) == "unavailable"
    assert f.stage(one, replace(head, skeleton_hash=MAX - 1), report) == "unavailable"
    assert f.stage(one, replace(head, extractor=1), report) == "unavailable"
    assert f.stage(one, head, report, json.dumps(draft(head, prefix="wrong shape "))) == "draft_mismatch"
    wrong_source = draft(head)
    wrong_source["source"]["valid_from_commit"] = head.commit
    assert f.stage(one, head, report, json.dumps(wrong_source)) == "draft_mismatch"
    wrong_source = draft(head)
    wrong_source["source"]["line"] += 1
    assert f.stage(one, head, report, json.dumps(wrong_source)) == "draft_mismatch"
    f.stage(one, head, report, '{"untrusted":"fixture-secret-marker"}', error="invalid staged parser draft")
    f.stage(one, head, report, " " * 65537, error="byte limit")
    excess = draft(head)
    excess["tests"] *= 65
    f.stage(one, head, report, json.dumps(excess), error="test limit")
    print("PASS current report and scoped exact head membership, bounded draft and source correspondence", flush=True)

    raw = json.dumps(draft(head))
    with ThreadPoolExecutor(max_workers=2) as threads:
        replays = [threads.submit(f.stage, one, head, report, raw) for _ in range(2)]
        outcomes = sorted(attempt.result() for attempt in replays)
    first_id = int(outcomes[1].split()[1])
    assert outcomes == [f"replayed {first_id} tpl_Orders 7", f"stored {first_id} tpl_Orders 7"]
    f.stage(one, head, report, raw, discard=True)
    assert f.stage(one, head, report, raw) == f"replayed {first_id} tpl_Orders 7"
    assert f.land(one, landed) == "unavailable"
    f.manifest(one, landed, [landed_file])
    evidence = {
        "id": first_id, "template": "tpl_Orders", "version": 7, "project": 1, "repo": 901,
        "service_id": "orders", "pull": report.number, "report": report.report_id, "base": base,
        "epoch": 0, "extractor": head.extractor, "path": PATH, "head": head.commit,
        "head_blob": head.blob, "head_site": str(head.site), "landed": landed.commit,
        "landed_blob": landed.blob, "landed_site": str(landed.site), "hash": str(MAX), "line": landed.line,
        "symbol": "recordOrder", "logger": "logger.info", "raw": raw,
    }
    assert json.loads(f.land(one, landed)) == evidence
    assert json.loads(f.land(one, landed)) == evidence
    for scope in (replace(one, org=two.org), replace(one, epoch=1), replace(one, service="other"),
                  other_service, two, foreign_repo):
        assert f.land(scope, landed) == "unavailable"
    for pin in (replace(landed, blob=head.blob), replace(landed, extractor=1), replace(landed, site=head.site),
                replace(landed, skeleton_hash=MAX - 1), neighbor):
        assert f.land(one, pin) == "unavailable"
    f.manifest(two, head, [f.index(two, head)])
    f.manifest(two, landed, [f.index(two, landed)])
    tenant_raw = json.dumps(draft(head, template="tpl_TenantTwo", version=4294967295))
    assert f.stage(two, head, report_two, tenant_raw).startswith("stored ")
    second_evidence = json.loads(f.land(two, landed))
    assert second_evidence["project"] == 2 and second_evidence["id"] != first_id
    assert second_evidence["version"] == 4294967295 and second_evidence["raw"] == tenant_raw
    assert json.loads(f.land(one, landed)) == evidence
    assert f.stage(other_service, head, report).startswith("stored ")
    assert json.loads(f.land(other_service, landed))["service_id"] == other_service.service
    print("PASS concurrent exact replay, independent tenants and services, real squash with different commit/blob/site IDs",
          flush=True)

    outside = replace(landed, path="src/private/orders.ts", site=MAX - 4)
    outside_id = f.index(one, outside, [fact(outside, prefix="unrelated text ")])
    safe = replace(landed, commit="c" * 40)
    f.manifest(one, safe, [landed_file, outside_id])
    assert json.loads(f.land(one, safe))["id"] == first_id
    unrelated = replace(outside, path="src/sibling.ts")
    unrelated_id = f.index(one, unrelated, [fact(unrelated, prefix="different shape with the same hash ")])
    collision = replace(landed, commit="d" * 40)
    f.manifest(one, collision, [landed_file, unrelated_id])
    assert f.land(one, collision) == "ambiguous"
    wrong_shape = replace(landed, commit="e" * 40, blob="f" * 40)
    wrong_file = f.index(one, wrong_shape, [fact(wrong_shape, prefix="different shape with the same hash ")])
    f.manifest(one, wrong_shape, [wrong_file])
    assert f.land(one, wrong_shape) == "unavailable"
    competing_report = f.report(one, head, base, number=43)
    assert f.stage(one, head, competing_report, raw).startswith("stored ")
    assert f.land(one, landed) == "ambiguous"

    now = int(time.time())
    assert f.close(one, head, competing_report, now - TTL) == "recorded"
    assert f.close(one, head, competing_report, now - TTL) == "replayed"
    assert f.close(one, head, competing_report, now - TTL + 1) == "conflict"
    assert json.loads(f.land(one, landed)) == evidence
    assert f.stage(one, head, competing_report, json.dumps(draft(head, version=8))) == "unavailable"
    assert f.close(two, head, report, now - TTL) == "unavailable"
    f.call("close", two, head, (*report_two.args(), str(now + 3600)), error="invalid closed-unmerged timestamp")
    assert f.close(two, head, report_two, now - TTL + 3600) == "recorded"
    assert json.loads(f.land(two, landed)) == second_evidence
    assert f.stage(two, head, report_two, tenant_raw).startswith("replayed ")
    assert f.stage(two, head, report_two) == "unavailable"
    print("PASS full-shape and service-scoped hash collision checks, competing report exclusion, 14-day observed expiry",
          flush=True)

    with ThreadPoolExecutor(max_workers=2) as threads:
        changes = [threads.submit(f.stage, one, head, report, json.dumps(draft(head, version=v))) for v in (8, 9)]
        competing = sorted(change.result() for change in changes)
    assert competing[0] == "competing" and competing[1].startswith("stored ")
    assert f.stage(one, head, report, raw) == f"replayed {first_id} tpl_Orders 7"
    assert f.land(one, landed) == "ambiguous"
    assert db.query(f"SELECT draft_source FROM public.drift_staged_specs WHERE id = {first_id}") == raw
    db.query("UPDATE public.drift_staged_specs SET draft_source = '{}' WHERE id = 1", "bind_worker", error="42501")
    db.query("SELECT * FROM public.drift_staged_specs", "bind_worker", error="42501")
    db.query("SELECT public.drift_staged_scope(1, 901, 0, 'orders')", "bind_api", error="42501")
    newer_base = "b" * 40
    admission = DB["scoped"](f"""
        SELECT attempt_id FROM public.drift_report_begin(1, 901, {report.number}, '{head.commit}', '{newer_base}')
    """)
    assert f.held_write(admission, lambda: f.stage(one, head, report, raw), role="bind_worker") == "unavailable"
    assert f.land(one, landed) == "unavailable"
    report_new = f.report(one, head, "b" * 40)
    assert f.stage(one, head, report_new, raw).startswith("stored ")

    remap = """
        UPDATE public.services SET exclude_globs = ARRAY['src/**']::public.repo_relative_path[]
        WHERE project_id = 1 AND service_id = 'orders'
    """
    assert f.held_write(remap, lambda: f.land(one, landed)) == "unavailable"
    db.query("UPDATE public.services SET exclude_globs = '{}' WHERE project_id = 1 AND service_id = 'orders'")
    assert json.loads(f.land(one, landed))["report"] == report_new.report_id
    deletion = DB["scoped"]("""
        SELECT public.deletion_append_request(1, gen_random_uuid(), '{"kind":"record_ids"}',
            ARRAY[123]::public.event_rec_seq[])
    """)
    assert f.held_write(deletion, lambda: f.land(one, landed), role="bind_worker") == "unavailable"
    assert f.stage(one, head, report_new) == "unavailable"
    epoch_one = replace(one, epoch=1)
    assert f.land(epoch_one, landed) == "unavailable"
    assert f.stage(epoch_one, head, f.report(epoch_one, head, base), raw).startswith("stored ")
    assert json.loads(f.land(epoch_one, landed))["epoch"] == 1
    assert json.loads(f.land(two, landed)) == second_evidence

    tombstone = DB["scoped"]("""
        SELECT public.deletion_append_request(2, gen_random_uuid(), '{"kind":"project"}')
    """, project=2)
    assert f.held_write(tombstone, lambda: f.land(two, landed), role="bind_worker") == "unavailable"
    assert f.stage(two, head, report_two, tenant_raw) == "unavailable"
    verify_match_kinds(f, epoch_one, base)
    assert registry_state(db) == initial_registry
    db.query("DELETE FROM public.projects WHERE id = 2")
    assert db.query("SELECT count(*) FROM public.drift_staged_specs WHERE project_id = 2") == "0"
    assert db.query("SELECT count(*) FROM public.drift_staged_spec_closures WHERE project_id = 2") == "0"
    print("PASS concurrent competing drafts, immutable receipts, fresh report and mapping, deletion races, zero live registry writes",
          flush=True)


def build_driver(scratch):
    driver = scratch / "worker"
    driver.mkdir()
    shutil.copyfile(HERE / "main.mpl.fixture", driver / "main.mpl")
    (driver / "mesh.toml").write_text(
        '[package]\nname = "bind-drift-staged-test"\nversion = "0.1.0"\n'
        f'[dependencies]\nbind-registry = {{ path = {json.dumps(str(ROOT / "lib/registry"))} }}\n'
    )
    binary = scratch / "staged-specs-fixture"
    subprocess.run([os.environ.get("MESHC", "meshc"), "build", driver, "-o", binary], check=True, timeout=120)
    return binary


def main():
    with TemporaryDirectory(prefix="bind-drift-staged-") as temp:
        scratch = Path(temp)
        binary = build_driver(scratch)
        head, landed, base = git_squash(scratch)
        with DB["POSTGRES"](scratch) as db:
            runner, pairs = DB["bootstrap"](db, through=MIGRATION)
            print("PostgreSQL", db.query("SHOW server_version"), flush=True)
            fixture = Fixture(db, binary)
            verify(db, fixture, head, landed, base)
            migrations = DB["MIGRATIONS"]
            db.query((migrations / f"{MIGRATION}.down.sql").read_text()
                     + f"DELETE FROM public.bind_schema_migrations WHERE filename = '{MIGRATION}.up.sql';",
                     "bind_migrator")
            assert db.query("SELECT to_regclass('public.drift_staged_specs') IS NULL") == "t"
            assert db.query("SELECT to_regclass('public.drift_staged_spec_closures') IS NULL") == "t"
            runner["migrate_postgres"](db.url("bind_migrator", "bind_test"), pairs)
            assert db.query("SELECT count(*) FROM public.drift_staged_specs") == "0"
            scope = replace(Scope(), epoch=1)
            assert fixture.land(scope, landed) == "unavailable"
            assert fixture.stage(scope, head, fixture.report(scope, head, base)).startswith("stored ")
            assert json.loads(fixture.land(scope, landed))["epoch"] == 1
            print("PASS migration down/up through the migration runner", flush=True)


if __name__ == "__main__":
    main()
