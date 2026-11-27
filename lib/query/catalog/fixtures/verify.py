#!/usr/bin/env python3
"""Resolve published registry IDs and compile a real tenant-scoped event relation."""

from contextlib import ExitStack
import json
import os
from pathlib import Path
import runpy
import subprocess
import tempfile
import time
import uuid


HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[3]
VISIBILITY = runpy.run_path(str(ROOT / "lib/query/fixtures/event_visibility/verify.py"))
PG = VISIBILITY["PG"]
PUBLISH = runpy.run_path(str(ROOT / "lib/registry/tests/verify.py"))
A, B, FOREIGN = "evt_A", "evt_B", "evt_Foreign"
MATCH = {"kind": "object", "shape": ["user"]}
VALUE = PUBLISH["field"]("value", "int", {"path": "value"})
SCORE = PUBLISH["field"]("score", "int", {"path": "score"})
USER_A = PUBLISH["field"]("user_a", "string", {"path": "user"})
USER_B = PUBLISH["field"]("user_b", "string", {"path": "user"})
EVENT_A, EVENT_B, EVENT_FOREIGN_A = (2**63 - 3, 2**63 - 2, 2**63 - 1)
TEMPLATE_A, TEMPLATE_B, TEMPLATE_FOREIGN_A = (2**53 + 1, 2**53 + 2, 2**53 + 3)


def draft(template, event, version, fields):
    values = {"user": "example", "value": 41, "score": 42}
    expected = {field["name"]: values[field["from"]["path"]] for field in fields}
    return {
        **PUBLISH["spec"](template, MATCH, fields, [{"object": values, "expect": expected}], version=version),
        "event": event.lower(),
    }


