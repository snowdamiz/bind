#!/usr/bin/env python3
"""Exercise the terminal lifecycle boundary with disposable PostgreSQL and Mesh."""

import json
import os
from pathlib import Path
import runpy
import shutil
import subprocess
from tempfile import TemporaryDirectory


HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[3]
AUTH_DIR = ROOT / "db/tests/migrations/github_installation_authority"
AUTH = runpy.run_path(str(AUTH_DIR / "verify.py"))
MIGRATION = "20261127170000_github_installation_uninstall"
ORG_A = AUTH["ORG_A"]
ORG_B = AUTH["ORG_B"]
OWNER_B = AUTH["OTHER"]
OLD = AUTH["INSTALL_A"]
OTHER = AUTH["INSTALL_B"]
PAIR = AUTH["OVERLAP"]
PROOF_ONLY = AUTH["LEGACY"]
NEW = 721
UNKNOWN = 723
HISTORICAL = 724
SHA = "a" * 40
SHA_2 = "b" * 40
ORG_SCOPE = {1: (ORG_A, AUTH["OWNER"]), 2: (ORG_B, OWNER_B), 3: (ORG_A, AUTH["OWNER"])}
CODE = (
    "project_repositories", "repo_file_indexes", "callsites", "repo_snapshots", "index_blob_facts",
    "index_blob_parse_events", "chat_code_repo_heads", "chat_code_names", "chat_code_template_sites",
    "drift_report_pulls", "drift_reports", "drift_staged_specs", "drift_staged_spec_closures",
    "app_profiles", "app_profile_sources",
)
PROJECT_DATA = (
    "projects", "registry_event_types", "registry_templates", "registry_parser_specs",
    "dashboards", "dashboard_revisions", "deploys", "loader_hosted_release_authority",
)


def scope(sql, project=1):
    org, actor = ORG_SCOPE[project]
    return AUTH["scope"](sql, project=project, org=org, actor=actor)


def observe(installation, status):
    return f"SELECT public.github_observe_installation({installation}, '{status}')"


def tracks(installation, project=1, repo=PAIR):
    return scope(f"SELECT public.github_worker_tracks_branch({project}, {installation}, {repo}, 'refs/heads/main')", project)


def verified(project, installation, *repos):
    return scope(AUTH["record"](project, installation, *((repo, "refs/heads/main") for repo in repos)), project)


def link(project, installation, repo=PAIR):
    return scope(AUTH["link"](project, installation, repo), project)


def seed_code(db, p, repo, label):
    call = json.dumps([dict(site_id="18446744073709551615", line=1, end_line=1, column=1,
                            symbol="code", logger="info", sink_chain=["log"], recognized_by="bound",
                            kind="text", skeleton=[{"lit": label}], holes=[], payload_keys=[],
                            skeleton_hash="5", completeness="full", flags=[])])
    file_id = db.query(scope(f"""
        SELECT public.record_repo_file_index({p}, {repo}, 'source.ts', '{SHA}', decode('aa','hex'), 1, 'ts', '{call}')
    """, p), "bind_worker")
    db.query(scope(f"""
        INSERT INTO public.repo_snapshots VALUES ({p}, {repo}, '{SHA}', 1, ARRAY[{file_id}]::bigint[]);
        INSERT INTO public.index_blob_facts VALUES ({p}, {repo}, '{SHA}', 1, 'ts', 'facts', '{{"code":"{label}"}}');
        INSERT INTO public.index_blob_parse_events VALUES ({p}, {repo}, '{SHA}', 1, 'ts', '{SHA}', 'run', 1, 'started');
        INSERT INTO public.chat_code_repo_heads (project_id, repo_id, commit_sha, extractor_version, owner_name, repo_name)
            VALUES ({p}, {repo}, '{SHA}', 1, 'fixture', 'source');
        INSERT INTO public.chat_code_names VALUES ({p}, {repo}, {file_id}, 'callee', 'log', 1, 1);
        INSERT INTO public.chat_code_template_sites (project_id, template_id, repo_id, file_index_id, site_id)
            VALUES ({p}, 'tpl_Fixture', {repo}, {file_id}, 18446744073709551615);
        INSERT INTO public.app_profile_sources (project_id, repo_id, run_id, source_hash, evidence)
            VALUES ({p}, {repo}, gen_random_uuid(), repeat('e',64), '{label}');
        INSERT INTO public.app_profiles (project_id, repo_id, source_hash, profile)
            VALUES ({p}, {repo}, repeat('e',64),
                '{{"summary":"{label}","app_kind":"other","business_model":"unknown","primary_entities":[]}}');
        WITH report AS (
            INSERT INTO public.drift_reports (project_id, repo_id, pull_number, head_sha, base_sha, deletion_epoch, findings)
                VALUES ({p}, {repo}, 1, '{SHA}', '{SHA_2}', 0, '[]') RETURNING id
        ), pull AS (
            INSERT INTO public.drift_report_pulls
                SELECT {p}, {repo}, 1, gen_random_uuid(), '{SHA}', '{SHA_2}', 0, id FROM report
        ), draft AS (
            INSERT INTO public.drift_staged_specs
                (project_id, repo_id, pull_number, report_id, service_id, file_index_id, site_id, skeleton_hash, draft_source)
                SELECT {p}, {repo}, 1, id, 'service', {file_id}, 18446744073709551615, 5, '{label}' FROM report
        )
        INSERT INTO public.drift_staged_spec_closures SELECT {p}, {repo}, 1, id, 1 FROM report;
    """, p))


