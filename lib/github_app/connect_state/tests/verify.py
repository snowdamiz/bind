#!/usr/bin/env python3
"""Exercise the native GitHub connect state against migrated PostgreSQL."""

from concurrent.futures import ThreadPoolExecutor
from hashlib import sha256
import json
import os
from pathlib import Path
import re
import runpy
import subprocess
from tempfile import TemporaryDirectory

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[3]
AUTHORITY = runpy.run_path(str(ROOT / "db/tests/migrations/github_installation_authority/verify.py"))
MIGRATION = "20261127162533_github_pending_connect"
OWNER, VIEWER, ADMIN, ORG = (AUTHORITY[key] for key in ("OWNER", "VIEWER", "ADMIN", "ORG_A"))
INSTALLATION = AUTHORITY["INSTALL_A"]
REPO = AUTHORITY["OVERLAP"]
SESSION = "01" * 32
SESSION_TWO = "02" * 32
VIEWER_SESSION = "03" * 32
ADMIN_SESSION = "04" * 32


def digest(value):
    return sha256(bytes.fromhex(value)).hexdigest()


def seed_sessions(db):
    sessions = ((SESSION, OWNER), (SESSION_TWO, OWNER), (VIEWER_SESSION, VIEWER), (ADMIN_SESSION, ADMIN))
    values = ", ".join(f"(decode('{digest(token)}', 'hex'), '{actor}')" for token, actor in sessions)
    db.query(f"""
        GRANT SELECT, UPDATE (last_seen_at) ON public.sessions TO bind_api;
        INSERT INTO public.sessions (token_hash, user_id) VALUES {values};
    """)


def verify(db, driver):
    env = {**os.environ, "BIND_CONNECT_TEST_DB": db.url("bind_api", "bind_test")}

    def call(*args, token=SESSION, fail=None):
        result = subprocess.run([driver, *args], text=True, capture_output=True, timeout=10,
                                env={**env, "BIND_CONNECT_TEST_SESSION": token})
        if fail:
            assert result.returncode == 1 and fail in result.stderr, result
        else:
            assert result.returncode == 0, result
        return result.stdout.strip()

    def begin(project=1, token=SESSION):
        state = call("begin", str(project), ORG, token=token)
        assert re.fullmatch("[0-9a-f]{64}", state)
        return state

    def finish(state, ref="refs/heads/main", token=SESSION):
        repositories = json.dumps([dict(repo_id=str(REPO), default_ref=ref)])
        return call("finish", state, str(INSTALLATION), repositories, token=token)

    def picker():
        query = f"SELECT repo_id, default_ref FROM github_verified_repositories(1, {INSTALLATION})"
        return db.query(AUTHORITY["scope"](query), "bind_api")

    claimed = f"claimed 1 {ORG}"
    db.query("SELECT * FROM public.github_pending_connects", "bind_api", error="42501")
    db.query("SELECT public.github_lock_pending_connect(NULL, NULL, false)", "bind_api", error="42501")
    call("begin", "1", ORG, token=VIEWER_SESSION, fail="github_connect_scope_denied")
    call("begin", "2", ORG, fail="github_connect_scope_denied")
    call("claim", "invalid", fail="invalid_github_connect_credential")
    original = begin()
    assert db.query("""
        SELECT encode(state_hash, 'hex'), expires_at > clock_timestamp() + interval '9 minutes',
               expires_at <= clock_timestamp() + interval '10 minutes'
        FROM public.github_pending_connects
    """) == f"{digest(original)}|t|t"
    assert call("claim", original, token=SESSION_TWO) == "denied"
    assert call("claim", original, token=ADMIN_SESSION) == "denied"
    assert finish(original) == "denied"
    assert picker() == ""
    with ThreadPoolExecutor(max_workers=6) as claims:
        results = list(claims.map(lambda _: call("claim", original), range(6)))
    assert results.count(claimed) == 1 and results.count("denied") == 5, results
    print("PASS hashed nonce, exact session and project scope, and one claim across six processes", flush=True)

    newer = "42" * 32
    start_newer = AUTHORITY["scope"](f"""
        SELECT public.github_begin_pending_connect(1, decode('{digest(SESSION_TWO)}', 'hex'),
                                                   decode('{digest(newer)}', 'hex'))
    """)
    stale_subset = json.dumps([dict(repo_id=str(REPO), default_ref="refs/heads/obsolete")])
    finish_older = AUTHORITY["scope"](f"""
        SELECT public.github_finish_pending_connect(decode('{digest(SESSION)}', 'hex'),
            decode('{digest(original)}', 'hex'), {INSTALLATION}, '{stale_subset}')
    """)
    started, stale = db.race(start_newer, finish_older, "bind_api", "bind_api")
    assert started == ["t"] and stale == "f"
    assert call("claim", newer, token=SESSION_TWO) == claimed
    assert finish(newer, token=SESSION_TWO) == "recorded"
    assert finish(newer, token=SESSION_TWO) == "denied"
    assert picker() == f"{REPO}|refs/heads/main"

    rollback = begin()
    assert call("claim", rollback) == claimed
    call("finish", rollback, str(INSTALLATION), "{}", fail="expected a verified repository array")
    assert db.query("SELECT count(*) FROM public.github_pending_connects WHERE claimed") == "1"
    assert picker() == f"{REPO}|refs/heads/main"
    assert finish(rollback, "refs/heads/current") == "recorded"

    expired = begin()
    db.query("UPDATE public.github_pending_connects SET expires_at = clock_timestamp()")
    assert call("claim", expired) == "denied"
    expired = begin()
    assert call("claim", expired) == claimed
    db.query("UPDATE public.github_pending_connects SET expires_at = clock_timestamp()")
    assert finish(expired) == "denied"
    assert picker() == f"{REPO}|refs/heads/current"
    print("PASS supersession, exact verified subset, failed-write rollback and expiry at both boundaries", flush=True)

    revoked = begin(token=SESSION_TWO)
    assert call("claim", revoked, token=SESSION_TWO) == claimed
    db.query(f"DELETE FROM public.sessions WHERE token_hash = decode('{digest(SESSION_TWO)}', 'hex')")
    call("finish", revoked, str(INSTALLATION), "[]", token=SESSION_TWO, fail="unauthenticated")
    assert db.query(f"SELECT count(*) FROM public.github_pending_connects "
                    f"WHERE state_hash = decode('{digest(revoked)}', 'hex')") == "0"
    downgraded = begin()
    assert call("claim", downgraded) == claimed
    db.query(f"UPDATE public.memberships SET role = 'viewer' WHERE (org_id, user_id) = ('{ORG}', '{OWNER}')")
    assert finish(downgraded) == "denied"
    db.query(f"UPDATE public.memberships SET role = 'owner' WHERE (org_id, user_id) = ('{ORG}', '{OWNER}')")
    deleted = begin(project=3)
    assert call("claim", deleted) == f"claimed 3 {ORG}"
    db.query("INSERT INTO public.loader_raw_project_states (project_id, deleted) VALUES (3, true)")
    assert finish(deleted) == "denied"
    assert picker() == f"{REPO}|refs/heads/current"
    print("PASS logout, role changes and project deletion prevent callback publication", flush=True)


