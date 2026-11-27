#!/usr/bin/env python3
"""Exercise production dashboard observations and inline field stats against pinned stores."""

from datetime import datetime, timezone
import json
import os
from pathlib import Path
import runpy
import subprocess
from tempfile import TemporaryDirectory

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[4]
EXECUTION = runpy.run_path(str(HERE.parent.parent / "execution/tests/verify.py"))
SAVE = EXECUTION["SAVE"]
DATABASE = runpy.run_path(str(ROOT / "db/tests/migrations/event_visibility/verify.py"))


def scoped(db, org, sql):
    return db.query(f"SET LOCAL bind.org_id = '{org}'; SET LOCAL bind.project_id = '1'; {sql}", "bind_worker")


def seed_registry(db):
    SAVE["seed_registry"](db)
    db.query("""
        UPDATE registry_fields SET semantic = 'money', unit = 'USD' WHERE project_id = 1 AND id = 'fld_Price';
        UPDATE registry_fields SET semantic = 'http.method' WHERE project_id = 1 AND id = 'fld_Text';
        UPDATE registry_fields SET pii_class = 'pseudonymous_id' WHERE id IN ('fld_Buyer', 'fld_SalesAccount');
        INSERT INTO registry_fields (project_id, id, event_type_id, name, field_type, semantic, slot)
          VALUES (1, 'fld_Draft', 'evt_Sales', 'proposed', 'int', 'count', 'i03'),
                 (2, 'fld_Price', 'evt_Sales', 'foreign price', 'int', 'count', 'i03');
        INSERT INTO registry_templates (project_id, id, event_type_id, status, source, match_pattern)
        SELECT id, 'tpl_Observation', 'evt_Sales', 'active', '{"kind":"mined"}', '{"kind":"text"}'
        FROM projects;
        WITH editions(project, version, status, ids, published_at) AS (
          VALUES (1, 1, 'active', ARRAY['fld_Price', 'fld_Text', 'fld_OldPrice'], now()),
                 (1, 2, 'active', ARRAY['fld_Price', 'fld_Text', 'fld_Buyer', 'fld_SalesAccount'], now()),
                 (1, 3, 'provisional', ARRAY['fld_Draft'], now()),
                 (1, 4, 'active', ARRAY['fld_Draft'], now() + interval '1 day'),
                 (2, 1, 'active', ARRAY['fld_Price'], now())
        )
        INSERT INTO registry_parser_specs (project_id, template_id, event_type_id, version, spec, published_at)
        SELECT project, 'tpl_Observation', 'evt_Sales', version, jsonb_build_object(
            'template', 'tpl_Observation', 'version', version, 'origin', 'user', 'status', status,
            'match', '{"kind":"text"}'::jsonb, 'fields', (
              SELECT jsonb_agg(jsonb_build_object('id', f.id, 'type', f.field_type) ORDER BY f.id)
              FROM registry_fields f WHERE f.project_id = project AND f.id = ANY(ids)),
            'tests', '[]'::jsonb), published_at
        FROM editions;
        INSERT INTO registry_project_snapshots (project_id, bundle)
        SELECT p.project_id, jsonb_build_object(
            'specs', jsonb_agg(p.spec::text ORDER BY p.version),
            'storage', jsonb_build_object('version', 1, 'parsers', jsonb_agg(jsonb_build_object(
                'template_id', t.id, 'parser_version', p.version, 'event_type_id', e.id,
                'template_storage_id', t.storage_id::text, 'event_type_storage_id', e.storage_id::text,
                'fields', fields.entries) ORDER BY p.version)))
        FROM registry_parser_specs p
        JOIN registry_templates t ON (p.project_id, p.template_id) = (t.project_id, t.id)
        JOIN registry_event_types e ON (p.project_id, p.event_type_id) = (e.project_id, e.id)
        CROSS JOIN LATERAL (
          SELECT jsonb_agg(jsonb_build_object('field_id', f.id, 'type', f.field_type,
            'pii', f.pii_class, 'slot', f.slot) ORDER BY field.ord) AS entries
          FROM jsonb_array_elements(p.spec->'fields') WITH ORDINALITY field(decl, ord)
          JOIN registry_fields f ON f.project_id = p.project_id AND f.id = field.decl->>'id'
        ) fields
        GROUP BY p.project_id;
        INSERT INTO registry_live_versions (project_id, template_id, parser_version, published_snapshot_version)
        SELECT p.project_id, p.template_id, p.version, s.snapshot_version
        FROM registry_parser_specs p JOIN registry_project_snapshots s USING (project_id);
    """)
    return {
        int(project): (int(event), int(template), int(snapshot))
        for project, event, template, snapshot in map(lambda row: row.split("|"), db.query("""
          SELECT t.project_id, e.storage_id, t.storage_id, s.snapshot_version
          FROM registry_templates t JOIN registry_event_types e
            ON (t.project_id, t.event_type_id) = (e.project_id, e.id)
          JOIN registry_project_snapshots s ON s.project_id = t.project_id
        """).splitlines())
    }