def verify(binary, db, publisher, ch):
    config = PUBLISH["literal"]
    db.query(f"""
        INSERT INTO registry_event_types (project_id, id, name, storage_id) OVERRIDING SYSTEM VALUE VALUES
          (1, '{A}', '{A.lower()}', {EVENT_A}), (1, '{B}', '{B.lower()}', {EVENT_B}),
          (2, '{A}', '{A.lower()}', {EVENT_FOREIGN_A}), (2, '{FOREIGN}', '{FOREIGN.lower()}', 10);
        INSERT INTO registry_entities (project_id, id, name)
          VALUES (1, 'ent_User', 'User'), (2, 'ent_User', 'User'), (2, 'ent_Foreign', 'Foreign');
        INSERT INTO registry_templates (project_id, id, storage_id, source, match_pattern)
          OVERRIDING SYSTEM VALUE VALUES
          (1, 'tpl_Alpha', {TEMPLATE_A}, '{{"kind":"mined"}}', {config(MATCH)}),
          (1, 'tpl_Beta', {TEMPLATE_B}, '{{"kind":"mined"}}', {config(MATCH)}),
          (2, 'tpl_Alpha', {TEMPLATE_FOREIGN_A}, '{{"kind":"mined"}}', {config(MATCH)}),
          (2, 'tpl_Foreign', 10, '{{"kind":"mined"}}', {config(MATCH)});
        INSERT INTO registry_fields (project_id, id, event_type_id, name, field_type, slot, entity_id) VALUES
          (1, 'fld_value', '{A}', 'value', 'int', 'i01', NULL),
          (1, 'fld_score', '{B}', 'score', 'int', 'i01', NULL),
          (1, 'fld_usera', '{A}', 'user_a', 'string', 'actor', 'ent_User'),
          (1, 'fld_userb', '{B}', 'user_b', 'string', 'actor', 'ent_User'),
          (2, 'fld_value', '{A}', 'value', 'int', 'i12', NULL),
          (2, 'fld_usera', '{A}', 'user_a', 'string', 'account', 'ent_User'),
          (2, 'fld_Foreign', '{FOREIGN}', 'foreign', 'int', 'i01', NULL);
    """)
    first = publisher.publish(draft("tpl_Alpha", A, 1, [VALUE, USER_A]), event=A)
    publisher.publish(draft("tpl_Beta", B, 1, [SCORE, USER_B]), event=B)
    publisher.publish(draft("tpl_Alpha", A, 2, [USER_A]), event=A)

    def move_after(version, slot):
        # Model a storage migration between eras. Preserve the old publication
        # and remove its live membership before publishing with the new slot.
        db.query(f"""
            DELETE FROM registry_live_versions
            WHERE project_id = 1 AND template_id = 'tpl_Alpha' AND parser_version = {version};
            UPDATE registry_fields SET slot = '{slot}' WHERE project_id = 1 AND id = 'fld_value';
        """)

    move_after(1, "i02")
    publisher.publish(draft("tpl_Alpha", A, 3, [VALUE, USER_A]), event=A)
    move_after(3, "extra")
    fourth = publisher.publish(draft("tpl_Alpha", A, 4, [VALUE, USER_A]), event=A)
    publisher.publish(draft("tpl_Alpha", A, 1, [VALUE, USER_A]), project=2, event=A)

    def run(*, events=(A, B), templates=(), fields=(), entities=(), project=1, org=None,
            role="bind_api", error=None, clickhouse=False, minute=0):
        org = project if org is None else org
        env = {
            **os.environ,
            "CATALOG_PG": db.url(role, "bind_test"),
            "CATALOG_PROJECT": str(project),
            "CATALOG_ORG": f"00000000-0000-0000-0000-{org:012d}",
            "CATALOG_EVENTS": ",".join(events), "CATALOG_TEMPLATES": ",".join(templates),
            "CATALOG_FIELDS": ",".join(fields), "CATALOG_ENTITIES": ",".join(entities),
            "CATALOG_CH": ch.url if clickhouse else "", "CATALOG_MINUTE": str(minute),
        }
        result = subprocess.run([binary], env=env, text=True, capture_output=True, timeout=25)
        if error:
            assert result.returncode == 1 and error in result.stdout, result
        else:
            assert result.returncode == 0, result
        return result.stdout.splitlines()

    expected = [
        f"event|{EVENT_B}", f"event|{EVENT_A}", f"template|tpl_Alpha|{TEMPLATE_A}|{A}",
        f"field|fld_score|{EVENT_B}|{TEMPLATE_B}|1|1",
        f"field|fld_value|{EVENT_A}|{TEMPLATE_A}|1|1",
        f"field|fld_value|{EVENT_A}|{TEMPLATE_A}|3|2",
        f"field|fld_value|{EVENT_A}|{TEMPLATE_A}|4|extra",
        "entity|ent_User|actor",
    ]
    for role in ("bind_api", "bind_worker"):
        assert run(events=(B, A), templates=("tpl_Alpha",), fields=("fld_score", "fld_value"),
                   entities=("ent_User",), role=role) == expected
    assert run(events=(A,), templates=("tpl_Alpha",), fields=("fld_value",), entities=("ent_User",),
               project=2) == [
        f"event|{EVENT_FOREIGN_A}", f"template|tpl_Alpha|{TEMPLATE_FOREIGN_A}|{A}",
        f"field|fld_value|{EVENT_FOREIGN_A}|{TEMPLATE_FOREIGN_A}|1|12", "entity|ent_User|account",
    ]
    assert run(events=(A,), fields=("fld_usera",))[-1] == f"field|fld_usera|{EVENT_A}|{TEMPLATE_A}|4|actor"
    assert run(events=(), templates=("tpl_Foreign",), project=2) == ["template|tpl_Foreign|10|"]
    print("PASS two tenant catalogs, exact bigint IDs, stable request order, shared slot and entity resolution")

    for options in (
        {"events": (FOREIGN,)}, {"templates": ("tpl_Foreign",)}, {"fields": ("fld_Foreign",)},
        {"entities": ("ent_Foreign",)},
    ):
        run(**options, error="is unavailable in the authorized project")
    run(events=(A,), fields=("fld_score",), error="outside the selected event source")
    run(events=(A,), templates=("tpl_Beta",), error="outside the selected event source")
    run(org=2, error="requires matching organization and project scopes")
    run(role="bind_test_admin", error="requires matching organization and project scopes")
    print("PASS foreign IDs, cross-event references, mismatched organizations and RLS bypass rejected")

    minute = int(time.time() // 60 * 60000)
    row = VISIBILITY["row"]
    VISIBILITY["insert"](ch, minute, [
        dict(row("a-fixed", TEMPLATE_A, 1, seq=1, event=EVENT_A), actor="member-1",
             i01=11, i02=91, extra={"fld_value": "911"}),
        dict(row("a-missing", TEMPLATE_A, 2, seq=2, event=EVENT_A), actor="",
             i01=92, i02=93, extra={"fld_value": "922"}),
        dict(row("a-moved", TEMPLATE_A, 3, seq=3, event=EVENT_A), actor="member-3",
             i01=94, i02=13, extra={"fld_value": "933"}),
        dict(row("a-overflow", TEMPLATE_A, 4, seq=4, event=EVENT_A), actor="member-4",
             i01=95, i02=96, extra={"fld_value": "14"}),
        dict(row("b-fixed", TEMPLATE_B, 1, seq=5, event=EVENT_B), i01=21),
        dict(row("foreign", TEMPLATE_FOREIGN_A, 1, seq=6, event=EVENT_FOREIGN_A, project=2),
             actor="different-role", account="account-2", i12=31),
    ])
    assert run(fields=("fld_value", "fld_score"), clickhouse=True, minute=minute) == [
        "a-fixed\t11\tnull", "a-missing\tnull\tnull", "a-moved\t13\tnull",
        "a-overflow\t14\tnull", "b-fixed\tnull\t21",
    ]
    assert run(events=(A,), fields=("fld_value",), project=2, clickhouse=True, minute=minute) == ["foreign\t31"]
    assert run(events=(A,), fields=("fld_usera",), clickhouse=True, minute=minute) == [
        "a-fixed\tmember-1", "a-missing\tnull", "a-moved\tmember-3", "a-overflow\tmember-4",
    ]
    assert run(events=(A,), fields=("fld_usera",), project=2, clickhouse=True, minute=minute) == [
        "foreign\taccount-2",
    ]
    print("PASS compiled ClickHouse relation resolves fixed, absent, moved and overflow values per parser and tenant")
    print("PASS built-in entity fields keep their parser-era slots and represent unset values as null")

    db.query("UPDATE registry_templates SET status = 'retired' WHERE project_id = 1 AND id = 'tpl_Alpha'")
    run(templates=("tpl_Alpha",), error="tpl_Alpha is retired")
    assert run(fields=("fld_value",))[-1].endswith("|4|extra")
    db.query("UPDATE registry_fields SET retired_at = now() WHERE project_id = 1 AND id = 'fld_value'")
    run(fields=("fld_value",), error="fld_value is retired")
    db.query("UPDATE registry_fields SET retired_at = now() WHERE project_id = 1 AND id = 'fld_userb'")
    run(entities=("ent_User",), error="needs a non-retired binding on every selected event")
    print("PASS saved references become invalid on retirement while published eras remain readable")

    db.query("""
        DELETE FROM registry_live_versions WHERE project_id = 1 AND template_id = 'tpl_Beta';
        UPDATE registry_fields SET retired_at = NULL, slot = 'account'
        WHERE project_id = 1 AND id = 'fld_userb';
    """)
    publisher.publish(draft("tpl_Beta", B, 2, [SCORE, USER_B]), event=B)
    run(entities=("ent_User",), error="has ambiguous actor and account bindings")

    db.query(f"""
        UPDATE registry_fields SET retired_at = NULL WHERE project_id = 1 AND id = 'fld_value';
        UPDATE registry_live_versions SET published_snapshot_version = {first}
        WHERE (project_id, template_id, parser_version) = (1, 'tpl_Alpha', 4);
    """)
    run(fields=("fld_value",), error="incomplete or ambiguous Storage v1 metadata for tpl_Alpha/4")
    db.query(f"""
        UPDATE registry_live_versions SET published_snapshot_version = {fourth}
        WHERE (project_id, template_id, parser_version) = (1, 'tpl_Alpha', 4);
    """)
    first_bundle = json.loads(db.query(f"""
        SELECT bundle FROM registry_project_snapshots WHERE project_id = 1 AND snapshot_version = {first}
    """))
    parser = next(parser for parser in first_bundle["storage"]["parsers"]
                  if (parser["template_id"], parser["parser_version"]) == ("tpl_Alpha", 1))
    field = next(field for field in parser["fields"] if field["field_id"] == "fld_value")
    assert field["slot"] == "i01", field
    field["slot"] = "i02"
    db.query(f"INSERT INTO registry_project_snapshots (project_id, bundle) VALUES (1, {config(first_bundle)})")
    run(fields=("fld_value",), error="incomplete or ambiguous Storage v1 metadata for tpl_Alpha/1")
    foreign_field = {**SCORE, "id": "fld_Foreign", "name": "foreign"}
    legacy = draft("tpl_Foreign", FOREIGN, 1, [foreign_field])
    db.query(f"""
        UPDATE registry_templates SET event_type_id = '{FOREIGN}', status = 'active'
        WHERE project_id = 2 AND id = 'tpl_Foreign';
        INSERT INTO registry_parser_specs (project_id, template_id, event_type_id, version, spec)
        VALUES (2, 'tpl_Foreign', '{FOREIGN}', 1, {config(legacy)});
        WITH snapshot AS (
          INSERT INTO registry_project_snapshots (project_id, bundle)
          SELECT 2, jsonb_build_object('specs', jsonb_build_array(spec::text))
          FROM registry_parser_specs
          WHERE (project_id, template_id, version) = (2, 'tpl_Foreign', 1)
          RETURNING snapshot_version
        )
        INSERT INTO registry_live_versions (project_id, template_id, parser_version, published_snapshot_version)
        SELECT 2, 'tpl_Foreign', 1, snapshot_version FROM snapshot;
    """)
    assert run(project=2, events=(FOREIGN,)) == ["event|10"]
    run(project=2, events=(FOREIGN,), fields=("fld_Foreign",),
        error="incomplete or ambiguous Storage v1 metadata for tpl_Foreign/1")
    publisher.publish(draft("tpl_Foreign", FOREIGN, 2, []), project=2, event=FOREIGN)
    assert run(project=2, events=(FOREIGN,), fields=("fld_Foreign",))[-1] == "field|fld_Foreign|10|10|1|1"
    print("PASS ambiguous and incomplete history rejected and a legacy era resolves after exact publication")


def main():
    meshc = os.environ.get("MESHC", str(ROOT / ".build/toolchain/bin/meshc"))
    os.environ["MESHC_BIN"] = meshc
    migrate = runpy.run_path(str(ROOT / "scripts/migrate"))
    migrations = migrate["read_migrations"]("clickhouse", migrate["CLICKHOUSE_FILENAME"])
    compose = [
        "docker", "compose", "-p", f"bind-query-catalog-{uuid.uuid4().hex[:10]}",
        "-f", ROOT / "evals/storage/docker-compose.yml",
    ]
    with ExitStack() as resources:
        work = Path(resources.enter_context(tempfile.TemporaryDirectory(prefix="bind-query-catalog-")))
        binary = work / "catalog"
        subprocess.run([meshc, "build", HERE / "mesh", "-o", binary], check=True, timeout=120)
        postgres = PUBLISH["POSTGRES"](work) if "PG_BINDIR" in os.environ else PG["PinnedPostgres"]()
        db = resources.enter_context(postgres)
        PG["bootstrap"](db)
        resources.callback(subprocess.run, [*compose, "down", "--volumes"], check=True, timeout=30)
        subprocess.run([*compose, "up", "-d", "--pull", "never", "--wait", "--wait-timeout", "90"],
                       check=True, timeout=110)
        port = subprocess.check_output([*compose, "port", "clickhouse", "8123"], text=True).strip()
        endpoint = f"http://{port}"
        migrate["migrate_clickhouse"](migrate["ClickHouse"](endpoint, "bind", "default", ""), migrations)
        ch = VISIBILITY["CHClient"](endpoint, user="default", password="")
        for user, role in (("fixture_dash", "bind_dash_role"), ("fixture_backfill", "bind_backfill_role"),
                           ("fixture_seed", "bind_admin_role")):
            ch.execute(f"CREATE USER {user} IDENTIFIED WITH no_password DEFAULT ROLE {role}")
            ch.execute(f"GRANT {role} TO {user}")
        seed = VISIBILITY["CHClient"](endpoint, user="fixture_seed", password="")
        print(f"PostgreSQL {db.query('SHOW server_version', database='postgres')}")
        print(f"ClickHouse {ch.execute('SELECT version()')}")
        verify(binary, db, PUBLISH["Fixture"](db, work, endpoint + "/"), seed)


if __name__ == "__main__":
    main()
