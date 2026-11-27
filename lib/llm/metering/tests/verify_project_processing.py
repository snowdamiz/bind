#!/usr/bin/env python3
"""Prove the project setting authority and reservation fence against disposable PostgreSQL."""

from pathlib import Path
import runpy
import subprocess
from tempfile import TemporaryDirectory
from uuid import UUID


HERE = Path(__file__).resolve().parent
METER = runpy.run_path(str(HERE / "verify.py"))
ROOT = METER["ROOT"]
API, WORKER, OWNER = (METER[name] for name in ("API", "WORKER", "OWNER"))
ORG, OWNER_USER = METER["ORG"], METER["OWNER_USER"]
scoped, settings_scope, reserve, finalize = (
    METER[name] for name in ("scoped", "settings_scope", "reserve", "finalize")
)
ADMIN, MEMBER, VIEWER, OUTSIDER = (UUID(int=n) for n in range(11, 15))
FOREIGN_ORG = UUID(int=2)
RESERVE_SIGNATURE = "public.llm_reserve(bigint,uuid,integer,text,text,text,integer,bigint)"


def read(project):
    return f"SELECT * FROM public.project_model_processing_read({project})"


def update(project, revision, enabled, metadata=""):
    return f"SELECT * FROM public.project_model_processing_set({project}, {revision}, {enabled}{metadata})"


