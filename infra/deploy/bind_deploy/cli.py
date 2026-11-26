"""CLI entrypoint for `bind-deploy` (T0.4.5, section 15)."""

from __future__ import annotations

import argparse
import json
import sys
from pathlib import Path
from typing import Any

from .config import DEFAULT_SERVICES, DEFAULT_TARGET, load_inventory
from .orchestrator import (
    EXIT_ERROR,
    EXIT_OK,
    deploy_release,
    inspect_hosts,
    rollback_hosts,
    select_hosts,
    upload_release_to_hosts,
)
from .release import build_release, load_release_bundle
from .transport import make_transport


def _resolve_path(base: Path, raw: str) -> Path:
    p = Path(raw)
    return p if p.is_absolute() else (base / p)


def _emit(data: dict[str, Any], as_json: bool) -> None:
    if as_json:
        print(json.dumps(data, indent=2, sort_keys=True))
        return

    action = data.get("action", "result")
    ok = data.get("ok", False)
    status_word = "OK" if ok else "FAILED"
    print(f"[bind-deploy:{action}] {status_word}")
    if data.get("environment"):
        print(f"  environment: {data['environment']}")
    if data.get("release_id"):
        print(f"  release_id:  {data['release_id']}")
    if data.get("mesh_commit"):
        print(f"  mesh_commit: {data['mesh_commit']}")
    if data.get("tarball_path"):
        print(f"  tarball:     {data['tarball_path']}")
    if data.get("error"):
        print(f"  error:       {data['error']}")
    if isinstance(data.get("hosts"), dict):
        for hname, hdata in data["hosts"].items():
            if hdata.get("skipped"):
                print(f"  host {hname}: SKIPPED ({hdata.get('reason')})")
                continue
            rc = hdata.get("exit_code")
            res = hdata.get("result") or {}
            outcome = res.get("outcome") or ("ok" if res.get("ok") else "failed")
            extra = ""
            if res.get("reason"):
                extra = f" — {res['reason']}"
            elif res.get("current_release"):
                extra = f" (current={res['current_release']}, prev={res.get('previous_release')})"
            print(f"  host {hname}: {outcome} (rc={rc}){extra}")


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(
        prog="bind-deploy",
        description="Bind release build, upload, systemd rollout, health watch, and rollback CLI (§15).",
    )
    parser.add_argument(
        "--repo-root",
        default=".",
        help="Repository root directory (default: current working directory)",
    )
    parser.add_argument(
        "--json",
        action="store_true",
        dest="as_json",
        help="Emit full structured JSON output",
    )

    sub = parser.add_subparsers(dest="command", required=True)

    # build
    p_build = sub.add_parser("build", help="Build (or package from .build/bin) a verified release bundle")
    p_build.add_argument("--inventory", help="Optional inventory JSON to read default build settings from")
    p_build.add_argument("--bin-dir", help="Directory containing built binaries (default: .build/bin)")
    p_build.add_argument("--out-dir", help="Output directory for release bundles (default: .build/releases)")
    p_build.add_argument("--services", help="Comma-separated binary names (default: gateway,loader,api,worker)")
    p_build.add_argument("--target", help=f"Target triple metadata (default: {DEFAULT_TARGET})")
    p_build.add_argument("--release-id", help="Explicit release identifier (default: <git-sha>-<utc-ts>)")
    p_build.add_argument("--mesh-commit", help="Explicit Mesh compiler commit pin")
    p_build.add_argument("--build-cmd", help="Shell command that builds assets into --bin-dir")
    p_build.add_argument(
        "--skip-build",
        action="store_true",
        help="Skip build execution and package pre-built binaries already under --bin-dir",
    )

    # upload
    p_up = sub.add_parser("upload", help="Upload and verify a built release bundle on target hosts")
    p_up.add_argument("--inventory", required=True, help="Path to environment inventory JSON")
    p_up.add_argument("--bundle-dir", required=True, help="Path to built release bundle directory")
    p_up.add_argument("--host", action="append", dest="hosts", help="Limit to specific host(s)")
    p_up.add_argument("--lock-timeout", type=float, help="Override node-local deploy lock timeout (seconds)")

    # deploy
    p_dep = sub.add_parser(
        "deploy",
        help="Full rollout: build (or load bundle) -> upload & verify -> migrate -> switch -> watch -> auto-rollback",
    )
    p_dep.add_argument("--inventory", required=True, help="Path to environment inventory JSON")
    p_dep.add_argument("--bundle-dir", help="Use an already-built release bundle directory instead of building")
    p_dep.add_argument("--bin-dir", help="Override .build/bin directory")
    p_dep.add_argument("--out-dir", help="Override .build/releases directory")
    p_dep.add_argument("--release-id", help="Explicit release identifier")
    p_dep.add_argument("--mesh-commit", help="Explicit Mesh compiler commit pin")
    p_dep.add_argument("--build-cmd", help="Override build command")
    p_dep.add_argument(
        "--skip-build",
        action="store_true",
        help="Package pre-built binaries already present in --bin-dir",
    )
    p_dep.add_argument("--skip-migrations", action="store_true", help="Skip database migrations step")
    p_dep.add_argument("--host", action="append", dest="hosts", help="Limit rollout to specific host(s)")
    p_dep.add_argument("--watch-seconds", type=float, help="Override post-switch watch duration (default: 300s)")
    p_dep.add_argument("--watch-interval", type=float, help="Override watch poll interval (default: 5s)")
    p_dep.add_argument("--lock-timeout", type=float, help="Override node-local deploy lock timeout (seconds)")
    p_dep.add_argument(
        "--rollback-prior-hosts",
        action="store_true",
        help="If a later host fails, also roll back hosts that already succeeded in this rollout",
    )

    # rollback
    p_rb = sub.add_parser("rollback", help="Roll back hosts to previous release (or --release) without down migrations")
    p_rb.add_argument("--inventory", required=True, help="Path to environment inventory JSON")
    p_rb.add_argument("--release", dest="release_id", help="Specific release ID to roll back to (default: previous)")
    p_rb.add_argument("--host", action="append", dest="hosts", help="Limit rollback to specific host(s)")
    p_rb.add_argument("--watch-seconds", type=float, default=0.0, help="Post-rollback watch window (default: 0s)")
    p_rb.add_argument("--watch-interval", type=float, help="Override watch poll interval")
    p_rb.add_argument("--lock-timeout", type=float, help="Override node-local deploy lock timeout (seconds)")

    # status
    p_st = sub.add_parser("status", help="Inspect deployed release, slots, unit states, and health on hosts")
    p_st.add_argument("--inventory", required=True, help="Path to environment inventory JSON")
    p_st.add_argument("--host", action="append", dest="hosts", help="Limit inspection to specific host(s)")

    # verify
    p_ver = sub.add_parser("verify", help="Verify active release hashes, symlinks, units, and /healthz+/readyz")
    p_ver.add_argument("--inventory", required=True, help="Path to environment inventory JSON")
    p_ver.add_argument("--host", action="append", dest="hosts", help="Limit verification to specific host(s)")

    return parser


