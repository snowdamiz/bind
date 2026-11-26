#!/usr/bin/env python3
"""Verify deterministic slot allocation and storage identity on PostgreSQL."""

import os
from pathlib import Path
import random
import runpy
import subprocess
from tempfile import TemporaryDirectory


HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[3]
POSTGRES = runpy.run_path(str(HERE / "verify.py"))["POSTGRES"]
MIGRATION = "20261126225008_registry_slot_assignment"


def request(project, event, identifier, kind, options=""):
    return (
        "SELECT slot, overflow, created FROM public.registry_assign_field_slot("
        f"{project}, 'evt_{event}', 'fld_{identifier}', '{identifier}', '{kind}'{options})"
    )


def scoped(project, sql):
    return f"SET LOCAL bind.project_id = '{project}';\n{sql}"


def provision(db):
    db.query("CREATE ROLE bind_migrator LOGIN; CREATE ROLE bind_api LOGIN; "
             "CREATE ROLE bind_worker LOGIN; CREATE ROLE bind_loader LOGIN",
             database="postgres")
    db.query("CREATE DATABASE bind_test OWNER bind_migrator", database="postgres")
    os.environ["PATH"] = os.pathsep.join((str(db.bin), os.environ["PATH"]))
    migrate = runpy.run_path(str(ROOT / "scripts/migrate"))
    pairs = migrate["postgres_pairs"]()
    for _ in range(2):
        migrate["migrate_postgres"](db.url("bind_migrator", "bind_test"), pairs)
    db.query("""
        INSERT INTO organizations (slug, name) VALUES ('slots', 'Slots');
        INSERT INTO projects (org_id, slug, name)
            SELECT id, p.slug, p.slug FROM organizations
            CROSS JOIN (VALUES ('first'), ('second')) AS p(slug) ORDER BY p.slug;
        INSERT INTO registry_event_types (project_id, id, name)
            SELECT project.id, 'evt_' || e.name, e.name FROM projects AS project
            CROSS JOIN (VALUES ('Allocation'), ('Other'), ('Concurrent')) AS e(name);
        INSERT INTO registry_entities (project_id, id, name)
            VALUES (1, 'ent_User', 'user'), (1, 'ent_Account', 'account'), (2, 'ent_OnlyTwo', 'foreign');
    """)


def property_check(db):
    families = {
        "string": ("s", 24), "enum": ("s", 24), "int": ("i", 12),
        "float": ("f", 12), "bool": ("b", 4), "timestamp": ("t", 4), "json": ("", 0),
    }
    for project in (1, 2):
        for event in ("Allocation", "Other"):
            types = list(families) * 30
            random.Random(f"{project}:{event}").shuffle(types)
            requests, expected = [], []
            next_index = {prefix: 1 for prefix, _ in families.values()}
            slots = set()
            for index, kind in enumerate(types):
                prefix, limit = families[kind]
                number = next_index[prefix]
                slot = f"{prefix}{number:02}" if number <= limit else "extra"
                if slot != "extra":
                    assert slot not in slots
                    slots.add(slot)
                    next_index[prefix] += 1
                requests.append(request(project, event, f"{event}{index}", kind))
                expected.append(f"{slot}|{'t' if slot == 'extra' else 'f'}|t")
            receipt = db.query(scoped(project, ";\n".join(requests)), "bind_api")
            assert receipt.splitlines() == expected, (project, event)
            assert db.query(f"""
                SELECT count(*) = count(DISTINCT slot) FROM registry_fields
                WHERE project_id = {project} AND event_type_id = 'evt_{event}' AND slot <> 'extra'
            """) == "t"
    print("PASS generated slot sequences in two projects and two event types, including every overflow family")


def verify(db):
    provision(db)
    property_check(db)
    first = request(1, "Concurrent", "First", "int")
    second = request(1, "Concurrent", "Second", "int")
    left, right = db.race(scoped(1, first), scoped(1, second), "bind_api", "bind_worker")
    assert left == ["i01|f|t"] and right == "i02|f|t", (left, right)
    db.query(scoped(1, "UPDATE registry_fields SET name = 'renamed' WHERE id = 'fld_First'"), "bind_api")
    assert db.query(scoped(1, first), "bind_api") == "i01|f|f"
    assert db.query("SELECT name FROM registry_fields WHERE project_id = 1 AND id = 'fld_First'") == "renamed"
    db.query(scoped(1, request(1, "Concurrent", "First", "float")), "bind_api", error="23505")
    db.query(scoped(1, "UPDATE registry_fields SET retired_at = now() WHERE id = 'fld_First'"), "bind_api")
    replacement = request(1, "Concurrent", "Third", "float", ", p_replaces_field_id => 'fld_First'")
    assert db.query(scoped(1, replacement), "bind_api") == "f01|f|t"
    next_int = request(1, "Concurrent", "Fourth", "int")
    assert db.query(scoped(1, next_int), "bind_worker") == "i03|f|t"
    assert db.query(scoped(1, first), "bind_api") == "i01|f|f"

    actor = ", p_entity_id => 'ent_User', p_entity_slot => 'actor'"
    account = ", p_entity_id => 'ent_Account', p_entity_slot => 'account'"
    assert db.query(scoped(1, request(1, "Concurrent", "Owner", "string", actor)), "bind_api") == "actor|f|t"
    assert db.query(scoped(1, request(1, "Concurrent", "OtherActor", "string", actor)), "bind_worker") == "s01|f|t"
    assert db.query(scoped(1, request(1, "Concurrent", "Account", "string", account)), "bind_api") == "account|f|t"
    db.query(scoped(1, request(1, "Concurrent", "BadActor", "int", actor)), "bind_api", error="22023")
    foreign = ", p_entity_id => 'ent_OnlyTwo', p_entity_slot => 'actor'"
    db.query(scoped(1, request(1, "Concurrent", "Foreign", "string", foreign)), "bind_api", error="23503")
    db.query(scoped(2, first), "bind_api", error="42501")
    db.query(scoped(1, first), "bind_loader", error="42501")
    print("PASS concurrent writer serialization, replay, reserved entity slots, retirement, and tenant isolation")

    owner = db.psql("bind_migrator", "bind_test")
    migration = ROOT / "db/migrations/postgres"
    for direction in ("down", "up"):
        subprocess.run([*owner, "-1", "-f", migration / f"{MIGRATION}.{direction}.sql"], check=True, timeout=15)
    assert db.query(scoped(1, first), "bind_api") == "i01|f|f"
    print("PASS migration rollback and reapply preserved existing slot receipts")


if __name__ == "__main__":
    with TemporaryDirectory(prefix="bind-registry-slots-") as work, POSTGRES(work) as postgres:
        print(postgres.run("postgres", "--version").strip(), flush=True)
        verify(postgres)
