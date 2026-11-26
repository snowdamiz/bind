#!/usr/bin/env python3
"""Decrypt SOPS+age secrets in memory and deliver them as host-encrypted systemd credentials.

Supports two delivery modes:
  1. --sops-file <path>: runs `sops --decrypt --output-type json` locally and pipes
     each secret value directly into `systemd-creds encrypt`.
  2. --from-stdin-json: reads decrypted SOPS JSON from stdin (e.g. decrypted on an
     Ansible control node and piped over SSH) so the target host never holds the age key.

Security guarantees:
  - Plaintext secrets are never written to disk, never passed in CLI arguments,
    and never exported into process environment variables.
  - Each credential is encrypted with `systemd-creds encrypt --name=<name>` and
    atomically placed at `<credstore-dir>/<unit>/<name>.cred` with mode 0400 inside
    a 0700 directory.
  - Fails closed if any required key is missing or empty, or if bind-worker-sandbox
    is mapped to any credential other than postgres_password.
"""

from __future__ import annotations

import argparse
import importlib.util
import json
import os
import subprocess
import sys
import tempfile
from pathlib import Path

sys.dont_write_bytecode = True

SECRETS_ROOT = Path(__file__).resolve().parent.parent
DEFAULT_MANIFEST = SECRETS_ROOT / "manifest.json"
DEFAULT_SOPS_CONFIG = SECRETS_ROOT / ".sops.yaml"


def _load_render_module():
    script_path = Path(__file__).resolve().parent / "render-dropins.py"
    spec = importlib.util.spec_from_file_location("render_dropins", script_path)
    if spec is None or spec.loader is None:
        raise RuntimeError(f"Unable to load sibling script: {script_path}")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def resolve_dot_path(data: dict, dot_path: str) -> str:
    """Resolve a dotted key path inside decrypted SOPS JSON without leaking values on error."""
    cursor: object = data
    parts = dot_path.split(".")
    for idx, part in enumerate(parts):
        if not isinstance(cursor, dict) or part not in cursor:
            prefix = ".".join(parts[: idx + 1])
            raise KeyError(f"Missing required secret key path: {prefix}")
        cursor = cursor[part]
    if not isinstance(cursor, str):
        raise TypeError(
            f"Secret key path {dot_path!r} must resolve to a string, got {type(cursor).__name__}"
        )
    if cursor == "":
        raise ValueError(f"Secret key path {dot_path!r} is empty")
    return cursor


def decrypt_sops_to_dict(
    sops_file: Path,
    sops_config: Path | None = None,
    age_key_file: Path | None = None,
) -> dict:
    cmd = ["sops"]
    if sops_config is not None and sops_config.exists():
        cmd.extend(["--config", str(sops_config)])
    cmd.extend(["--decrypt", "--output-type", "json", str(sops_file)])

    env = os.environ.copy()
    if age_key_file is not None:
        env["SOPS_AGE_KEY_FILE"] = str(age_key_file)

    proc = subprocess.run(
        cmd,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        env=env,
        check=False,
    )
    if proc.returncode != 0:
        err_text = proc.stderr.decode("utf-8", errors="replace").strip()
        raise RuntimeError(f"sops decrypt failed (exit {proc.returncode}): {err_text}")

    try:
        payload = json.loads(proc.stdout.decode("utf-8"))
    except Exception as exc:
        raise RuntimeError(f"sops decrypted output is not valid JSON: {exc.__class__.__name__}") from None

    if not isinstance(payload, dict):
        raise RuntimeError("sops decrypted root document must be a JSON object")
    return payload


def read_stdin_json() -> dict:
    raw = sys.stdin.buffer.read()
    if not raw:
        raise RuntimeError("Expected decrypted SOPS JSON on stdin, received EOF")
    try:
        payload = json.loads(raw.decode("utf-8"))
    except Exception as exc:
        raise RuntimeError(f"stdin payload is not valid JSON: {exc.__class__.__name__}") from None
    if not isinstance(payload, dict):
        raise RuntimeError("stdin decrypted root document must be a JSON object")
    return payload


