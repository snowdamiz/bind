#!/usr/bin/env python3
"""Exercise the notification channel authority through the pinned native Mesh adapter."""

from concurrent.futures import ThreadPoolExecutor
from hashlib import sha256
import json
import os
from pathlib import Path
import runpy
import shutil
import subprocess
from tempfile import TemporaryDirectory

CHANNELS = Path(__file__).resolve().parents[1]
ROOT = CHANNELS.parents[3]
Postgres = runpy.run_path(str(ROOT / "db/tests/migrations/loader_metadata/verify.py"))["Postgres"]
MIGRATION = ROOT / "db/migrations/postgres/20261127075000_notification_channel_authority"
API = "bind_api"
WORKER = "bind_worker"
MIGRATOR = "bind_migrator"
ORG = "10000000-0000-0000-0000-000000000001"
FOREIGN = "10000000-0000-0000-0000-000000000002"
SOURCE = "10800000-0000-0000-0000-000000000001"
EMAIL = "Member@example.test"
OWNERS = ["owner@example.test", "second-owner@example.test"]
CANARY = b"channel-credential-test-marker-no-send"


def user(n):
    return f"20000000-0000-0000-0000-{n:012d}"


def provision(db):
    for role in (MIGRATOR, API, WORKER, "bind_loader", "bind_gateway", "bind_load_dispatcher", "bind_worker_sandbox"):
        db.query(f"CREATE ROLE {role} LOGIN NOBYPASSRLS", database="postgres")
    db.query(f"CREATE DATABASE bind_test OWNER {MIGRATOR}", database="postgres")
    os.environ["PATH"] = os.pathsep.join((str(db.bin), os.environ["PATH"]))
    migrate = runpy.run_path(str(ROOT / "scripts/migrate"))
    pairs = migrate["postgres_pairs"]()
    migrate["migrate_postgres"](db.url(MIGRATOR, "bind_test"), pairs)
    subprocess.run([*db.psql(MIGRATOR, "bind_test"), "-1", "-f", MIGRATION.with_suffix(".down.sql"),
                    "-f", MIGRATION.with_suffix(".up.sql")], check=True, timeout=20)
    migrate["migrate_postgres"](db.url(MIGRATOR, "bind_test"), pairs)

    db.query(f"""
        INSERT INTO public.organizations (id, slug, name)
        VALUES ('{ORG}', 'local', 'Local'), ('{FOREIGN}', 'foreign', 'Foreign');
        INSERT INTO public.projects (org_id, slug, name, access)
        VALUES ('{ORG}', 'main', 'Main', 'org'), ('{ORG}', 'restricted', 'Restricted', 'restricted'),
               ('{FOREIGN}', 'foreign', 'Foreign', 'org');
        INSERT INTO public.users (id) VALUES {', '.join(f"('{user(n)}')" for n in range(1, 8))};
        INSERT INTO public.memberships (org_id, user_id, role)
        VALUES ('{ORG}', '{user(1)}', 'owner'), ('{ORG}', '{user(2)}', 'owner'),
               ('{ORG}', '{user(3)}', 'admin'), ('{ORG}', '{user(4)}', 'member'),
               ('{ORG}', '{user(5)}', 'viewer'), ('{ORG}', '{user(6)}', 'owner'),
               ('{FOREIGN}', '{user(7)}', 'owner');
        INSERT INTO public.identities (provider, subject, user_id, email, email_verified)
        VALUES ('github', '1', '{user(1)}', '{OWNERS[0]}', true),
               ('github', '2', '{user(2)}', '{OWNERS[1]}', true),
               ('other', '2', '{user(2)}', 'secondary@example.test', true),
               ('github', '3', '{user(3)}', 'admin@example.test', true),
               ('github', '4', '{user(4)}', '{EMAIL}', true),
               ('github', '5', '{user(5)}', 'viewer@example.test', true),
               ('github', '6', '{user(6)}', 'unverified@example.test', false),
               ('github', '7', '{user(7)}', 'foreign@example.test', true);
    """)


def expect(response, status, **fields):
    assert response == {"status": status, **fields}, response
    return response


def scoped(project, sql):
    return f"SET LOCAL bind.project_id = '{project}'; SET LOCAL bind.org_id = '{ORG}'; {sql}"


