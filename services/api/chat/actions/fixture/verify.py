#!/usr/bin/env python3
"""Exercise the native pending-action store and business publications in PostgreSQL."""

import json
import os
from pathlib import Path
import subprocess
import sys
from runpy import run_path
from tempfile import TemporaryDirectory
from uuid import UUID

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parents[2] / "tests"))
from verify_auth import EMAIL, HIDDEN_ORG, digest
from verify_logs import (
    FOREIGN, PROJECT, ROOT, USER_ID, VISIBLE_ORG, append_deletion, database, provision, provision_logs_authority,
)

MIGRATIONS = ROOT / "db/migrations/postgres"
MIGRATION = MIGRATIONS / "20261127095730_chat_pending_actions"
RESULT_FIXTURE = run_path(str(HERE.parents[1] / "result_store/fixture/verify.py"))
parallel = RESULT_FIXTURE["parallel"]
commit_while_read_waits = RESULT_FIXTURE["commit_while_read_waits"]
THREAD = "9aaaaaaa-0000-4000-8000-000000000001"
OTHER_THREAD = "9aaaaaaa-0000-4000-8000-000000000002"
PEER = "9aaaaaaa-0000-4000-8000-000000000003"
ASK = "9aaaaaaa-0000-4000-8000-000000000010"
NEXT = "9aaaaaaa-0000-4000-8000-000000000011"
MISSING = "9aaaaaaa-0000-4000-8000-000000000012"
UNOPENED = "9aaaaaaa-0000-4000-8000-000000000013"
TOKEN = "11" * 32
SECOND_TOKEN = "22" * 32
PEER_TOKEN = "33" * 32
ITEM = "itm_Fixture"
RULE = "alr_Fixture"
DENIED = {"error": "action_scope_denied"}
STALE = {"error": "action_authority_changed"}
BASE_CHANGED = {"error": "action_base_changed"}
REJECTED = {"status": "rejected"}
EXPIRED = {"status": "expired"}


def compact(value):
    return json.dumps(value, separators=(",", ":"), ensure_ascii=False)


def migrate(sql, direction):
    sql("-1", "-c", "SET LOCAL ROLE bind_action_migrator", "-f", MIGRATION.with_suffix(f".{direction}.sql"))


