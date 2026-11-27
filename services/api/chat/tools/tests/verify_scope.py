#!/usr/bin/env python3
"""Verify chat tool scope through native Mesh and PostgreSQL."""

import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
from tempfile import TemporaryDirectory

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parents[2] / "tests"))
from verify_auth import HIDDEN_ORG
from verify_logs import (FOREIGN, PROJECT, ROOT, USER_ID, VISIBLE_ORG, append_deletion, database, provision,
                         provision_logs_authority)

PEER = "80000000-0000-4000-8000-000000000001"
THREAD = "80000000-0000-4000-8000-000000000002"
OTHER_THREAD = "80000000-0000-4000-8000-000000000003"
DENIED = {"error": "chat_scope_denied"}


def verify(work, executable, url, sql):
    provision(sql)
    provision_logs_authority(sql)
    migration, = (ROOT / "db/migrations/postgres").glob("*_chat_threads.up.sql")
    sql("-1", "-f", migration)
    sql("-c", f"""
      INSERT INTO users(id) VALUES ('{PEER}');
      INSERT INTO memberships(org_id, user_id, role) VALUES ('{VISIBLE_ORG}', '{PEER}', 'viewer');
      INSERT INTO chat_threads(project_id, user_id, id, first_request_id) VALUES
        ({PROJECT}, '{USER_ID}', '{THREAD}', gen_random_uuid()),
        ({PROJECT}, '{PEER}', '{OTHER_THREAD}', gen_random_uuid());
    """)
    env = os.environ | dict(FIXTURE_DATABASE_URL=url.replace("//postgres@", "//bind_api@"), FIXTURE_ORG=VISIBLE_ORG,
                            FIXTURE_PROJECT=PROJECT, FIXTURE_USER=USER_ID, FIXTURE_THREAD=THREAD)

    def scope(**options):
        data = subprocess.check_output([executable], cwd=work, env=env | options, text=True, timeout=8)
        return json.loads(data)

    assert scope() == {"epoch": 0}
    assert scope(FIXTURE_USER=PEER, FIXTURE_THREAD=OTHER_THREAD) == {"epoch": 0}
    assert scope(FIXTURE_THREAD=OTHER_THREAD) == DENIED
    assert scope(FIXTURE_USER=PEER) == DENIED
    assert scope(FIXTURE_PROJECT=FOREIGN, FIXTURE_ORG=HIDDEN_ORG) == DENIED
    assert scope(FIXTURE_ORG=HIDDEN_ORG) == DENIED
    assert append_deletion(sql, 981, "record_ids", [100]) == "1"
    assert scope() == {"epoch": 1}
    sql("-c", f"DELETE FROM memberships WHERE org_id = '{VISIBLE_ORG}' AND user_id = '{PEER}'")
    assert scope(FIXTURE_USER=PEER, FIXTURE_THREAD=OTHER_THREAD) == DENIED
    assert append_deletion(sql, 982, "project") == "2"
    assert scope() == DENIED
    print("PASS chat thread owner, tenant scope, membership revocation and deletion authority on " + sql("-c", "SHOW server_version"))


def main():
    with TemporaryDirectory(prefix="bind-chat-tool-scope-") as tmp:
        work = Path(tmp)
        package = work / "scope"
        shutil.copytree(HERE / "scope", package)
        manifest = package / "mesh.toml"
        manifest.write_text(manifest.read_text().replace('"../.."', json.dumps(str(HERE.parent))))
        executable = work / "gate"
        subprocess.run([os.environ.get("MESHC", "meshc"), "build", package, "-o", executable], check=True, timeout=120)
        with database(work) as (url, sql):
            verify(work, executable, url, sql)


if __name__ == "__main__":
    main()