def main():
    with TemporaryDirectory(prefix="bind-github-pending-connect-") as scratch:
        work = Path(scratch)
        driver = work / "connect-state"
        subprocess.run([os.environ.get("MESHC", "meshc"), "build", HERE / "driver", "-o", driver],
                       check=True, timeout=120)
        with AUTHORITY["POSTGRES"](work) as db:
            runner, migrations = AUTHORITY["bootstrap"](db)
            current = [pair for pair in runner["postgres_pairs"]() if pair[0].filename == f"{MIGRATION}.up.sql"]
            assert len(current) == 1
            url = db.url("bind_migrator", "bind_test")
            runner["migrate_postgres"](url, migrations)
            baseline = AUTHORITY["schema"](db)
            runner["migrate_postgres"](url, migrations + current)
            seed_sessions(db)
            print(db.run("postgres", "--version").strip(), flush=True)
            verify(db, driver)
            down = ROOT / "db/migrations/postgres" / f"{MIGRATION}.down.sql"
            subprocess.run([*db.psql("bind_migrator", "bind_test"), "-1", "-f", down, "-c",
                            f"DELETE FROM bind_schema_migrations WHERE filename = '{MIGRATION}.up.sql'"],
                           check=True, timeout=15)
            db.query("REVOKE SELECT, UPDATE (last_seen_at) ON public.sessions FROM bind_api")
            assert AUTHORITY["schema"](db) == baseline
            runner["migrate_postgres"](url, migrations + current)
            assert db.query("SELECT count(*) FROM public.github_pending_connects") == "0"
            print("PASS migration down and reapply", flush=True)


if __name__ == "__main__":
    main()
