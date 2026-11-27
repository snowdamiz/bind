#!/usr/bin/env python3
"""Verify the SQL and Mesh metering paths against an isolated, live PostgreSQL."""

import os
from pathlib import Path
import runpy
import subprocess
from tempfile import TemporaryDirectory
from uuid import UUID

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[3]
MIGRATION = "20261127002251_llm_metering"
PROJECT_MIGRATION = "20261127104444_project_model_processing"
POSTGRES = runpy.run_path(str(ROOT / "db/tests/migrations/loader_metadata/verify.py"))["Postgres"]
WORKER = "bind_worker"
OWNER = "bind_migrator"
API = "bind_api"
PURPOSE = "structure.enrich"
ORG = UUID(int=1)
OWNER_USER = UUID(int=10)


def scoped(project, sql):
    return f"SET LOCAL bind.project_id = '{project}'; {sql}"


def settings_scope(project, sql, *, org=ORG, user=OWNER_USER):
    return scoped(project, f"SET LOCAL bind.org_id = '{org}'; SET LOCAL bind.user_id = '{user}'; {sql}")


def reserve(project, run, cost=1, *, turn=0, purpose=PURPOSE, tier="fast"):
    return (
        f"SELECT decision FROM public.llm_reserve({project}, '{UUID(int=run)}', {turn}, "
        f"'{purpose}', '{tier}', 'fixture/model', 1, {cost})"
    )


def finalize(project, run, cost=0, *, status="ok", http=200):
    return (
        f"SELECT public.llm_finalize({project}, '{UUID(int=run)}', 0, '{status}', {cost}, "
        f"'fixture/us', {http}, 0, 0, 0, 0, 10, 'stop')"
    )


