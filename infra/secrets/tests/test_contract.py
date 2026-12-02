"""Synthetic-only tests; no controller keys, host key, service manager, or network."""
import base64
import copy
import importlib.util
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

sys.dont_write_bytecode = True
ROOT = Path(__file__).resolve().parents[1]
SCRIPTS = ROOT / "scripts"
sys.path.insert(0, str(SCRIPTS))
from secret_contract import (ContractError, HOSTS, UNITS, load_manifest, read_json,
                             select_host, shape, strict_json, validate_payload, validate_sops, verify_shape)


def module(name, filename):
    spec = importlib.util.spec_from_file_location(name, SCRIPTS / filename)
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


deliver = module("deliver", "deliver-credentials.py")
audit = module("audit", "audit-secrets.py")
render = module("render", "render-dropins.py")


def encoded(data):
    return base64.b64encode(data).decode()


def map_shape(expected, transform):
    return {key: transform(value) if "sops_path" in value else map_shape(value, transform)
            for key, value in expected.items()}


def synthetic(cred, version="first"):
    label = f"synthetic-{version}-{cred['sops_path']}"
    if cred["format"] == "postgres_url":
        return f"postgresql://fixture:{label}@db.example.invalid:5432/bind?sslmode=verify-full"
    if cred["format"] in ("pem", "certificate_pem"):
        # Deliberately not a usable key/certificate. Tests verify text structure and transport only.
        kind = "CERTIFICATE" if cred["format"] == "certificate_pem" else "PRIVATE " + "KEY"
        return f"-----BEGIN {kind}-----\n{encoded(label.encode())}\n-----END {kind}-----\n"
    return label


def fake_sops(manifest):
    # Structure-only, deliberately not decryptable ciphertext or a real age key.
    enc = f"ENC[AES256_GCM,data:{encoded(b'synthetic ciphertext')},iv:{encoded(bytes(32))},tag:{encoded(bytes(16))},type:str]"
    doc = map_shape(shape(manifest), lambda _: enc)
    doc["sops"] = {
        "age": [{"recipient": "age1" + "q" * 58,
                 "enc": "-----BEGIN AGE ENCRYPTED FILE-----\n" +
                        encoded(b"age-encryption.org/v1\nsynthetic envelope") +
                        "\n-----END AGE ENCRYPTED FILE-----\n"}],
        "mac": f"ENC[AES256_GCM,data:{encoded(bytes(128))},iv:{encoded(bytes(32))},tag:{encoded(bytes(16))},type:str]",
        "version": "3.13.3",
        "lastmodified": "2026-11-27T12:00:00Z",
        "unencrypted_suffix": "_unencrypted",
    }
    return doc


