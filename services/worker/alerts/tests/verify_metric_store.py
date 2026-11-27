#!/usr/bin/env python3
"""Run the production metric planner and transaction against disposable PostgreSQL."""

from contextlib import contextmanager
import json
import os
from pathlib import Path
import runpy
import shutil
import subprocess
from tempfile import TemporaryDirectory
import time


HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[3]
DATABASE = runpy.run_path(str(ROOT / "db/tests/migrations/event_visibility/verify.py"))
MIGRATION = "20261127073600_alert_metric_instances"
CHANNELS = "20261127075000_notification_channel_authority"
MINUTE = 60_000_000_000
USER = "10000000-0000-0000-0000-000000000001"
RULE = "alr_checkout"
HIGH = "900719925474099300.125"


def org(project):
    return f"00000000-0000-0000-0000-{project:012d}"


def seed(db, now):
    db.query(f"""
        INSERT INTO users (id) VALUES ('{USER}');
        INSERT INTO memberships (org_id, user_id, role) VALUES ('{org(1)}', '{USER}', 'member');
        INSERT INTO identities (provider, subject, user_id, email, email_verified)
        VALUES ('email', 'z', '{USER}', 'secondary@bind.example', true),
               ('email', 'a', '{USER}', 'primary@bind.example', true);
        INSERT INTO alert_channels (project_id, id, transport, email, member_user_id)
        VALUES (1, 'chn_A', 'email', 'primary@bind.example', '{USER}'),
               (1, 'chn_Z', 'email', 'secondary@bind.example', '{USER}');
        INSERT INTO alert_channel_defaults VALUES (1, 'critical', 'chn_A'), (1, 'critical', 'chn_Z');
        INSERT INTO notification_outbox_channels (project_id, channel_id, transport)
        VALUES (1, 'chn_Z', 'slack');
        INSERT INTO loader_shards (shard_id, watermark_ns) VALUES (7, {now + 100 * MINUTE});
        INSERT INTO alert_rules VALUES (1, '{RULE}', 1), (2, '{RULE}', 1);
        INSERT INTO alert_rule_versions (project_id, rule_id, version, spec, validation, actor_user_id)
        SELECT project_id, id, 1,
          '{{"id":"{RULE}","spec_version":1,"type":"threshold","enabled":true,"severity":"critical",
             "window":"5m","every":"2m","delay":"60s","for":"2m","resolve_after":"1m",
             "no_data":"keep","incident_per":"instance",
             "query":{{"builtin":"log_count"}},"condition":{{"measure":"log_count","op":"gt","value":10,"resolve_value":8}}}}',
          '{{"execution":"measured"}}', '{USER}' FROM alert_rules;
    """)


class Fixture:
    def __init__(self, db, binary, scratch, now):
        self.db, self.binary, self.scratch, self.now = db, binary, scratch, now
        self.env = dict(os.environ, ALERT_FIXTURE_PG=db.url("bind_worker", "bind_test"))

    def args(self, key, minute, value, project, authority, mode, shard):
        return [self.binary, str(project), org(authority), key, str(self.now + minute * MINUTE),
                str(value), mode, str(shard)]

    def step(self, key, minute, value, expect, *, project=1, authority=None, mode="normal", shard=7, fails=False):
        args = self.args(key, minute, value, project, authority or project, mode, shard)
        outcome = subprocess.run(args, env=self.env, capture_output=True, text=True, timeout=10)
        assert outcome.returncode == int(fails) and outcome.stdout.strip() == expect, outcome

    @contextmanager
    def staged(self, key, minute, value, slot):
        ready = self.scratch / f"{slot}-ready"
        release = self.scratch / f"{slot}-release"
        env = dict(self.env, ALERT_FIXTURE_READY=str(ready), ALERT_FIXTURE_RELEASE=str(release))
        args = self.args(key, minute, value, 1, 1, "race", 7)
        with subprocess.Popen(args, env=env, text=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE) as process:
            try:
                deadline = time.monotonic() + 4
                while not ready.exists():
                    assert process.poll() is None, process.communicate(timeout=1)
                    assert time.monotonic() < deadline, "fixture did not reach the commit barrier"
                    time.sleep(0.01)

                def commit(expect):
                    release.touch()
                    stdout, stderr = process.communicate(timeout=8)
                    assert process.returncode == 0 and stdout.strip() == expect, (stdout, stderr)

                yield commit
            finally:
                if process.poll() is None:
                    process.kill()
                    process.wait(timeout=5)

    def inspect(self, key, project=1):
        text = self.db.query(f"""
            SELECT jsonb_build_object('phase', snapshot->>'phase', 'since', snapshot->'phase_since',
              'availability', snapshot->>'availability', 'errors', snapshot->'consecutive_errors',
              'attempt', last_attempt, 'horizon', evaluated_through)
            FROM alert_metric_instances WHERE instance_key = '{key}' AND project_id = {project}
            ORDER BY rule_version DESC LIMIT 1
        """)
        return json.loads(text) if text else None


