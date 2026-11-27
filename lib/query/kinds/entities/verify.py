#!/usr/bin/env python3
"""Build and run the entities compiler against disposable migrated databases."""

import json
import math
import os
from pathlib import Path
import runpy
import subprocess
import tempfile
import uuid


HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[3]
EVENT_FIXTURE = runpy.run_path(str(ROOT / "lib/query/fixtures/event_visibility/verify.py"))
PG = EVENT_FIXTURE["PG"]
CHClient = EVENT_FIXTURE["CHClient"]
STORAGE = ROOT / "evals/storage"
REMOVED = 2**64 - 1


def register(db):
    db.query("""
        ALTER TABLE registry_event_types ALTER COLUMN storage_id RESTART WITH 9007199254740993;
        UPDATE registry_event_types SET storage_id = DEFAULT WHERE project_id = 1 AND id = 'evt_Paid';
        INSERT INTO registry_event_types (project_id, id, name)
            SELECT id, 'evt_Viewed', 'Viewed' FROM projects ORDER BY id;
        INSERT INTO registry_templates (project_id, id, event_type_id, status, source, match_pattern)
            SELECT id, 'tpl_View', 'evt_Viewed', 'active', '{"kind":"mined"}', '{"kind":"text"}'
            FROM projects ORDER BY id;
        INSERT INTO registry_entities (project_id, id, name)
            SELECT project.id, entity.id, entity.name FROM projects AS project
            CROSS JOIN (VALUES ('ent_User', 'User'), ('ent_Account', 'Account')) AS entity(id, name);
        INSERT INTO registry_fields (project_id, id, event_type_id, name, field_type, entity_id, slot)
            SELECT project.id, field.* FROM projects AS project CROSS JOIN (VALUES
                ('fld_PaidUser', 'evt_Paid', 'payer', 'string', 'ent_User', 'actor'),
                ('fld_ViewUser', 'evt_Viewed', 'viewer', 'string', 'ent_User', 'account'),
                ('fld_PaidAccount', 'evt_Paid', 'billing customer', 'string', 'ent_Account', 'account'),
                ('fld_ViewAccount', 'evt_Viewed', 'visitor business', 'string', 'ent_Account', 'actor'),
                ('fld_PaidAmount', 'evt_Paid', 'amount', 'int', NULL, 'i01'),
                ('fld_ViewDuration', 'evt_Viewed', 'duration', 'float', NULL, 'f01')
            ) AS field(id, event_id, name, field_type, entity_id, slot);
    """)


def binding(db, project, entity, event):
    sql = PG["scoped"](f"""
        SELECT events.storage_id, templates.storage_id, fields.slot
        FROM registry_entities AS entities
        JOIN registry_fields AS fields ON (fields.project_id, fields.entity_id) = (entities.project_id, entities.id)
        JOIN registry_event_types AS events ON (events.project_id, events.id) = (fields.project_id, fields.event_type_id)
        JOIN registry_templates AS templates ON (templates.project_id, templates.event_type_id) = (events.project_id, events.id)
        WHERE entities.id = '{entity}' AND events.id = 'evt_{event}'
          AND templates.id IN ('tpl_A', 'tpl_View') AND fields.retired_at IS NULL
          AND fields.slot IN ('actor', 'account')
    """, project=project)
    return db.query(sql, PG["API"]).split("|")


