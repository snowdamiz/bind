#!/usr/bin/env python3
"""Run the compiled repo.sync authority and snapshot write on disposable PostgreSQL."""

from contextlib import contextmanager
import json
import os
from pathlib import Path
import runpy
import select
import subprocess
from tempfile import TemporaryDirectory
import time


HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[3]
DATABASE = runpy.run_path(str(ROOT / "db/tests/migrations/event_visibility/verify.py"))
MIGRATION = "20261127164823_repo_sync_authority"
WORKER = "bind_worker"
API = "bind_api"
ORG = "00000000-0000-0000-0000-000000000001"
OTHER_ORG = "00000000-0000-0000-0000-000000000002"
ACTOR = "00000000-0000-0000-0000-000000000003"
INSTALL = 9007199254740993
REPO = 9223372036854775807
LEGACY = REPO - 1
PROJECT = 4294967295
MAIN = "refs/heads/main"
RELEASE = "refs/heads/Release/v2"
STABLE = "refs/heads/stable"
PUSH = dict(installation_id=INSTALL, repository_id=REPO, ref="refs/heads/old", head_sha="0" * 40)
LINK = dict(installation_id=INSTALL, repository_id=REPO, project_id=PROJECT, ref=STABLE)


def scoped(sql, project=1, org=ORG):
    return (f"SET LOCAL bind.org_id = '{org}'; SET LOCAL bind.project_id = '{project}'; "
            f"SET LOCAL bind.user_id = '{ACTOR}'; {sql}")


def unlink():
    return f"public.github_unlink_repository(1, {REPO})"


def link(releases=(MAIN, RELEASE, RELEASE)):
    refs = "ARRAY[" + ", ".join(map(DATABASE["sql_text"], releases)) + "]::text[]" if releases else "'{}'"
    return f"public.github_link_repository(1, {INSTALL}, {REPO}, {refs})"


def proof(project=1, ref=MAIN, name="team/repo", installation=INSTALL):
    entries = [dict(repo_id=str(REPO), default_ref=ref, full_name=name, private=True)]
    return f"public.github_record_verified_installation({project}, {installation}, {DATABASE['payload'](entries)})"


def observe(status):
    return f"public.github_observe_installation({INSTALL}, '{status}')"


def presence(value):
    return f"public.github_observe_repository({INSTALL}, {REPO}, {str(value).lower()})"


def bootstrap(db):
    runner, _ = DATABASE["bootstrap"](db, through="20261127163353_github_repository_choice")
    db.query(f"""
        INSERT INTO public.projects (id, org_id, slug, name) OVERRIDING SYSTEM VALUE
            VALUES ({PROJECT}, '{ORG}', 'max', 'Max');
        INSERT INTO public.users (id) VALUES ('{ACTOR}');
        INSERT INTO public.memberships (org_id, user_id, role)
            VALUES ('{ORG}', '{ACTOR}', 'owner'), ('{OTHER_ORG}', '{ACTOR}', 'owner');
        INSERT INTO public.project_repositories (project_id, repo_id) VALUES (1, {LEGACY}), (2, {REPO});
    """)
    assert db.query(scoped(f"SELECT {proof()}; SELECT {link()}"), API) == "t\nt"
    assert db.query(scoped(f"SELECT {proof(PROJECT, STABLE, None)}", PROJECT), API) == "t"
    assert db.query(scoped(f"""
        SELECT public.github_choose_repositories({PROJECT}, {INSTALL}, ARRAY[{REPO}]::bigint[], NULL, NULL)
            IS NOT NULL
    """, PROJECT), API) == "t"
    assert db.query(scoped(f"SELECT {proof(2)}", 2, OTHER_ORG), API) == "f"
    assert db.query(scoped(f"SELECT {proof(2, name='other/repo', installation=INSTALL - 1)}; "
                           f"SELECT public.github_link_repository(2, {INSTALL - 1}, {REPO})",
                           2, OTHER_ORG), API) == "t\nt"
    url = db.url("bind_migrator", "bind_test")
    pairs = [pair for pair in runner["postgres_pairs"]() if pair[0].filename <= MIGRATION + ".up.sql"]
    for _ in range(2):
        runner["migrate_postgres"](url, pairs)
    return pairs[-1]


