#!/usr/bin/env python3
"""Run the native drift reader under bind_worker against disposable PostgreSQL."""

import json
import os
from pathlib import Path
import runpy
import shutil
import subprocess
from tempfile import TemporaryDirectory


HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[4]
DATABASE = runpy.run_path(str(ROOT / "db/tests/migrations/event_visibility/verify.py"))
PAID, OTHER = "evt_Paid", "evt_Other"
PRICE, COST, HISTORY, RETIRED, ALIAS = (
    "fld_Price", "fld_Cost", "fld_History", "fld_Retired", "fld_alias"
)
TIME = {"range": "7d", "interval": "auto"}
SEVERITY = {"field": "severity", "op": "gte", "value": 17}
SQL_TEXT = DATABASE["sql_text"]
PAYLOAD = DATABASE["payload"]


def org(project):
    return f"00000000-0000-0000-0000-{project:012d}"


def metric(event=PAID, *, field=None, filters=()):
    source = {"scope": "project"} if event is None else {"event": event}
    measure = {"name": "total", "agg": "count"} if field is None else {
        "name": "total", "agg": "sum", "field": field,
    }
    return {"kind": "scalar", "source": source, "measures": [measure], "filters": list(filters)}


def item(suffix, query=None, *, primitive="metric_tile", config=None):
    spec = {
        "id": f"itm_{suffix}", "primitive": primitive, "title": "Fixture",
        "config": config or {}, "layout": {"w": 6, "h": 3},
        "ownership": {"origin": "user", "pinned": False, "user_modified": []},
    }
    if query is not None:
        spec["query"] = {**query, "time": TIME}
    return spec


def snapshot(items):
    return {"spec_version": 1, "items": items, "pages": [
        {"id": "pg_Main", "title": "Main", "sections": [
            {"id": "sec_Main", "title": "Main", "items": [entry["id"] for entry in items]}
        ]},
    ]}


def publish(db, project, expected, items):
    head = "NULL" if expected is None else str(expected)
    assert db.query(f"""
        SET LOCAL bind.project_id = '{project}';
        SELECT public.dashboard_publish_revision(
            {project}, {head}, {PAYLOAD(snapshot(items))}, 'user', 'fixture', 'manual_edit', 'Fixture', '[]')
    """, "bind_worker") == str((expected or 0) + 1)


def rule(db, project, suffix, head, queries):
    rule_id = "alr_" + suffix
    specs = []
    for version, query in enumerate(queries, 1):
        if query is None:
            specs.append(f"({project}, '{rule_id}', {version}, NULL, NULL, '{org(1)}')")
            continue
        enabled = query is not False
        spec = {
            "id": rule_id, "spec_version": 1, "name": "Fixture", "type": "threshold", "enabled": enabled,
            "severity": "critical", "window": "5m", "every": "1m",
            "condition": {"measure": "total", "op": "gt", "value": 1},
            "query": query if enabled else metric(field=HISTORY, filters=[SEVERITY]),
        }
        specs.append(f"({project}, '{rule_id}', {version}, {PAYLOAD(spec)}, "
                     f"""'{{"execution":"measured"}}', '{org(1)}')""")
    db.query(f"""
        INSERT INTO public.alert_rules (project_id, id, head_version) VALUES ({project}, '{rule_id}', {head});
        INSERT INTO public.alert_rule_versions (project_id, rule_id, version, spec, validation, actor_user_id)
        VALUES {', '.join(specs)};
    """)


