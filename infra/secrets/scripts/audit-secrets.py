#!/usr/bin/env python3
"""Audit JSON SOPS structure, generated drop-ins and rendered Bind systemd units.

Static checks are intentionally strict, not a substitute for the disposable host
gate (systemctl cat/show, actual service users and credential visibility).
"""
from __future__ import annotations

import argparse
import importlib.util
import re
import shlex
import sys
from pathlib import Path
from urllib.parse import urlsplit

sys.dont_write_bytecode = True
from secret_contract import (ContractError, HOSTS, MANIFEST, ROOT, UNITS, load_manifest, require, read_json,
                             shape, validate_sops, verify_shape)

spec = importlib.util.spec_from_file_location("render_dropins", Path(__file__).with_name("render-dropins.py"))
render = importlib.util.module_from_spec(spec)
spec.loader.exec_module(render)

AGE_SECRET_PREFIX = "AGE-SECRET-" + "KEY-1"
PEM_PRIVATE_RE = re.compile(r"-----BEGIN [A-Z0-9 ]*PRIVATE " + r"KEY-----")

# Explicit nonsecret configuration. A secret-looking variable name isn't a sufficient audit.
COMMON = {
    "BIND_ENV", "HTTP_PORT", "BIND_LISTEN_ADDR", "BIND_PRIVATE_LISTEN_ADDR", "BIND_PG_HOST", "BIND_PG_PORT", "BIND_PG_SSLMODE",
    "BIND_PG_SSLROOTCERT", "BIND_OVERRIDES_PATH", "MESH_SCHEDULER_MAX_WORKERS",
}
STORE = {"BIND_R2_ENDPOINT", "BIND_R2_REGION", "BIND_R2_SEGMENTS_BUCKET"}
CLICKHOUSE = {"BIND_CLICKHOUSE_URL", "BIND_CLICKHOUSE_CA"}
ENV_KEYS = {
    "bind-gateway": COMMON | STORE | {"BIND_GATEWAY_ID", "BIND_SHARD_COUNT", "BIND_LOADER_REGISTER_ORIGIN",
                                     "BIND_TLS_CLIENT_CA_FILE", "BIND_TLS_REQUIRE_CLIENT_CERT", "BIND_TLS_HOSTNAME"},
    "bind-loader": COMMON | STORE | {"BIND_SHARD_ID", "BIND_SHARD_COUNT", "BIND_OBJECT_STORE_HOST",
                                     "BIND_OBJECT_STORE_BUCKET", "BIND_OBJECT_STORE_REGION", "BIND_OBJECT_STORE_TLS",
                                     "BIND_LOADER_REQUEST_WRITES", "BIND_LOADER_RETIRE_PAYLOADS"},
    "bind-api": COMMON | CLICKHOUSE | {
        "BIND_APP_ORIGIN", "BIND_API_HOST", "BIND_ADMIN_HOST", "BIND_API_ORIGIN", "BIND_INGEST_ORIGIN",
        "BIND_WS_LISTEN_ADDR", "BIND_INSTALL_WS_PORT", "BIND_LOGS_WS_PORT", "BIND_CHAT_WS_PORT",
        "BIND_LOGS_CLICKHOUSE_URL", "BIND_AUTH_EMAIL_SENDER", "BIND_AUTH_EMAIL_TEMPLATE",
        "BIND_AUTH_SUPPORT_EMAIL", "BIND_AUTH_POSTMARK_ENDPOINT", "BIND_AUTH_CLIENT_IP_HEADER",
        "BIND_PUBLIC_DAILY_BYTE_CAP", "BIND_GITHUB_APP_SLUG", "BIND_GITHUB_APP_CLIENT_ID",
        "BIND_GITHUB_OAUTH_CLIENT_ID", "BIND_GITHUB_WEBHOOK", "BIND_CHAT_EXECUTION",
        "BIND_CHAT_FAST_MODEL", "BIND_CHAT_FAST_ENDPOINTS", "BIND_CHAT_FAST_RESERVED_NUSD",
        "BIND_CHAT_STRONG_MODEL", "BIND_CHAT_STRONG_ENDPOINTS", "BIND_CHAT_STRONG_RESERVED_NUSD",
        "BIND_TLS_CLIENT_CA_FILE", "BIND_TLS_REQUIRE_CLIENT_CERT", "BIND_TLS_HOSTNAME",
    },
    "bind-worker": COMMON | STORE | CLICKHOUSE | {
        "BIND_WORKER_ROLE", "BIND_R2_BACKUPS_BUCKET", "BIND_R2_EXPORTS_BUCKET", "BIND_APP_ORIGIN",
        "BIND_APP_PROFILE_FAST_ENDPOINTS", "BIND_APP_PROFILE_RESERVED_NUSD",
        "BIND_FIELD_STATS_PROJECTS_FILE", "BIND_FIELD_STATS_CLICKHOUSE_URL",
        "BIND_DASHBOARD_RUNS_PROJECTS_FILE", "BIND_DASHBOARD_RUNS_CLICKHOUSE_URL",
        "BIND_DASHBOARD_RUNS_FAST_ENDPOINTS", "BIND_DASHBOARD_RUNS_PLANNER_MODE", "BIND_DASHBOARD_RUNS_RESERVED_NUSD",
        "BIND_NOTIFY_PROJECTS_FILE", "BIND_NOTIFY_POSTMARK_ENDPOINT", "BIND_NOTIFY_EMAIL_SENDER",
        "BIND_NOTIFY_DRAIN_MAX_ATTEMPTS", "BIND_GITHUB_APP_CLIENT_ID", "BIND_GITHUB_REDELIVERY_ENABLED",
        "BIND_GITHUB_REDELIVERY_ORIGIN",
    },
    "bind-worker-sandbox": COMMON | {"BIND_WORKER_ROLE", "BIND_SANDBOX_CHECKOUT_DIR"},
}
FORBIDDEN = {"EnvironmentFile", "PassEnvironment", "UnsetEnvironment", "LoadCredential", "SetCredential",
             "SetCredentialEncrypted", "ImportCredential"}