def setup(sql):
    provision(sql)
    provision_logs_authority(sql)
    for name in ("dashboard_revisions", "chat_threads", "dashboard_save_authority", "alert_rules",
                 "notification_outbox", "notification_channel_authority", "chat_result_store"):
        migration, = MIGRATIONS.glob(f"*_{name}.up.sql")
        sql("-1", "-f", migration)
    sql("-c", """
        CREATE ROLE bind_action_migrator NOSUPERUSER NOBYPASSRLS;
        GRANT CREATE ON SCHEMA public TO bind_action_migrator;
        GRANT SELECT, UPDATE ON public.chat_messages, public.projects, public.memberships,
            public.identities, public.alert_channels TO bind_action_migrator;
        GRANT REFERENCES ON public.chat_result_turns TO bind_action_migrator;
        GRANT EXECUTE ON FUNCTION public.event_visibility_project(),
            public.dashboard_user_can_edit(bigint, uuid), public.dashboard_lock_save_basis(bigint, bigint, bigint),
            public.notification_email_valid(text),
            public.alert_publish_rule(bigint, text, bigint, jsonb, jsonb, uuid, bigint, bigint)
        TO bind_action_migrator;
    """)
    migrate(sql, "up")
    sql("-c", f"""
        INSERT INTO users(id) VALUES ('{PEER}');
        INSERT INTO memberships(org_id, user_id, role)
            VALUES ('{VISIBLE_ORG}','{PEER}','member'), ('{HIDDEN_ORG}','{USER_ID}','member');
        INSERT INTO sessions(token_hash, user_id, authenticated_at, created_at, last_seen_at) VALUES
            (decode('{digest(TOKEN)}','hex'),'{USER_ID}',now(),now(),now()),
            (decode('{digest(SECOND_TOKEN)}','hex'),'{USER_ID}',now(),now(),now()),
            (decode('{digest(PEER_TOKEN)}','hex'),'{PEER}',now(),now(),now());
        INSERT INTO chat_threads(project_id,user_id,id,first_request_id) VALUES
            ({PROJECT},'{USER_ID}','{THREAD}','{ASK}'),
            ({PROJECT},'{USER_ID}','{OTHER_THREAD}','{OTHER_THREAD}'),
            ({PROJECT},'{PEER}','{THREAD}','{ASK}'),
            ({FOREIGN},'{USER_ID}','{THREAD}','{ASK}');
        INSERT INTO chat_messages(project_id,user_id,thread_id,ordinal,request_id,content)
        SELECT project_id,user_id,id,1,first_request_id,'stored ask' FROM chat_threads;
        INSERT INTO chat_messages(project_id,user_id,thread_id,ordinal,request_id,content) VALUES
            ({PROJECT},'{USER_ID}','{OTHER_THREAD}',2,'{ASK}','same request in another thread'),
            ({PROJECT},'{USER_ID}','{THREAD}',2,'{NEXT}','next ask'),
            ({PROJECT},'{USER_ID}','{THREAD}',3,'{UNOPENED}','unopened ask');
        INSERT INTO alert_channels(project_id,id,transport,email,member_user_id)
            VALUES ({PROJECT},'chn_fixture','email','{EMAIL.lower()}','{USER_ID}');

        CREATE TABLE fixture_action_failure(enabled boolean NOT NULL);
        INSERT INTO fixture_action_failure VALUES (false);
        CREATE FUNCTION fail_action_commit() RETURNS trigger LANGUAGE plpgsql
        SECURITY DEFINER SET search_path = pg_catalog AS $$
        BEGIN
            IF NEW.status = 'applied' AND (SELECT enabled FROM public.fixture_action_failure) THEN
                RAISE EXCEPTION 'fixture deferred receipt failure';
            END IF;
            RETURN NULL;
        END;
        $$;
        CREATE CONSTRAINT TRIGGER fail_action_commit AFTER UPDATE ON chat_pending_actions
            DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION fail_action_commit();
    """)


