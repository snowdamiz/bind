#!/usr/bin/env python3
"""Audit Bind secrets layout and systemd units for T0.4.4 compliance.

Checks enforced:
  1. Manifest integrity and bind-worker-sandbox least-privilege isolation (section 14).
  2. Committed infra/secrets/systemd/ drop-ins match infra/secrets/manifest.json.
  3. No systemd unit or drop-in reads a secret from EnvironmentFile= or Environment=,
     and no Bind unit uses unencrypted LoadCredential=/SetCredential= directives.
  4. Every *.sops.yaml / *.sops.yml file under infra/secrets/ (excluding .sops.yaml config)
     contains SOPS age metadata, a SOPS MAC, and zero unencrypted leaf values outside sops:.
  5. No age private keys or PEM private key blocks exist anywhere under infra/secrets/.
  6. No unencrypted environment files exist under infra/secrets/environments/.
"""

from __future__ import annotations

import argparse
import importlib.util
import re
import sys
from pathlib import Path

sys.dont_write_bytecode = True

SECRETS_ROOT = Path(__file__).resolve().parent.parent
DEFAULT_MANIFEST = SECRETS_ROOT / "manifest.json"
DEFAULT_SYSTEMD_DIR = SECRETS_ROOT / "systemd"

# Constructed dynamically so this audit script itself never triggers secret scanners.
AGE_SECRET_PREFIX = "AGE-SECRET-" + "KEY-1"
PEM_PRIVATE_RE = re.compile(r"-----BEGIN [A-Z0-9 ]*PRIVATE " + r"KEY-----")

SECRET_ENV_KEY_RE = re.compile(
    r"(?i)(?:^|[^A-Z0-9_])("
    r"[A-Z0-9_]*(?:PASSWORD|PASSWD|SECRET|TOKEN|API_KEY|PRIVATE_KEY|SIGNING_KEY|WRAP_KEY|CREDENTIAL)[A-Z0-9_]*"
    r"|DATABASE_URL|POSTGRES_URL|CLICKHOUSE_URL|OPENROUTER_KEY|STRIPE_KEY|R2_KEY"
    r")\s*="
)

SOPS_ENC_VALUE_RE = re.compile(r"^ENC\[AES256_GCM,data:.*,type:.*\]$")


def _load_render_module():
    script_path = Path(__file__).resolve().parent / "render-dropins.py"
    spec = importlib.util.spec_from_file_location("render_dropins", script_path)
    if spec is None or spec.loader is None:
        raise RuntimeError(f"Unable to load sibling script: {script_path}")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def audit_systemd_file(path: Path, errors: list[str]) -> list[tuple[str, str]]:
    """Audit one systemd unit/drop-in file for forbidden env-file secrets and return LoadCredentialEncrypted pairs."""
    creds: list[tuple[str, str]] = []
    text = path.read_text(encoding="utf-8")
    for lineno, raw_line in enumerate(text.splitlines(), start=1):
        line = raw_line.strip()
        if not line or line.startswith("#") or line.startswith(";"):
            continue
        if "=" not in line:
            continue
        key, value = line.split("=", 1)
        key = key.strip()
        value = value.strip()

        if key == "EnvironmentFile":
            errors.append(
                f"{path}:{lineno}: Forbidden EnvironmentFile= directive ({value!r}); "
                "Bind processes must not read secrets from environment files."
            )
        elif key == "Environment":
            if SECRET_ENV_KEY_RE.search(value):
                errors.append(
                    f"{path}:{lineno}: Forbidden secret-bearing Environment= directive; "
                    "deliver secrets via LoadCredentialEncrypted= instead."
                )
        elif key in ("LoadCredential", "SetCredential"):
            errors.append(
                f"{path}:{lineno}: Unencrypted {key}= directive; "
                "use LoadCredentialEncrypted= backed by systemd-creds."
            )
        elif key == "LoadCredentialEncrypted":
            if ":" not in value:
                errors.append(f"{path}:{lineno}: Malformed LoadCredentialEncrypted={value!r}")
            else:
                cred_name, cred_path = value.split(":", 1)
                creds.append((cred_name, cred_path))
    return creds