def stamp(ns, precision=9):
    seconds, nanos = divmod(ns, 10**9)
    base = datetime.fromtimestamp(seconds, timezone.utc).strftime("%Y-%m-%d %H:%M:%S")
    return f"{base}.{nanos:09d}"[:20 + precision]


def seed_clickhouse(ch, ids, project, cutoff, pending=0):
    ch_events, logs = [], []

    def record(seq, at, *, version=2, generation=0, severity=9, dimensions=("prod", "checkout", "r1")):
        env, service, release = dimensions
        row = dict(project_id=project, ts=stamp(at), rec_seq=seq, severity=severity, env=env, service=service,
                   release=release, retention_days=396)
        logs.append(row)
        event, template, _ = ids[project]
        ch_events.append(row | dict(ts=stamp(at, 3), event_id=event, template_id=template, ingest_ts=stamp(at, 3),
                                    parser_version=version, gen=generation, actor="synthetic-user",
                                    account="synthetic-account", i01=seq, i03=seq, s01="GET"))

    before = cutoff - cutoff % 1_000_000 - 1_000_000
    after = before + 2_000_000
    if project == 1:
        record(10, before - 1_000_000_000, version=1)
        record(11, before, severity=22, dimensions=("deleted", "deleted", "deleted"))
        record(12, before, severity=17)
        record(13, before, dimensions=("alice@example.test", "203.0.113.8", "r1"))
        record(14, after, severity=24, dimensions=("future", "future", "future"))
        record(15, before - 7 * 86400 * 10**9, severity=24, dimensions=("old", "old", "old"))
        record(16, before, generation=pending, severity=24)
        logs.pop()  # A pending event backfill row has no accompanying raw insert here.
        logs.append(logs[0] | dict(ts=stamp(cutoff), rec_seq=19, severity=27, env="at-cutoff"))
        if cutoff % 1_000_000:
            record(17, cutoff - cutoff % 1_000_000, dimensions=("floor", "checkout", "r1"))
            logs.pop()  # Exercise the structured table's millisecond edge separately.
    else:
        record(11, before, version=1, dimensions=("staging", "foreign", "r2"))
    for table, rows in (("events", ch_events), ("logs", logs)):
        ch.execute(f"INSERT INTO bind.{table} FORMAT JSONEachRow\n" + "\n".join(map(json.dumps, rows)), user="save_seed")
    return before


