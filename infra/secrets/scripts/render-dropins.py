#!/usr/bin/env python3
"""Render or verify systemd LoadCredentialEncrypted drop-in units from manifest.json.

Every Bind service reads its secrets exclusively from $CREDENTIALS_DIRECTORY/<name>.
No Environment= or EnvironmentFile= secret directives are emitted.
"""

from __future__ import annotations

import argparse
import json
import sys
from pathlib import Path

sys.dont_write_bytecode = True

SECRETS_ROOT = Path(__file__).resolve().parent.parent
DEFAULT_MANIFEST = SECRETS_ROOT / "manifest.json"
DEFAULT_OUT_DIR = SECRETS_ROOT / "systemd"


def load_manifest(path: Path) -> dict:
    with path.open("r", encoding="utf-8") as fh:
        data = json.load(fh)
    if data.get("schema_version") != 1:
        raise ValueError(f"Unsupported manifest schema_version: {data.get('schema_version')!r}")
    if data.get("delivery_directive") != "LoadCredentialEncrypted":
        raise ValueError(
            f"Unsupported delivery_directive: {data.get('delivery_directive')!r} "
            "(expected 'LoadCredentialEncrypted')"
        )
    return data


def validate_unit_spec(unit_key: str, spec: dict) -> None:
    cred_names = [c["name"] for c in spec.get("credentials", [])]
    if len(cred_names) != len(set(cred_names)):
        raise ValueError(f"Unit {unit_key!r} contains duplicate credential names")
    forbidden = set(spec.get("forbidden_credentials", []))
    overlap = forbidden.intersection(cred_names)
    if overlap:
        raise ValueError(
            f"Unit {unit_key!r} declares forbidden credentials: {sorted(overlap)}"
        )
    if unit_key == "bind-worker-sandbox":
        if set(cred_names) != {"postgres_password"}:
            raise ValueError(
                f"bind-worker-sandbox must hold ONLY ['postgres_password'], got {cred_names}"
            )


def render_dropin(unit_key: str, spec: dict, credstore_root: str, directive: str) -> str:
    validate_unit_spec(unit_key, spec)
    lines = [
        "# Managed by infra/secrets/scripts/render-dropins.py from infra/secrets/manifest.json.",
        f"# Unit: {spec['systemd_unit']} (user: {spec['user']})",
        "# Secrets are decrypted at deploy time and bound to this host via systemd-creds encrypt.",
        "# Processes read secrets from $CREDENTIALS_DIRECTORY/<name> (never EnvironmentFile=).",
        "[Service]",
    ]
    base = credstore_root.rstrip("/")
    for cred in spec["credentials"]:
        name = cred["name"]
        cred_path = f"{base}/{unit_key}/{name}.cred"
        lines.append(f"{directive}={name}:{cred_path}")
    lines.append("")
    return "\n".join(lines)


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--manifest",
        type=Path,
        default=DEFAULT_MANIFEST,
        help="Path to infra/secrets/manifest.json",
    )
    parser.add_argument(
        "--out-dir",
        type=Path,
        default=DEFAULT_OUT_DIR,
        help="Output directory for <unit>.d/<dropin_filename>",
    )
    parser.add_argument(
        "--credstore-root",
        type=str,
        default=None,
        help="Override credstore_root from manifest (default: /etc/credstore.encrypted)",
    )
    parser.add_argument(
        "--check",
        action="store_true",
        help="Verify existing drop-in files match rendered output without writing.",
    )
    args = parser.parse_args(argv)

    manifest = load_manifest(args.manifest)
    credstore_root = args.credstore_root or manifest["credstore_root"]
    dropin_filename = manifest["dropin_filename"]
    directive = manifest["delivery_directive"]

    expected_files: dict[Path, str] = {}
    for unit_key, spec in manifest["units"].items():
        target = args.out_dir / f"{spec['systemd_unit']}.d" / dropin_filename
        expected_files[target] = render_dropin(unit_key, spec, credstore_root, directive)

    if args.check:
        errors: list[str] = []
        for target, expected in expected_files.items():
            if not target.exists():
                errors.append(f"Missing drop-in file: {target}")
                continue
            actual = target.read_text(encoding="utf-8")
            if actual != expected:
                errors.append(f"Drift detected in {target}; run render-dropins.py")

        if args.out_dir.exists():
            actual_files = {p for p in args.out_dir.rglob("*.conf") if p.is_file()}
            unexpected = sorted(actual_files - set(expected_files.keys()))
            for extra in unexpected:
                errors.append(f"Unexpected drop-in file not in manifest: {extra}")

        if errors:
            for err in errors:
                print(f"ERROR: {err}", file=sys.stderr)
            return 1
        print(f"OK: verified {len(expected_files)} systemd credential drop-in files.")
        return 0

    for target, content in expected_files.items():
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_text(content, encoding="utf-8")
        print(f"WROTE: {target}")

    return 0


if __name__ == "__main__":
    raise SystemExit(main())