def check_access(db, run):
    expect(run("list", actor=""), "channel_access_denied")
    expect(run("list", actor=user(7)), "channel_access_denied")
    expect(run("list", project=3), "scope_denied")
    expect(run("list", project=2, project_scope=1), "scope_denied")
    expect(run("list", actor=user(5)), "listed", channels=[])
    expect(run("list", project=2, actor=user(4)), "channel_access_denied")
    expect(run("list", project=2, actor=user(3)), "listed", channels=[])
    expect(run("list", project=3, org=FOREIGN, actor=user(7)), "listed", channels=[])
    for actor in (user(4), user(5)):
        expect(run("create", actor=actor, id="chn_member", email=EMAIL), "channel_access_denied")
        expect(run("enable", actor=actor, id="chn_missing", enable="false"), "channel_access_denied")
        expect(run("defaults", actor=actor, ids="chn_missing"), "channel_access_denied")

    for role in (API, WORKER, "bind_gateway", "bind_worker_sandbox"):
        for table in ("alert_channels", "alert_channel_defaults"):
            db.query(scoped(1, f"SELECT * FROM public.{table}"), role, error="42501")
        db.query(scoped(1, "SELECT * FROM public.notification_channel_routes(1, NULL)"), role, error="42501")
        db.query(scoped(1, "SELECT public.notification_channel_audit(1, 'create', 'chn_fake', '{}')"),
                 role, error="42501")
    db.query(scoped(1, "SELECT public.notification_channel_lookup(1, 'chn_missing', 'email')"), API, error="42501")
    db.query(scoped(1, "SELECT public.notification_channel_select(1, 'warning', '[]')"), API, error="42501")
    db.query(scoped(1, "SELECT public.notification_channel_create(1, 'chn_missing', 'slack', NULL)"),
             WORKER, error="42501")
    db.query(scoped(1, "SELECT public.notification_channel_list(1)"), WORKER, error="42501")
    assert db.query("""
        SELECT count(*) FROM pg_class WHERE relname IN ('alert_channels', 'alert_channel_defaults')
          AND relrowsecurity AND relforcerowsecurity
    """) == "2"
    print("PASS scoped metadata reads, owner/admin writes, restricted projects, and database grants", flush=True)


def check_setup(db, run):
    def create(id, state, **params):
        expect(run("create", id=id, **params), "created", channel_id=id, channel_status=state,
               transport=params.get("transport", "email"))

    create("chn_member", "active", actor=user(3), email=EMAIL)
    expect(run("create", id="chn_member", email=EMAIL.lower()), "duplicate", channel_id="chn_member",
           transport="email", channel_status="active")
    expect(run("create", id="chn_member", email="owner@example.test"), "channel_conflict")
    expect(run("create", id="chn_member", transport="slack"), "channel_conflict")
    create("chn_external", "confirmation_required", email="outside@example.test")
    create("chn_unverified", "confirmation_required", email="unverified@example.test")
    create("chn_foreign", "confirmation_required", email="foreign@example.test")
    create("chn_restricted", "confirmation_required", project=2, email=EMAIL)
    create("chn_slack", "setup_required", transport="slack")
    create("chn_webhook", "setup_required", transport="webhook")
    create("chn_other", "active", project=3, org=FOREIGN, actor=user(7), email="foreign@example.test")
    create("chn_member", "active", project=3, org=FOREIGN, actor=user(7), email="foreign@example.test")
    expect(run("create", id="chn_owner_" + "a" * 64, email=EMAIL), "invalid_channel")
    expect(run("create", id="chn_invalid", email="a@example.test,b@example.test"), "invalid_channel")
    expect(run("enable", id="chn_missing"), "not_found")

    with ThreadPoolExecutor(max_workers=2) as pool:
        results = list(pool.map(lambda _: run("create", id="chn_concurrent", transport="slack"), range(2)))
    assert {row["status"] for row in results} == {"created", "duplicate"}, results
    assert db.query("SELECT count(*) FROM public.alert_channels WHERE id = 'chn_concurrent'") == "1"

    # Synthetic sealed values exercise the privacy boundary even if ciphertext is present.
    db.query(f"""
        UPDATE public.alert_channels SET destination_ciphertext = decode('{CANARY.hex()}', 'hex'),
            signing_key_ciphertext = decode('{CANARY.hex()}', 'hex') WHERE id = 'chn_webhook'
    """)
    channels = run("list", actor=user(5))["channels"]
    assert {row["channel_id"] for row in channels} == {
        "chn_member", "chn_external", "chn_unverified", "chn_foreign", "chn_slack", "chn_webhook", "chn_concurrent",
    }
    assert all(set(row) == {"channel_id", "transport", "status", "default_for"} for row in channels)
    assert CANARY.decode() not in json.dumps(channels) and "@example.test" not in json.dumps(channels)
    assert db.query(scoped(2, "SELECT string_agg(id, ',') FROM public.alert_channels"), MIGRATOR) == "chn_restricted"
    for bad_row in (
        "(1, 'chn_nomail', 'email', NULL, NULL, NULL)",
        "(1, 'chn_badem', 'email', 'bad', NULL, NULL)",
        "(1, 'chn_both', 'email', 'ok@example.test', decode(repeat('aa', 29), 'hex'), NULL)",
        "(1, 'chn_slackkey', 'slack', NULL, decode(repeat('aa', 29), 'hex'), decode(repeat('aa', 29), 'hex'))",
        "(1, 'chn_webhookkey', 'webhook', NULL, NULL, decode(repeat('aa', 29), 'hex'))",
        "(1, 'chn_short', 'slack', NULL, decode('aa', 'hex'), NULL)",
        "(1, 'chn_badtype', 'other', NULL, NULL, NULL)",
    ):
        db.query("INSERT INTO public.alert_channels "
                 "(project_id, id, transport, email, destination_ciphertext, signing_key_ciphertext) VALUES "
                 + bad_row, error="23514")
    db.query("INSERT INTO public.alert_channel_defaults VALUES (1, 'warning', 'chn_other')", error="23503")
    db.query("INSERT INTO public.alert_channel_defaults VALUES (1, 'high', 'chn_member')", error="23514")
    print("PASS stable setup replay, pending states, ciphertext privacy, and storage constraints", flush=True)