def seed_project_data(db):
    db.query(f"""
        INSERT INTO public.registry_event_types (project_id,id,name)
            SELECT id, 'evt_Fixture', 'fixture' FROM public.projects;
        INSERT INTO public.registry_templates (project_id,id,event_type_id,status,source,match_pattern)
            SELECT id, 'tpl_Fixture', 'evt_Fixture', 'active', '{{"kind":"callsite","path":"source.ts"}}',
                '{{"kind":"text"}}' FROM public.projects;
        INSERT INTO public.registry_parser_specs (project_id,template_id,event_type_id,version,spec)
            SELECT id, 'tpl_Fixture', 'evt_Fixture', 1, '{{"template":"tpl_Fixture","version":1,
                "origin":"user","status":"active","source":{{"valid_from_commit":"{SHA}"}},
                "match":{{}},"fields":[],"tests":[{{"input":"fixture log"}}]}}' FROM public.projects;
        INSERT INTO public.dashboards VALUES (1);
        INSERT INTO public.dashboard_revisions VALUES (1, 1, '{{"spec_version":1,"pages":[],"items":[]}}');
        INSERT INTO public.deploys (project_id, occurred_at, service, release, origin)
            VALUES (1, now(), 'service', 'release', 'first_release_record');
        INSERT INTO public.loader_hosted_project_policy VALUES (1, true, false);
        INSERT INTO public.loader_hosted_release_authority VALUES (1, 'service', 'release', '{{"tpl_Fixture":1}}');
    """)


def code_counts(db, project, repo):
    return db.query(" UNION ALL ".join(
        f"SELECT count(*) FROM public.{table} WHERE (project_id, repo_id) = ({project}, {repo})" for table in CODE
    )).splitlines()


def project_state(db):
    return [db.query(f"SELECT coalesce(jsonb_agg(to_jsonb(r) ORDER BY to_jsonb(r)), '[]') FROM public.{table} r")
            for table in PROJECT_DATA]


def build(scratch):
    package = scratch / "github_uninstall"
    shutil.copytree(HERE.parent, package, ignore=shutil.ignore_patterns("__pycache__", "verify.py"))
    binary = scratch / "uninstall-gate"
    subprocess.run([os.environ.get("MESHC", "meshc"), "build", package / "tests", "-o", binary],
                   check=True, timeout=120)
    return binary