@contextmanager
def process(args, env=None):
    with subprocess.Popen(args, env=env, text=True, stdin=subprocess.PIPE,
                          stdout=subprocess.PIPE, stderr=subprocess.PIPE) as proc:
        try:
            yield proc
        finally:
            if proc.poll() is None:
                proc.kill()


def write(proc, text):
    proc.stdin.write(text)
    proc.stdin.flush()


def expect_lock_marker(proc):
    assert select.select([proc.stdout], [], [], 5)[0], "session did not acquire locks"
    assert proc.stdout.readline().strip() == "locked", "session failed before acquiring locks"


def finish(proc, text=None):
    out, err = proc.communicate(text, timeout=8)
    assert proc.returncode == 0 and not err, (proc.returncode, out, err)
    return out.strip()


class Gate:
    def __init__(self, db, binary):
        self.db = db
        self.binary = binary
        self.env = {**os.environ, "FIXTURE_DB": db.url(WORKER, "bind_test")}

    def call(self, args, *, error=None):
        result = subprocess.run(args, env=self.env, text=True, capture_output=True, timeout=10)
        if error is not None:
            assert result.returncode == 1 and error in result.stderr, result
            return None
        assert result.returncode == 0, result
        return result.stdout.strip()

    def resolve(self, args=PUSH, *, limit=128, cursor=None, error=None):
        wire = json.dumps(args) if isinstance(args, dict) else args
        params = [self.binary, "resolve", wire, str(limit)]
        if cursor:
            params += [str(cursor["project_id"]), cursor["git_ref"]]
        result = self.call(params, error=error)
        return json.loads(result) if result is not None else None

    def target(self, ref=MAIN, project=1):
        return next(row for row in self.resolve() if (row["project_id"], row["git_ref"]) == (project, ref))

    def publish_args(self, target, sha, mode="commit", scoped_org=None):
        return [self.binary, "publish", json.dumps(target), scoped_org or target["org_id"], sha * 40, mode]

    def publish(self, target, sha, *, mode="commit", scoped_org=None, error=None):
        return self.call(self.publish_args(target, sha, mode, scoped_org), error=error)

    def wait_for_block(self, proc, match):
        deadline = time.monotonic() + 5
        while time.monotonic() < deadline:
            if self.db.query(f"""SELECT EXISTS (SELECT FROM pg_stat_activity
                    WHERE ({match}) AND cardinality(pg_blocking_pids(pid)) > 0)""") == "t":
                return
            assert proc.poll() is None, "concurrent transaction returned before waiting"
            time.sleep(0.02)
        raise AssertionError("concurrent transaction never waited on PostgreSQL locks")

    def mutation_first(self, sql, role, target, sha):
        with process(self.db.psql(role, "bind_test")) as writer:
            write(writer, f"BEGIN;\n{sql};\n\\echo locked\n")
            expect_lock_marker(writer)
            with process(self.publish_args(target, sha), self.env) as publisher:
                self.wait_for_block(publisher, "usename = 'bind_worker' AND query LIKE '%github_lock_repo_sync_target(%'")
                finish(writer, "COMMIT;\n\\q\n")
                assert finish(publisher) == "denied"

    def publication_first(self, target, sha, sql, role):
        with process(self.publish_args(target, sha, "hold"), self.env) as publisher:
            expect_lock_marker(publisher)
            with process([*self.db.psql(role, "bind_test"), "-c", sql],
                         {**os.environ, "PGAPPNAME": "bind-repo-sync-mutation"}) as writer:
                self.wait_for_block(writer, "application_name = 'bind-repo-sync-mutation'")
                assert finish(publisher, "continue\n") == "published"
                assert finish(writer) == "t"


def assert_publication(db, sha, project=None):
    expected = "" if project is None else f"{project}|{REPO}"
    assert db.query(f"SELECT project_id, repo_id FROM public.repo_snapshots WHERE commit_sha = '{sha * 40}'") == expected