def is_safe_value(key, value, unit):
    if key == "BIND_PG_SSLMODE":
        return value == "verify-full"
    if key == "BIND_WORKER_ROLE":
        return value == ("sandbox" if unit == "bind-worker-sandbox" else "trusted")
    if not value:
        return True  # optional public settings can be intentionally empty
    if any(ord(c) < 32 or ord(c) == 127 for c in value) or "$" in value or "\\" in value:
        return False
    if key.endswith(("_URL", "_ORIGIN", "_ENDPOINT")):
        try:
            url = urlsplit(value)
            return bool(url.scheme in ("https", "http") and url.hostname and not url.username and not url.password
                        and not url.query and not url.fragment and "@" not in url.netloc and "%" not in url.netloc
                        and not any(c.isspace() for c in value) and url.port != 0)
        except ValueError:
            return False
    if key.endswith(("_FILE", "_DIR", "_PATH", "_TEMPLATE")) or key in ("BIND_PG_SSLROOTCERT", "BIND_CLICKHOUSE_CA"):
        # Only declared credential-file mappings (handled separately) may point at credential stores.
        return bool(re.fullmatch(r"(?:/)?[A-Za-z0-9_./%-]+", value) and ".." not in Path(value).parts
                    and not any(piece in value for piece in ("credstore", "/run/credentials", "%d"))
                    and not value.endswith((".key", ".cred", ".agekey")))
    if key.endswith(("_PORT", "_COUNT", "_NUSD", "_CAP", "_ATTEMPTS")) or key in ("MESH_SCHEDULER_MAX_WORKERS",):
        return value.isdecimal()
    if key == "BIND_SHARD_ID":
        return value == "%i" or value.isdecimal()
    if key in ("BIND_OBJECT_STORE_HOST", "BIND_PG_HOST", "BIND_API_HOST", "BIND_ADMIN_HOST",
               "BIND_LISTEN_ADDR", "BIND_WS_LISTEN_ADDR", "BIND_PRIVATE_LISTEN_ADDR", "BIND_TLS_HOSTNAME"):
        return bool(re.fullmatch(r"[A-Za-z0-9.:\[\]_-]+", value))
    if key.endswith(("_SENDER", "_EMAIL")):
        return bool(re.fullmatch(r"[^\s@<>]+@[^\s@<>]+", value))
    return bool(re.fullmatch(r"[A-Za-z0-9_./,:+~-]+", value))


def environment_valid(manifest, unit, assignment):
    if "=" not in assignment:
        return False
    key, value = assignment.split("=", 1)
    spec = manifest["units"].get(unit, {})
    files = {**spec.get("file_env", {}), **spec.get("optional_file_env", {})}
    if key in files:
        return value == f"%d/{files[key]}" or (key in spec.get("optional_file_env", {}) and not value)
    return key in ENV_KEYS.get(unit, set()) and is_safe_value(key, value, unit)