def seed_events(db, seed, minute):
    paid, paid_template, _ = binding(db, 1, "ent_User", "Paid")
    viewed, viewed_template, _ = binding(db, 1, "ent_User", "Viewed")
    other_paid, other_paid_template, _ = binding(db, 2, "ent_User", "Paid")
    other_viewed, other_viewed_template, _ = binding(db, 2, "ent_User", "Viewed")
    assert int(paid) > 2**53 and int(viewed) > 2**53

    def row(actor, account, seq, *, is_view=False, project=1, **columns):
        event, template = {
            (1, False): (paid, paid_template),
            (1, True): (viewed, viewed_template),
            (2, False): (other_paid, other_paid_template),
            (2, True): (other_viewed, other_viewed_template),
        }[project, is_view]
        base = EVENT_FIXTURE["row"]("prod", template=template, event=event, seq=seq, project=project)
        return dict(base, actor=actor, account=account, **columns)

    utc = EVENT_FIXTURE["utc"](minute)
    published = EVENT_FIXTURE["opened"](db, 1, [PG["member"](100, "prod", utc, (0, 1, "prod", utc))])
    prior = row("obsolete", "obsolete-account", 100, i01=900)
    replacement = row("kim", "acct-1", 100, extra={"fld_PaidAmount": "7"})
    EVENT_FIXTURE["insert"](seed, minute, [prior, dict(replacement, gen=published, parser_version=3)])
    evidence = EVENT_FIXTURE["observed"](seed, 1, published)
    assert EVENT_FIXTURE["writer"](db, PG["publish_sql"](published, evidence)) == "t"
    pending = EVENT_FIXTURE["opened"](db, 2, [PG["member"](107, "prod", utc)], version=4)
    EVENT_FIXTURE["insert"](seed, minute, [
        row("alex", "acct-1", 102, i01=7),
        row("bob", "acct-2", 103, i01=3),
        row("", "acct-empty-user", 104, i01=1000),
        row("alex", "", 105),
        row("removed", "removed-account", REMOVED, i01=10000),
        dict(row("pending", "pending-account", 107), gen=pending, parser_version=4),
        dict(row("unpublished", "unpublished-account", 108), gen=pending + 10, parser_version=4),
        dict(row("until", "until-account", 110, i01=10000), offset=180000),
        dict(row("before", "before-account", 111, i01=10000), offset=-1000),
        row("acct-1", "alex", 200, is_view=True, f01=2.5),
        row("acct-2", "kim", 201, is_view=True, f01=3.5),
        row("acct-3", "zoe", 202, is_view=True, f01=5.5),
        row("acct-unidentified", "", 203, is_view=True, f01=100),
        row("acct-3", "zoe", 204, is_view=True, f01=5.5),
        row("acct-2", "kim", 208, is_view=True, f01=1.5),
        row("acct-2", "kim", 209, is_view=True, f01=8.5),
        dict(row("excluded-event", "excluded-account", 205, i01=10000), event_id=other_paid),
        row("alex", "other-account", 102, project=2, i01=99),
        row("other-account", "alex", 200, project=2, is_view=True, f01=1.5),
        dict(row("alex", "foreign-account", 207, i01=10000), project_id=2),
    ])


def execute(db, endpoint, binary, minute, project=1, entity="ent_User", **overrides):
    paid, paid_template, paid_slot = binding(db, project, entity, "Paid")
    viewed, viewed_template, viewed_slot = binding(db, project, entity, "Viewed")
    env = dict(
        os.environ,
        FIXTURE_CLICKHOUSE=endpoint,
        FIXTURE_POSTGRES=db.url(PG["API"], "bind_test"),
        FIXTURE_PROJECT=str(project),
        FIXTURE_ORG=f"00000000-0000-0000-0000-{project:012d}",
        FIXTURE_MINUTE=str(minute),
        FIXTURE_ENTITY=entity,
        FIXTURE_PAID=paid,
        FIXTURE_VIEWED=viewed,
        FIXTURE_PAID_TEMPLATE=paid_template,
        FIXTURE_VIEWED_TEMPLATE=viewed_template,
        FIXTURE_PAID_SLOT=paid_slot,
        FIXTURE_VIEWED_SLOT=viewed_slot,
        FIXTURE_REMOVED=str(REMOVED),
        **overrides,
    )
    result = subprocess.run([binary], env=env, capture_output=True, text=True, timeout=25)
    assert result.returncode == 0, (result.stdout, result.stderr)
    return [json.loads(line) for line in result.stdout.splitlines() if line]


def check_rank(rows, expected):
    observed = [(row["entity_value"], int(row["m0"]), None if row["m1"] is None else int(row["m1"]))
                for row in rows]
    assert observed == expected, rows