def main(argv: list[str] | None = None) -> int:
    parser = build_parser()
    args = parser.parse_args(argv)
    repo_root = Path(args.repo_root).resolve()

    try:
        if args.command == "build":
            inv = load_inventory(_resolve_path(repo_root, args.inventory)) if args.inventory else None
            bin_dir = _resolve_path(repo_root, args.bin_dir or (inv.build.bin_dir if inv else ".build/bin"))
            out_dir = _resolve_path(repo_root, args.out_dir or (inv.build.out_dir if inv else ".build/releases"))
            services = (
                [s.strip() for s in args.services.split(",") if s.strip()]
                if args.services
                else (inv.build.services if inv else list(DEFAULT_SERVICES))
            )
            target = args.target or (inv.build.target if inv else DEFAULT_TARGET)
            build_cmd = args.build_cmd if args.build_cmd is not None else (inv.build.command if inv else None)

            bundle = build_release(
                repo_root=repo_root,
                bin_dir=bin_dir,
                out_dir=out_dir,
                services=services,
                target=target,
                release_id=args.release_id,
                mesh_commit=args.mesh_commit,
                build_cmd=build_cmd,
                skip_build=args.skip_build,
            )
            _emit(
                {
                    "ok": True,
                    "action": "build",
                    "release_id": bundle.release_id,
                    "bundle_dir": str(bundle.bundle_dir),
                    "tarball_path": str(bundle.tarball_path),
                    "manifest_path": str(bundle.manifest_path),
                    "sums_path": str(bundle.sums_path),
                    "mesh_commit": bundle.manifest["mesh_commit"],
                    "git_sha": bundle.manifest["git_sha"],
                    "artifacts": bundle.manifest["artifacts"],
                },
                as_json=args.as_json,
            )
            return EXIT_OK

        inv = load_inventory(_resolve_path(repo_root, args.inventory))

        if args.command == "upload":
            bundle = load_release_bundle(_resolve_path(repo_root, args.bundle_dir))
            hosts = select_hosts(inv, args.hosts)
            transports = {h.name: make_transport(h) for h in hosts}
            rc, report = upload_release_to_hosts(
                inventory=inv,
                bundle=bundle,
                hosts=hosts,
                transports=transports,
                lock_timeout_override=args.lock_timeout,
            )
            report["action"] = "upload"
            report["environment"] = inv.environment
            _emit(report, as_json=args.as_json)
            return rc

        if args.command == "deploy":
            if args.bundle_dir:
                bundle = load_release_bundle(_resolve_path(repo_root, args.bundle_dir))
            else:
                bin_dir = _resolve_path(repo_root, args.bin_dir or inv.build.bin_dir)
                out_dir = _resolve_path(repo_root, args.out_dir or inv.build.out_dir)
                build_cmd = args.build_cmd if args.build_cmd is not None else inv.build.command
                bundle = build_release(
                    repo_root=repo_root,
                    bin_dir=bin_dir,
                    out_dir=out_dir,
                    services=inv.build.services,
                    target=inv.build.target,
                    release_id=args.release_id,
                    mesh_commit=args.mesh_commit,
                    build_cmd=build_cmd,
                    skip_build=args.skip_build,
                )

            rc, report = deploy_release(
                inventory=inv,
                bundle=bundle,
                repo_root=repo_root,
                host_names=args.hosts,
                skip_migrations=args.skip_migrations,
                watch_seconds_override=args.watch_seconds,
                watch_interval_override=args.watch_interval,
                lock_timeout_override=args.lock_timeout,
                rollback_prior_hosts_on_failure=args.rollback_prior_hosts,
            )
            _emit(report, as_json=args.as_json)
            return rc

        if args.command == "rollback":
            rc, report = rollback_hosts(
                inventory=inv,
                target_release=args.release_id,
                host_names=args.hosts,
                watch_seconds_override=args.watch_seconds,
                watch_interval_override=args.watch_interval,
                lock_timeout_override=args.lock_timeout,
            )
            _emit(report, as_json=args.as_json)
            return rc

        if args.command == "status":
            rc, report = inspect_hosts(inventory=inv, verify_mode=False, host_names=args.hosts)
            _emit(report, as_json=args.as_json)
            return rc

        if args.command == "verify":
            rc, report = inspect_hosts(inventory=inv, verify_mode=True, host_names=args.hosts)
            _emit(report, as_json=args.as_json)
            return rc

        raise ValueError(f"Unknown command: {args.command}")
    except Exception as exc:
        _emit(
            {
                "ok": False,
                "action": getattr(args, "command", "error"),
                "error": str(exc),
                "error_type": type(exc).__name__,
            },
            as_json=args.as_json,
        )
        return EXIT_ERROR


if __name__ == "__main__":
    sys.exit(main())
