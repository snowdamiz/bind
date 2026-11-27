#!/usr/bin/env python3
"""Drive create_alert with actual Mesh validation and PostgreSQL channel authority."""

from hashlib import sha256
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
from tempfile import TemporaryDirectory

HERE = Path(__file__).resolve().parent
TOOL = HERE.parent
API = TOOL.parents[2]
sys.path.insert(0, str(API / "tests"))

from verify_logs import (FOREIGN, PROJECT, ROOT, USER_ID, VISIBLE_ORG,
                         append_deletion, database, provision, provision_logs_authority)
from verify_auth import EMAIL, HIDDEN_ORG

THREAD = "80000000-0000-4000-8000-000000000001"
PEER_THREAD = "80000000-0000-4000-8000-000000000002"
PEER = "80000000-0000-4000-8000-000000000003"
TURN = "80000000-0000-4000-8000-000000000004"
FOREIGN_USER = "80000000-0000-4000-8000-000000000005"
FOREIGN_THREAD = "80000000-0000-4000-8000-000000000006"
MINUTE = 60_000_000_000
CUTOFF = 29_930_000 * MINUTE
RULE = {
    "name": " Review-only rule ",
    "type": "threshold",
    "query": {"builtin": "error_count", "group_by": ["service"]},
    "condition": {"op": "gt", "value": 10},
    "provenance": {"reason": "private draft rationale"},
}


def build(work):
    package = work / "create_alert"
    (package / "alerts").mkdir(parents=True)
    shutil.copyfile(TOOL / "chat_create_alert.mpl", package / "chat_create_alert.mpl")
    shutil.copytree(HERE / "mesh", package / "tests/mesh")
    # Import the owning validator byte for byte without loading the entire API.
    shutil.copyfile(API / "alerts/spec.mpl", package / "alerts/spec.mpl")
    manifest = (TOOL / "mesh.toml").read_text()
    (package / "mesh.toml").write_text(
        manifest.replace('".."', json.dumps(str(TOOL.parent)))
        .replace('"../../../../../lib/query"', json.dumps(str(ROOT / "lib/query")))
    )
    executable = work / "fixture"
    subprocess.run([os.environ["MESHC"], "build", package / "tests/mesh", "-o", executable],
                   check=True, timeout=120)
    return executable