def target(id):
    return {"channel_id": id, "transport": "email"}


def check_selection(db, run):
    expect(run("select", org=FOREIGN), "scope_denied")
    expect(run("select", project_scope=2), "scope_denied")
    defaults = run("select")["targets"]
    assert len(defaults) == 2 and all(item == target(item["channel_id"]) for item in defaults)
    assert defaults == run("select")["targets"]
    assert defaults != run("select", project=2)["targets"]
    owner_by_address = {}
    for item in defaults:
        owner_id = item["channel_id"]
        assert owner_id.startswith("chn_owner_")
        receipt = run("lookup", id=owner_id)
        expect(receipt, "active", recipient=receipt["recipient"])
        owner_by_address[receipt["recipient"]] = owner_id
        expect(run("lookup", id=owner_id, project=2), "not_found")
    assert sorted(owner_by_address) == sorted(OWNERS)

    expect(run("defaults", ids="chn_other"), "not_found")
    expect(run("select"), "selected", targets=defaults)
    expect(run("defaults", ids="chn_member,chn_slack,chn_member"), "updated")
    expect(run("select"), "selected", targets=[target("chn_member")])
    expect(run("select", severity="critical"), "selected", targets=defaults)
    expect(run("select", ids="chn_other,chn_restricted,chn_external,chn_webhook"), "selected", targets=[])
    expect(run("select", ids="chn_member,chn_member,chn_pending"), "selected", targets=[target("chn_member")])
    expect(run("lookup", id="chn_member"), "active", recipient=EMAIL)
    expect(run("lookup", id="chn_member", project=3, org=FOREIGN), "active", recipient="foreign@example.test")
    expect(run("lookup", id="chn_member", transport="webhook"), "channel_transport_conflict")
    expect(run("lookup", id="chn_other"), "not_found")
    expect(run("lookup", id="chn_external"), "confirmation_required")
    expect(run("lookup", id="chn_webhook", transport="webhook"), "setup_required")
    expect(run("lookup", id="chn_slack", transport="slack"), "setup_required")
    expect(run("enable", id="chn_webhook", enable="false"), "updated", channel_id="chn_webhook",
           channel_status="disabled")
    expect(run("enable", id="chn_webhook"), "updated", channel_id="chn_webhook", channel_status="setup_required")
    expect(run("enable", id="chn_external", enable="false"), "updated", channel_id="chn_external",
           channel_status="disabled")
    expect(run("enable", id="chn_external"), "updated", channel_id="chn_external",
           channel_status="confirmation_required")

    key = sha256(json.dumps([1, SOURCE, "chn_member", "test", 1]).encode()).hexdigest()
    expect(run("enqueue"), "enqueued", message_key=key)
    expect(run("enqueue"), "duplicate", message_key=key)
    assert db.query(f"SELECT payload::text FROM public.notification_outbox WHERE message_key = '{key}'") == '{"test": true}'
    claim = json.loads(db.query(scoped(1, "SELECT public.notification_outbox_claim(1)"), WORKER))
    assert (claim["status"], claim["message_key"], claim["channel_id"], claim["transport"]) == (
        "claimed", key, "chn_member", "email")
    expect(run("enable", id="chn_member", enable="false"), "updated", channel_id="chn_member",
           channel_status="disabled")
    expect(run("enable", id="chn_member", enable="false"), "updated", channel_id="chn_member",
           channel_status="disabled")
    expect(run("lookup", id=claim["channel_id"], transport=claim["transport"]), "disabled")
    expect(run("select"), "selected", targets=[])
    expect(run("enable", id="chn_member"), "updated", channel_id="chn_member", channel_status="active")
    expect(run("defaults", ids="chn_slack,chn_member"), "updated")
    expect(run("select"), "selected", targets=[target("chn_member")])
    assert {row["channel_id"]: row["default_for"] for row in run("list")["channels"]}["chn_member"] == ["warning"]
    audit = json.loads(db.query("""
        SELECT jsonb_agg(jsonb_build_array(action, target_id, metadata) ORDER BY created_at)
        FROM public.audit_log WHERE project_id = 1 AND (target_id = 'chn_member' OR target_id IS NULL)
    """))
    assert audit == [
        ["notification_channel.create", "chn_member", {"transport": "email"}],
        ["notification_channel.defaults", None, {"severity": "warning", "channel_ids": ["chn_member", "chn_slack"]}],
        ["notification_channel.disable", "chn_member", {}],
        ["notification_channel.enable", "chn_member", {}],
    ], audit

    db.query(f"UPDATE public.identities SET email_verified = false WHERE user_id = '{user(4)}'")
    expect(run("lookup", id="chn_member"), "recipient_unavailable")
    expect(run("select"), "selected", targets=[])
    db.query(f"UPDATE public.identities SET email_verified = true WHERE user_id = '{user(4)}'")
    db.query(f"DELETE FROM public.memberships WHERE org_id = '{ORG}' AND user_id = '{user(4)}'")
    db.query(f"""
        INSERT INTO public.identities (provider, subject, user_id, email, email_verified)
        VALUES ('other', '3', '{user(3)}', '{EMAIL}', true)
    """)
    expect(run("lookup", id="chn_member"), "recipient_unavailable")
    expect(run("defaults"), "updated")
    expect(run("select"), "selected", targets=defaults)
    db.query(f"UPDATE public.memberships SET role = 'admin' WHERE org_id = '{ORG}' AND user_id = '{user(1)}'")
    expect(run("lookup", id=owner_by_address[OWNERS[0]]), "not_found")
    expect(run("select"), "selected", targets=[target(owner_by_address[OWNERS[1]])])
    db.query(f"UPDATE public.identities SET email_verified = false WHERE user_id = '{user(2)}'")
    expect(run("lookup", id=owner_by_address[OWNERS[1]]), "recipient_unavailable")
    expect(run("select"), "selected", targets=[])
    print("PASS explicit and severity selection, live owner fallback, recipient revocation, and outbox replay", flush=True)