class Proof:
    def __init__(self, db):
        self.db = db
        self.meter = METER["Gate"](db)
        self.meter.initialize(through="20261127100101_dashboard_coordinator_basis")
        self.db.query(f"""
            INSERT INTO organizations (id, slug, name) VALUES ('{FOREIGN_ORG}', 'foreign', 'Foreign');
            INSERT INTO projects (org_id, slug, name) VALUES ('{FOREIGN_ORG}', 'foreign', 'Foreign');
            INSERT INTO users (id) VALUES ('{ADMIN}'), ('{MEMBER}'), ('{VIEWER}'), ('{OUTSIDER}');
            INSERT INTO memberships (org_id, user_id, role)
                VALUES ('{ORG}', '{ADMIN}', 'admin'), ('{ORG}', '{MEMBER}', 'member'),
                       ('{ORG}', '{VIEWER}', 'viewer'), ('{FOREIGN_ORG}', '{OUTSIDER}', 'owner');
            UPDATE projects SET access = 'restricted' WHERE id = 2;
        """)
        self.prior = self.reserve_definition()
        migrate = runpy.run_path(str(ROOT / "scripts/migrate"))
        through = METER["PROJECT_MIGRATION"] + ".up.sql"
        pairs = [pair for pair in migrate["postgres_pairs"]() if pair[0].filename <= through]
        self.pair = pairs[-1]
        assert self.pair[0].filename == through
        for _ in range(2):
            migrate["migrate_postgres"](db.url(OWNER, "bind_test"), pairs)
        assert self.reserve_definition()[0] == self.prior[0]

    def reserve_definition(self):
        return self.db.query(f"""
            SELECT proacl, pg_get_functiondef(oid) FROM pg_proc WHERE oid = '{RESERVE_SIGNATURE}'::regprocedure
        """).split("|", 1)

    def settings(self, project, sql, *, user=OWNER_USER, org=ORG, error=None):
        return self.db.query(settings_scope(project, sql, user=user, org=org), API, error=error)

    def authority(self):
        assert self.settings(1, read(1)) == "t|0"
        assert self.settings(1, update(1, 0, "true")) == "unchanged|t|0"
        assert self.settings(2, read(2), user=ADMIN) == "t|0"
        for user in (MEMBER, VIEWER):
            assert self.settings(1, read(1), user=user) == "t|0"
            assert self.settings(2, read(2), user=user) == ""
            self.settings(1, update(1, 0, "false"), user=user, error="42501")

        for project, statement, org, user in (
            (1, 1, ORG, OUTSIDER), (1, 1, FOREIGN_ORG, OUTSIDER),
            (6, 6, ORG, OWNER_USER), (1, 2, ORG, OWNER_USER), (7, 7, ORG, OWNER_USER),
            (1, 1, ORG, ""),
        ):
            assert self.settings(project, read(statement), org=org, user=user) == ""
            self.settings(project, update(statement, 0, "false"), org=org, user=user, error="42501")

        assert self.settings(6, read(6), org=FOREIGN_ORG, user=OUTSIDER) == "t|0"
        assert self.db.query(read(1), API) == ""
        self.db.query(update(1, 0, "false"), API, error="42501")
        self.db.query(settings_scope(1, "SELECT * FROM public.project_model_processing"), API, error="42501")
        self.db.query(settings_scope(1, "INSERT INTO public.project_model_processing VALUES (1, false, 1)"),
                      API, error="42501")
        for role in (WORKER, "bind_gateway", "bind_loader", "ops_agent"):
            self.db.query(settings_scope(1, read(1)), role, error="42501")
            self.db.query(settings_scope(1, update(1, 0, "false")), role, error="42501")
        self.settings(1, update(1, -1, "false"), error="22023")
        self.settings(1, update(1, 0, "NULL"), error="22023")
        self.db.query("BEGIN ISOLATION LEVEL REPEATABLE READ; "
                      + settings_scope(1, update(1, 0, "false")), API, error="25001")

        off = update(1, 0, "false", ", '192.0.2.10', repeat('a', 1100)")
        assert self.settings(1, off, user=ADMIN) == "updated|f|1"
        assert self.settings(1, read(1), user=MEMBER) == "f|1"
        assert self.settings(1, off, user=ADMIN) == "conflict|f|1"
        assert self.settings(1, update(1, 1, "false")) == "unchanged|f|1"
        assert self.settings(1, update(1, 1, "true")) == "updated|t|2"
        assert self.settings(1, off, user=ADMIN) == "conflict|t|2"
        assert self.db.query(f"""
            SELECT actor_type, actor_id, target_type, target_id,
                   metadata->>'previous_enabled', metadata->>'enabled', metadata->>'revision',
                   client_address, length(user_agent), previous_hash IS NULL
            FROM audit_log WHERE (org_id, project_id, action) = ('{ORG}', 1, 'project.model_processing.update')
            ORDER BY ((metadata->>'revision')::bigint)
        """).splitlines() == [
            f"user|{ADMIN}|project|1|true|false|1|192.0.2.10|1024|t",
            f"user|{OWNER_USER}|project|1|false|true|2|||f",
        ]
        print("PASS tenant and restricted-project reads, owner/admin CAS, privileges, and chained audit",
              flush=True)

    def reservations(self):
        self.meter.configure()
        for project, revision, purpose in ((1, 2, "chat.answer"), (2, 0, "structure.enrich")):
            first, second = self.db.race(
                settings_scope(project, update(project, revision, "false")),
                scoped(project, reserve(project, 100 + project, purpose=purpose)), API, WORKER,
            )
            assert (first, second) == ([f"updated|f|{revision + 1}"], "project_processing_disabled")
            assert self.meter.worker(project, reserve(project, 200 + project, 0, purpose=purpose)) == "guard_blocked"
        assert self.db.query("SELECT count(*) FROM llm_calls WHERE reserved_nusd > 0") == "0"

        # The reverse order is legal: an already admitted attempt can still settle.
        first, second = self.db.race(scoped(3, reserve(3, 300)), settings_scope(3, update(3, 0, "false")),
                                     WORKER, API)
        assert (first, second) == (["admitted"], "updated|f|1")
        assert self.meter.worker(3, reserve(3, 300)) == "duplicate"
        self.meter.worker(3, reserve(3, 300, 2), error="23505")
        assert self.meter.worker(3, reserve(3, 300, turn=1)) == "project_processing_disabled"
        assert self.meter.worker(3, finalize(3, 300)) == "finalized"
        assert self.meter.worker(3, finalize(3, 300)) == "duplicate"

        first, second = self.db.race(
            settings_scope(4, update(4, 0, "false")), settings_scope(4, update(4, 0, "false"), user=ADMIN),
            API, API,
        )
        assert (first, second) == (["updated|f|1"], "conflict|f|1")
        assert self.db.query("SELECT count(*) FROM audit_log WHERE project_id = 4") == "1"
        assert self.meter.worker(6, reserve(6, 400, purpose="chat.answer")) == "admitted"
        self.meter.worker(2, reserve(1, 401), error="42501")
        self.db.query(scoped(6, reserve(6, 401)), API, error="42501")

        deletion = f"SELECT public.deletion_append_request(5, '{UUID(int=600)}', '{{\"kind\":\"project\"}}')"
        first, second = self.db.race(settings_scope(5, deletion), scoped(5, reserve(5, 601)), WORKER, WORKER)
        assert (first, second) == (["1"], "project_processing_disabled")
        assert self.settings(5, read(5)) == ""
        self.settings(5, update(5, 0, "false"), error="42501")

        print("PASS serialized off transitions in chat and background, reverse ordering, CAS race, "
              "retry identities and deletion fence", flush=True)

    def rollback(self):
        owner = self.db.psql(OWNER, "bind_test")
        calls = self.db.query("SELECT count(*) FROM llm_calls")
        audit = self.db.query("SELECT count(*) FROM audit_log")
        migrations = ROOT / "db/migrations/postgres"
        subprocess.run([*owner, "-1", "-f", migrations / self.pair[1].filename], check=True, timeout=30)
        assert self.reserve_definition() == self.prior
        assert self.db.query("""
            SELECT to_regclass('project_model_processing') IS NULL
                AND to_regprocedure('project_model_processing_read(bigint)') IS NULL
                AND to_regprocedure('project_model_processing_set(bigint,bigint,boolean,inet,text)') IS NULL
        """) == "t"
        assert self.db.query("SELECT count(*) FROM llm_calls") == calls
        assert self.db.query("SELECT count(*) FROM audit_log") == audit
        assert self.meter.worker(1, reserve(1, 700)) == "admitted"
        subprocess.run([*owner, "-1", "-f", migrations / self.pair[0].filename], check=True, timeout=30)
        assert self.settings(1, read(1)) == "t|0"
        assert self.meter.worker(1, reserve(1, 701)) == "admitted"
        print("PASS migration replay, exact rollback of reservation definition and ACL, and reapply", flush=True)


if __name__ == "__main__":
    with TemporaryDirectory(prefix="bind-project-processing-") as work, METER["POSTGRES"](work) as postgres:
        print(postgres.run("postgres", "--version").strip(), flush=True)
        proof = Proof(postgres)
        proof.authority()
        proof.reservations()
        proof.rollback()
        proof.meter.budget_races()
        proof.meter.stale_and_tiers()
        proof.meter.breakers()
