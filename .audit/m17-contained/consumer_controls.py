"""Offline first-party fixtures. No actual relay, compiler, mount or build."""
import hashlib
import json
import os
import re
import subprocess
import sys
import tempfile
import tomllib
import unittest
from pathlib import Path
from unittest.mock import patch

import consumer as c

BIND = Path(__file__).resolve().parents[2]


def fixture(root):
    root.mkdir()
    for name in c.CAPS:
        (root/name).write_bytes(b"{}" if name.endswith(".json") else b"")
    lanes = {"workflow": 0, "qualification": 0}
    reserved = 0
    rows = {}
    for seq, (label, rc) in enumerate(c.COMMANDS.items(), 1):
        use = "workflow" if label in c.WORKFLOW_COMMANDS else "qualification"
        stream = ("synthetic:" + label).encode()
        (root/(label+".stdout")).write_bytes(stream)
        lanes[use] += len(stream)
        reserved += c.SLOTS[label]*c.PROOF_FILE
        build = label in c.BUILD_COMMANDS
        fsize = c.BUILD_FILE if build else c.PROOF_FILE
        (root/(label+".json")).write_bytes(c.encode({
            "returncode": rc, "rc_before_cleanup": rc, "reason": "exit", "build": build,
            "cleanup": {"removed": True, "events_after_kill": {"populated": "0"}, "members_after_kill": []},
            "proof_slots": c.SLOTS[label], "proof_reserved": reserved,
            "fsize_soft_hard": [fsize, fsize], "core_soft_hard": [0, 0],
            "sequence": seq, "lane_used": lanes[use],
            "stdout_bytes": len(stream), "stderr_bytes": 0,
            "stdout_sha256": c.digest(stream), "stderr_sha256": c.digest(b""),
        }, c.META))
        rows[label] = {"expected": rc, "executed": True, "state": "successful",
                       "observed": rc, "cleanup": "verified", "reason": None}
    for label in c.COMMANDS:
        if label+"-refusal.json" in c.CAPS:
            law, backend, mode = label.rsplit("-",2)
            (root/(label+"-refusal.json")).write_bytes(c.encode({
                "backend_requested":backend, "mode":mode, "proof_entries":0,
                "code":"V0002" if law=="first-route" else "V0003",
                "target":{"package":"bind-miner"}, "requirement_digest":"a"*64,
                "reason":"synthetic-only",
            },c.META))
    (root/"cleanup.json").write_bytes(c.encode({"proof_unmounted":True,"build_unmounted":True,
        "relay_target_unmounted":True,"relay_receipts_unmounted":True,"relay_journal_unmounted":True,"proof_before":{"allocated":0,"inodes_free":c.PROOF_INODES-1}},c.META))
    for label in c.RELAY_PLAN:
        (root/f"relay-{label}.json").write_text("synthetic-only\n")
    (root/"relay-identity.json").write_text("synthetic-only\n")
    (root/"qualification-result.json").write_bytes(c.encode({
        "status": "qualified-hypothetical", "candidate": c.MESH,
        "actual_base_trusted_active": 68, "return_only_active": 72, "composed_active": 72,
        "precise_eq_refusal_both_backends_both_modes": True,
    }, c.META))
    for name, count in {"base": (13,68,0), "return": (14,72,68), "candidate": (14,72,72)}.items():
        (root/(name+"-active-summary.json")).write_bytes(c.encode(
            dict(zip(("packages","verified_replayed","preserved"),count)), c.META))
    return rows


def synthetic_relay_only(root):
    """Used ONLY for publication controls, never actual qualification."""
    for label in c.RELAY_PLAN:
        c.require((root/f"relay-{label}.json").read_bytes() == b"synthetic-only\n", "fixture")
    c.require((root/"relay-identity.json").read_bytes() == b"synthetic-only\n", "fixture")


