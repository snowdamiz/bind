#!/usr/bin/env python3
"""Execute the actual staging role bootstrap in an isolated local PG 16+ cluster."""
import argparse
import os
import re
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
CANONICAL = ROOT.parent.parent / "evals/storage/bootstrap_postgres.sql"
TEMPLATE = ROOT / "roles/postgres/templates/init-roles.sql.j2"
ROLES = re.findall(r"(?m)^CREATE ROLE (\w+) LOGIN", CANONICAL.read_text())
ALL_ROLES = ROLES + ["ops_agent"]


class BootstrapTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.scratch = tempfile.TemporaryDirectory(prefix="bind-pg-bootstrap-")
        cls.addClassCleanup(cls.scratch.cleanup)
        directory = Path(cls.scratch.name)
        cls.data = directory / "data"
        cls.socket = directory / "socket"
        cls.socket.mkdir(mode=0o700)
        cls.env = {"PATH": str(BINDIR) + os.pathsep + os.defpath, "HOME": str(directory), "LC_ALL": "C"}
        cls.bootstrap = directory / "bootstrap.sql"
        rendered = TEMPLATE.read_text().replace("{{ postgres_database_name }}", "bind_fixture")
        if "{{" in rendered or "{%" in rendered:
            raise ValueError("unexpected bootstrap template expression")
        cls.bootstrap.write_text(rendered)
        cls.run_tool("initdb", "-D", str(cls.data), "-U", "fixture_admin", "--no-locale", "-E", "UTF8",
                     "--auth-local=trust", "--auth-host=reject")
        cls.addClassCleanup(cls.run_tool, "pg_ctl", "-D", str(cls.data), "-m", "immediate", "-w", "stop")
        cls.run_tool("pg_ctl", "-D", str(cls.data), "-l", str(directory / "postgres.log"),
                     "-o", f"-c listen_addresses='' -c unix_socket_directories={cls.socket} -c unix_socket_permissions=0700",
                     "-w", "start")

    @classmethod
    def run_tool(cls, name, *args, check=True):
        result = subprocess.run([str(BINDIR / name), *args], env=cls.env, text=True,
                                stdout=subprocess.PIPE, stderr=subprocess.PIPE, check=False, timeout=60)
        if check and result.returncode:
            raise RuntimeError(f"{name}: {result.stderr}")
        return result

    @classmethod
    def psql(cls, *args, check=True):
        return cls.run_tool("psql", "-X", "-v", "ON_ERROR_STOP=1", "-A", "-t", "-h", str(cls.socket),
                            "-U", "fixture_admin", "-d", "postgres", *args, check=check)

    def setUp(self):
        self.psql("-c", "DROP DATABASE IF EXISTS bind_fixture")
        self.psql("-c", "DROP ROLE IF EXISTS " + ", ".join(ALL_ROLES + ["fixture_extra"]))

    def bootstrap_roles(self):
        return self.psql("-f", str(self.bootstrap), check=False)

    def catalog(self):
        return self.psql("-c", """SELECT rolname, rolcanlogin, rolinherit, rolsuper, rolcreatedb,
            rolcreaterole, rolreplication, rolbypassrls, rolconfig
            FROM pg_roles WHERE rolname LIKE 'bind_%' OR rolname = 'ops_agent' ORDER BY rolname""").stdout

    def memberships(self):
        return self.psql("-c", """SELECT r.rolname, m.rolname, a.admin_option, a.inherit_option, a.set_option
            FROM pg_auth_members a JOIN pg_roles r ON r.oid=a.roleid JOIN pg_roles m ON m.oid=a.member
            WHERE r.rolname LIKE 'bind_%' OR m.rolname LIKE 'bind_%'
                OR r.rolname='ops_agent' OR m.rolname='ops_agent' ORDER BY 1,2,3,4,5""").stdout

    def assert_rejected(self):
        before = self.catalog(), self.memberships()
        result = self.bootstrap_roles()
        self.assertNotEqual(result.returncode, 0, "unsafe preexisting role was accepted")
        self.assertIn("Bind role bootstrap refused", result.stderr)
        self.assertEqual((self.catalog(), self.memberships()), before)
        self.assertEqual(self.psql("-c", "SELECT datname FROM pg_database WHERE datname='bind_fixture'").stdout, "")

    def test_fresh_and_idempotent(self):
        initial = None
        for _ in range(2):
            result = self.bootstrap_roles()
            self.assertEqual(result.returncode, 0, result.stderr)
            rows = [row.split("|") for row in self.catalog().splitlines()]
            self.assertEqual({row[0] for row in rows}, set(ALL_ROLES))
            self.assertTrue(all(row[1:8] == ["t", "t", "f", "f", "f", "f", "f"] for row in rows))
            self.assertEqual(self.memberships(), "pg_monitor|ops_agent|f|t|t\n")
            self.assertEqual(self.psql("-c", "SELECT pg_get_userbyid(datdba) FROM pg_database WHERE datname='bind_fixture'").stdout,
                             "bind_migrator\n")
            state = self.catalog(), self.memberships()
            if initial is not None:
                self.assertEqual(state, initial)
            initial = state

    def test_wrong_role_attributes(self):
        for role, attribute in zip(ALL_ROLES, ["SUPERUSER", "CREATEDB", "CREATEROLE", "REPLICATION",
                                              "BYPASSRLS", "NOLOGIN", "NOINHERIT", "SUPERUSER"], strict=True):
            with self.subTest(role=role, attribute=attribute):
                self.setUp()
                self.psql("-c", f"CREATE ROLE {role} LOGIN")
                self.psql("-c", f"ALTER ROLE {role} {attribute}")
                self.assert_rejected()

    def test_wrong_role_memberships(self):
        for grant in ("GRANT fixture_extra TO bind_api", "GRANT bind_api TO fixture_extra",
                      "GRANT fixture_extra TO ops_agent", "GRANT ops_agent TO fixture_extra",
                      "GRANT pg_monitor TO ops_agent WITH ADMIN OPTION",
                      "GRANT pg_monitor TO ops_agent WITH INHERIT FALSE",
                      "GRANT pg_monitor TO ops_agent WITH SET FALSE"):
            with self.subTest(grant=grant):
                self.setUp()
                self.psql("-c", "CREATE ROLE bind_api LOGIN; CREATE ROLE ops_agent LOGIN; CREATE ROLE fixture_extra")
                self.psql("-c", grant)
                self.assert_rejected()


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--bindir", type=Path, required=True, help="already installed PostgreSQL 16+ tool directory")
    options = parser.parse_args()
    BINDIR = options.bindir.resolve()
    print(subprocess.check_output([str(BINDIR / "postgres"), "--version"], text=True).strip(), flush=True)
    unittest.main(argv=[__file__, "-v"])