def verify(db, fixture):
    step, inspect = fixture.step, fixture.inspect
    step("checkout", 0, 12, "committed 0")
    pending = inspect("checkout")
    assert pending["phase"] == "pending" and pending["since"] == fixture.now - MINUTE
    step("checkout", 1, 12, "skipped")
    assert inspect("checkout") == pending
    step("checkout", 2, HIGH, "alert notification enqueue was refused: channel_transport_conflict", fails=True)
    assert inspect("checkout") == pending
    assert db.query("SELECT count(*) FROM incidents") == "0"
    assert db.query("SELECT count(*) FROM notification_outbox") == "0"
    assert db.query("SELECT count(*) FROM notification_outbox_channels WHERE channel_id = 'chn_A'") == "0"
    db.query("UPDATE alert_channels SET disabled = true WHERE project_id = 1 AND id = 'chn_Z'")
    step("checkout", 2, HIGH, "committed 1")
    firing = inspect("checkout")
    assert firing["phase"] == "firing" and firing["horizon"] == fixture.now + MINUTE
    assert db.query("SELECT opening_value::text FROM incidents") == HIGH
    step("checkout", 2, HIGH, "skipped")
    assert inspect("checkout") == firing
    step("checkout", 4, 7, "committed 0")
    recovering = inspect("checkout")
    assert recovering["phase"] == "firing" and recovering["since"] == fixture.now + 3 * MINUTE
    step("checkout", 6, 7, "committed 1")
    assert inspect("checkout")["phase"] == "resolved"
    assert db.query("SELECT string_agg(kind, ',' ORDER BY sequence) FROM notification_outbox") == "firing,resolved"
    print("PASS restored exact timers, cadence, atomic rollback, retry, firing and resolution")

    step("checkout", 0, 12, "committed 0", project=2)
    step("checkout", 2, HIGH, "unavailable", project=2, authority=1)
    assert inspect("checkout")["phase"] == "resolved" and inspect("checkout", 2)["phase"] == "pending"
    db.query("SELECT 1 FROM alert_metric_instances", role="bind_api", error="42501")
    db.query("UPDATE alert_metric_instances SET last_attempt = 2", role="bind_worker", error="42501")
    with fixture.staged("race", 0, 12, "older") as older:
        with fixture.staged("race", 2, 12, "newer") as newer:
            newer("committed 0")
            older("superseded")
    assert inspect("race")["since"] == fixture.now + MINUTE
    print("PASS concurrent snapshots, missing initial-row fence, tenant isolation and narrow grants")

    for minute in (10, 11, 12):
        step("errors", minute, "timeout", "committed 0")
    assert inspect("errors")["errors"] == 3 and inspect("errors")["horizon"] is None
    step("errors", 13, 12, "committed 0", shard=8)
    assert inspect("errors")["availability"] == "missing_watermark" and inspect("errors")["horizon"] is None
    step("errors", 14, 12, "committed 0")
    assert inspect("errors")["errors"] == 0 and inspect("errors")["phase"] == "pending"
    print("PASS errors and missing watermark preserve the horizon")

    db.query(f"""
        INSERT INTO alert_suppression_windows (project_id, kind, matcher, starts_at, ends_at, reason, created_by)
        VALUES (1, 'silence', '{{"labels":{{"service":"checkout"}}}}',
          clock_timestamp() - interval '1 minute', clock_timestamp() + interval '1 hour', 'fixture', '{USER}')
    """)
    step("silenced", 16, 12, "committed 0")
    step("silenced", 18, 12, "committed 0")
    assert db.query("SELECT count(*) FROM incident_events WHERE disposition = 'silenced'") == "1"
    assert db.query("SELECT count(*) FROM notification_outbox") == "2"
    step("silenced", 20, 7, "committed 0")
    step("silenced", 22, 7, "committed 0")
    step("silenced", 52, 12, "committed 0")
    assert db.query("SELECT flaps FROM incidents WHERE fingerprint_instance = 'silenced'") == "1"
    with fixture.staged("version", 20, 12, "version") as commit:
        db.query(f"""
            INSERT INTO alert_rule_versions (project_id, rule_id, version, spec, validation, actor_user_id)
            SELECT project_id, rule_id, 2, spec, validation, actor_user_id
            FROM alert_rule_versions WHERE (project_id, rule_id, version) = (1, '{RULE}', 1);
            UPDATE alert_rules SET head_version = 2 WHERE (project_id, id) = (1, '{RULE}');
        """)
        commit("authority_changed")
    with fixture.staged("deletion", 22, 12, "deletion") as commit:
        db.query(DATABASE["scoped"]("""
            SELECT public.deletion_append_request(1, '10000000-0000-0000-0000-000000000002',
              '{"kind":"record_ids"}', ARRAY[42]::public.event_rec_seq[])
        """), role="bind_worker")
        commit("authority_changed")
    assert inspect("version") is None and inspect("deletion") is None
    print("PASS silence, exact flap deadline, and rule edit/deletion fences")


def main():
    with TemporaryDirectory(prefix="bind-alert-metric-store-") as directory:
        scratch = Path(directory)
        package = scratch / "mesh"
        package.mkdir()
        shutil.copyfile(HERE / "store/main.mpl", package / "main.mpl")
        (package / "mesh.toml").write_text(
            '[package]\nname = "bind-alert-metric-store-fixture"\nversion = "0.1.0"\n'
            f'[dependencies]\nbind-alert-evaluator = {{ path = {json.dumps(str(HERE.parent))} }}\n'
        )
        binary = scratch / "fixture"
        subprocess.run([os.getenv("MESHC", "meshc"), "build", package, "-o", binary], check=True, timeout=120)
        with DATABASE["POSTGRES"](scratch) as db:
            DATABASE["bootstrap"](db, through=CHANNELS)
            here = ROOT / "db/migrations/postgres"
            subprocess.run([*db.psql("bind_migrator", "bind_test"), "-1", "-f", here / f"{MIGRATION}.down.sql",
                            "-f", here / f"{MIGRATION}.up.sql"], check=True, timeout=20)
            now = (time.time_ns() // MINUTE - 120) * MINUTE
            seed(db, now)
            print("PostgreSQL", db.query("SHOW server_version"))
            verify(db, Fixture(db, binary, scratch, now))


if __name__ == "__main__":
    main()