class Contract(unittest.TestCase):
    def test_exact_source_law_counts_and_package_paths(self):
        for stage, revision in (("base","8194b459e1d006babcfe783425bb66a00edb1fca"),
                                ("return",c.BIND)):
            def git(*args):
                return subprocess.check_output(["git","-C", BIND,*args], text=True)
            paths = git("ls-tree","-r","--name-only",revision).splitlines()
            observed = []
            for path in sorted(p for p in paths if p.endswith("/mesh.toml") and not any(
                    x.startswith(".") or x in ("vendor","node_modules","target") for x in Path(p).parts)):
                root = str(Path(path).parent)
                name = tomllib.loads(git("show",f"{revision}:{path}"))["package"]["name"]
                count = 0
                for law in paths:
                    if law.startswith(root+"/laws/") and law.endswith(".law"):
                        raw = git("show",f"{revision}:{law}")
                        self.assertIsNone(re.search(r"^\s*theorem\s",raw,re.M))
                        count += len(re.findall(r"^\s*law\s",raw,re.M))
                observed.append([name,root,count])
            self.assertEqual(observed,c.PACKAGE_COUNTS[stage])
            self.assertEqual(sum(row[2] for row in observed),68 if stage=="base" else 72)
        self.assertEqual(c.PACKAGE_COUNTS["candidate"],c.PACKAGE_COUNTS["return"])

    def test_relay_plan_exact_fixture_and_test_only_delta(self):
        mesh = Path(os.environ["M17_MESH_SOURCE"])
        def git(*args):
            return subprocess.check_output(["git","-C",mesh,*args])
        self.assertEqual(git("rev-parse","HEAD").decode().strip(), c.MESH)
        self.assertEqual(git("rev-parse","HEAD^{tree}").decode().strip(), c.TREE)
        self.assertEqual(set(git("diff","--name-only","HEAD^","HEAD").decode().splitlines()),
            {"compiler/meshc/tests/e2e_context_derived_eq.rs","scripts/tests/m17-derived-eq-bind.py",
             "compiler/meshc/tests/support/m17_outer_adapter.rs"})
        fixture = "compiler/meshc/tests/fixtures/context/bind_miner_first_route"
        tokens, miner, law = [git("show", f"{c.MESH}:{fixture}/{name}")
                              for name in ("miner_tokens.mpl","miner.mpl","first-route.law")]
        manifest = b'[package]\nname = "bind-miner"\nversion = "0.1.0"\n'
        expected = {}
        def entry(label, t=tokens, l=law, collision=False, args=("--list",), rc=1, diagnostic="E0006", slots=0):
            files = {"mesh.toml":manifest,"miner_tokens.mpl":t,"miner.mpl":miner,"laws/first-route.law":l}
            if collision:
                files["zzz_collision.mpl"]=b"pub type TokenKind do\n  Foreign\nend deriving()\n"
            entries={"laws":{"kind":"directory"},**{k:{"kind":"file","bytes":len(v),"sha256":c.digest(v)}
                     for k,v in files.items()}}
            expected[label]={"argv":["verify","<project>",*args,"--json"],
                             "project_files":{k:c.digest(v) for k,v in sorted(files.items())},
                             "project_id":"original" if label.startswith("original-") else label,
                             "project_sha256":c.digest(c.encode(entries,64*c.K)),
                             "expected_rc":rc,"diagnostic":diagnostic,"proof_slots":slots}
        entry("implicit-list", tokens.replace(b" deriving(Eq)",b""))
        entry("manual-list", tokens.replace(b"end deriving(Eq)",b"end deriving()\n\nimpl Eq for TokenKind do\n  fn eq(self, other :: TokenKind) -> Bool = true\nend"))
        entry("payload-list", tokens.replace(b"  Number\n",b"  Number(Int)\n"))
        entry("original-list",rc=0,diagnostic=None)
        for backend in ("native","reference"):
            for mode in ("ordinary","verdict"):
                args=["--backend",backend,"--emit-proof",f"<proof>/{backend}-{'true' if mode=='verdict' else 'false'}-proofs"]
                if mode=="verdict":
                    args.append("--verdict")
                entry(f"original-{backend}-{mode}",args=args,diagnostic="V0002",slots=2)
        entry("unselected-list",l=law.replace(b"context from MinerTokens import TokenKind\n",b""),diagnostic="V0101")
        entry("collision-list",collision=True,diagnostic="V0101")
        self.assertEqual(c.RELAY_PLAN,expected)

    def test_ledger_and_proof_reservation(self):
        self.assertEqual((len(c.COMMANDS),len(c.CAPS)),(397,1463))
        self.assertEqual(sum(c.SLOTS.values()),268)
        self.assertEqual(sum(name.endswith(".json") and not name.endswith(".mesh-proof.json")
                             for name in c.CAPS),c.relay.OUTER_METADATA_FILES)
        self.assertLessEqual(c.relay.OUTER_PUBLICATION_BOUND,c.UPLOAD)
        self.assertLessEqual(c.relay.OUTER_WORK_ALLOCATED_BOUND,c.relay.STORAGE_PROFILE["outer_work_required_live"])
        self.assertLessEqual(c.relay.OUTER_WORK_INODE_BOUND,c.relay.STORAGE_PROFILE["outer_work_required_inodes"])
        self.assertEqual(sum(name.endswith(".mesh-proof.json") for name in c.CAPS),212)
        self.assertEqual(sum(c.SLOTS.values())*c.PROOF_FILE,8232960)
        budget=c.Budget(c.PROOF_TOTAL)
        for slots in c.SLOTS.values():
            budget.reserve(slots*c.PROOF_FILE)
        self.assertEqual(budget.used,8232960)
        with self.assertRaises(c.Refusal):
            budget.reserve(c.PROOF_TOTAL-budget.used+1)
        for law in ("first-route","prefer","fit","timestamps"):
            for backend in ("native","reference"):
                for mode in ("ordinary","verdict"):
                    label=f"{law}-{backend}-{mode}"
                    self.assertEqual((c.COMMANDS[label],c.SLOTS[label]),(1,2))
                    self.assertIn(label+"-refusal.json",c.CAPS)
        self.assertEqual(len(c.RELAY_PLAN),10)
        self.assertEqual(sum(x["proof_slots"] for x in c.RELAY_PLAN.values()),8)
        self.assertEqual(c.RELAY_RESERVED,614400)

    def test_exact_inventory_and_manifest_bindings(self):
        with tempfile.TemporaryDirectory() as t:
            p=Path(t)
            raw=p/"raw"
            rows=fixture(raw)
            # Even complete names and direct command evidence cannot pass
            # before the shared actual relay is bound.
            with self.assertRaisesRegex(c.Refusal,"shared-relay-corrected-source-and-consumer-storage-unqualified"):
                c.seal(raw,rows,p/"stage",p/"sealed")
            self.assertFalse((p/"stage").exists())
            with patch.object(c,"verify_relay_receipts",synthetic_relay_only):
                missing=next(iter(c.CAPS))
                value=(raw/missing).read_bytes()
                (raw/missing).unlink()
                with self.assertRaisesRegex(c.Refusal,"missing-receipt"):
                    c.seal(raw,rows,p/"stage",p/"sealed")
                (raw/missing).write_bytes(value)
                (raw/"extra").write_bytes(b"extra")
                with self.assertRaisesRegex(c.Refusal,"unexpected-receipt"):
                    c.seal(raw,rows,p/"stage",p/"sealed")
                (raw/"extra").unlink()
                (raw/missing).unlink()
                (raw/missing).symlink_to(raw/"context.json")
                with self.assertRaisesRegex(c.Refusal,"receipt-kind"):
                    c.seal(raw,rows,p/"stage",p/"sealed")
                (raw/missing).unlink()
                (raw/missing).write_bytes(value)
                bad=dict(rows)
                label=next(iter(bad))
                bad[label]=dict(bad[label],cleanup="unverified")
                with self.assertRaisesRegex(c.Refusal,"incomplete-phase"):
                    c.seal(raw,bad,p/"stage",p/"sealed")
                raw_stream=raw/(label+".stdout")
                original=raw_stream.read_bytes()
                raw_stream.write_bytes(original+b"x")
                with self.assertRaisesRegex(c.Refusal,"stream-binding"):
                    c.seal(raw,rows,p/"stage",p/"sealed")
                raw_stream.write_bytes(original)
                meta=raw/(label+".json")
                original=meta.read_bytes()
                meta.write_bytes(b"x"*(c.META+1))
                with self.assertRaisesRegex(c.Refusal,"file-limit-or-kind"):
                    c.seal(raw,rows,p/"stage",p/"sealed")
                meta.write_bytes(original)
                with patch.object(c,"UPLOAD",c.MANIFEST+c.STATUS+c.FAILURE+1):
                    with self.assertRaises(c.Refusal):
                        c.seal(raw,rows,p/"too-small",p/"sealed")
                self.assertFalse((p/"sealed").exists())
                for stage, trigger in (("partial","after_copy"),("complete","before_publish")):
                    pid=os.fork()
                    if pid==0:
                        c.seal(raw,rows,p/stage,p/"sealed",**{trigger:lambda:os._exit(77)})
                        os._exit(99)
                    _, status=os.waitpid(pid,0)
                    self.assertEqual(os.waitstatus_to_exitcode(status),77)
                    self.assertFalse((p/"sealed").exists())
                    self.assertTrue((p/stage).is_dir())
                c.seal(raw,rows,p/"stage",p/"sealed")
                manifest=json.loads((p/"sealed/manifest.json").read_bytes())
                self.assertEqual(set(manifest["files"]),set(c.CAPS)|{"status.json"})
                for name, entry in manifest["files"].items():
                    data=(p/"sealed"/name).read_bytes()
                    self.assertEqual(entry,{"bytes":len(data),"sha256":hashlib.sha256(data).hexdigest()})
                self.assertLessEqual(sum(q.stat().st_size for q in (p/"sealed").iterdir())+c.FAILURE,c.UPLOAD)
                self.assertEqual(len(list((p/"sealed").iterdir())),1465)

    def test_hold_without_mount_or_producer(self):
        with tempfile.TemporaryDirectory() as t:
            root=Path(t)
            (root/"failure").mkdir()
            (root/"failure/status.json").write_text('{"status":"hold"}')
            (root/"context.json").write_text(json.dumps({"head":"a"*40,"run_id":"123"}))
            result=subprocess.run([sys.executable,"-B",str(c.HERE/"consumer.py"),str(root),str(BIND),
                                   str(BIND),"1001","1001"],stdout=subprocess.PIPE,stderr=subprocess.PIPE)
            self.assertEqual(result.returncode,1)
            marker=json.loads((root/"failure/status.json").read_text())
            self.assertEqual((marker["status"],marker["cleanup"],marker["executed"],marker["missing"]),
                             ("hold","never-started",0,397))
            self.assertIn("shared relay",marker["detail"])
            self.assertFalse((root/"build").exists())
            self.assertFalse((root/"proof").exists())
            self.assertFalse((root/"sealed").exists())


if __name__ == "__main__":
    unittest.main()