def verify(executable, url, sql):
    provision(sql)
    provision_logs_authority(sql)
    migrations = ROOT / "db/migrations/postgres"
    sql("-c", "CREATE ROLE bind_gateway LOGIN NOBYPASSRLS")
    for name in ("chat_threads", "project_deletion_requests", "dashboard_revisions",
                 "dashboard_save_authority", "alert_rules", "alert_incidents",
                 "notification_outbox", "notification_channel_authority"):
        migration, = migrations.glob(f"*_{name}.up.sql")
        sql("-1", "-f", migration)
    sql("-c", f"""
        INSERT INTO users (id) VALUES ('{PEER}'), ('{FOREIGN_USER}');
        INSERT INTO identities (provider, subject, user_id, email, email_verified)
            VALUES ('email', 'foreign-address', '{FOREIGN_USER}', 'private@example.test', true);
        INSERT INTO memberships (org_id, user_id, role) VALUES
            ('{VISIBLE_ORG}', '{PEER}', 'viewer'), ('{HIDDEN_ORG}', '{FOREIGN_USER}', 'member');
        INSERT INTO chat_threads (project_id, user_id, id, first_request_id) VALUES
            ({PROJECT}, '{USER_ID}', '{THREAD}', gen_random_uuid()),
            ({PROJECT}, '{PEER}', '{PEER_THREAD}', gen_random_uuid()),
            ({FOREIGN}, '{FOREIGN_USER}', '{FOREIGN_THREAD}', gen_random_uuid());
        INSERT INTO alert_channels (project_id, id, transport, email, member_user_id, disabled) VALUES
            ({PROJECT}, 'chn_A', 'email', lower('{EMAIL}'), '{USER_ID}', false),
            ({PROJECT}, 'chn_B', 'email', lower('{EMAIL}'), '{USER_ID}', false),
            ({PROJECT}, 'chn_Disabled', 'email', lower('{EMAIL}'), '{USER_ID}', true),
            ({PROJECT}, 'chn_External', 'email', 'unconfirmed@example.test', NULL, false),
            ({PROJECT}, 'chn_Pending', 'slack', NULL, NULL, false),
            ({FOREIGN}, 'chn_Foreign', 'email', 'private@example.test', '{FOREIGN_USER}', false);
        INSERT INTO alert_channel_defaults VALUES ({PROJECT}, 'warning', 'chn_A');
    """)
    assert append_deletion(sql, 983, "record_ids", [100]) == "1"
    env = os.environ | dict(
        FIXTURE_DATABASE_URL=url.replace("//postgres@", "//bind_api@"), FIXTURE_ADMIN_URL=url,
        FIXTURE_ORG=VISIBLE_ORG, FIXTURE_PROJECT=PROJECT, FIXTURE_USER=USER_ID, FIXTURE_THREAD=THREAD,
        FIXTURE_TURN=TURN, FIXTURE_CUTOFF=str(CUTOFF), FIXTURE_INDEX="2",
    )

    def prepare(rule=RULE, channels=("chn_B", "chn_A"), mode="complete", **options):
        arguments = {"rule": rule}
        if channels is not None:
            arguments["channel_ids"] = channels
        output = subprocess.check_output([executable], cwd=executable.parent, text=True, timeout=8,
                                         env=env | dict(FIXTURE_CALL=json.dumps(arguments),
                                                        FIXTURE_MODE=mode) | options)
        return json.loads(output)

    def error(code, path="", mode="must_not_read", **options):
        response = prepare(mode=mode, **options)
        assert response == {"model": {"status": "error", "code": code, "path": path}}, response

    def state():
        return sql("-c", """
            SELECT (SELECT count(*) FROM alert_rules), (SELECT count(*) FROM alert_rule_versions),
                   (SELECT count(*) FROM incidents), (SELECT count(*) FROM notification_outbox),
                   (SELECT count(*) FROM audit_log), (SELECT count(*) FROM alert_channels),
                   (SELECT count(*) FROM alert_channel_defaults)
        """)

    before = state()
    error("chat_scope_denied", FIXTURE_ORG=HIDDEN_ORG, FIXTURE_PROJECT=FOREIGN)
    error("chat_scope_denied", FIXTURE_THREAD=PEER_THREAD)
    error("alert_edit_denied", FIXTURE_USER=PEER, FIXTURE_THREAD=PEER_THREAD)
    foreign = prepare(channels=("chn_Foreign",), mode="no_watermark", FIXTURE_ORG=HIDDEN_ORG,
                      FIXTURE_PROJECT=FOREIGN, FIXTURE_USER=FOREIGN_USER, FIXTURE_THREAD=FOREIGN_THREAD)
    assert json.loads(foreign["review"])["channels"] == ["chn_Foreign"]
    for channel in ("chn_Foreign", "chn_Missing", "chn_Disabled", "chn_External", "chn_Pending"):
        error("channel_ineligible", "arguments.channel_ids", channels=("chn_A", channel))
    for channels in (None, []):
        error("invalid_channel_ids", "arguments.channel_ids", channels=channels)
    for channels in (["chn_A"] * 2, [f"chn_{i}" for i in range(17)], ["https://example.test"]):
        error("invalid_argument", "arguments.channel_ids", channels=channels)
    error("invalid_rule", "arguments.rule", rule=RULE | {"window": "67s"})
    error("invalid_rule", "arguments.rule", rule=RULE | {"spec_version": 7})
    error("invalid_rule", "arguments.rule", rule=RULE | {"condition": {"op": "gt", "value": 1, "resolve_value": 2}})
    error("invalid_rule", "arguments.rule.channels", rule=RULE | {"channels": ["chn_A"]})
    error("invalid_rule", "arguments.rule.provenance", rule=RULE | {"provenance": {"created_by": "user"}})
    error("invalid_alert_replay_key", FIXTURE_INDEX="10")
    error("wrong_tool", "name", FIXTURE_TOOL="get_dashboard", FIXTURE_CALL="{}")
    print("PASS fixed errors for wrong tenant, thread, editor, ineligible channels and invalid rules")

    draft = prepare()
    assert draft["model"] == {"status": "pending_review", "current": "available", "backtest": "available"}, draft
    policy = json.loads(draft["review"])
    assert re.fullmatch(r"alr_[0-9a-f]{64}", policy.pop("id"))
    assert policy == {
        "spec_version": 1, "name": "Review-only rule", "type": "threshold", "severity": "warning",
        "enabled": True, "window": "5m", "every": "1m", "for": "5m", "resolve_after": "5m",
        "delay": "60s", "no_data": "keep", "incident_per": "rule", "channels": ["chn_B", "chn_A"],
        "renotify": None, "ownership": {"origin": "user", "pinned": False, "user_modified": []},
        "provenance": {"created_by": "chat", "reason": "private draft rationale"},
        "query": RULE["query"], "condition": {"measure": "error_count", "op": "gt", "value": 10, "resolve_value": 10},
    }, policy
    horizon = CUTOFF - 2 * MINUTE
    assert draft["current"] == {
        "horizon_ns": horizon, "from_ns": horizon - 5 * MINUTE,
        "values": [{"instance": f"private-instance-{index}", "value": 12.5} for index in range(50)],
    }
    assert draft["backtest"] == {
        "from_ns": horizon - 14 * 1440 * MINUTE, "until_ns": horizon, "incident_openings": 3,
        "policy_sha256": sha256(draft["review"].encode()).hexdigest(),
    }
    assert (draft["turn_id"], draft["call_index"], draft["deletion_epoch"]) == (TURN, 2, 1)
    assert draft == prepare()
    assert json.loads(prepare(FIXTURE_INDEX="3")["review"])["id"] != json.loads(draft["review"])["id"]
    assert prepare(mode="empty_current")["current"]["values"] == []
    assert prepare(mode="fresh_watermark")["current"]["horizon_ns"] == CUTOFF - MINUTE
    event = prepare(rule={"name": "Drift", "type": "drift", "level": "breaking"}, mode="must_not_read")
    assert event["model"] == {"status": "pending_review", "current": "unavailable", "backtest": "unavailable"}
    assert event["current"] is None and event["backtest"] is None

    for mode, current, backtest in (
        ("no_watermark", "unavailable", "unavailable"),
        ("stale_watermark", "stale", "stale"),
        ("unavailable_backtest", "available", "unavailable"),
        ("stale_backtest", "available", "stale"),
        ("foreign_backtest", "available", "stale"),
        ("stale_epoch", "available", "stale"),
        ("different_policy", "available", "stale"),
        ("unbounded_backtest", "available", "unavailable"),
        ("too_many_instances", "unavailable", "available"),
    ):
        response = prepare(mode=mode)
        assert response["model"] == {"status": "pending_review", "current": current, "backtest": backtest}, response
        assert response["current"] == (draft["current"] if current == "available" else None)
        assert response["backtest"] == (draft["backtest"] if backtest == "available" else None)

    assert state() == before
    error("alert_authority_changed", mode="deletion_changed")
    assert sql("-c", f"SELECT max(epoch) FROM deletion_requests WHERE project_id = {PROJECT}") == "2"
    assert state() == before
    assert append_deletion(sql, 984, "project") == "3"
    error("chat_scope_denied")
    print("PASS exact replayable draft, bounded evidence, stale reads and deletion fence on " +
          sql("-c", "SHOW server_version"))


def main():
    with TemporaryDirectory(prefix="bind-create-alert-") as scratch:
        work = Path(scratch)
        executable = build(work)
        with database(work) as (url, sql):
            verify(executable, url, sql)


if __name__ == "__main__":
    main()