def unit_owners(path):
    parent = path.parent.name
    name = parent[:-2] if parent.endswith(".d") else path.name
    # systemd's all-service and truncated dash-prefix drop-ins are inherited.
    if parent.endswith(".d") and name == "service":
        return list(UNITS)
    if parent.endswith(".d") and name.startswith("bind-") and name.endswith("-.service"):
        prefix = name.removesuffix(".service")
        return [unit for unit in UNITS if unit.startswith(prefix)]
    for unit, template in UNITS.items():
        if name == template or (template.endswith("@.service") and
                re.fullmatch(re.escape(unit) + r"@[^/]+\.service", name)):
            return [unit]
    if name.startswith("bind-") and name.endswith((".service", ".socket")):
        return ["unmapped-bind-unit"]
    return []


def audit_systemd_dir(directory, manifest, credstore_root=None, host=None, require_base=False):
    errors = []
    require(directory.is_dir(), "rendered systemd directory does not exist")
    selected = set(HOSTS[host]) if host else None
    bindings = {}
    refs = {}
    units_seen = set()
    identities = {}
    for path in sorted(directory.rglob("*")):
        if path.suffix not in (".service", ".conf", ".socket") or not path.is_file():
            continue
        owners = unit_owners(path)
        if not owners:
            continue
        units_seen.update(owner for owner in owners if owner in UNITS)
        lines = path.read_text(encoding="utf-8").splitlines()
        section = ""
        for number, raw in enumerate(lines, 1):
            line = raw.strip()
            if not line or line.startswith(("#", ";")):
                continue
            location = f"{path}:{number}"
            if line.endswith("\\"):
                errors.append(f"{location}: continued directive is not supported by static audit")
                continue
            if line.startswith("[") and line.endswith("]"):
                section = line
                continue
            if "=" not in line:
                errors.append(f"{location}: malformed directive")
                continue
            key, value = (item.strip() for item in line.split("=", 1))
            if key in FORBIDDEN:
                errors.append(f"{location}: forbidden {key}= directive")
            elif key == "Environment":
                try:
                    items = shlex.split(value)
                except ValueError:
                    items = []
                if section != "[Service]" or not items or any(
                        not environment_valid(manifest, owner, item) for owner in owners for item in items):
                    errors.append(f"{location}: undeclared or unsafe Environment= assignment")
                else:
                    for owner in owners:
                        for item in items:
                            env_key, env_value = item.split("=", 1)
                            if env_key in manifest["units"].get(owner, {}).get("file_env", {}):
                                refs.setdefault(owner, []).append((env_key, env_value))
            elif key == "LoadCredentialEncrypted":
                if section != "[Service]" or len(owners) != 1 or owners[0] not in UNITS:
                    errors.append(f"{location}: credentials attached to an unapproved unit or inherited drop-in")
                    continue
                owner = owners[0]
                allowed = render.credential_bindings(manifest, owner, credstore_root)
                name, sep, filename = value.partition(":")
                if not sep or name not in allowed or filename != allowed[name]:
                    errors.append(f"{location}: undeclared or misbound encrypted credential")
                else:
                    expected_parent = f"{UNITS[owner]}.d"
                    if path.parent.name != expected_parent or path.name != manifest["dropin_filename"]:
                        errors.append(f"{location}: credential must be in its generated template drop-in")
                    bindings.setdefault(owner, []).append(name)
            elif key in ("User", "Group"):
                if section != "[Service]" or any(owner in UNITS and value != owner for owner in owners):
                    errors.append(f"{location}: unit identity differs from credential isolation contract")
                else:
                    for owner in owners:
                        if owner in UNITS and path.name == UNITS[owner] and path.parent == directory:
                            identities.setdefault(owner, set()).add(key)
            elif key.startswith("Exec") and any(owner in UNITS for owner in owners):
                # A systemd '+'/'!' command bypasses all or part of User=/Group=.
                if re.match(r"[-:@|]*[+!]", value):
                    errors.append(f"{location}: privileged execution prefix bypasses unit identity")
            elif key == "SupplementaryGroups" and "bind-worker-sandbox" in owners and value:
                errors.append(f"{location}: sandbox must not join supplementary credential-reader groups")
            elif key == "DynamicUser" and any(owner in UNITS for owner in owners) and value != "no":
                errors.append(f"{location}: manifest unit must retain its dedicated identity")
    if selected is not None:
        if units_seen - selected:
            errors.append(f"{directory}: contains units outside the selected host profile")
        units_seen |= selected
    for unit in sorted(units_seen):
        if require_base and identities.get(unit) != {"User", "Group"}:
            errors.append(f"{directory}: missing explicit base unit User=/Group= for {unit}")
        allowed = render.credential_bindings(manifest, unit, credstore_root)
        got = bindings.get(unit, [])
        if sorted(got) != sorted(allowed):
            errors.append(f"{directory}: missing or duplicate credential bindings for {unit}")
        expected_refs = {key: f"%d/{name}" for key, name in manifest["units"][unit].get("file_env", {}).items()}
        # Identical repeats are harmless; any different assignment was already rejected above.
        if dict(refs.get(unit, [])) != expected_refs:
            errors.append(f"{directory}: missing required credential-file environment mapping for {unit}")
        target = directory / f"{UNITS[unit]}.d" / manifest["dropin_filename"]
        if not target.is_file() or target.read_text() != render.render_dropin(manifest, unit, credstore_root):
            errors.append(f"{directory}: generated drop-in missing or drifted for {unit}")
    return errors