def verify(binary, url, sql):
    setup(sql)
    print("PostgreSQL", sql("-c", "SHOW server_version"), flush=True)

    def raw(operation, **fields):
        login = fields.pop("login", "bind_api")
        settings = dict(operation=operation, org=VISIBLE_ORG, user=USER_ID, project=PROJECT,
                        thread=THREAD, ask=ASK, token=TOKEN, kind="save", target=ITEM)
        settings.update(fields)
        env = {f"ACTION_{key.upper()}": str(value) for key, value in settings.items()}
        env["ACTION_DATABASE"] = url.replace("postgresql://postgres@", f"postgresql://{login}@")
        return subprocess.check_output([binary], env=os.environ | env, text=True, timeout=10).strip()

    def call(operation, **fields):
        return json.loads(raw(operation, **fields))

    def check(expected, operation, **fields):
        actual = call(operation, **fields)
        assert actual == expected, (operation, expected, actual)
        return actual

    item = dict(id=ITEM, title="Revenue", ownership={"origin": "user"}, provenance={"created_by": "chat"})
    page = dict(id="pg_Fixture", title="Revenue", sections=[dict(id="sec_Fixture", items=[ITEM])])
    snapshot = dict(spec_version=1, pages=[page], items=[item])
    body = compact(snapshot | {"items": [item | {"validation": {"sample_rows": ["SAMPLE_CANARY"]}}]})
    changed_item = item | {"title": "Gross revenue"}
    changed_snapshot = snapshot | {"items": [changed_item]}
    policy = dict(id=RULE, spec_version=1, type="ingestion_stopped", channels=["chn_fixture"])
    changes = [{"op": "add_item", "item_id": ITEM, "reason": "Chat confirmation"}]
    saved = dict(kind="saved", target=ITEM, version=1, status="applied")
    updated = dict(kind="updated", target=ITEM, version=2, status="applied")

    turn = call("open")
    assert turn["cutoff"] > 0 and turn["registry"] > 0, turn
    next_turn = call("open", ask=NEXT)
    common = dict(body=body) | turn

    def stage(index, **fields):
        outcome = call("stage", **(common | dict(index=index) | fields))
        assert "id" in outcome and UUID(outcome["id"]).version == 4, outcome
        return outcome["id"]

    def prepared(action, **scope):
        stamp = call("prepare", id=action, **scope)
        assert stamp["id"] == action and len(stamp["digest"]) == 64, stamp
        return dict(id=action, prepared_id=action, digest=stamp["digest"],
                    snapshot=compact(snapshot), changes=compact(changes)) | scope

    def confirm_thread(action, **fields):
        request = dict(id=action, ask=MISSING, expect_turn=ASK, snapshot=compact(snapshot), changes=compact(changes))
        return call("confirm_thread", **(request | fields))

    first, replay = parallel(lambda: stage(0), lambda: stage(0, token=SECOND_TOKEN))
    assert first == replay
    assert call("stage", **(common | dict(index=0))) == {"id": first}
    check({"error": "action_call_conflict"}, "stage", **(common | dict(index=0, body=compact(changed_snapshot))))
    check({"error": "action_invalid"}, "stage", **(common | dict(index=10)))
    check({"error": "action_invalid"}, "stage", **(common | dict(index=1, body="[]")))
    check({"error": "action_invalid"}, "stage", **(common | dict(index=1, body="oversized")))
    check(DENIED, "stage", **(common | dict(ask=UNOPENED, index=1)))
    check(DENIED, "stage", **(common | dict(ask=MISSING, index=1)))
    check(STALE, "stage", **(common | dict(cutoff=turn["cutoff"] + 1, index=1)))
    check(STALE, "stage", **(common | dict(registry=turn["registry"] + 1, index=1)))
    pending = call("read", id=first)
    assert pending["status"] == "pending" and json.loads(pending["body"]) == snapshot, pending
    assert sql("-c", "SELECT count(*) FROM dashboard_revisions") == "0"

    other_turn = call("open", thread=OTHER_THREAD)
    peer_turn = call("open", user=PEER)
    foreign_turn = call("open", project=FOREIGN, org=HIDDEN_ORG)
    another_thread = stage(0, **(other_turn | dict(thread=OTHER_THREAD)))
    another_ask = stage(0, **(next_turn | dict(ask=NEXT)))
    another_user = stage(0, **(peer_turn | dict(user=PEER, token=PEER_TOKEN)))
    another_project = stage(0, **(foreign_turn | dict(project=FOREIGN, org=HIDDEN_ORG)))
    assert len({first, another_thread, another_ask, another_user, another_project}) == 5

    batch_scope = next_turn | dict(ask=NEXT, body=body)
    stage(3, **(batch_scope | dict(body=compact(changed_snapshot))))
    check({"error": "action_call_conflict"}, "stage_batch", **(batch_scope | dict(index=2, second_index=3)))
    assert sql("-c", f"SELECT count(*) FROM chat_pending_actions WHERE turn_id='{NEXT}' AND call_index=2") == "0"
    check({"error": "action_invalid"}, "stage_batch", **(batch_scope | dict(index=1, second_index=1)))
    staged, staged_replay = parallel(
        lambda: call("stage_batch", **(batch_scope | dict(index=2, second_index=1))),
        lambda: call("stage_batch", **(batch_scope | dict(index=1, second_index=2, token=SECOND_TOKEN))),
    )
    assert staged == staged_replay and [row["index"] for row in staged] == [1, 2], staged
    assert all(UUID(row["id"]).version == 4 and row["target"] == ITEM and row["kind"] == "save_item"
               for row in staged), staged
    print("PASS atomic draft batch, ordered concurrent replay, and rollback on a conflicting slot", flush=True)

    for mismatch in (dict(token=PEER_TOKEN), dict(token="ff" * 32), dict(user=PEER, token=PEER_TOKEN),
                     dict(thread=OTHER_THREAD), dict(ask=NEXT), dict(project=FOREIGN, org=HIDDEN_ORG),
                     dict(org=HIDDEN_ORG), dict(id=first.upper())):
        for operation in ("read", "confirm", "reject"):
            check(DENIED, operation, **(dict(id=first) | mismatch))
        if "ask" not in mismatch:
            check(DENIED, "confirm_thread", **(dict(id=first, fail_validator="yes") | mismatch))
    assert confirm_thread(MISSING, fail_validator="yes") == DENIED
    assert confirm_thread(another_ask, expect_turn=NEXT, fail_validator="yes") == {"error": "fixture_validation_denied"}
    assert sql("-c", "SET ROLE bind_api; SELECT count(*) FROM chat_pending_actions") == "0"
    assert sql("-c", f"""SET ROLE bind_api; SET bind.org_id = '{VISIBLE_ORG}';
        SET bind.project_id = '{PROJECT}'; SET bind.user_id = '{PEER}';
        SELECT id FROM chat_pending_actions ORDER BY id""") == another_user
    print("PASS scoped action IDs, exact staging replay, RLS and credential/ask/turn denials", flush=True)

    first_prep = prepared(first)
    other_prep = prepared(another_thread, thread=OTHER_THREAD)
    check({"error": "action_preparation_changed"}, "confirm", **(first_prep | dict(prepared_id=another_thread)))
    check({"error": "action_preparation_changed"}, "confirm", **(first_prep | dict(digest="wrong")))
    check({"error": "action_effect_failed"}, "confirm", **(first_prep | dict(effect="alert")))
    sql("-c", "UPDATE fixture_action_failure SET enabled = true")
    check({"error": "action_store_unavailable"}, "confirm", **first_prep)
    assert sql("-c", "SELECT count(*) FROM dashboard_revisions") == "0"
    assert sql("-c", "SELECT count(*) FROM dashboard_changelog") == "0"
    assert call("read", id=first) == pending
    sql("-c", "UPDATE fixture_action_failure SET enabled = false")

    assert confirm_thread(first, fail_validator="yes") == {"error": "fixture_validation_denied"}
    assert call("read", id=first) == pending
    assert sql("-c", "SELECT count(*) FROM dashboard_revisions") == "0"
    discarded, replay = parallel(lambda: confirm_thread(first),
                                 lambda: call("confirm", **(first_prep | dict(token=SECOND_TOKEN))))
    assert replay == saved | dict(id=first)
    assert discarded == {"turn_id": ASK, "receipt": replay}
    assert confirm_thread(first, fail_validator="yes") == discarded
    assert sql("-c", "SELECT count(*) FROM dashboard_revisions") == "1"
    assert sql("-c", f"""SELECT actor_kind, actor_id, trigger, base_revision, revision
        FROM dashboard_changelog WHERE project_id={PROJECT}""") == f"chat|{first}|chat_confirmation||1"
    assert sql("-c", f"SELECT status, draft IS NULL FROM chat_pending_actions WHERE id='{first}'") == "applied|t"
    check(saved | dict(id=first), "confirm", id=first)
    check(saved | dict(id=first), "reject", id=first)
    check(BASE_CHANGED, "confirm", **other_prep)
    check(BASE_CHANGED, "read", id=another_ask, ask=NEXT)
    assert confirm_thread(another_ask, expect_turn=NEXT, fail_validator="yes") == BASE_CHANGED
    print("PASS dashboard revision and receipt commit together, rollback at COMMIT, and lost-ack replay", flush=True)

    update = stage(1, kind="update", base=1, body=compact(changed_item | {"validation": {"sample": "PRIVATE"}}))
    assert json.loads(call("read", id=update)["body"]) == changed_item
    update_prep = prepared(update) | dict(snapshot=compact(changed_snapshot), changes=compact(
        [{"op": "change_item", "item_id": ITEM, "reason": "Chat confirmation"}]))
    changed, rejected = parallel(lambda: call("confirm", **update_prep),
                                 lambda: call("reject", id=update, token=SECOND_TOKEN))
    if changed == updated | dict(id=update):
        assert rejected == changed
    else:
        assert changed == {"error": "action_rejected"} and rejected == REJECTED
        update = stage(2, kind="update", base=1, body=compact(changed_item))
        check(updated | dict(id=update), "confirm", **(update_prep | prepared(update) | dict(
            snapshot=compact(changed_snapshot))))
    assert sql("-c", f"SELECT head_revision FROM dashboards WHERE project_id={PROJECT}") == "2"
    check(saved | dict(id=first), "confirm", id=first)
    assert confirm_thread(first, fail_validator="yes") == discarded
    check({"id": first}, "stage", **(common | dict(index=0)))

    stale_head = stage(3, base=2)
    stale_prep = prepared(stale_head)
    external_publish = f"""SET LOCAL bind.project_id='{PROJECT}';
        DO $fixture$ BEGIN
          PERFORM dashboard_publish_revision({PROJECT},2,$draft${compact(snapshot)}$draft$::jsonb,
            'user','fixture','manual','External write','[]');
        END $fixture$"""
    assert commit_while_read_waits(url, sql, external_publish, "dashboard_publish_revision",
                                  lambda: call("confirm", **stale_prep)) == BASE_CHANGED
    check(BASE_CHANGED, "stage", **(common | dict(index=8, base=2)))
    assert sql("-c", f"SELECT count(*) FROM dashboard_revisions WHERE project_id={PROJECT}") == "3"
    print("PASS confirm/reject race and dashboard CAS against a concurrent publisher", flush=True)

    alert = stage(4, kind="alert", target=RULE, body=compact(policy | {"validation": {"current": "PRIVATE"}}))
    assert json.loads(call("read", id=alert)["body"]) == policy
    alert_prep = prepared(alert) | dict(effect="alert", validation=compact({"execution": "not_applicable"}))
    disable = f"UPDATE alert_channels SET disabled=true WHERE project_id={PROJECT} AND id='chn_fixture'"
    assert commit_while_read_waits(url, sql, disable, "chat_action_publish_alert",
                                  lambda: call("confirm", **alert_prep)) == {"error": "action_channel_changed"}
    assert sql("-c", "SELECT count(*) FROM alert_rules") == "0"
    sql("-c", disable.replace("disabled=true", "disabled=false"))
    created = dict(status="applied", id=alert, kind="alert_created", target=RULE, version=1)
    assert confirm_thread(alert, effect="alert", validation=alert_prep["validation"]) == {"turn_id": ASK, "receipt": created}
    check(created, "confirm", id=alert)
    duplicate_target = stage(8, kind="alert", target=RULE, body=compact(policy))
    check(BASE_CHANGED, "confirm", **(prepared(duplicate_target) | dict(
        effect="alert", validation=compact({"execution": "not_applicable"}))))
    assert sql("-c", f"SELECT count(*) FROM alert_rule_versions WHERE rule_id='{RULE}'") == "1"
    assert sql("-c", f"SELECT spec->'channels' FROM alert_rule_versions WHERE rule_id='{RULE}'") == '["chn_fixture"]'
    print("PASS alert publication uses the stored policy and fences channel eligibility", flush=True)

    expires = stage(5, base=3)
    expire_prep = prepared(expires)
    sql("-c", f"UPDATE chat_pending_actions SET expires_at=clock_timestamp()-interval '1 second' WHERE id='{expires}'")
    check(EXPIRED, "read", id=expires)
    check(EXPIRED, "reject", id=expires)
    check({"error": "action_expired"}, "confirm", **expire_prep)
    assert confirm_thread(expires, fail_validator="yes") == {"error": "action_expired"}
    assert call("purge") == {"error": "action_store_unavailable"}
    assert call("purge", login="bind_worker", limit=1) == 1
    assert call("purge", login="bind_worker", limit=1) == 0
    assert sql("-c", f"SELECT status, draft IS NULL FROM chat_pending_actions WHERE id='{expires}'") == "expired|t"
    assert stage(5, base=3) == expires
    skipped = stage(6, base=3)
    check(REJECTED, "reject", id=skipped)
    check(REJECTED, "reject", id=skipped)
    check({"error": "action_rejected"}, "confirm", id=skipped)
    assert confirm_thread(skipped, fail_validator="yes") == {"error": "action_rejected"}
    assert sql("-c", f"SELECT status, draft IS NULL FROM chat_pending_actions WHERE id='{skipped}'") == "rejected|t"

    lost_authority = stage(7, base=3)
    lost_prep = prepared(lost_authority)
    change_membership = f"UPDATE memberships SET role='viewer' WHERE org_id='{VISIBLE_ORG}' AND user_id='{USER_ID}'"
    assert commit_while_read_waits(url, sql, change_membership, "dashboard_user_can_edit",
                                  lambda: call("confirm", **lost_prep)) == DENIED
    check(DENIED, "read", id=lost_authority)
    check(DENIED, "confirm", id=first)
    sql("-c", change_membership.replace("role='viewer'", "role='member'"))
    revoke = f"DELETE FROM sessions WHERE token_hash=decode('{digest(SECOND_TOKEN)}','hex')"
    assert commit_while_read_waits(url, sql, revoke, "UPDATE public.sessions",
                                  lambda: call("confirm", **(lost_prep | dict(token=SECOND_TOKEN)))) == DENIED
    bump = f"UPDATE dashboard_registry_epochs SET epoch=epoch+1 WHERE project_id={PROJECT}"
    assert commit_while_read_waits(url, sql, bump, "dashboard_lock_save_basis",
                                  lambda: call("confirm", **lost_prep)) == STALE
    check(STALE, "read", id=lost_authority)
    check(STALE, "stage", **(common | dict(index=9, base=3)))
    check(saved | dict(id=first), "confirm", id=first)
    print("PASS expiration, draft cleanup, rejection, and held editor/session/registry changes", flush=True)

    opened = call("open", ask=UNOPENED)
    deletion = stage(0, **(opened | dict(ask=UNOPENED, base=3)))
    deletion_prep = prepared(deletion, ask=UNOPENED)
    append_deletion(sql, 108, "record_ids", [4711])
    check(STALE, "confirm", **deletion_prep)
    assert confirm_thread(deletion, expect_turn=UNOPENED, fail_validator="yes") == STALE
    check(saved | dict(id=first), "confirm", id=first)
    drop_ask = f"DELETE FROM chat_messages WHERE project_id={PROJECT} AND user_id='{USER_ID}' AND request_id='{UNOPENED}'"
    assert commit_while_read_waits(url, sql, drop_ask, "chat_action_lock_ask",
                                  lambda: call("confirm", **deletion_prep)) == DENIED
    assert sql("-c", f"SELECT count(*) FROM chat_pending_actions WHERE id='{deletion}'") == "0"
    assert confirm_thread(deletion, fail_validator="yes") == DENIED
    append_deletion(sql, 109, "project")
    check(STALE, "confirm", id=first)

    count = sql("-c", "SELECT count(*) FROM chat_messages")
    migrate(sql, "down")
    assert sql("-c", "SELECT to_regclass('public.chat_pending_actions') IS NULL") == "t"
    assert sql("-c", "SELECT count(*) FROM chat_messages") == count
    migrate(sql, "up")
    assert sql("-c", "SELECT count(*) FROM chat_pending_actions") == "0"
    print("PASS deletion epoch, removed ask/project, and down/up preserves stored asks", flush=True)


def main():
    with TemporaryDirectory(prefix="bind-chat-actions-") as scratch:
        directory = Path(scratch)
        fixture = directory / "fixture"
        fixture.mkdir()
        (fixture / "main.mpl").write_bytes((HERE / "main.mpl.in").read_bytes())
        manifest = (HERE / "mesh.toml").read_text()
        for relative in ("..", "../../result_store", "../../tools"):
            manifest = manifest.replace(compact(relative), compact(str((HERE / relative).resolve())))
        (fixture / "mesh.toml").write_text(manifest)
        binary = directory / "chat-actions"
        subprocess.run([os.environ.get("MESHC", "meshc"), "build", fixture, "-o", binary],
                       check=True, timeout=120)
        with database(directory) as (url, sql):
            try:
                verify(binary, url, sql)
            except Exception:
                print((directory / "postgres.log").read_text()[-6000:], file=sys.stderr)
                raise


if __name__ == "__main__":
    main()