def check_deletion(db, run):
    expect(run("defaults", ids="chn_slack"), "updated")
    append = """SELECT public.deletion_append_request(1, '30000000-0000-0000-0000-000000000001',
                                                      '{"kind":"project"}')"""
    _, result = db.race(scoped(1, append), scoped(1, "SELECT public.notification_channel_lookup(1, 'chn_slack', 'slack')"),
                        WORKER, WORKER)
    expect(json.loads(result), "project_authority_changed")
    for command in ("list", "lookup", "create", "enable", "defaults", "select"):
        expect(run(command, id="chn_slack", transport="slack"), "project_authority_changed")

    db.query("DELETE FROM public.projects WHERE id = 1")
    for table in ("alert_channels", "alert_channel_defaults", "notification_outbox"):
        assert db.query(f"SELECT count(*) FROM public.{table} WHERE project_id = 1") == "0"
    expect(run("lookup", project=3, org=FOREIGN, id="chn_other"), "active", recipient="foreign@example.test")
    print("PASS deletion is ordered against lookup and cascades project-local state and ciphertext", flush=True)


def main():
    with TemporaryDirectory(prefix="bind-notification-channels-") as directory:
        work = Path(directory)
        for package in (CHANNELS, CHANNELS.parent / "outbox"):
            shutil.copytree(package, work / package.name, ignore=shutil.ignore_patterns(".mesh", "build", "__pycache__"))
        binary = work / "fixture"
        subprocess.run([os.environ.get("MESHC", "meshc"), "build", work / "channels/tests/mesh", "-o", binary],
                       check=True, timeout=120)

        with Postgres(work) as db:
            print("PostgreSQL", db.query("SHOW server_version", database="postgres"), flush=True)
            provision(db)
            print("PASS full migration chain and channel migration rollback, reapply, and replay", flush=True)

            def run(command, *, actor=user(1), project=1, org=ORG, **params):
                role = API if command in ("list", "create", "enable", "defaults") else WORKER
                env = {key: value for key, value in os.environ.items() if not key.startswith("CHANNEL_")}
                env.update(CHANNEL_DATABASE=db.url(role, "bind_test"), CHANNEL_COMMAND=command,
                           CHANNEL_ACTOR=actor, CHANNEL_PROJECT=str(project), CHANNEL_ORG=org)
                env.update({f"CHANNEL_{key.upper()}": str(value) for key, value in params.items()})
                return json.loads(subprocess.check_output([binary], env=env, text=True, timeout=8))

            check_access(db, run)
            check_setup(db, run)
            check_selection(db, run)
            check_deletion(db, run)


if __name__ == "__main__":
    main()
