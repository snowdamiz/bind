"""Control-plane command for explicit staging or disposable synthetic inventory."""
from __future__ import annotations

import argparse
import json
import os
from pathlib import Path

from .config import load_inventory
from .orchestrator import (LockBusy, deploy_release, inspect_hosts, rollback_hosts,
                           rollout_lock, select_hosts, upload_release)
from .release import build_release, load_release_bundle, require_current_source
from .transport import ReservationBusy, ReservationLost, cluster_reservation


def main(argv=None):
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("--repo-root", default=".")
    p.add_argument("--json", action="store_true", help="Structured JSON (always emitted)")
    sub = p.add_subparsers(dest="command", required=True)
    for cmd in ("build", "upload", "deploy", "rollback", "status", "verify"):
        s = sub.add_parser(cmd)
        if cmd != "build":
            s.add_argument("--inventory", required=True)
        if cmd in ("build", "deploy"):
            s.add_argument("--bin-dir", default=".build/bin")
            s.add_argument("--out-dir", default=".build/releases")
            s.add_argument("--release-id")
            s.add_argument("--mesh-commit", help="Optional assertion; must equal HEAD gitlink")
            s.add_argument("--skip-build", action="store_true")
        if cmd == "build":
            s.add_argument("--synthetic-test", action="store_true")
        if cmd in ("upload", "deploy"):
            s.add_argument("--bundle-dir", required=cmd == "upload")
        if cmd == "rollback":
            s.add_argument("--release", help="Optional assertion; must equal recorded previous release")
        if cmd in ("rollback", "status", "verify"):
            s.add_argument("--host", action="append")
    args = p.parse_args(argv)
    repo = Path(args.repo_root).resolve()

    def resolve(raw):
        return (repo / raw).resolve()

    def build(synthetic):
        return build_release(repo, resolve(args.bin_dir), resolve(args.out_dir), args.release_id,
                             synthetic=synthetic, skip_build=args.skip_build, mesh_commit=args.mesh_commit)

    report = {}
    try:
        if args.command == "build":
            bundle = build(args.synthetic_test)
            rc, report = 0, {"ok": True, "action": "build", "identity": bundle.identity,
                             "bundle_dir": str(bundle.bundle_dir), "tarball": str(bundle.tarball_path)}
        else:
            inventory = load_inventory(resolve(args.inventory))
            lock_root = Path(os.path.commonpath([h.root_dir for h in inventory.hosts])) if inventory.synthetic else repo
            with rollout_lock(lock_root, inventory.lock_timeout):
                if args.command in ("upload", "deploy"):
                    bundle = load_release_bundle(resolve(args.bundle_dir)) if args.bundle_dir else build(inventory.synthetic)
                    require_current_source(bundle, repo, inventory.synthetic)
                if args.command in ("status", "verify"):
                    rc, report = inspect_hosts(inventory, args.command, args.host)
                    print(json.dumps(report, indent=2, sort_keys=True))
                    return rc
                plan = None
                if not inventory.synthetic:
                    rollback = args.command == "rollback"
                    plan = {"operation": args.command,
                            "hosts": {h.name: {"host": h.name, "role": h.role, "slot": h.slot,
                                               "health_bases": h.bases} for h in inventory.hosts},
                            "targets": [h.name for h in select_hosts(
                                inventory, args.host if rollback else None, reverse=rollback)],
                            "identity": None if rollback else bundle.identity,
                            "rollback_release": args.release if rollback else None}
                with cluster_reservation(inventory, plan) as check:
                    if args.command == "upload":
                        rc, report = upload_release(inventory, bundle, repo, check)
                    elif args.command == "deploy":
                        rc, report = deploy_release(inventory, bundle, repo, check)
                    elif args.command == "rollback":
                        rc, report = rollback_hosts(inventory, check, args.host, args.release)

    except (LockBusy, ReservationBusy) as exc:
        rc, report = 75, {"ok": False, "error": str(exc)}
    except ReservationLost as exc:
        rc, report = 3, {**report, "ok": False, "error": str(exc)}
    except Exception as exc:
        rc, report = 1, {"ok": False, "error": str(exc), "error_type": type(exc).__name__}
    print(json.dumps(report, indent=2, sort_keys=True))
    return rc