def audit_repo(root, manifest):
    errors = []
    try:
        def placeholder(value, _cred, path):
            require(value == f"<set-via-sops:{path}>", f"schema example placeholder mismatch: {path}")
        verify_shape(read_json(root / "examples/staging.schema.example.json"), shape(manifest), placeholder)
    except (ContractError, OSError):
        errors.append("schema example is missing or differs from the manifest")
    for path in sorted(root.rglob("*")):
        if not path.is_file():
            continue
        rel = path.relative_to(root)
        if "__pycache__" in rel.parts or path.suffix == ".pyc":
            continue
        if path.is_symlink():
            errors.append(f"{rel}: unexpected symlink")
            continue
        if rel.parts[0] == "environments" and (
                len(rel.parts) != 2 or path.name not in {"README.md", "staging.sops.json", "production.sops.json"}):
            errors.append("environments/: unexpected file (only fixed encrypted environment documents are permitted)")
            continue
        try:
            contents = path.read_text(encoding="utf-8")
        except UnicodeError:
            errors.append(f"{rel}: unexpected binary file")
            continue
        if AGE_SECRET_PREFIX in contents or PEM_PRIVATE_RE.search(contents):
            errors.append(f"{rel}: plaintext private key marker")
        if path.name.endswith(".sops.json"):
            try:
                validate_sops(read_json(path), manifest)
            except ContractError as error:
                errors.append(f"{rel}: {error}")
        elif path.name != ".sops.yaml" and path.name.endswith((".sops.yaml", ".sops.yml")):
            errors.append(f"{rel}: unsupported SOPS document format; use strict JSON")
    return errors


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--manifest", type=Path, default=MANIFEST)
    parser.add_argument("--secrets-root", type=Path, default=ROOT)
    parser.add_argument("--systemd-dir", type=Path, action="append", default=[])
    parser.add_argument("--credstore-root")
    parser.add_argument("--host", choices=HOSTS, help="require exactly this host profile in each rendered directory")
    parser.add_argument("--systemd-only", action="store_true")
    args = parser.parse_args(argv)
    try:
        manifest = load_manifest(args.manifest)
        require(not args.systemd_only or args.systemd_dir, "--systemd-only requires a rendered directory")
        errors = []
        if not args.systemd_only:
            errors += render.check(manifest, args.secrets_root / "systemd")
            errors += audit_systemd_dir(args.secrets_root / "systemd", manifest)
            errors += audit_repo(args.secrets_root, manifest)
        for directory in args.systemd_dir:
            errors += audit_systemd_dir(directory, manifest, args.credstore_root, args.host, require_base=True)
        if errors:
            for error in errors:
                print(f"AUDIT FAIL: {error}", file=sys.stderr)
            return 1
        print("AUDIT PASS: manifest, SOPS structure and rendered credential policy checks passed.")
        return 0
    except ContractError as error:
        print(f"AUDIT FAIL: {error}", file=sys.stderr)
    except (OSError, ValueError, TypeError):
        print("AUDIT FAIL: unable to read or validate input.", file=sys.stderr)
    return 1


if __name__ == "__main__":
    raise SystemExit(main())