def audit_systemd_dir(
    systemd_dir: Path,
    manifest: dict,
    credstore_root: str | None,
    require_manifest_coverage: bool,
    errors: list[str],
) -> None:
    if not systemd_dir.exists():
        errors.append(f"Systemd directory does not exist: {systemd_dir}")
        return

    expected_root = (credstore_root or manifest["credstore_root"]).rstrip("/")
    unit_map = {spec["systemd_unit"]: (unit_key, spec) for unit_key, spec in manifest["units"].items()}
    seen_units: set[str] = set()

    files = sorted(
        p for p in systemd_dir.rglob("*") if p.is_file() and p.suffix in (".conf", ".service")
    )
    for path in files:
        found_creds = audit_systemd_file(path, errors)

        # If this file belongs to a Bind unit drop-in directory, verify credential bindings strictly.
        parent_name = path.parent.name
        unit_name: str | None = None
        if parent_name.endswith(".d"):
            candidate = parent_name[:-2]
            if candidate in unit_map:
                unit_name = candidate
        elif path.name in unit_map:
            unit_name = path.name

        if unit_name is not None:
            seen_units.add(unit_name)
            unit_key, spec = unit_map[unit_name]
            forbidden = set(spec.get("forbidden_credentials", []))
            allowed = {
                c["name"]: f"{expected_root}/{unit_key}/{c['name']}.cred"
                for c in spec["credentials"]
            }
            for cred_name, cred_path in found_creds:
                if cred_name in forbidden:
                    errors.append(
                        f"{path}: Forbidden credential {cred_name!r} attached to {unit_name}"
                    )
                elif cred_name not in allowed:
                    errors.append(
                        f"{path}: Undeclared credential {cred_name!r} attached to {unit_name}"
                    )
                elif cred_path != allowed[cred_name]:
                    errors.append(
                        f"{path}: Credential {cred_name!r} path {cred_path!r} != expected {allowed[cred_name]!r}"
                    )

            if path.name == manifest["dropin_filename"]:
                found_names = {name for name, _ in found_creds}
                missing = sorted(set(allowed.keys()) - found_names)
                if missing:
                    errors.append(
                        f"{path}: Missing manifest credentials for {unit_name}: {missing}"
                    )

    if require_manifest_coverage:
        missing_units = sorted(set(unit_map.keys()) - seen_units)
        if missing_units:
            errors.append(f"{systemd_dir}: Missing systemd drop-ins for units: {missing_units}")


def audit_sops_yaml(path: Path, errors: list[str]) -> None:
    """Verify a *.sops.yaml file has SOPS age metadata, MAC, and no plaintext leaf values."""
    lines = path.read_text(encoding="utf-8").splitlines()
    in_sops_block = False
    has_sops_block = False
    has_age_recipient = False
    has_mac = False
    encrypted_leaves = 0

    for lineno, raw_line in enumerate(lines, start=1):
        stripped = raw_line.strip()
        if not stripped or stripped.startswith("#"):
            continue

        indent = len(raw_line) - len(raw_line.lstrip(" "))
        if indent == 0 and stripped == "sops:":
            in_sops_block = True
            has_sops_block = True
            continue
        if indent == 0 and in_sops_block:
            in_sops_block = False

        if in_sops_block:
            if stripped.startswith("- recipient: age1") or stripped.startswith("recipient: age1"):
                has_age_recipient = True
            if stripped.startswith("mac: ENC[AES256_GCM,"):
                has_mac = True
            continue

        # Outside sops: metadata block, every key: value leaf MUST be encrypted with SOPS ENC[...].
        if ":" in stripped and not stripped.startswith("- "):
            _, after_colon = stripped.split(":", 1)
            val = after_colon.strip()
            if val == "" or val.startswith("#"):
                # Mapping parent key (e.g. `services:`, `bind_gateway:`)
                continue
            if not SOPS_ENC_VALUE_RE.match(val):
                errors.append(
                    f"{path}:{lineno}: Unencrypted value detected outside sops metadata block."
                )
            else:
                encrypted_leaves += 1

    if not has_sops_block:
        errors.append(f"{path}: Missing top-level 'sops:' metadata block.")
    if not has_age_recipient:
        errors.append(f"{path}: Missing 'age1...' recipient in sops metadata.")
    if not has_mac:
        errors.append(f"{path}: Missing SOPS 'mac: ENC[AES256_GCM,...]' integrity tag.")
    if encrypted_leaves == 0:
        errors.append(f"{path}: Contains zero encrypted secret entries.")