def encrypt_credential_atomic(
    unit_dir: Path,
    cred_name: str,
    secret_value: str,
    with_key: str,
) -> Path:
    """Encrypt one credential via systemd-creds stdin pipe and atomically install with mode 0400."""
    unit_dir.mkdir(parents=True, exist_ok=True)
    os.chmod(unit_dir, 0o700)

    final_path = unit_dir / f"{cred_name}.cred"
    fd, tmp_name = tempfile.mkstemp(prefix=f".{cred_name}.", suffix=".tmp", dir=str(unit_dir))
    os.close(fd)
    tmp_path = Path(tmp_name)

    try:
        os.chmod(tmp_path, 0o600)
        cmd = [
            "systemd-creds",
            "encrypt",
            f"--with-key={with_key}",
            f"--name={cred_name}",
            "-",
            str(tmp_path),
        ]
        proc = subprocess.run(
            cmd,
            input=secret_value.encode("utf-8"),
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            check=False,
        )
        if proc.returncode != 0:
            err_text = proc.stderr.decode("utf-8", errors="replace").strip()
            raise RuntimeError(
                f"systemd-creds encrypt failed for credential {cred_name!r} "
                f"(exit {proc.returncode}): {err_text}"
            )
        if tmp_path.stat().st_size == 0:
            raise RuntimeError(f"systemd-creds produced an empty credential for {cred_name!r}")
        os.chmod(tmp_path, 0o400)
        os.replace(tmp_path, final_path)
    except BaseException:
        try:
            tmp_path.unlink(missing_ok=True)
        except OSError:
            pass
        raise

    return final_path


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--manifest",
        type=Path,
        default=DEFAULT_MANIFEST,
        help="Path to infra/secrets/manifest.json",
    )
    source_group = parser.add_mutually_exclusive_group(required=True)
    source_group.add_argument(
        "--sops-file",
        type=Path,
        help="Path to SOPS-encrypted YAML/JSON secrets file.",
    )
    source_group.add_argument(
        "--from-stdin-json",
        action="store_true",
        help="Read decrypted SOPS JSON from stdin (control-node decrypt over SSH).",
    )
    parser.add_argument(
        "--sops-config",
        type=Path,
        default=DEFAULT_SOPS_CONFIG,
        help="Optional path to .sops.yaml (default: infra/secrets/.sops.yaml).",
    )
    parser.add_argument(
        "--sops-age-key-file",
        type=Path,
        default=None,
        help="Optional path to age private key file (passed only to sops subprocess).",
    )
    target_group = parser.add_mutually_exclusive_group(required=True)
    target_group.add_argument(
        "--all",
        action="store_true",
        help="Deliver credentials for all units defined in manifest.json.",
    )
    target_group.add_argument(
        "--unit",
        action="append",
        dest="units",
        help="Deliver credentials for a specific unit key (repeatable).",
    )
    parser.add_argument(
        "--credstore-dir",
        type=Path,
        default=None,
        help="Target encrypted credstore root (default: manifest credstore_root).",
    )
    parser.add_argument(
        "--dropin-dir",
        type=Path,
        default=None,
        help="Optional systemd drop-in output root (writes <unit>.d/20-credentials.conf).",
    )
    parser.add_argument(
        "--with-key",
        choices=["auto", "host", "tpm2", "host+tpm2", "auto-initrd"],
        default="auto",
        help="Key selection passed to `systemd-creds encrypt --with-key=` (default: auto).",
    )
    parser.add_argument(
        "--prune",
        action="store_true",
        help="Remove stale *.cred files in delivered unit directories not present in manifest.",
    )
    parser.add_argument(
        "--dry-run",
        action="store_true",
        help="Decrypt and validate all required secret paths without writing .cred files.",
    )
    args = parser.parse_args(argv)

    os.umask(0o077)
    render_mod = _load_render_module()
    manifest = render_mod.load_manifest(args.manifest)
    credstore_dir = args.credstore_dir or Path(manifest["credstore_root"])

    all_units = manifest["units"]
    if args.all:
        selected_units = list(all_units.keys())
    else:
        selected_units = args.units or []
        unknown = [u for u in selected_units if u not in all_units]
        if unknown:
            print(f"ERROR: Unknown unit(s): {unknown}", file=sys.stderr)
            return 2

    # Validate manifest invariants up front (fail closed before decrypting).
    for unit_key in selected_units:
        render_mod.validate_unit_spec(unit_key, all_units[unit_key])

    if args.from_stdin_json:
        secrets_doc = read_stdin_json()
    else:
        secrets_doc = decrypt_sops_to_dict(
            sops_file=args.sops_file,
            sops_config=args.sops_config,
            age_key_file=args.sops_age_key_file,
        )

    # Resolve and validate EVERY required secret BEFORE writing ANY credential file (fail closed).
    resolved: dict[str, list[tuple[str, str]]] = {}
    for unit_key in selected_units:
        unit_spec = all_units[unit_key]
        unit_pairs: list[tuple[str, str]] = []
        for cred in unit_spec["credentials"]:
            val = resolve_dot_path(secrets_doc, cred["sops_path"])
            unit_pairs.append((cred["name"], val))
        resolved[unit_key] = unit_pairs

    if args.dry_run:
        for unit_key, pairs in resolved.items():
            names = [name for name, _ in pairs]
            print(f"DRY-RUN OK: {unit_key} -> {len(names)} credentials ({', '.join(names)})")
        return 0

    credstore_dir.mkdir(parents=True, exist_ok=True)
    os.chmod(credstore_dir, 0o700)

    for unit_key, pairs in resolved.items():
        unit_dir = credstore_dir / unit_key
        expected_filenames: set[str] = set()
        for cred_name, secret_value in pairs:
            written = encrypt_credential_atomic(
                unit_dir=unit_dir,
                cred_name=cred_name,
                secret_value=secret_value,
                with_key=args.with_key,
            )
            expected_filenames.add(written.name)

        if args.prune:
            for existing in unit_dir.glob("*.cred"):
                if existing.name not in expected_filenames:
                    existing.unlink()
                    print(f"PRUNED: {existing}")

        if args.dropin_dir is not None:
            unit_spec = all_units[unit_key]
            dropin_content = render_mod.render_dropin(
                unit_key=unit_key,
                spec=unit_spec,
                credstore_root=str(credstore_dir),
                directive=manifest["delivery_directive"],
            )
            dropin_target = (
                args.dropin_dir
                / f"{unit_spec['systemd_unit']}.d"
                / manifest["dropin_filename"]
            )
            dropin_target.parent.mkdir(parents=True, exist_ok=True)
            dropin_target.write_text(dropin_content, encoding="utf-8")

        print(f"DELIVERED: {unit_key} -> {len(pairs)} encrypted credentials in {unit_dir}")

    return 0


if __name__ == "__main__":
    raise SystemExit(main())