def seed(db):
    db.query("""
        INSERT INTO public.registry_event_types (project_id, id, name) VALUES
          (1, 'evt_Other', 'Other'), (2, 'evt_Other', 'Other'), (1, 'evt_Spare', 'Spare'),
          (1, 'evt_Empty', 'Empty');
        INSERT INTO public.registry_fields (project_id, event_type_id, id, name, field_type, slot) VALUES
          (1, 'evt_Paid', 'fld_Price', 'Price', 'int', 'i01'),
          (1, 'evt_Paid', 'fld_Cost', 'Cost', 'int', 'i02'),
          (1, 'evt_Paid', 'fld_History', 'History', 'int', 'i03'),
          (1, 'evt_Paid', 'fld_Retired', 'Retired', 'int', 'i04'),
          (1, 'evt_Paid', 'fld_alias', 'Alias', 'int', 'i05'),
          (2, 'evt_Paid', 'fld_Price', 'Price', 'int', 'i01'),
          (2, 'evt_Paid', 'fld_Away', 'Away', 'int', 'i02'),
          (2, 'evt_Other', 'fld_Cost', 'Cost', 'int', 'i01');
    """)
    history = [item("Archived", metric(field=HISTORY))]
    publish(db, 1, None, history)
    funnel = {"kind": "funnel", "source": {"events": [PAID, OTHER]}, "window": "1h",
              "steps": [{"event": PAID, "where": [{"field": RETIRED, "op": "exists"}]}, {"event": OTHER}]}
    alias = {**metric(), "kind": "breakdown", "group_by": ["env"],
             "measures": [{"name": ALIAS, "agg": "count"}], "sort": {"by": ALIAS, "direction": "desc"}}
    publish(db, 1, 1, [
        item("Note", primitive="note", config={"text": "${paid} ${again}", "bindings": {
            "paid": {"query": metric(field=PRICE)}, "again": {"query": metric(field=PRICE)},
        }}),
        item("Alias", alias, primitive="table", config={"columns": [{"key": ALIAS, "label": "Alias"}]}),
        item("Funnel", funnel, primitive="funnel"),
        item("Measure", metric(field=PRICE)),
        item("Text", {"kind": "logs", "text": f"{PAID} {PRICE}"}, primitive="log_stream"),
        item("Table", {"kind": "rows", "source": {"event": PAID}, "fields": [PRICE],
                       "sort": {"field": COST, "direction": "asc"}},
             primitive="table", config={"columns": [{"key": PRICE, "label": "Price"}]}),
        item("Other", metric(OTHER, filters=[{"field": "env", "op": "eq", "value": PRICE}])),
    ])
    db.query(f"""
        INSERT INTO public.dashboard_revisions VALUES (1, 100, {PAYLOAD(snapshot(history))});
        UPDATE public.registry_fields SET retired_at = now() WHERE (project_id, id) = (1, '{RETIRED}');
    """)
    publish(db, 2, None, [item("Measure", metric(OTHER, field=COST)), item("TenantTwo", metric(field=PRICE))])

    severity_measure = {"name": "total", "agg": "count", "where": [SEVERITY]}
    where = {**metric(), "source": {"events": [PAID, "evt_Spare"]}, "measures": [severity_measure]}
    grouped = {**metric(OTHER, field=None), "kind": "breakdown", "group_by": ["severity"]}
    rule(db, 1, "Filter", 2, [metric(field=HISTORY), metric(field=PRICE, filters=[SEVERITY]), metric(field=HISTORY)])
    rule(db, 1, "Where", 1, [where])
    rule(db, 1, "Grouped", 1, [grouped])
    rule(db, 1, "Project", 1, [metric(None, filters=[SEVERITY])])
    rule(db, 1, "Builtin", 1, [{"builtin": "error_count", "group_by": ["event", "severity"]}])
    rule(db, 1, "Disabled", 2, [metric(field=HISTORY), False])
    rule(db, 1, "Deleted", 2, [metric(field=HISTORY, filters=[SEVERITY]), None])
    rule(db, 2, "Filter", 1, [metric(OTHER, field=COST, filters=[SEVERITY])])
    rule(db, 2, "TenantTwo", 1, [metric(field=PRICE)])