def audit_repo_tree(secrets_root: Path, errors: list[str]) -> None:
    """Ensure no age private keys, PEM private keys, or unencrypted environment secrets exist."""
    for path in sorted(secrets_root.rglob("*")):
        if not path.is_file():
            continue
        rel = path.relative_to(secrets_root)
        if "__pycache__" in rel.parts or path.suffix == ".pyc":
            continue
        try:
            content = path.read_text(encoding="utf-8")
        except UnicodeDecodeError:
            errors.append(f"{rel}: Unexpected binary file under infra/secrets/")
            continue

        if AGE_SECRET_PREFIX in content:
            errors.append(f"{rel}: Found raw age private key material in infra/secrets/!")
        if PEM_PRIVATE_RE.search(content):
            errors.append(f"{rel}: Found raw PEM private key block in infra/secrets/!")

        if path.name != ".sops.yaml" and path.name.endswith((".sops.yaml", ".sops.yml")):
            audit_sops_yaml(path, errors)

        if rel.parts and rel.parts[0] == "environments":
            allowed_env_names = {"README.md", ".gitkeep"}
            is_sops = path.name.endswith((".sops.yaml", ".sops.yml", ".sops.json"))
            if path.name not in allowed_env_names and not is_sops:
                errors.append(
                    f"{rel}: Non-SOPS file inside infra/secrets/environments/ is forbidden."
                )


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--manifest",
        type=Path,
        default=DEFAULT_MANIFEST,
        help="Path to infra/secrets/manifest.json",
    )
    parser.add_argument(
        "--secrets-root",
        type=Path,
        default=SECRETS_ROOT,
        help="Root of infra/secrets/ to audit (default: infra/secrets)",
    )
    parser.add_argument(
        "--systemd-dir",
        type=Path,
        action="append",
        default=[],
        help="Additional systemd unit/drop-in directory to audit for EnvironmentFile=/Environment= secrets.",
    )
    parser.add_argument(
        "--credstore-root",
        type=str,
        default=None,
        help="Override expected credstore_root when auditing generated drop-ins.",
    )
    parser.add_argument(
        "--systemd-only",
        action="store_true",
        help="Audit only the specified --systemd-dir path(s) without scanning the repo tree.",
    )
    args = parser.parse_args(argv)

    render_mod = _load_render_module()
    errors: list[str] = []

    manifest = render_mod.load_manifest(args.manifest)
    for unit_key, spec in manifest["units"].items():
        try:
            render_mod.validate_unit_spec(unit_key, spec)
        except ValueError as exc:
            errors.append(str(exc))

    if not args.systemd_only:
        # 1. Verify committed drop-ins match manifest.
        check_rc = render_mod.main(
            [
                "--manifest",
                str(args.manifest),
                "--out-dir",
                str(args.secrets_root / "systemd"),
                "--check",
            ]
        )
        if check_rc != 0:
            errors.append("render-dropins.py --check failed.")

        # 2. Audit committed systemd drop-ins.
        audit_systemd_dir(
            systemd_dir=args.secrets_root / "systemd",
            manifest=manifest,
            credstore_root=args.credstore_root,
            require_manifest_coverage=True,
            errors=errors,
        )

        # 3. Audit repo tree for SOPS integrity and absence of plaintext keys.
        audit_repo_tree(args.secrets_root, errors)

    for extra_dir in args.systemd_dir:
        audit_systemd_dir(
            systemd_dir=extra_dir,
            manifest=manifest,
            credstore_root=args.credstore_root,
            require_manifest_coverage=False,
            errors=errors,
        )

    if errors:
        for err in errors:
            print(f"AUDIT FAIL: {err}", file=sys.stderr)
        return 1

    print("AUDIT PASS: all SOPS, manifest, isolation, and systemd credential checks passed.")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