def exercise(db, binary):
    def worker(sql, error=None):
        return db.query(sql, "bind_worker", error=error)

    def api(sql):
        return db.query(sql, "bind_api")

    def mesh(command, *args, error=None):
        result = subprocess.run([binary, command, *(str(arg) for arg in args)], capture_output=True, text=True,
                                env={**os.environ, "BIND_GITHUB_UNINSTALL_GATE_PG": db.url("bind_worker", "bind_test")},
                                timeout=20)
        if error:
            assert result.returncode and error in result.stdout, result
        else:
            assert result.returncode == 0, result
        return result.stdout.strip()

    assert mesh("record", HISTORICAL) == "legacy_revoked"
    assert mesh("list", HISTORICAL) == ""
    assert mesh("record", 0) == "invalid"
    assert mesh("record", UNKNOWN) == mesh("record", UNKNOWN) == "recorded"
    assert mesh("list", UNKNOWN) == ""
    for role in ("bind_api", "bind_gateway", "bind_worker_sandbox"):
        db.query(f"SELECT public.github_record_verified_uninstall({OLD})", role, error="42501")
        db.query(f"SELECT * FROM public.github_uninstall_checkout_targets({OLD})", role, error="42501")
        db.query(f"SELECT public.github_finish_uninstall_checkout({OLD}, '{ORG_A}', 1, {PAIR})", role, error="42501")
    worker("SELECT * FROM public.github_uninstall_targets", error="42501")
    worker(f"SELECT public.github_capture_uninstall({OLD}, '{ORG_A}')", error="42501")

    assert api(verified(1, OLD, PAIR, PROOF_ONLY)) == "t"
    assert api(verified(2, OTHER, PAIR)) == "t"
    assert api(verified(3, OLD, PAIR)) == "t"
    for project, installation in ((1, OLD), (2, OTHER)):
        assert api(link(project, installation)) == "t"

    seed_project_data(db)
    seed_code(db, 1, PAIR, "old")
    seed_code(db, 2, PAIR, "other")
    seed_code(db, 1, PROOF_ONLY, "legacy")
    db.query(f"""
        INSERT INTO public.services (project_id, service_id, repo_id, include_globs, exclude_globs)
        VALUES (1,'service',{PAIR},'{{src/**}}','{{src/test/**}}'), (2,'service',{PAIR},'{{src/**}}','{{}}'),
            (1,'legacy',{PROOF_ONLY},'{{legacy/**}}','{{}}');
        INSERT INTO public.releases VALUES (1,'service','release',{PAIR},'{SHA}'),
            (2,'service','release',{PAIR},'{SHA}'), (1,'legacy','release',{PROOF_ONLY},'{SHA}');
    """)
    retained = project_state(db)
    one_each = ["1"] * len(CODE)
    assert code_counts(db, 1, PAIR) == code_counts(db, 2, PAIR) == code_counts(db, 1, PROOF_ONLY) == one_each
    assert worker(tracks(OLD)) == "t"
    assert worker(observe(OLD, "suspended")) == "t"
    assert worker(tracks(OLD)) == "f"
    assert worker(tracks(OTHER, 2)) == "t"
    assert mesh("list", OLD) == ""
    assert code_counts(db, 1, PAIR) == one_each
    assert worker(observe(OLD, "active")) == "t"
    print("PASS real roles, legacy/unknown terminal receipts, suspension and overlapping tenant authority", flush=True)

    terminal = f"SELECT public.github_record_verified_uninstall({OLD})"
    update_release = scope(f"INSERT INTO public.releases VALUES (1,'service','late',{PAIR},'{SHA}')")
    first, second = db.race(update_release, f"BEGIN; {terminal}; ROLLBACK", "bind_worker", "bind_worker")
    assert first == [] and second == "recorded"
    assert mesh("list", OLD) == ""
    assert worker(tracks(OLD)) == "t"
    assert code_counts(db, 1, PAIR) == one_each

    # The terminal read waits for a competing real API link on the same installation.
    first, second = db.race(link(3, OLD), f"BEGIN; {terminal}; ROLLBACK", "bind_api", "bind_worker")
    assert first == ["t"] and second == "recorded"
    scoped_terminal = scope(f"{terminal}; SELECT current_setting('bind.project_id')", project=2)
    old_choice = scope(f"SELECT public.github_choose_repositories(3, {OLD}, ARRAY[{PAIR}], NULL, 'fixture') IS NULL",
                       project=3)
    first, second = db.race(scoped_terminal, old_choice, "bind_worker", "bind_api")
    assert first == ["recorded", "2"] and second == "t"
    expected_targets = f"{OLD}|{ORG_A}|1|{PAIR}|pending\n{OLD}|{ORG_A}|3|{PAIR}|pending"
    assert mesh("list", OLD) == expected_targets
    assert mesh("record", OLD) == "recorded"
    assert mesh("list", OLD) == expected_targets
    assert worker(observe(OLD, "active")) == "f"
    assert worker(observe(OLD, "suspended")) == "f"
    assert api(verified(1, OLD, PAIR)) == api(link(1, OLD)) == "f"
    assert worker(tracks(OLD)) == worker(tracks(OLD, 3)) == "f"
    assert worker(tracks(OTHER, 2)) == "t"
    worker(scope(f"INSERT INTO public.repo_snapshots VALUES (1,{PAIR},'{SHA}',1,'{{}}')"), error="23503")
    assert code_counts(db, 1, PAIR) == ["0"] * len(CODE)
    assert code_counts(db, 2, PAIR) == code_counts(db, 1, PROOF_ONLY) == one_each
    assert db.query("SELECT repo_id IS NULL AND commit_sha IS NULL FROM public.releases "
                    "WHERE project_id=1 AND service_id='service' ORDER BY release") == "t\nt"
    assert db.query("SELECT repo_id IS NULL, include_globs, exclude_globs FROM public.services "
                    "WHERE project_id=1 AND service_id='service'") == "t|{src/**}|{src/test/**}"
    assert db.query("SELECT count(*) FROM public.releases WHERE repo_id IS NOT NULL") == "2"
    assert project_state(db) == retained
    print("PASS atomic receipt rollback and replay, link-before-uninstall race, scoped cascade and retained project rows",
          flush=True)

    assert api(verified(1, NEW, PAIR)) == "t"
    assert api(link(1, NEW)) == "t"
    seed_code(db, 1, PAIR, "new")
    worker(scope(f"UPDATE public.services SET repo_id={PAIR} WHERE project_id=1 AND service_id='service'"))
    worker(scope(f"INSERT INTO public.releases VALUES (1,'service','release-v2',{PAIR},'{SHA_2}')"))
    worker(scope(f"UPDATE public.releases SET repo_id={PAIR}, commit_sha='{SHA_2}' "
                 "WHERE project_id=1 AND service_id='service' AND release='release'"), error="23514")
    assert worker(tracks(OLD)) == "f" and worker(tracks(NEW)) == "t"
    assert mesh("record", OLD) == "recorded"
    assert code_counts(db, 1, PAIR) == one_each

    assert mesh("remove", OLD, ORG_B, 2, PAIR) == "missing"
    assert mesh("remove", NEW, ORG_A, 1, PAIR) == "missing"
    key = f"{OLD}, '{ORG_A}', 1, {PAIR}"
    exact = (OLD, ORG_A, 1, PAIR)
    invoked = f"called {OLD}|{ORG_A}|1|{PAIR}"
    assert mesh("fail", *exact, error="fixture cleanup failed") == f"{invoked}\nfixture cleanup failed"
    assert mesh("list", OLD) == expected_targets
    lock = f"SELECT public.github_lock_uninstall_checkout({key})"
    finish = f"SELECT public.github_finish_uninstall_checkout({key})"
    assert worker(lock) == "pending"
    assert worker(finish) == "f"
    first, second = db.race(f"{lock}; {finish}", lock, "bind_worker", "bind_worker")
    assert first == ["pending", "t"] and second == "complete"
    assert mesh("remove", *exact) == "already_removed"
    assert project_state(db) == retained
    db.query("DELETE FROM public.projects WHERE id = 3")
    assert mesh("remove", OLD, ORG_A, 3, PAIR) == f"called {OLD}|{ORG_A}|3|{PAIR}\nremoved"
    assert mesh("remove", OLD, ORG_A, 3, PAIR) == "already_removed"
    assert mesh("list", OLD) == expected_targets.replace("pending", "complete")
    assert code_counts(db, 1, PAIR) == code_counts(db, 2, PAIR) == one_each
    print("PASS replacement link fencing, release tombstones, exact checkout targets after project deletion, "
          "retry and concurrent claim/ack",
          flush=True)


