#!/usr/bin/env python3
"""Publish a staged squash-landing draft and project the release's first record."""

import json
import os
from pathlib import Path
import runpy
import subprocess
from tempfile import TemporaryDirectory

from verify import Fixture, clickhouse, command

ROOT = Path(__file__).resolve().parents[3]
STAGED = runpy.run_path(str(ROOT / "services/worker/drift/staged_specs/tests/verify.py"))
LOADER = runpy.run_path(str(ROOT / "lib/loadrun/tests/verify_projection.py"))
EVENT = "evt_Orders"
TEMPLATE = "tpl_Orders"
PROJECT = 3


def setup(db):
    STAGED["DB"]["bootstrap"](db, through=STAGED["MIGRATION"])
    db.query(f"""
        INSERT INTO public.projects (id, org_id, slug, name) OVERRIDING SYSTEM VALUE
        VALUES ({PROJECT}, '{STAGED["Scope"]().org}', 'landed-orders', 'Landed Orders');
        INSERT INTO public.project_repositories (project_id, repo_id) VALUES ({PROJECT}, 901);
        INSERT INTO public.services (project_id, repo_id, service_id, include_globs)
        VALUES ({PROJECT}, 901, 'orders', ARRAY['src/**']);
        INSERT INTO public.registry_event_types (project_id, id, name)
        VALUES ({PROJECT}, '{EVENT}', 'order.paid');
        INSERT INTO public.registry_fields (project_id, id, event_type_id, name, field_type, semantic, slot)
        VALUES ({PROJECT}, 'fld_Amount', '{EVENT}', 'amount', 'int', 'count', 'i01');
    """)


def publish(db, work, endpoint, stage_driver, head, landed, base):
    scope = STAGED["Scope"](project=PROJECT)
    staging = STAGED["Fixture"](db, stage_driver)
    draft = STAGED["draft"](head)
    raw = json.dumps(draft)
    report = staging.report(scope, head, base)
    staging.manifest(scope, head, [staging.index(scope, head)])
    staging.manifest(scope, landed, [staging.index(scope, landed)])
    stage = staging.stage(scope, head, report, raw)
    assert stage.startswith("stored "), stage
    receipt = int(stage.split()[1])
    assert json.loads(staging.land(scope, landed))["raw"] == raw

    publisher = Fixture(db, work, endpoint)
    publisher.env.update({
        "BIND_REGISTRY_TEST_LANDED": "1",
        "BIND_REGISTRY_TEST_ORG": scope.org,
        "BIND_REGISTRY_TEST_EPOCH": str(scope.epoch),
        "BIND_REGISTRY_TEST_PATH": landed.path,
        "BIND_REGISTRY_TEST_BLOB": landed.blob,
        "BIND_REGISTRY_TEST_SITE": str(landed.site),
        "BIND_REGISTRY_TEST_HASH": str(landed.skeleton_hash),
        "BIND_REGISTRY_TEST_STAGE": str(receipt + 1),
    })
    options = dict(project=scope.project, event=EVENT, release=landed.commit)
    publisher.refuse(draft, "staged parser landing is missing or ambiguous", **options)
    assert db.query(f"SELECT count(*) FROM registry_templates WHERE id = '{TEMPLATE}'") == "0"
    publisher.env["BIND_REGISTRY_TEST_STAGE"] = str(receipt)
    pin = publisher.publish(draft, **options)
    state = publisher.state()
    assert publisher.publish(draft, offline=True, **options) == pin
    assert publisher.state() == state
    bundle = json.loads(publisher.read(scope.project, pin))
    assert len(bundle["specs"]) == 1
    saved = json.loads(bundle["specs"][0])
    assert saved == {
        **draft, "status": "active",
        "source": {**draft["source"], "line": landed.line, "valid_from_commit": landed.commit},
    }
    assert json.loads(staging.land(scope, landed))["raw"] == raw
    return pin, saved["version"], bundle["storage"]["parsers"][0]


def project_first_record(db, work, binary, pin, version, landed):
    record = {
        **LOADER["fixture"]()[1],
        "project_id": PROJECT, "service": "orders", "release": landed.commit, "body": "order paid 19",
    }
    authority = {str(PROJECT): {
        "default_field_policy": True, "no_repo": False,
        "releases": [["orders", landed.commit, {TEMPLATE: version}]],
    }}
    options = dict(version=version, pin=pin, loader_url=db.url("bind_loader", "bind_test"),
                   release_authority=authority)
    LOADER["project"](binary, work, None, {**record, "release": "unresolved-release"}, "unresolved",
                      error="release has no unambiguous pinned parser version", **options)
    return LOADER["project"](binary, work, None, record, "first-record", **options)


def verify_clickhouse(logs, events, version, storage):
    assert events, "the first record did not produce an event"
    with LOADER["clickhouse_rows"](logs, events) as client:
        result = LOADER["checked"](client("""
            SELECT e.project_id, e.template_id, e.event_id, e.parser_version, e.i01,
                   toTypeName(e.i01) AS amount_type, l.body
            FROM events e INNER JOIN logs l USING (project_id, rec_seq)
            SETTINGS output_format_json_quote_64bit_integers = 0 FORMAT JSONEachRow
        """))
        assert json.loads(result) == {
            "project_id": PROJECT, "template_id": int(storage["template_storage_id"]),
            "event_id": int(storage["event_type_storage_id"]), "parser_version": version,
            "i01": 19, "amount_type": "Nullable(Int64)", "body": "order paid 19",
        }


def main():
    with TemporaryDirectory(prefix="bind-landed-first-record-") as scratch:
        work = Path(scratch)
        stage_driver = STAGED["build_driver"](work)
        loader = work / "projection"
        command(os.environ.get("MESHC_BIN", "meshc"), "build", ROOT / "lib/loadrun/tests/projection",
                "--opt-level", "0", "--output", loader)
        head, landed, base = STAGED["git_squash"](work)
        with STAGED["DB"]["POSTGRES"](work) as db:
            setup(db)
            print(db.run("postgres", "--version").strip(), flush=True)
            with clickhouse(work) as endpoint:
                pin, version, storage = publish(db, work, endpoint, stage_driver, head, landed, base)
            logs, events = project_first_record(db, work, loader, pin, version, landed)
        verify_clickhouse(logs, events, version, storage)
    print("PASS squash receipt, exact publish replay, pinned release selection, and first ClickHouse event")


if __name__ == "__main__":
    main()