def verify(db, binary):
    def read(project, event, *fields, authority=None, role="bind_worker", error=None):
        result = subprocess.run([binary, org(project if authority is None else authority), str(project), event, *fields],
                                env={**os.environ, "DRIFT_REFERENCES_PG": db.url(role, "bind_test")},
                                text=True, capture_output=True, timeout=10)
        if error is not None:
            assert result.returncode == 1 and error in result.stdout, result
        else:
            assert result.returncode == 0, result
            return json.loads(result.stdout)

    assert read(1, PAID, PRICE, COST, RETIRED, HISTORY, ALIAS) == {
        "event": {"items": ["itm_Alias", "itm_Funnel", "itm_Measure", "itm_Note", "itm_Table"],
                  "alerts": ["alr_Filter", "alr_Where"]},
        "fields": [
            [PRICE, ["itm_Measure", "itm_Note", "itm_Table"], ["alr_Filter"]],
            [COST, ["itm_Table"], []], [RETIRED, ["itm_Funnel"], []],
            [HISTORY, [], []], [ALIAS, [], []],
        ],
        "severity": True, "deletion_epoch": 0,
    }
    assert read(1, OTHER) == {
        "event": {"items": ["itm_Funnel", "itm_Other"], "alerts": ["alr_Grouped"]},
        "fields": [], "severity": False, "deletion_epoch": 0,
    }
    assert read(1, "evt_Spare") == {
        "event": {"items": [], "alerts": ["alr_Where"]}, "fields": [], "severity": True, "deletion_epoch": 0,
    }
    assert read(1, "evt_Empty") == {
        "event": {"items": [], "alerts": []}, "fields": [], "severity": False, "deletion_epoch": 0,
    }
    print("PASS live heads, historical and uncurrent exclusions, disabled and tombstoned alerts, exact event/field/severity facts")

    assert read(2, PAID, PRICE) == {
        "event": {"items": ["itm_TenantTwo"], "alerts": ["alr_TenantTwo"]},
        "fields": [[PRICE, ["itm_TenantTwo"], ["alr_TenantTwo"]]], "severity": False, "deletion_epoch": 0,
    }
    read(2, PAID, authority=1, error="matching organization and project scopes under RLS")
    read(1, PAID, role="bind_test_admin", error="matching organization and project scopes under RLS")
    read(1, PAID, "fld_Away", error="project registry")
    read(2, PAID, COST, error="project registry")
    read(1, "evt_Unknown", error="project registry")
    print("PASS overlapping tenant IDs, wrong organization or field owner, and RLS bypass rejection")

    db.query(f"""
        SET LOCAL bind.org_id = '{org(1)}';
        SET LOCAL bind.project_id = '1';
        SELECT public.deletion_append_request(1, gen_random_uuid(),
            '{{"kind":"record_ids"}}', ARRAY[123]::public.event_rec_seq[]);
    """, "bind_worker")
    assert read(1, PAID)["deletion_epoch"] == 1

    publish(db, 1, 2, [item(f"Over{i:04d}", primitive="note", config={"text": "Fixture"})
                       for i in range(1024)] + [item("Target", metric(field=PRICE))])
    read(1, PAID, PRICE, error="dashboard scan exceeds its budget")
    db.query("""
        SET LOCAL bind.project_id = '1';
        SELECT public.dashboard_publish_revision(
          1, 3, jsonb_build_object('spec_version', 1, 'pages', '[]'::jsonb,
            'items', jsonb_build_array(jsonb_build_object('id', 'itm_BigNote', 'primitive', 'note',
              'config', jsonb_build_object('text', repeat('x', 2097152))))),
          'user', 'fixture', 'manual_edit', 'Fixture', '[]');
    """, "bind_worker")
    read(1, PAID, PRICE, error="dashboard scan exceeds its budget")
    db.query("""
        INSERT INTO public.alert_rules (project_id, id, head_version) VALUES (2, 'alr_Large', 1);
        INSERT INTO public.alert_rule_versions (project_id, rule_id, version, spec, validation, actor_user_id)
          VALUES (2, 'alr_Large', 1, jsonb_build_object('id', 'alr_Large', 'spec_version', 1,
            'type', 'threshold', 'enabled', true, 'query', jsonb_build_object('kind', 'scalar',
              'source', jsonb_build_object('event', 'evt_Paid'), 'padding', repeat('x', 65536))),
            '{"execution":"measured"}', '10000000-0000-0000-0000-000000000001');
    """)
    read(2, PAID, PRICE, error="alert query exceeds 64 KiB")
    db.query("DELETE FROM public.alert_rules WHERE (project_id, id) = (2, 'alr_Large')")
    db.query("""
        INSERT INTO public.alert_rules (project_id, id, head_version)
          SELECT 2, 'alr_Extra' || i, 1 FROM generate_series(1, 100) AS i;
        INSERT INTO public.alert_rule_versions (project_id, rule_id, version, spec, validation, actor_user_id)
          SELECT project_id, id, 1, jsonb_build_object('id', id, 'spec_version', 1,
            'type', 'quota', 'enabled', true), '{"execution":"not_applicable"}',
            '10000000-0000-0000-0000-000000000001'
          FROM public.alert_rules WHERE project_id = 2 AND id LIKE 'alr_Extra%';
    """)
    read(2, PAID, PRICE, error="enabled alert scan exceeds 100 rules")
    print("PASS item and alert count and byte limits fail explicitly")

    db.query(f"""
        SET LOCAL bind.org_id = '{org(2)}';
        SET LOCAL bind.project_id = '2';
        SELECT public.deletion_append_request(2, gen_random_uuid(),
            '{{"kind":"project"}}', ARRAY[]::public.event_rec_seq[]);
    """, "bind_worker")
    read(2, PAID, PRICE, error="active deletion authority")
    print("PASS deletion epoch stamp and deleted-project rejection")


def main():
    with TemporaryDirectory(prefix="bind-drift-references-") as directory:
        scratch = Path(directory)
        package = scratch / "mesh"
        package.mkdir()
        shutil.copyfile(HERE / "main.mpl", package / "main.mpl")
        (package / "mesh.toml").write_text(
            '[package]\nname = "bind-drift-references-fixture"\nversion = "0.1.0"\n'
            f'[dependencies]\nbind-drift-references = {{ path = {json.dumps(str(HERE.parent))} }}\n'
        )
        binary = scratch / "fixture"
        subprocess.run([os.environ.get("MESHC", "meshc"), "build", package, "-o", binary],
                       check=True, timeout=120)
        with DATABASE["POSTGRES"](scratch) as db:
            DATABASE["bootstrap"](db, through="20261127064500_alert_rules")
            seed(db)
            print("PostgreSQL", db.query("SHOW server_version"))
            verify(db, binary)


if __name__ == "__main__":
    main()