def verify(db, endpoint, binary):
    PG["bootstrap"](db)
    register(db)
    ch = CHClient(endpoint, user="default", password="")
    version = ch.execute("SELECT version()")
    assert version == "26.3.72.6", version
    ch.execute("CREATE USER fixture_entities IDENTIFIED WITH no_password DEFAULT ROLE bind_dash_role")
    ch.execute("CREATE USER fixture_entities_seed IDENTIFIED WITH no_password DEFAULT ROLE bind_admin_role")
    seed = CHClient(endpoint, user="fixture_entities_seed", password="")
    minute = int(ch.execute("SELECT toUnixTimestamp(toStartOfMinute(now())) - 240")) * 1000
    seed_events(db, seed, minute)
    print(f"ClickHouse {version}, PostgreSQL {db.query('SHOW server_version')}", flush=True)

    users = execute(db, endpoint, binary, minute)
    check_rank(users, [("alex", 3, 7), ("kim", 4, 7), ("bob", 1, 3), ("zoe", 2, None)])
    duration_measures = [
        (1, 2.5, 2.5, 2.5, 2.5, 2.5, 2.5, 2.5),
        (3, 4.5, 1.5, 8.5, 3.5, 8.5, 8.5, 8.5),
        (0, None, None, None, None, None, None, None),
        (1, 5.5, 5.5, 5.5, 5.5, 5.5, 5.5, 5.5),
    ]
    for row, expected in zip(users, duration_measures):
        values = (int(row["m2"]), *(row[f"m{index}"] for index in range(3, 10)))
        assert values == expected, row
        assert math.isclose(row["m10"], int(row["m0"]) / 180), row
    print("PASS user ranks across both events, numeric measures, visibility, deletions and time window")

    accounts = execute(db, endpoint, binary, minute, entity="ent_Account", FIXTURE_RANK_BY="0")
    check_rank(accounts, [
        ("acct-2", 4, 3), ("acct-1", 3, 14), ("acct-3", 2, None),
        ("acct-empty-user", 1, 1000), ("acct-unidentified", 1, None),
    ])
    assert execute(db, endpoint, binary, minute, FIXTURE_LIMIT="1") == users[:1]
    print("PASS account mapping, alternate ranking measure, empty identities and tied top-one")

    db.query(PG["scoped"]("""
        UPDATE registry_entities SET name = 'User renamed' WHERE id = 'ent_User';
        UPDATE registry_fields SET name = name || ' renamed' WHERE entity_id = 'ent_User'
    """), PG["API"])
    assert execute(db, endpoint, binary, minute) == users
    check_rank(execute(db, endpoint, binary, minute, project=2), [("alex", 2, 99)])
    assert execute(db, endpoint, binary, minute, FIXTURE_DELETE_PROJECT="yes") == []
    print("PASS stable ID after registry rename, second tenant and whole-project removal")


def main():
    meshc = os.environ.get("MESHC", str(ROOT / ".build/toolchain/bin/meshc"))
    runner = runpy.run_path(str(ROOT / "scripts/migrate"))
    migrations = runner["read_migrations"]("clickhouse", runner["CLICKHOUSE_FILENAME"])
    compose = [
        "docker", "compose", "-p", f"bind-entities-{uuid.uuid4().hex[:10]}",
        "-f", str(STORAGE / "docker-compose.yml"),
    ]
    with tempfile.TemporaryDirectory(prefix="bind-entities-") as tmp:
        binary = Path(tmp) / "fixture"
        subprocess.run([meshc, "test", HERE / "fixture"], check=True, timeout=120)
        subprocess.run([meshc, "build", HERE / "fixture", "-o", binary], check=True, timeout=120)
        try:
            subprocess.run([*compose, "up", "-d", "--pull", "never", "--wait", "--wait-timeout", "70"],
                           check=True, timeout=90)
            address = subprocess.check_output([*compose, "port", "clickhouse", "8123"], text=True).strip()
            endpoint = f"http://{address}"
            runner["migrate_clickhouse"](runner["ClickHouse"](endpoint, "bind", "default", ""), migrations)
            with PG["PinnedPostgres"]() as db:
                verify(db, endpoint, binary)
        finally:
            subprocess.run([*compose, "down", "--volumes"], check=True, timeout=30)


if __name__ == "__main__":
    main()