def main():
    with TemporaryDirectory(prefix="bind-github-uninstall-") as temp:
        scratch = Path(temp)
        binary = build(scratch)
        with AUTH["POSTGRES"](scratch) as db:
            runner, _ = AUTH["bootstrap"](db)
            role = "bind_migrator"
            url = db.url(role, "bind_test")
            pairs = [pair for pair in runner["postgres_pairs"]() if pair[0].filename <= f"{MIGRATION}.up.sql"]
            assert pairs[-1][0].filename == f"{MIGRATION}.up.sql"
            runner["migrate_postgres"](url, pairs[:-1])
            subprocess.run([*db.psql(role, "bind_test"), "-1", "-f", ROOT / "services/worker/indexing/schema.sql"],
                           check=True, timeout=15)
            assert db.query(observe(HISTORICAL, "revoked"), "bind_worker") == "t"
            baseline = AUTH["schema"](db)
            runner["migrate_postgres"](url, pairs)
            print(db.run("postgres", "--version").strip(), flush=True)
            exercise(db, binary)
            runner["migrate_postgres"](url, pairs)
            down = ROOT / "db/migrations/postgres" / f"{MIGRATION}.down.sql"
            db.query(down.read_text() +
                     f"DELETE FROM bind_schema_migrations WHERE filename='{MIGRATION}.up.sql';", role)
            assert AUTH["schema"](db) == baseline
            runner["migrate_postgres"](url, pairs)
            assert db.query("SELECT count(*) FROM public.github_uninstall_targets") == "0"
            assert db.query(tracks(OLD), "bind_worker") == "f"
            assert db.query(tracks(NEW), "bind_worker") == "t"
            print("PASS migration checksum replay, down schema equivalence and reapply", flush=True)


if __name__ == "__main__":
    main()
