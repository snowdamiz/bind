"""Offline driver checks: no subprocesses, sockets, database, or credentials."""

import contextlib
import io
from pathlib import Path
import unittest
from unittest.mock import patch

import verify


class DriverPreflightTests(unittest.TestCase):
    def test_missing_canonical_table_stops_preflight(self):
        with patch.object(Path, "is_file", autospec=True) as is_file:
            is_file.side_effect = lambda path: path == verify.ACCOUNTS
            with self.assertRaisesRegex(RuntimeError, "canonical migrations missing") as raised:
                verify.require_migrations()
            self.assertIn("20261126200440_sign_in_attempts.up.sql", str(raised.exception))
            self.assertIn("20261126200440_sign_in_attempts.down.sql", str(raised.exception))

    def test_all_canonical_migration_paths_are_sufficient_for_preflight(self):
        with patch.object(Path, "is_file", return_value=True) as is_file:
            verify.require_migrations()
        self.assertEqual(is_file.call_count, 3)

    def test_exact_native_revision_is_required(self):
        with patch.object(verify.subprocess, "check_output") as version:
            version.return_value = f"meshc fixture (git {verify.MESH_REVISION})"
            with contextlib.redirect_stdout(io.StringIO()):
                verify.require_compiler("meshc-fixture", verify.MESH_REVISION)
            version.assert_called_once_with(
                ["meshc-fixture", "--version"], text=True, timeout=15,
            )
            version.return_value = "meshc fixture (git " + "0" * 40 + ")"
            with self.assertRaisesRegex(RuntimeError, "required revision"):
                verify.require_compiler("meshc-fixture", verify.MESH_REVISION)
            version.reset_mock()
            with self.assertRaisesRegex(RuntimeError, "exact 40-character Git SHA"):
                verify.require_compiler("meshc-fixture", "f8050490")
            version.assert_not_called()

    def test_driver_constructs_a_synthetic_connection_environment(self):
        fixture_env = {
            "PATH": "/synthetic/bin",
            "PGHOST": "unused-host",
            "PGSERVICE": "unused-service",
            "PGPASSFILE": "/unused-path",
            "BIND_SESSION_TEST_DATABASE_URL": "unused-dsn",
            "BIND_SESSION_TEST_DB_PORT": "0",
        }
        with patch.dict(verify.os.environ, fixture_env, clear=True):
            env = verify.local_environment(Path("/synthetic/fixture"))
        self.assertEqual(env, {
            "PATH": "/synthetic/bin",
            "PGPASSFILE": "/synthetic/fixture/unused-pgpass",
            "PGSERVICEFILE": "/synthetic/fixture/unused-pgservice",
        })

    def test_preflight_never_builds_or_starts_integration_fixture(self):
        with (
            patch("sys.argv", ["verify.py", "--preflight"]),
            patch.dict(verify.os.environ, {"MESHC": "meshc-fixture"}, clear=True),
            patch.object(verify, "require_migrations") as migrations,
            patch.object(verify, "require_compiler") as compiler,
            patch.object(verify.subprocess, "run") as run,
            patch.object(verify, "verify_postgres") as postgres,
            patch.object(verify.tempfile, "TemporaryDirectory") as directory,
            contextlib.redirect_stdout(io.StringIO()) as output,
        ):
            verify.main()
        migrations.assert_called_once_with()
        compiler.assert_called_once_with("meshc-fixture", verify.MESH_REVISION)
        run.assert_not_called()
        postgres.assert_not_called()
        directory.assert_not_called()
        self.assertIn("PASS: migration files and native compiler revision available", output.getvalue())


if __name__ == "__main__":
    unittest.main()