def verify_targets(gate):
    targets = gate.resolve()
    assert [(t["project_id"], t["git_ref"], t["is_default"], t["is_release"], t["metadata"]) for t in targets] == [
        (1, RELEASE, False, True, {"name": "team/repo"}),
        (1, MAIN, True, True, {"name": "team/repo"}),
        (PROJECT, STABLE, True, False, {}),
    ]
    for target in targets:
        assert (target["installation_id"], target["repository_id"], target["org_id"]) == (INSTALL, REPO, ORG)
    assert gate.resolve(dict(PUSH, ref=STABLE, head_sha="a" * 40)) == targets
    assert gate.resolve(LINK) == targets[-1:]
    assert gate.resolve(dict(LINK, ref=MAIN)) == []
    assert gate.resolve(dict(LINK, project_id=2, ref=MAIN)) == []
    neighbor = gate.resolve(dict(PUSH, installation_id=INSTALL - 1))
    assert [(row["project_id"], row["org_id"], row["installation_id"]) for row in neighbor] == [
        (2, OTHER_ORG, INSTALL - 1)
    ]
    assert gate.resolve(dict(PUSH, installation_id=INSTALL - 2)) == []
    assert gate.resolve(dict(PUSH, repository_id=LEGACY)) == []
    assert gate.resolve(limit=1) == targets[:1]
    assert gate.resolve(limit=1, cursor=targets[0]) == targets[1:2]
    assert gate.resolve(limit=1, cursor=targets[1]) == targets[2:]
    assert gate.resolve(limit=1, cursor=targets[2]) == []
    gate.resolve(dict(PUSH, repository_id=2**63), error="expected Int")
    gate.resolve(dict(PUSH, installation_id=float(INSTALL)), error="positive integer")
    gate.resolve(dict(PUSH, project_id=None), error="invalid repo.sync selection")
    gate.resolve(dict(LINK, project_id=None), error="expected Int")
    gate.resolve(limit=0, error="page size")
    print("PASS two linked projects, exact bigint, keyset pages, exact explicit ref, legacy and cross-tenant exclusion")


def verify_changes(db, gate):
    original = gate.target()
    assert gate.publish(original, "a", scoped_org=OTHER_ORG) == "denied"
    assert gate.publish(dict(original, org_id=OTHER_ORG), "a") == "denied"
    assert gate.publish(dict(original, git_ref="refs/heads/Main"), "a") == "denied"
    assert gate.publish(dict(original, git_ref=RELEASE), "a") == "denied"
    assert gate.publish(dict(original, project_id=PROJECT, git_ref=STABLE), "a") == "denied"
    gate.publish(original, "a", mode="rollback", error="fixture rollback")
    assert_publication(db, "a")
    assert gate.publish(original, "a") == "published"
    assert_publication(db, "a", 1)

    assert db.query(scoped(f"SELECT {proof()}; SELECT {link()}"), API) == "t\nt"
    assert original == gate.target()
    release = gate.target(RELEASE)
    assert db.query(scoped(f"SELECT {link((MAIN,))}"), API) == "t"
    assert gate.publish(release, "b") == gate.publish(original, "b") == "denied"
    assert db.query(scoped(f"SELECT {link()}"), API) == "t"
    assert gate.publish(release, "b") == "denied"
    before_default_move = gate.target()
    assert db.query(scoped(f"SELECT {proof(ref=STABLE)}"), API) == "t"
    assert gate.target(MAIN)["is_default"] is False
    assert gate.publish(before_default_move, "b") == "denied"
    assert db.query(scoped(f"SELECT {proof()}"), API) == "t"

    before_unlink = gate.target()
    gate.publication_first(before_unlink, "b", scoped(f"SELECT {unlink()}"), API)
    assert_publication(db, "b", 1)
    assert all(row["project_id"] == PROJECT for row in gate.resolve())
    assert db.query(scoped(f"SELECT {link()}"), API) == "t"
    assert gate.publish(before_unlink, "c") == "denied"

    before_suspend = gate.target()
    assert db.query(f"SELECT {observe('suspended')}", WORKER) == "t"
    assert gate.resolve() == []
    assert db.query(f"SELECT {observe('active')}", WORKER) == "t"
    assert gate.publish(before_suspend, "c") == "denied"
    gate.mutation_first(f"DO $$ BEGIN PERFORM {observe('suspended')}; PERFORM {observe('active')}; END $$",
                        WORKER, gate.target(), "c")
    assert_publication(db, "c")

    before_remove = gate.target()
    assert db.query(f"SELECT {presence(False)}", WORKER) == "t"
    assert gate.resolve() == []
    assert db.query(f"SELECT {presence(True)}", WORKER) == "t"
    assert gate.resolve() == []
    assert db.query(scoped(f"SELECT {proof()}; SELECT {link()}"), API) == "t\nt"
    assert db.query(scoped(f"SELECT {proof(PROJECT, STABLE, None)}; "
                           f"SELECT public.github_link_repository({PROJECT}, {INSTALL}, {REPO})",
                           PROJECT), API) == "t\nt"
    assert gate.publish(before_remove, "c") == "denied"
    print("PASS real snapshot rollback, no-op refresh, stale branch changes, unlink/relink and suspend/resume ABA, removal")