class ContractTests(unittest.TestCase):
    def setUp(self):
        self.manifest = load_manifest()
        self.source = map_shape(shape(self.manifest), synthetic)
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.work = Path(self.temp.name)

    def write(self, path, data):
        path.write_text(json.dumps(data))
        return path

    def test_schema_example_matches_manifest_and_consumer_names(self):
        schema = read_json(ROOT / "examples/staging.schema.example.json")
        verify_shape(schema, shape(self.manifest), lambda value, cred, path: self.assertEqual(value, f"<set-via-sops:{path}>"))
        required = {
            "bind-gateway": {"gateway_pg_url", "stream_register_token", "r2_segments_access_key_id",
                             "r2_segments_secret_access_key", "tls_certificate_pem", "tls_private_key_pem"},
            "bind-loader": {"loader_database_url", "stream_register_database_url", "stream_register_token",
                            "r2_segments_access_key_id", "r2_segments_secret_access_key"},
            "bind-api": {"auth_database_url", "github_app_client_secret", "github_oauth_client_secret",
                         "github_webhook_secret", "email_api_key", "openrouter_api_key", "clickhouse_password",
                         "clickhouse_dash_long_password", "clickhouse_chat_password", "clickhouse_chat_long_password",
                         "chat_meter_database_url", "tls_certificate_pem", "tls_private_key_pem"},
            "bind-worker": {"app_profile_database_url", "field_stats_database_url", "field_stats_queue_database_url",
                            "dashboard_runs_database_url", "github_redelivery_database_url",
                            "github_redelivery_queue_database_url", "notify_database_url", "notify_queue_database_url",
                            "clickhouse_dash_password", "clickhouse_dash_long_password", "clickhouse_field_stats_password",
                            "github_app_private_key_pem", "openrouter_api_key", "email_api_key"},
            "bind-worker-sandbox": {"postgres_password"},
        }
        self.assertEqual(required, {unit: {c["name"] for c in spec["credentials"]}
                                    for unit, spec in self.manifest["units"].items()})

    def test_direct_mesh_tls_credentials_are_bound_to_each_public_unit(self):
        # D21: Cloudflare connects directly to the two Mesh origins. Each
        # gets its own TLS pair, and only its unit receives the file paths.
        tls = {"BIND_TLS_CERT": "tls_certificate_pem", "BIND_TLS_KEY_PATH": "tls_private_key_pem"}
        for host in HOSTS:
            public_unit = f"bind-{host}"
            payload = select_host(self.source, self.manifest, host)
            for unit, values in payload["units"].items():
                with self.subTest(host=host, unit=unit):
                    text = render.render_dropin(self.manifest, unit)
                    if unit == public_unit:
                        for variable, name in tls.items():
                            self.assertEqual(values[name], self.source["services"][unit.replace("-", "_")][name])
                            self.assertIn(f"Environment={variable}=%d/{name}\n", text)
                            self.assertIn(f"/bind-current/{unit}/{name}.cred\n", text)
                    else:
                        for variable, name in tls.items():
                            self.assertNotIn(name, values)
                            self.assertNotIn(variable, text)
                            self.assertNotIn(name, text)
        for name in tls.values():
            self.assertNotEqual(self.source["services"]["bind_gateway"][name],
                                self.source["services"]["bind_api"][name])

    def test_manifest_rejects_unsafe_schema(self):
        def mutate(func):
            m = copy.deepcopy(self.manifest)
            func(m)
            with self.assertRaises(ContractError):
                load_manifest(self.write(self.work / "manifest.json", m))
        mutate(lambda m: m["host_profiles"]["gateway"].append("bind-api"))
        mutate(lambda m: m["units"]["bind-worker-sandbox"]["credentials"].append(
            copy.deepcopy(m["units"]["bind-worker"]["credentials"][0])))
        mutate(lambda m: m["units"]["bind-worker-sandbox"]["credentials"][0].update(
            sops_path="services.bind_worker.postgres_password"))
        mutate(lambda m: m["units"]["bind-api"]["credentials"][0].update(name="../escape"))
        mutate(lambda m: m["units"]["bind-loader"]["credentials"].append(m["units"]["bind-loader"]["credentials"][0]))
        mutate(lambda m: m["units"]["bind-api"]["credentials"][0].pop("format"))
        mutate(lambda m: m["units"]["bind-api"]["file_env"].update(BIND_TEST_FILE="foreign"))
        mutate(lambda m: m["units"]["bind-api"].update(user="root"))

    def test_duplicate_and_malformed_json(self):
        for raw in (b'{"a":"fixture","a":"fixture2"}', b'{"a":NaN}', b'["invalid"'):
            with self.subTest(raw=raw), self.assertRaises(ContractError):
                strict_json(raw)

    def test_structural_sops_validation(self):
        validate_sops(fake_sops(self.manifest), self.manifest)
        mutations = [
            lambda d: d["services"]["bind_api"].pop("github_app_client_secret"),
            lambda d: d["services"]["bind_gateway"].update(gateway_pg_url="plaintext-marker"),
            lambda d: d["services"]["bind_gateway"].update(gateway_pg_url=["plaintext-marker"]),
            lambda d: d["services"]["bind_gateway"].update(gateway_pg_url=None),
            lambda d: d["services"]["bind_gateway"].update(gateway_pg_url="ENC[AES256_GCM,data:x,type:str]"),
            lambda d: d["services"]["bind_api"].update(extra="plaintext-marker"),
            lambda d: d["sops"].pop("mac"),
            lambda d: d["sops"].update(mac=d["services"]["bind_gateway"]["gateway_pg_url"]),
            lambda d: d["sops"].update(lastmodified="2026-13-99T12:00:00Z"),
            lambda d: d["sops"].update(age=[]),
            lambda d: d["sops"]["age"][0].update(enc="plaintext-marker"),
            lambda d: d["sops"].update(encrypted_regex=".*"),
            lambda d: d["sops"].update(mac_only_encrypted=True),
            lambda d: d["sops"].update(pgp=[{"enc": "plaintext-marker"}]),
        ]
        for mutate in mutations:
            doc = fake_sops(self.manifest)
            mutate(doc)
            with self.subTest(mutation=mutate), self.assertRaises(ContractError) as error:
                validate_sops(doc, self.manifest)
            self.assertNotIn("plaintext-marker", str(error.exception))

    def test_prepare_requires_entire_schema_even_if_not_delivered(self):
        missing = copy.deepcopy(self.source)
        missing["services"]["bind_api"].pop("github_app_client_secret")
        invalid = copy.deepcopy(self.source)
        invalid["services"]["bind_api"]["github_app_client_secret"] = []
        for source in (missing, invalid):
            with self.assertRaises(ContractError):
                select_host(source, self.manifest, "gateway")

    def test_prepartition_shared_source_is_single_leaf_and_validated_for_all_consumers(self):
        for host in HOSTS:
            for owner in HOSTS["gateway"]:
                shadow = copy.deepcopy(self.source)
                shadow["services"][owner.replace("-", "_")]["stream_register_token"] = "synthetic-shadow"
                with self.assertRaises(ContractError) as error:
                    select_host(shadow, self.manifest, host)
                self.assertNotIn("synthetic-shadow", str(error.exception))
            for value in (None, "", [], {"bind_gateway": "synthetic-first", "bind_loader": "synthetic-second"}):
                invalid = copy.deepcopy(self.source)
                invalid["shared"]["stream_register_token"] = value
                with self.assertRaises(ContractError):
                    select_host(invalid, self.manifest, host)
        # A shared source leaf is represented only once in shape(). Validation
        # must nevertheless check both consumer specs, even on the other host.
        manifest = copy.deepcopy(self.manifest)
        gateway_token = next(c for c in manifest["units"]["bind-gateway"]["credentials"]
                             if c["name"] == "stream_register_token")
        gateway_token["format"] = "base64_32b"
        with self.assertRaises(ContractError):
            select_host(self.source, manifest, "api")

    def test_invalid_values(self):
        for value in ("", " ", None, False, [], "postgres://name:fixture@db.example.invalid/bind",
                      "postgres://name:fixture@db.example.invalid/bind?sslmode=disable", "<set-via-sops:example>"):
            with self.subTest(value=value):
                src = copy.deepcopy(self.source)
                src["services"]["bind_gateway"]["gateway_pg_url"] = value
                with self.assertRaises(ContractError):
                    select_host(src, self.manifest, "gateway")

    def test_host_only_payloads_and_receiver_boundaries(self):
        for host, units in HOSTS.items():
            selected = select_host(self.source, self.manifest, host)
            wire = json.dumps(selected)
            self.assertEqual(set(selected["units"]), set(units))
            self.assertEqual(validate_payload(selected, self.manifest, host), selected["units"])
            for unit in set(UNITS) - set(units):
                self.assertNotIn(unit, wire)
                for value in self.source["services"][unit.replace("-", "_")].values():
                    self.assertNotIn(value, wire)
            mismatch = next(h for h in HOSTS if h != host)
            with self.assertRaises(ContractError):
                validate_payload(selected, self.manifest, mismatch)
        gateway = select_host(self.source, self.manifest, "gateway")
        gateway["units"]["bind-api"] = {"github_app_client_secret": "synthetic-foreign"}
        with self.assertRaises(ContractError):
            validate_payload(gateway, self.manifest, "gateway")
        api = select_host(self.source, self.manifest, "api")
        api["units"]["bind-worker-sandbox"]["github_app_private_key_pem"] = "synthetic-foreign"
        with self.assertRaises(ContractError):
            validate_payload(api, self.manifest, "api")
        self.assertEqual(select_host(self.source, self.manifest, "gateway")["units"]["bind-loader"]["stream_register_token"],
                         select_host(self.source, self.manifest, "gateway")["units"]["bind-gateway"]["stream_register_token"])

    def test_receiver_rejects_inconsistent_shared_token_before_touching_store(self):
        good = select_host(self.source, self.manifest, "gateway")
        self.assertEqual(validate_payload(good, self.manifest, "gateway"), good["units"])
        # Identically named but independently scoped credentials are not shared.
        self.assertNotEqual(good["units"]["bind-gateway"]["r2_segments_secret_access_key"],
                            good["units"]["bind-loader"]["r2_segments_secret_access_key"])
        for owner in HOSTS["gateway"]:
            bad = copy.deepcopy(good)
            bad["units"][owner]["stream_register_token"] = "synthetic-inconsistent-token"
            with self.subTest(owner=owner), self.assertRaisesRegex(
                    ContractError, r"^inconsistent shared credential: shared\.stream_register_token$"):
                validate_payload(bad, self.manifest, "gateway")
            with patch.object(deliver, "locked_store") as lock, patch.object(deliver, "encrypt_file") as encrypt:
                with self.assertRaises(ContractError):
                    deliver.install(self.work / "store", self.manifest, "gateway", bad)
                lock.assert_not_called()
                encrypt.assert_not_called()
            self.assertFalse((self.work / "store").exists())

    def test_controller_filters_before_output_and_uses_only_encrypted_stdin_for_sops(self):
        encrypted = self.write(self.work / "synthetic.sops.json", fake_sops(self.manifest))
        fake_key_path = self.work / "not-a-real-key.agekey"
        output = json.dumps(self.source).encode()
        with patch.object(deliver.subprocess, "run", return_value=subprocess.CompletedProcess([], 0, stdout=output)) as run:
            payload = deliver.prepare(self.manifest, "gateway", encrypted, fake_key_path)
        self.assertEqual(payload, select_host(self.source, self.manifest, "gateway"))
        command = run.call_args.args[0]
        options = run.call_args.kwargs
        self.assertNotIn("--ignore-mac", command)
        self.assertEqual(options["input"], encrypted.read_bytes())
        self.assertEqual(set(options["env"]), {"PATH", "LANG", "SOPS_AGE_KEY_FILE"})
        self.assertEqual(options["stderr"], subprocess.DEVNULL)
        with patch.object(deliver.subprocess, "run", return_value=subprocess.CompletedProcess(
                [], 1, stdout=b"unexpected secret", stderr=b"unexpected secret")):
            with self.assertRaisesRegex(ContractError, "^SOPS decryption or MAC verification failed$"):
                deliver.prepare(self.manifest, "gateway", encrypted, fake_key_path)

    def test_receiver_cli_rejects_environment_and_wrong_host_without_output(self):
        payload = select_host(self.source, self.manifest, "api")
        command = [sys.executable, str(SCRIPTS / "deliver-credentials.py"), "--host", "gateway", "--from-stdin-json",
                   "--dry-run", "--credstore-dir", str(self.work / "store")]
        missing = select_host(self.source, self.manifest, "gateway")
        missing["units"]["bind-loader"].pop("stream_register_token")
        inconsistent = select_host(self.source, self.manifest, "gateway")
        inconsistent["units"]["bind-loader"]["stream_register_token"] = "synthetic-inconsistent-token"
        for value in (payload, self.source, missing, inconsistent):
            result = subprocess.run(command, input=json.dumps(value), text=True, capture_output=True)
            self.assertNotEqual(result.returncode, 0)
            self.assertEqual(result.stdout, "")
            self.assertNotIn("synthetic-", result.stderr)
            self.assertFalse((self.work / "store").exists())
        result = subprocess.run(command, input=json.dumps(select_host(self.source, self.manifest, "gateway")),
                                text=True, capture_output=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout, "")

    def test_host_encryption_is_name_bound_and_no_plaintext_in_args_or_environment(self):
        target = self.work / "encrypted.cred"
        with patch.object(deliver.subprocess, "run", return_value=subprocess.CompletedProcess([], 0, stdout=b"fake ciphertext")) as run:
            deliver.encrypt_file(target, "postgres_password", "synthetic-unique-marker")
        command = run.call_args.args[0]
        kwargs = run.call_args.kwargs
        self.assertIn("--name=postgres_password", command)
        self.assertIn("--with-key=host", command)
        self.assertNotIn("synthetic-unique-marker", repr(command) + repr(kwargs["env"]))
        self.assertEqual(kwargs["input"], b"synthetic-unique-marker")
        self.assertEqual(target.read_bytes(), b"fake ciphertext")
        self.assertEqual(target.stat().st_mode & 0o777, 0o400)

    def test_atomic_generation_and_rollback(self):
        # Stub only encryption: exercise real directory creation, locking, fsync, rename and rollback.
        import hashlib
        def fake_encrypt(path, name, value):
            deliver.write_file(path, hashlib.sha256((name + value).encode()).digest(), 0o400)
        root = self.work / "store"
        host = "gateway"
        first = select_host(self.source, self.manifest, host)
        other = select_host(map_shape(shape(self.manifest), lambda c: synthetic(c, "second")), self.manifest, host)
        with patch.object(deliver, "encrypt_file", side_effect=fake_encrypt):
            generation1 = deliver.install(root, self.manifest, host, first)
            active = root / deliver.CURRENT
            first_files = {p.relative_to(active): p.read_bytes() for p in active.rglob("*.cred")}
            self.assertEqual(len(first_files), sum(len(v) for v in first["units"].values()))
            self.assertEqual(root.stat().st_mode & 0o777, 0o700)
            for unit in first["units"]:
                self.assertEqual((active / unit).stat().st_mode & 0o777, 0o700)
            self.assertNotIn("synthetic-", repr(first_files))
            inconsistent = copy.deepcopy(other)
            inconsistent["units"]["bind-loader"]["stream_register_token"] = first["units"]["bind-loader"]["stream_register_token"]
            with patch.object(deliver, "encrypt_file") as encrypt, self.assertRaises(ContractError):
                deliver.install(root, self.manifest, host, inconsistent)
            encrypt.assert_not_called()
            self.assertEqual(deliver.current_name(root), generation1)
            self.assertEqual(first_files, {p.relative_to(active): p.read_bytes() for p in active.rglob("*.cred")})
            self.assertEqual(len(list((root / deliver.GENERATIONS).iterdir())), 1)
            count = 0
            def fail_after_first(path, name, value):
                nonlocal count
                count += 1
                if count == 2:
                    raise ContractError("injected encryption failure")
                fake_encrypt(path, name, value)
            with patch.object(deliver, "encrypt_file", side_effect=fail_after_first), self.assertRaises(ContractError):
                deliver.install(root, self.manifest, host, other)
            self.assertEqual(deliver.current_name(root), generation1)
            self.assertEqual(first_files, {p.relative_to(active): p.read_bytes() for p in active.rglob("*.cred")})
            self.assertEqual(len(list((root / deliver.GENERATIONS).iterdir())), 1)
            with patch.object(deliver, "switch", side_effect=OSError("synthetic rename failure")), self.assertRaises(OSError):
                deliver.install(root, self.manifest, host, other)
            self.assertEqual(deliver.current_name(root), generation1)
            self.assertEqual(len(list((root / deliver.GENERATIONS).iterdir())), 1)
            generation2 = deliver.install(root, self.manifest, host, other)
            self.assertNotEqual(generation1, generation2)
            self.assertNotEqual(first_files, {p.relative_to(active): p.read_bytes() for p in active.rglob("*.cred")})
            self.assertEqual(deliver.rollback(root, self.manifest, host), generation1)
            self.assertEqual(first_files, {p.relative_to(active): p.read_bytes() for p in active.rglob("*.cred")})
            with self.assertRaises(ContractError):
                deliver.install(root, self.manifest, "api", select_host(self.source, self.manifest, "api"))

    def test_reject_insecure_store_and_symlinks(self):
        root = self.work / "store"
        root.mkdir(mode=0o700)
        # mkdir applies the inherited umask (077 in the disposable host gate).
        root.chmod(0o755)
        self.assertEqual(root.lstat().st_mode & 0o777, 0o755)
        payload = select_host(self.source, self.manifest, "gateway")
        with patch.object(deliver, "encrypt_file", side_effect=AssertionError("unsafe store reached encryption")) as encrypt:
            with self.assertRaises(ContractError):
                deliver.install(root, self.manifest, "gateway", payload)
            self.assertEqual(list(root.iterdir()), [])
            root.chmod(0o700)
            link = self.work / "link"
            link.symlink_to(root)
            with self.assertRaises(ContractError):
                deliver.install(link, self.manifest, "gateway", payload)
            self.assertEqual(list(root.iterdir()), [])
            encrypt.assert_not_called()

    def rendered(self, host=None):
        directory = self.work / "systemd"
        for file, content in render.expected_files(self.manifest, directory).items():
            owner = audit.unit_owners(file)[0]
            if host and owner not in HOSTS[host]:
                continue
            file.parent.mkdir(parents=True, exist_ok=True)
            file.write_text(content)
            (directory / UNITS[owner]).write_text(
                f"[Service]\nUser={owner}\nGroup={owner}\nEnvironment=BIND_ENV=staging\n")
        return directory

    def test_generated_parity_and_valid_rendered_configuration(self):
        self.assertEqual(render.check(self.manifest, ROOT / "systemd"), [])
        directory = self.rendered("api")
        with (directory / UNITS["bind-api"]).open("a") as unit:
            unit.write('Environment="BIND_API_HOST=example.invalid" "BIND_CLICKHOUSE_URL=https://db.example.invalid:8443"\n')
        self.assertEqual(audit.audit_systemd_dir(directory, self.manifest, host="api", require_base=True), [])
        self.assertTrue(audit.audit_systemd_dir(directory, self.manifest, host="gateway"))

    def test_disposable_roundtrip_renders_real_dropins_for_every_instance(self):
        import hashlib
        from systemd_roundtrip import render_fixture
        expected = {}
        for host in HOSTS:
            directory = self.work / host
            directory.mkdir()
            credstore = self.work / f"{host}-store"
            fixtures = render_fixture(self.manifest, host, credstore, directory,
                                      self.work / "probe.py", self.source)
            expected.update(fixtures)
            for unit, values in select_host(self.source, self.manifest, host)["units"].items():
                spec = self.manifest["units"][unit]
                dropin = directory / f"{UNITS[unit]}.d" / self.manifest["dropin_filename"]
                self.assertEqual(dropin.read_text(), render.render_dropin(self.manifest, unit, str(credstore)))
                self.assertIn(f"User={unit}\nGroup={unit}\n", (directory / UNITS[unit]).read_text())
                unit_fixtures = [fixture for fixture in fixtures.values() if fixture["user"] == unit]
                self.assertEqual(len(unit_fixtures), len(spec["instances"]) or 1)
                for fixture in unit_fixtures:
                    self.assertEqual(fixture["credentials"], {name: hashlib.sha256(value.encode()).hexdigest()
                                                               for name, value in values.items()})
                    self.assertEqual(fixture["file_env"], spec.get("file_env", {}))
        self.assertEqual(set(expected), {"bind-gateway@a.service", "bind-gateway@b.service", "bind-loader@0.service",
                                         "bind-api@a.service", "bind-api@b.service", "bind-worker.service",
                                         "bind-worker-sandbox.service"})
        self.assertEqual({fixture["user"] for fixture in expected.values()}, set(UNITS))

    def test_disposable_probe_checks_environment_identity_and_foreign_credentials(self):
        import hashlib
        from types import SimpleNamespace
        import systemd_roundtrip_probe as probe
        instance = "bind-api@a.service"
        own = self.work / instance
        other = self.work / "bind-worker.service"
        own.mkdir()
        other.mkdir()
        (own / "auth_database_url").write_bytes(b"synthetic-own")
        foreign = other / "email_api_key"
        foreign.write_bytes(b"synthetic-foreign")
        expected = {
            instance: {"user": "bind-api", "credentials": {"auth_database_url": hashlib.sha256(b"synthetic-own").hexdigest()},
                       "file_env": {"BIND_AUTH_DATABASE_URL_FILE": "auth_database_url"},
                       "encrypted_dir": str(self.work / "unreadable-store")},
            other.name: {"user": "bind-worker", "credentials": {foreign.name: hashlib.sha256(b"synthetic-foreign").hexdigest()}},
        }
        env = {"CREDENTIALS_DIRECTORY": str(own), "BIND_AUTH_DATABASE_URL_FILE": str(own / "auth_database_url")}
        with patch.object(probe.pwd, "getpwnam", return_value=SimpleNamespace(pw_uid=101)), \
                patch.object(probe.grp, "getgrnam", return_value=SimpleNamespace(gr_gid=102)), \
                patch.object(probe.os, "getuid", return_value=101), patch.object(probe.os, "geteuid", return_value=101), \
                patch.object(probe.os, "getgid", return_value=102), patch.object(probe.os, "getegid", return_value=102), \
                patch.object(probe.os, "getgroups", return_value=[102]), patch.dict(probe.os.environ, env, clear=True):
            probe.verify(expected, instance, False)
            with self.assertRaisesRegex(AssertionError, "foreign credential readable"):
                probe.verify(expected, instance, True)
            foreign.unlink()
            probe.verify(expected, instance, True)
            with patch.dict(probe.os.environ, {"BIND_AUTH_DATABASE_URL_FILE": "synthetic-own"}), self.assertRaises(AssertionError):
                probe.verify(expected, instance, True)
            with patch.object(probe.os, "geteuid", return_value=0), self.assertRaises(AssertionError):
                probe.verify(expected, instance, True)

    def test_audit_rejects_unsafe_rendered_overrides_and_drift(self):
        directory = self.rendered()
        target = directory / "bind-api@a.service.d" / "99-extra.conf"
        target.parent.mkdir()
        cases = [
            "EnvironmentFile=/some/path",
            "Environment=BIND_AUTH_DATABASE_URL=synthetic-marker",
            'Environment="BIND_CLICKHOUSE_URL=https://user:synthetic-marker@db.example.invalid"',
            "Environment=BIND_R2_ACCESS_KEY_ID=synthetic-marker",
            "Environment=BIND_AUTH_DATABASE_URL_FILE=/tmp/other",
            "Environment=BIND_TLS_KEY_PATH=/etc/bind/tls/origin.key",
            "Environment=BIND_PG_SSLMODE=disable",
            "Environment=CREDENTIALS_DIRECTORY=/tmp/other",
            "PassEnvironment=BIND_SECRET",
            "ImportCredential=*",
            "LoadCredential=foo:/tmp/file",
            "SetCredentialEncrypted=foo:synthetic-marker",
            "LoadCredentialEncrypted=auth_database_url:/etc/credstore.encrypted/bind-current/bind-api/auth_database_url.cred",
            "LoadCredentialEncrypted=",
            "User=root",
            "ExecStart=+/usr/bin/true",
        ]
        for case in cases:
            target.write_text("[Service]\n" + case + "\n")
            findings = audit.audit_systemd_dir(directory, self.manifest)
            self.assertTrue(findings, case)
            self.assertNotIn("synthetic-marker", repr(findings))
        target.unlink()
        sandbox = directory / UNITS["bind-worker-sandbox"]
        sandbox.write_text("[Service]\nUser=bind-worker-sandbox\nEnvironment=BIND_WORKER_ROLE=trusted\n")
        self.assertTrue(audit.audit_systemd_dir(directory, self.manifest))
        sandbox.write_text("[Service]\nUser=bind-worker-sandbox\nEnvironment=BIND_WORKER_ROLE=sandbox\nLoadCredentialEncrypted=github_app_private_key_pem:/etc/credstore.encrypted/bind-current/bind-worker/github_app_private_key_pem.cred\n")
        self.assertTrue(audit.audit_systemd_dir(directory, self.manifest))
        sandbox.write_text("[Service]\nUser=bind-worker-sandbox\nGroup=bind-worker-sandbox\n")
        (directory / "service.d").mkdir()
        (directory / "service.d" / "99-extra.conf").write_text("[Service]\nImportCredential=*\n")
        self.assertTrue(audit.audit_systemd_dir(directory, self.manifest))
        (directory / "service.d" / "99-extra.conf").unlink()
        dropin = directory / f'{UNITS["bind-api"]}.d' / self.manifest["dropin_filename"]
        dropin.write_text(dropin.read_text().replace("github_app_client_secret.cred", "wrong.cred"))
        self.assertTrue(audit.audit_systemd_dir(directory, self.manifest))


if __name__ == "__main__":
    unittest.main()