class Gate:
    def __init__(self, db):
        self.db = db

    def worker(self, project, sql, error=None):
        return self.db.query(scoped(project, sql), WORKER, error=error)

    def configure(self, *, global_cap=100_000, project_cap=10_000, purpose_cap=50_000):
        self.db.query("TRUNCATE llm_calls, llm_purged_spend RESTART IDENTITY")
        self.db.query(f"""
            UPDATE llm_controls SET daily_limit_nusd = {global_cap}, default_project_daily_nusd = {project_cap},
                paused = false, halt_reason = NULL, halted_at = NULL, retry_after = NULL,
                probe_call_id = NULL, probe_until = NULL, sample_after_id = 0;
            INSERT INTO llm_purpose_limits VALUES
                ('{PURPOSE}', {purpose_cap}), ('structure.repair', {purpose_cap}), ('chat.answer', {purpose_cap})
            ON CONFLICT (purpose) DO UPDATE SET daily_limit_nusd = excluded.daily_limit_nusd;
        """, OWNER)

    def initialize(self, through=MIGRATION):
        roles = (OWNER, API, WORKER, "bind_gateway", "bind_loader", "bind_worker_sandbox",
                 "bind_load_dispatcher", "ops_agent")
        for role in roles:
            self.db.query(f"CREATE ROLE {role} LOGIN NOBYPASSRLS", database="postgres")
        self.db.query("CREATE DATABASE bind_test OWNER bind_migrator", database="postgres")
        os.environ["PATH"] = os.pathsep.join((str(self.db.bin), os.environ["PATH"]))
        migrate = runpy.run_path(str(ROOT / "scripts/migrate"))
        pairs = [pair for pair in migrate["postgres_pairs"]() if pair[0].filename <= f"{through}.up.sql"]
        url = self.db.url(OWNER, "bind_test")
        migrate["migrate_postgres"](url, pairs)
        migrate["migrate_postgres"](url, pairs)
        self.pair = pairs[-1]
        self.db.query(f"""
            INSERT INTO organizations (id, slug, name) VALUES ('{ORG}', 'metered', 'Metered');
            INSERT INTO projects (org_id, slug, name)
            SELECT id, 'project-' || n, 'Project ' || n
            FROM organizations CROSS JOIN generate_series(1, 5) AS n;
            INSERT INTO users (id) VALUES ('{OWNER_USER}');
            INSERT INTO memberships (org_id, user_id, role) VALUES ('{ORG}', '{OWNER_USER}', 'owner');
        """)
        assert self.worker(1, reserve(1, 1)) == "unconfigured"
        assert self.worker(1, reserve(1, 2, 0)) == "guard_blocked"
        assert self.worker(1, reserve(1, 2, 0)) == "duplicate"
        assert self.db.query("SELECT count(*) FROM llm_calls") == "1"

    def mesh_and_reads(self):
        self.configure()
        self.db.query(scoped(5, "INSERT INTO llm_project_limits VALUES (5, 'background', 10)"), OWNER)
        subprocess.run(
            [os.environ.get("MESHC_BIN", "meshc"), "test", HERE.parent],
            env={**os.environ, "BIND_LLM_TEST_DATABASE_URL": self.db.url(WORKER, "bind_test")},
            check=True, timeout=120,
        )
        summary = (
            "SELECT call_count, guard_blocked_count, uncertain_count, "
            "recorded_cost_nusd, recorded_cost_usd, budget_cost_nusd FROM llm_daily_usage"
        )
        assert self.db.query(scoped(5, summary), API) == "2|1|1|3|0.000000003|10"
        assert self.db.query(scoped(4, summary), API) == ""
        assert self.db.query(summary, API) == ""
        details = """
            SELECT status, cost_nusd, cost_uncertain, budget_cost_nusd, prompt_tokens, cached_tokens,
                completion_tokens, reasoning_tokens, provider, http_status
            FROM llm_call_details ORDER BY id
        """
        assert self.db.query(scoped(5, details), API).splitlines() == [
            "ok|3|f|3|100|20|40|10|fixture/us|200",
            "timeout||t|7|0|0|0|0||",
            "guard_blocked|0|f|0|0|0|0|0||",
        ]
        assert self.db.query(scoped(4, "SELECT count(*) FROM llm_calls"), API) == "0"
        self.worker(4, reserve(5, 7), error="42501")
        self.worker(4, finalize(5, 7), error="42501")
        self.db.query(reserve(5, 7), WORKER, error="42501")
        self.db.query(f"BEGIN ISOLATION LEVEL REPEATABLE READ; {scoped(5, reserve(5, 7))}",
                      WORKER, error="25001")
        self.db.query(scoped(5, "UPDATE llm_calls SET cost_nusd = 0"), WORKER, error="42501")
        self.db.query(scoped(5, reserve(5, 7)), API, error="42501")
        self.db.query("SELECT * FROM llm_controls", WORKER, error="42501")
        for role in ("ops_agent", "bind_gateway", "bind_loader", "bind_worker_sandbox", "bind_load_dispatcher"):
            self.db.query(scoped(5, summary), role, error="42501")
            self.db.query(scoped(5, reserve(5, 7)), role, error="42501")
        print("PASS Mesh reserve/finalize, exact admin cost, guard row, forced project RLS and least privilege",
              flush=True)

    def budget_races(self):
        scenarios = (
            ("project_budget", 100, 10, 100, 1),
            ("purpose_budget", 100, 100, 10, 2),
            ("global_budget", 10, 100, 100, 2),
        )
        for expected, global_cap, project_cap, purpose_cap, second_project in scenarios:
            self.configure(global_cap=global_cap, project_cap=project_cap, purpose_cap=purpose_cap)
            second_purpose = "structure.repair" if expected == "global_budget" else PURPOSE
            first, second = self.db.race(
                scoped(1, reserve(1, 11, 6)),
                scoped(second_project, reserve(second_project, 12, 5, purpose=second_purpose)),
                WORKER, WORKER,
            )
            assert (first, second) == (["admitted"], expected), (first, second)
            assert self.db.query("SELECT count(*), sum(budget_cost_nusd) FROM llm_calls") == "1|6"
            assert self.worker(1, reserve(1, 13, 4)) == "admitted"
            assert self.worker(second_project, reserve(second_project, 14, 1)) == expected

        # One receipt can be returned as admitted even when identical attempts contend.
        self.configure()
        request = scoped(1, reserve(1, 21))
        assert self.db.race(request, request, WORKER, WORKER) == (["admitted"], "duplicate")
        self.worker(1, reserve(1, 21, 2), error="23505")
        settled = scoped(1, finalize(1, 21))
        assert self.db.race(settled, settled, WORKER, WORKER) == (["finalized"], "duplicate")

        maximum = 2**63 - 1
        self.configure(global_cap=maximum, project_cap=maximum, purpose_cap=maximum)
        assert self.worker(1, reserve(1, 31, maximum)) == "admitted"
        assert self.worker(1, reserve(1, 32)) == "global_budget"
        print("PASS committed contention across project, purpose, global, identical attempts and finalizers",
              flush=True)

    def stale_and_tiers(self):
        self.configure(project_cap=10)
        assert self.worker(1, reserve(1, 101, 10)) == "admitted"
        self.db.query("""
            UPDATE llm_calls SET dispatch_before = clock_timestamp() - interval '151 seconds',
                uncertain_after = clock_timestamp() - interval '1 second'
        """)
        assert self.db.query(scoped(1, "SELECT status, cost_uncertain, budget_cost_nusd FROM llm_call_details"),
                             API) == "uncertain|t|10"
        assert self.worker(1, reserve(1, 101, 10)) == "duplicate"
        assert self.worker(1, reserve(1, 102)) == "project_budget"
        assert self.worker(1, finalize(1, 101, 2)) == "finalized"
        assert self.worker(1, finalize(1, 101, 2)) == "duplicate"
        assert self.worker(1, finalize(1, 101, 1)) == "conflict"
        assert self.worker(1, reserve(1, 102, 8)) == "admitted"

        self.configure()
        tier_batch = """
            SELECT count(*) FILTER (WHERE decision = 'admitted') FROM generate_series(1, {count}) AS n
            CROSS JOIN LATERAL public.llm_reserve(1, lpad((n + {offset})::text, 32, '0')::uuid,
                0, 'structure.enrich', '{tier}', 'fixture/model', 1, 1)
        """
        assert self.worker(1, tier_batch.format(count=500, offset=0, tier="fast")) == "500"
        assert self.worker(1, reserve(1, 1000)) == "tier_budget"
        assert self.worker(1, tier_batch.format(count=20, offset=2000, tier="strong")) == "20"
        assert self.worker(1, reserve(1, 1000, tier="strong")) == "tier_budget"
        first_strong = UUID("00000000000000000000000000002001").int
        assert self.worker(1, reserve(1, first_strong, tier="strong", turn=1)) == "admitted"
        self.db.query("UPDATE llm_calls SET started_at = started_at - interval '24 hours'")
        assert self.worker(1, reserve(1, 1000)) == "admitted"
        print("PASS safe stale and final replay, UTC budget reset, 500 fast calls and 20 distinct strong runs",
              flush=True)

    def breakers(self):
        for status in (402, 403, 404, 429):
            self.configure()
            assert self.worker(1, reserve(1, 201)) == "admitted"
            failure = finalize(1, 201, "NULL", status="provider_error", http=status)
            assert self.worker(1, failure) == "finalized"
            assert self.worker(1, failure) == "duplicate"
            assert self.worker(2, reserve(2, 202)) == ("admitted" if status == 429 else "breaker_open")
            expected = "breaker_open" if status in (403, 404) else "admitted"
            assert self.worker(2, reserve(2, 203, purpose="chat.answer")) == expected
            if status != 429:
                self.db.query("UPDATE llm_controls SET halt_reason = NULL, halted_at = NULL", OWNER)
                assert self.worker(2, reserve(2, 202)) == "admitted"
                assert self.worker(1, failure) == "duplicate"
                assert self.worker(2, reserve(2, 204)) == "admitted"

        self.configure()
        self.db.query("UPDATE llm_controls SET paused = true WHERE lane = 'background'", OWNER)
        assert self.worker(1, reserve(1, 211)) == "breaker_open"
        assert self.worker(1, reserve(1, 212, purpose="chat.answer")) == "admitted"
        self.db.query("UPDATE llm_controls SET paused = false WHERE lane = 'background'", OWNER)
        assert self.worker(1, reserve(1, 211)) == "admitted"
        assert self.worker(1, finalize(1, 211, 2)) == "finalized"
        assert self.worker(1, reserve(1, 213)) == "breaker_open"
        assert self.db.query(scoped(1, "SELECT cost_nusd FROM llm_calls WHERE cost_nusd > 0"), API) == "2"
        assert self.db.query("SELECT halt_reason FROM llm_controls WHERE lane = 'background'", OWNER) == "cost_overrun"

        self.configure()
        for run in range(301, 321):
            assert self.worker(1, reserve(1, run)) == "admitted"
            # Last twenty settled requests have ten failures before the next observation.
            result = finalize(1, run, status="timeout", http="NULL") if run > 310 else finalize(1, run)
            assert self.worker(1, result) == "finalized"
        assert self.worker(1, reserve(1, 321)) == "admitted"
        assert self.worker(1, finalize(1, 321, status="timeout", http="NULL")) == "finalized"
        assert self.worker(1, reserve(1, 322)) == "breaker_open"
        assert self.db.query("""
            SELECT retry_after > clock_timestamp() + interval '55 seconds'
                AND retry_after <= clock_timestamp() + interval '60 seconds'
            FROM llm_controls WHERE lane = 'background'
        """, OWNER) == "t"
        assert self.worker(1, reserve(1, 323, purpose="chat.answer")) == "admitted"

        self.db.query("UPDATE llm_controls SET retry_after = clock_timestamp() - interval '1 second' "
                      "WHERE lane = 'background'", OWNER)
        assert self.db.race(scoped(1, reserve(1, 324)), scoped(2, reserve(2, 325)), WORKER, WORKER) == (
            ["admitted"], "breaker_open"
        )
        self.db.query("UPDATE llm_controls SET probe_until = clock_timestamp() - interval '1 second' "
                      "WHERE lane = 'background'", OWNER)
        assert self.worker(1, finalize(1, 324)) == "finalized"
        assert self.worker(1, reserve(1, 326)) == "breaker_open"
        self.db.query("UPDATE llm_controls SET retry_after = clock_timestamp() - interval '1 second' "
                      "WHERE lane = 'background'", OWNER)
        assert self.worker(2, reserve(2, 325)) == "admitted"
        assert self.worker(2, finalize(2, 325)) == "finalized"
        assert self.worker(1, reserve(1, 326)) == "admitted"

        self.configure()
        assert self.worker(1, reserve(1, 401, 168)) == "admitted"
        assert self.worker(1, finalize(1, 401, 168)) == "finalized"
        self.db.query("UPDATE llm_calls SET started_at = clock_timestamp() - interval '2 hours' "
                      f"WHERE run_id = '{UUID(int=401)}'")
        assert self.worker(1, reserve(1, 402, 5)) == "admitted"
        assert self.worker(1, finalize(1, 402, 5)) == "finalized"
        assert self.worker(1, reserve(1, 403)) == "admitted"
        assert self.worker(1, finalize(1, 403, 1)) == "finalized"
        assert self.worker(1, reserve(1, 404)) == "spend_spike"
        assert self.worker(1, reserve(1, 405, purpose="chat.answer")) == "admitted"
        print("PASS routing, credits, manual pause, overrun, spend spike, 60-second failure breaker "
              "and one fenced probe", flush=True)

    def project_purge(self):
        self.configure(global_cap=10, purpose_cap=8)
        assert self.worker(2, reserve(2, 501, 8)) == "admitted"
        self.db.query("DELETE FROM projects WHERE id = 2")
        assert self.db.query(scoped(2, "SELECT count(*) FROM llm_call_details"), API) == "0"
        assert self.worker(1, reserve(1, 502)) == "purpose_budget"
        assert self.worker(1, reserve(1, 503, 2, purpose="structure.repair")) == "admitted"
        assert self.worker(1, reserve(1, 504)) == "global_budget"
        for role in (API, WORKER, "ops_agent"):
            self.db.query("SELECT * FROM llm_purged_spend", role, error="42501")
        self.configure()
        assert self.worker(3, reserve(3, 505, 168)) == "admitted"
        assert self.worker(3, finalize(3, 505, 168)) == "finalized"
        self.db.query("UPDATE llm_calls SET started_at = clock_timestamp() - interval '2 hours'")
        self.db.query("DELETE FROM projects WHERE id = 3")
        assert self.worker(1, reserve(1, 506, 6)) == "admitted"
        assert self.worker(1, finalize(1, 506, 6)) == "finalized"
        assert self.worker(1, reserve(1, 507)) == "spend_spike"
        print("PASS project purge removes call details and preserves shared budgets and spend history", flush=True)

    def rollback(self):
        owner = self.db.psql(OWNER, "bind_test")
        migrations = ROOT / "db/migrations/postgres"
        subprocess.run([*owner, "-1", "-f", migrations / self.pair[1].filename], check=True, timeout=30)
        assert self.db.query("""
            SELECT to_regclass('llm_calls') IS NULL AND to_regclass('llm_daily_usage') IS NULL
                AND to_regclass('llm_purged_spend') IS NULL AND to_regprocedure('llm_lock_meter()') IS NULL
        """) == "t"
        subprocess.run([*owner, "-1", "-f", migrations / self.pair[0].filename], check=True, timeout=30)
        assert self.worker(1, reserve(1, 1)) == "unconfigured"
        print("PASS migration replay, down and reapply with spend disabled by default", flush=True)


if __name__ == "__main__":
    with TemporaryDirectory(prefix="bind-llm-metering-") as work, POSTGRES(work) as postgres:
        print(postgres.run("postgres", "--version").strip(), flush=True)
        gate = Gate(postgres)
        gate.initialize()
        gate.mesh_and_reads()
        gate.budget_races()
        gate.stale_and_tiers()
        gate.breakers()
        gate.project_purge()
        gate.rollback()
