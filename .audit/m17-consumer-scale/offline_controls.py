"""Pure/small local source controls. No fixtures executed, privileges or mounts."""
import ast
import copy
import json
import os
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

import scale_profile as p
import scale_adapter as a
from containment import Refusal, digest, encode

C=p.consumer
BIND=Path(__file__).resolve().parents[2]


def snapshot():
    return {"mem_total":16*p.G,"mem_available":p.RAM_REQUIRED,"swap_total":8*p.G,"swap_free":8*p.G,
            "ancestors":[{"path":"/test.slice","current":1*p.G,
                         "max":p.RAM_REQUIRED+p.G,"high":"max"}],
            "export_available":p.host_export_need(4096),"export_inodes":p.HOST_FILES+p.HOST_INODE_HEADROOM,
            "export_fragment":4096}


class Profile(unittest.TestCase):
    def test_exact_profile_and_admission_boundaries(self):
        profile=p.exact_profile()
        self.assertEqual([profile["volumes"][x]["live"] for x in p.VOLUMES],
            [513*p.M,2*p.M,256*p.K,8*p.M,12*p.G,80*p.M])
        self.assertEqual(profile["potential_live_bytes"],13517455360)
        self.assertEqual(profile["ram_required_before_allocation"],15664939008)
        self.assertEqual(p.host_export_need(4096),146224272)
        self.assertEqual(p.HOST_FILES+p.HOST_INODE_HEADROOM,3060)
        good=snapshot()
        accepted=p.assess(good)
        self.assertFalse(accepted["geometry"]);self.assertFalse(accepted["allocated_build_12gib"])
        self.assertFalse(accepted["swap_counted"])
        for field,delta,reason in (("mem_available",-1,"host-available-below-full-profile"),
                                   ("export_available",-1,"host-export-space"),
                                   ("export_inodes",-1,"host-export-inodes")):
            bad=copy.deepcopy(good);bad[field]+=delta
            with self.subTest(field=field),self.assertRaisesRegex(Refusal,reason):
                p.assess(bad)
        bad=copy.deepcopy(good);bad["mem_total"]=p.RAM_REQUIRED-1;bad["mem_available"]=bad["mem_total"]
        with self.assertRaisesRegex(Refusal,"host-total-below-full-profile"):p.assess(bad)
        for key in ("max","high"):
            bad=copy.deepcopy(good);bad["ancestors"][0][key]=p.RAM_REQUIRED+p.G-1
            with self.subTest(key=key),self.assertRaisesRegex(Refusal,"cgroup-memory-headroom"):p.assess(bad)
        # An under-admitted host cannot be saved by huge swap.
        bad=copy.deepcopy(good);bad["mem_available"]=12*p.G;bad["swap_total"]=bad["swap_free"]=64*p.G
        with self.assertRaisesRegex(Refusal,"host-available-below-full-profile"):p.assess(bad)
        moved=copy.deepcopy(good);moved["mem_available"]-=512*p.M
        later=p.assess(moved,already_allocated=512*p.M)
        self.assertEqual(later["credited_own_allocated"],512*p.M)
        moved["swap_free"]-=1
        with self.assertRaisesRegex(Refusal,"host-available-below-full-profile"):
            p.assess(moved,already_allocated=512*p.M)
        self.assertEqual(len(p.recheck_stages()),34)

    def test_read_only_parsers_and_null_hold(self):
        parsed=p.parse_meminfo("MemTotal: 16384 kB\nMemAvailable: 8192 kB\nSwapTotal: 0 kB\nSwapFree: 0 kB\n")
        self.assertEqual(parsed["mem_total"],16*p.M)
        with self.assertRaises(Refusal):p.parse_meminfo("MemTotal: 100 bytes\n")
        with self.assertRaises(Refusal):p.parse_meminfo("MemTotal: 1 kB\nMemTotal: 2 kB\n")
        self.assertEqual(p.parse_membership("0::/test.slice/job\n"),Path("/test.slice/job"))
        self.assertEqual(p.parse_membership("0::/\n"),Path("/"))
        for text in ("5:memory:/x\n","0::/../x\n","0::/x\n0::/y\n"):
            with self.assertRaises(Refusal):p.parse_membership(text)
        self.assertIsNone(p.AUTHORITY["actual_run_authorization"])
        self.assertIsNone(p.AUTHORITY["fixture_binary_binding"])
        self.assertIsNone(p.AUTHORITY["consumer_activation"])
        self.assertIsNone(C.SHARED_RELAY_SOURCE)
        self.assertIsNone(C.SCALED_LIMITS_ACTUAL_AUDIT)
        self.assertIsNone(C.OUTER_STORAGE_SOURCE)
        # No source loading/read of live capacity/privileged code on the
        # currently held path.
        with patch.object(p,"read_admission",side_effect=AssertionError("must not read")),              patch.object(a,"load_central",side_effect=AssertionError("must not load")):
            with self.assertRaisesRegex(Refusal,"not authorized"):
                a.run_profile("/absent","/absent","/absent","/absent",1001,1001,{})

    def test_exact_central_source_and_fixed_seal_profile(self):
        with tempfile.TemporaryDirectory() as t:
            root=Path(t)
            for name in a.PIN["files"]:
                path=root/name;path.parent.mkdir(parents=True,exist_ok=True)
                path.write_bytes(subprocess.check_output(["git","-C",BIND,"show",f"{a.PIN['commit']}:{name}"]))
            self.assertEqual(subprocess.check_output(["git","-C",BIND,"rev-parse",a.PIN["commit"]+"^{tree}"],text=True).strip(),a.PIN["tree"])
            api=a.load_central(root)
            self.assertIs(api.hosted.Owner,api.preflight.Owner)
            self.assertEqual((api.relay.STREAM,api.relay.COMMAND,api.relay.LANE),(64*p.K,128*p.K,16*p.M))
            # V3 seal has fixed smaller accepted profile; never mutate its
            # limits to claim the 1463/32MiB consumer scope.
            with self.assertRaisesRegex(Refusal,"seal-profile"):
                api.relay.seal_files({},{"qualification":False},root/"stage",root/"sealed",
                                     members_cap=p.FILES,upload_cap=C.UPLOAD,
                                     status_cap=C.STATUS,manifest_cap=C.MANIFEST)
            self.assertFalse((root/"stage").exists())
            changed=root/".audit/nested-relay/outer_adapter.rs"
            changed.write_bytes(changed.read_bytes()+b" ")
            with self.assertRaisesRegex(Refusal,"central-source-hash"):a.load_central(root)
            for f in (p.HERE/"scale_profile.py",p.HERE/"scale_adapter.py",p.HERE/"inert_writer.py"):
                ast.parse(f.read_text())

    def test_exact_inert_profile_sizes(self):
        sizes=p.inert_stream_sizes()
        self.assertEqual(sum(n for k,n in sizes.items() if k.endswith((".stdout",".stderr"))),
                         C.WORKFLOW+C.QUALIFICATION-C.RELAY_RESERVED)
        self.assertEqual(sum(n for k,n in sizes.items() if k.endswith(".mesh-proof.json")),212*30*p.K)
        calls=p.inert_calls()
        self.assertEqual(set(calls),set(p.CALLS))
        self.assertEqual({r["case"] for r in calls.values()},set(x["project_id"] for x in p.CALLS.values()))
        self.assertEqual(sum(r["total"] for r in calls.values()),300*p.K)
        self.assertEqual(sum(c["expected_rc"] for c in p.CALLS.values()),9)
        metadata=sum(name.endswith(".json") and not name.endswith(".mesh-proof.json") for name in C.CAPS)
        self.assertEqual(metadata,437)
        logical=sum(sizes.values())+300*p.K+metadata*C.META
        self.assertEqual(logical,26562560)
        self.assertLessEqual(logical+C.STATUS+C.MANIFEST+C.FAILURE,p.PROFILE["outer_publication_bound"])
        self.assertLessEqual(p.PROFILE["outer_work_allocated_reserve"],80*p.M)
        self.assertEqual(p.PROFILE["outer_work_inode_reserve"],2932)
        self.assertEqual(len(p.padded_metadata("context.json",{"synthetic":True})),8*p.K)
        # Explicit source contract; no 12GiB dense write or build executed.
        self.assertEqual(p.VOLUMES["build"]["child_file"],2*p.G)

    def test_full_name_seal_export_and_failure_paths(self):
        # Ordinary filesystem fixture, deliberately reduced stream sizes.
        # Exact full 1463/1465 names, all 437 metadata at 8KiB; no mount.
        with tempfile.TemporaryDirectory() as t:
            root=Path(t);raw=root/"raw";raw.mkdir()
            for name,cap in C.CAPS.items():
                data=p.padded_metadata(name) if name.endswith(".json") and not name.endswith(".mesh-proof.json") else b"inert"[:cap]
                (raw/name).write_bytes(data)
            status={"schema":1,"qualification":False,"scope":"inert-consumer-scale-only",
                    "fixture_rows":397}
            with self.assertRaisesRegex(Refusal,"incomplete-phase"):
                C.seal(raw,{},root/"actual-stage",root/"actual-sealed")
            with self.assertRaisesRegex(Refusal,"inert-only-seal"):
                C.seal_inert_profile(raw,C.CAPS,dict(status,qualification=True),root/"wrong-stage",root/"wrong")
            missing=next(iter(C.CAPS));backup=(raw/missing).read_bytes();(raw/missing).unlink()
            with self.assertRaisesRegex(Refusal,"missing-receipt"):
                C.seal_inert_profile(raw,C.CAPS,status,root/"stage",root/"sealed")
            (raw/missing).write_bytes(backup)
            (raw/"extra").write_bytes(b"x")
            with self.assertRaisesRegex(Refusal,"unexpected-receipt"):
                C.seal_inert_profile(raw,C.CAPS,status,root/"stage",root/"sealed")
            (raw/"extra").unlink()
            meta=raw/"context.json";saved=meta.read_bytes()
            meta.write_bytes(p.padded_metadata("other"))
            with self.assertRaisesRegex(Refusal,"inert-only-metadata"):
                C.seal_inert_profile(raw,C.CAPS,status,root/"stage",root/"sealed")
            meta.write_bytes(saved)
            def interrupted():raise Refusal("fixture-interruption")
            with self.assertRaisesRegex(Refusal,"fixture-interruption"):
                C.seal_inert_profile(raw,C.CAPS,status,root/"stage",root/"sealed",after_copy=interrupted)
            self.assertTrue((root/"stage").is_dir());self.assertFalse((root/"sealed").exists())
            shutil.rmtree(root/"stage")
            C.seal_inert_profile(raw,C.CAPS,status,root/"stage",root/"sealed")
            receipt=a.membrane_manifest(root/"sealed")
            self.assertEqual(len(list((root/"sealed").iterdir())),1465)
            self.assertLessEqual(receipt["total"]+C.FAILURE,C.UPLOAD)
            copied=a.export_raw(raw,root/"export-private",root/"sealed")
            self.assertEqual(copied["files"],1463)
            with self.assertRaisesRegex(Refusal,"export-fresh"):
                a.export_raw(raw,root/"export-private",root/"sealed")
            tamper=raw/next(iter(C.CAPS));original=tamper.read_bytes()
            tamper.write_bytes((b"x"+original[1:]) if original else b"x")
            with self.assertRaisesRegex(Refusal,"export-work-manifest-binding"):
                a.export_raw(raw,root/"bad-export",root/"sealed")
            self.assertFalse((root/"bad-sealed").exists())
            tamper.write_bytes(original)
            (root/"export-private/cleanup.json").write_bytes(p.padded_metadata("cleanup.json",{"synthetic":True}))
            C.seal_inert_profile(root/"export-private",C.CAPS,status,root/"host-stage-private",root/"host-sealed")
            self.assertEqual(len(list((root/"host-sealed").iterdir())),1465)
            a.membrane_manifest(root/"host-sealed")
            print(json.dumps({"scope":"offline-ordinary-file-fixture-only","raw_names":1463,"sealed_names":1465,
                            "metadata_files_at_8192":437,"potential_live_bytes":p.FULL_LIVE,
                            "host_required_bytes":p.RAM_REQUIRED,"host_export_required_4k":p.host_export_need(4096),
                            "build_dense_allocated":False,"synthetic_payload_bound":26562560},sort_keys=True))


if __name__=="__main__":
    unittest.main()