def verify(binary, db, endpoint, ch):
    ids = seed_registry(db)
    orgs = dict(row.split("|") for row in db.query("SELECT id, org_id FROM projects").splitlines())
    ch.execute("TRUNCATE TABLE bind.events")
    ch.execute("CREATE USER observation_stats IDENTIFIED WITH no_password DEFAULT ROLE bind_field_stats_role")

    def run_id(project):
        return f"23ad90e1-9f9d-4096-93c2-{project:012d}"

    def launch(project, command, **overrides):
        env = {
            **os.environ, "POSTGRES_URL": db.url("bind_worker", "bind_test"),
            "PROJECT": str(project), "ORG": orgs[str(project)], "RUN_ID": run_id(project),
            "COMMAND": command, "CLICKHOUSE": endpoint,
        } | overrides
        return subprocess.Popen([binary], text=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE, env=env)

    def finish(process):
        try:
            stdout, stderr = process.communicate(timeout=25)
        except subprocess.TimeoutExpired:
            process.kill()
            process.communicate()
            raise
        assert process.returncode == 0, (stdout, stderr)
        return json.loads(stdout)

    org = orgs["1"]
    assert EXECUTION["exclude"](db, org, 11) == "1"
    for project in (1, 2):
        result = finish(launch(project, "admit"))
        assert result == {"status": "admitted"}, result
    cutoff = {project: int(db.query(f"SELECT cutoff_ns FROM dashboard_runs WHERE id = '{run_id(project)}'"))
              for project in (1, 2)}
    pending = int(scoped(db, org, DATABASE["open_sql"](
        71, [DATABASE["member"](16)], version=2, template="tpl_Observation", snapshot=ids[1][2])))
    seen = seed_clickhouse(ch, ids, 1, cutoff[1], pending)
    seed_clickhouse(ch, ids, 2, cutoff[2])

    result = finish(launch(1, "load"))
    assert result["status"] == "ok", result
    observed = result["observations"]
    event, = observed["archetypes"]["events"]
    fields = {field["id"]: field for field in event["fields"]}
    floor_row = int(cutoff[1] % 1_000_000 != 0)
    assert (event["id"], event["name"], event["events_7d"], event["severity"]) == (
        "evt_Sales", "Sales", 3 + floor_row, None,
    ), event
    assert set(fields) == {"fld_Price", "fld_Text", "fld_Buyer", "fld_SalesAccount"}, fields
    assert fields["fld_Price"]["unit"] == "USD" and fields["fld_Price"]["stats_7d"]["null_rate"] == 0, fields
    assert fields["fld_Text"]["grouping_allowed"] and not fields["fld_Buyer"]["grouping_allowed"], fields
    assert event["actor_link"] == dict(entity_id="ent_PersonA", field_id="fld_Buyer", present_rows_7d=2 + floor_row), event
    assert event["account_link"] == dict(entity_id="ent_Org", field_id="fld_SalesAccount", present_rows_7d=2 + floor_row), event
    assert observed["last_seen_by_event"] == {"evt_Sales": (seen + floor_row * 1_000_000) // 10**9}, observed
    assert observed["project_events_7d"] == 3 and observed["project_last_seen"] == seen // 10**9, observed
    assert observed["archetypes"]["error_records"] == 1, observed
    assert observed["scope"] == dict(env=["prod"], services=["checkout"], release=["r1"]), observed
    assert set(result["candidates"]) >= {"revenue_total", "throughput", "error_rate", "ingestion_health"}, result
    print("PASS the coordinator load stage combines the scoped reader and inline field stats to generate candidates", flush=True)

    foreign_result = finish(launch(2, "load"))
    assert foreign_result["status"] == "ok", foreign_result
    foreign = foreign_result["observations"]
    event, = foreign["archetypes"]["events"]
    field, = event["fields"]
    assert (event["id"], event["name"], event["events_7d"], event["severity"]) == ("evt_Sales", "Other sales", 1, 9), event
    assert field["id"] == "fld_Price" and field["name"] == "foreign price", event
    assert event["actor_link"] is None and event["account_link"] is None, event
    assert foreign["project_events_7d"] == 1 and foreign["archetypes"]["error_records"] == 0, foreign
    assert foreign["scope"] == dict(env=["staging"], services=["foreign"], release=["r2"]), foreign
    assert "revenue_total" not in foreign_result["candidates"], foreign_result
    empty = finish(launch(2, "observe", CUTOFF=str(cutoff[2] - 7 * 86400 * 10**9)))
    assert empty["status"] == "ok", empty
    assert empty["observations"]["project_events_7d"] == 0 and empty["observations"]["project_last_seen"] is None, empty
    assert empty["observations"]["archetypes"]["events"] == [], empty
    print("PASS overlapping tenants keep distinct catalogs, counts, exclusions and safe scope choices", flush=True)

    basis = {"CUTOFF": str(cutoff[1]), "EXCLUDED": '["11"]'}
    result = finish(launch(1, "observe", **basis))
    assert result["status"] == "ok", result
    without_stats = result["observations"]
    archetypes = without_stats["archetypes"]
    event, = archetypes["events"]
    assert all(field["stats_7d"] is None for field in event["fields"]), event
    assert archetypes["actor_history"] is None and archetypes["release_volume"] == [], archetypes
    assert event["actor_activity"] is None and without_stats["usage_by_archetype"] == {} and without_stats["retirements"] == {}, without_stats
    assert "throughput" in result["candidates"] and "revenue_total" not in result["candidates"], result
    assert not {"retention", "activation_funnel", "release_comparison"} & set(result["candidates"]), result
    print("PASS absent statistics and history leave independently supported candidates available", flush=True)

    event_id, template, _ = ids[1]
    late = dict(project_id=1, event_id=event_id, template_id=template, parser_version=2, rec_seq=21,
                ts=stamp(seen, 3), ingest_ts=stamp(cutoff[1] + 1_000_000, 3),
                retention_days=396, severity=9, i01=9, actor="synthetic-user")
    ch.execute("INSERT INTO bind.events FORMAT JSONEachRow\n" + json.dumps(late), user="save_seed")
    result = finish(launch(1, "load"))
    assert result["status"] == "ok", result
    event, = result["observations"]["archetypes"]["events"]
    assert event["events_7d"] == 4 + floor_row and event["actor_link"]["present_rows_7d"] == 3 + floor_row, event
    assert all(field["stats_7d"] is None for field in event["fields"]), event
    assert "throughput" in result["candidates"] and "revenue_total" not in result["candidates"], result
    print("PASS a late arrival preserves the new exact count and leaves incompatible cached field stats absent", flush=True)

    mismatch = finish(launch(1, "observe", CUTOFF=str(cutoff[1])))
    assert mismatch == {"status": "stopped", "reason": "deletion_changed"}, mismatch
    stale = finish(launch(1, "observe", **basis, REGISTRY="1"))
    assert stale == {"status": "stopped", "reason": "registry_changed"}, stale
    stale_base = finish(launch(1, "observe", **basis, OBSERVATION_BASE="1"))
    assert stale_base == {"status": "stopped", "reason": "stale_revision"}, stale_base
    wrong_org = finish(launch(1, "observe", **basis, ORG=orgs["2"]))
    assert wrong_org["status"] != "ok", wrong_org

    witness = EXECUTION["ReaderWitness"](ch)
    with witness.serve() as proxy:
        blocked = launch(1, "observe", **basis, CLICKHOUSE=proxy)
        try:
            witness.wait_for(1)
            witness.release(1)
            witness.wait_for(2)
            assert EXECUTION["exclude"](db, org, 12) == "2"
            witness.release(2)
            result = finish(blocked)
            assert result == {"status": "stopped", "reason": "deletion_changed"}, result
        finally:
            if blocked.poll() is None:
                blocked.kill()
                blocked.communicate()
    assert [row[2] for row in witness.responses] == [200, 200], witness.responses
    print("PASS stale authority and an in-flight deletion stop observations before they reach the caller", flush=True)


def main():
    with TemporaryDirectory(prefix="bind-dashboard-observation-") as directory:
        binary = Path(directory) / "observations"
        compiler = os.environ.get("MESHC", "meshc")
        subprocess.run([compiler, "build", HERE / "observations", "-o", binary], check=True, timeout=120)
        with DATABASE["PinnedPostgres"]() as db, SAVE["clickhouse"](datetime.now(timezone.utc)) as endpoint:
            print("PostgreSQL", db.query("SHOW server_version", database="postgres"), flush=True)
            ch = SAVE["CHClient"](endpoint, user="default", password="")
            verify(binary, db, endpoint, ch)


if __name__ == "__main__":
    main()