def verify_deletion_and_revoke(db, gate):
    far_project = gate.target(STABLE, PROJECT)
    assert gate.publish(far_project, "e") == "published"
    assert_publication(db, "e", PROJECT)
    deletion = (f"public.deletion_append_request({PROJECT}, '10000000-0000-0000-0000-000000000001', "
                """'{"kind":"project"}')""")
    gate.mutation_first(scoped(f"DO $$ BEGIN PERFORM {deletion}; END $$", PROJECT), WORKER, far_project, "d")
    assert_publication(db, "d")
    assert gate.resolve(LINK) == []
    assert gate.publish(far_project, "d") == "denied"

    original = gate.target()
    db.query(f"INSERT INTO public.github_organization_tombstones (org_id) VALUES ('{ORG}')")
    assert gate.resolve() == []
    assert gate.publish(original, "d") == "denied"
    db.query(f"DELETE FROM public.github_organization_tombstones WHERE org_id = '{ORG}'")
    gate.mutation_first(f"DO $$ BEGIN PERFORM {observe('revoked')}; END $$", WORKER, original, "d")
    assert db.query(f"SELECT {observe('active')}", WORKER) == "f"
    assert gate.resolve() == []
    assert gate.publish(original, "d") == "denied"
    assert_publication(db, "d")
    print("PASS deletion race, project and organization tombstones, and terminal revocation")


def verify_down(db, pair):
    _, down = pair
    db.query(down.sql.decode(), "bind_migrator")
    db.query(f"SELECT * FROM public.github_repo_sync_targets({INSTALL}, {REPO}, NULL, NULL, 0, '', 1)",
             WORKER, error="42883")
    assert db.query(f"SELECT status FROM public.github_installations WHERE installation_id = {INSTALL}") == "revoked"
    assert db.query("SELECT count(*) FROM public.project_repositories") == "4"
    assert_publication(db, "b", 1)
    print("PASS down migration removes the added authority and preserves existing linkage data")


def main():
    with TemporaryDirectory(prefix="bind-repo-sync-") as directory:
        work = Path(directory)
        binary = work / "gate"
        subprocess.run([os.environ.get("MESHC", "meshc"), "build", HERE / "driver", "-o", binary],
                       check=True, timeout=120)
        with DATABASE["POSTGRES"](work) as db:
            pair = bootstrap(db)
            gate = Gate(db, binary)
            read = f"SELECT * FROM public.github_repo_sync_targets({INSTALL}, {REPO}, NULL, NULL, 0, '', 1)"
            lock = "SELECT public.github_lock_repo_sync_target(1, NULL, NULL, NULL, NULL, NULL, NULL)"
            db.query(read, API, error="42501")
            db.query(lock, API, error="42501")
            db.query("SELECT * FROM public.github_project_repositories", WORKER, error="42501")
            verify_targets(gate)
            verify_changes(db, gate)
            verify_deletion_and_revoke(db, gate)
            verify_down(db, pair)


if __name__ == "__main__":
    main()
