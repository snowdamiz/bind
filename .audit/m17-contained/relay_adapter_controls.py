"""Cheap source/contract controls using the exact audited shared module.

No relay.run(), native executable, compiler, server, mount, sudo or dispatch.
The ledger data here are first-party synthetic values, not actual receipts.
"""
import json
import os
import subprocess
import tempfile
import unittest
from pathlib import Path

import consumer as c
import relay_adapter as a

BIND = Path(__file__).resolve().parents[2]


def source_api(root):
    for rel in a.SOURCE_PATHS:
        path = root/rel
        path.parent.mkdir(parents=True,exist_ok=True)
        path.write_bytes(subprocess.check_output(["git","-C",BIND,"show",f"{a.AUDITED['commit']}:{rel}"]))
    assert subprocess.check_output(["git","-C",BIND,"rev-parse",a.AUDITED["commit"]+"^{tree}"],text=True).strip()==a.AUDITED["tree"]
    return a.load_api(root,a.AUDITED)


class Adapter(unittest.TestCase):
    def test_central_authority_cannot_enable(self):
        self.assertIsNone(a.AUTHORITY["qualified_successor"])
        self.assertIsNone(a.AUTHORITY["consumer_storage_audit"])
        self.assertIsNone(c.OUTER_STORAGE_SOURCE)
        with self.assertRaisesRegex(c.Refusal,"shared-relay-corrected-source-and-consumer-storage-unqualified"):
            a.qualified_authority()

    def test_exact_shared_schema_and_project_projection(self):
        with tempfile.TemporaryDirectory() as t:
            base=Path(t).resolve()
            api=source_api(base/"central-source-only")
            mesh=Path(os.environ["M17_MESH_SOURCE"])
            self.assertEqual(c.digest((mesh/a.RUST_ADAPTER).read_bytes()),a.AUDITED["outer_adapter_sha256"])
            callsite=(mesh/"compiler/meshc/tests/e2e_context_derived_eq.rs").read_text()
            diagnostic=callsite[callsite.index("let authority = required_path"):callsite.index("fn diagnostics")]
            self.assertEqual(diagnostic.count("m17_outer_adapter::guarded_output("),1)
            self.assertLess(diagnostic.index("guarded_output("),diagnostic.index("let binding ="))
            self.assertIn("let cwd = root.to_str()",diagnostic)
            self.assertNotIn(".output()",diagnostic)
            self.assertNotIn('.arg("ack")',diagnostic)
            self.assertNotIn('.arg("run")',diagnostic)
            known=api.git_source_identity("8f70c6be35da21346c9e61fc56489e6161e11f78",
                                          "8485766373a990c63a99ac6a5db28c5acfe0463d")
            self.assertEqual(known,"e53651ee956deb04624567715219be27718a0d57f7fd283f353f5daab7f5fca7")
            self.assertEqual(a.git_source_digest(c.MESH,c.TREE),api.git_source_identity(c.MESH,c.TREE))
            with self.assertRaises(c.Refusal):a.git_source_digest(c.MESH.upper(),c.TREE)
            target_root=base/"relay-target";target_root.mkdir()
            projects=target_root/"projects"
            a.stage_projects(mesh,projects,api)
            self.assertEqual(len(list(projects.iterdir())),6)
            for row in a.PLAN_SPEC.values():
                self.assertEqual(api.project_digest(projects/row["project_id"]),row["project_sha256"])
            self.assertEqual(len(a.PLAN_SPEC),10)
            self.assertEqual(sum(v["proof_slots"] for v in a.PLAN_SPEC.values()),8)
            self.assertEqual(a.TOTAL,30*1024); self.assertEqual(a.RAW_CAP,300*1024)
            # A harmless inert file, never executed.
            binary=target_root/"meshc";binary.write_bytes(b"not-a-compiler; synthetic inert bytes\n");binary.chmod(0o555)
            binary_id=api.hash_file(binary,a.BINARY_LIMIT)
            built=base/"build/candidate-build/target/debug/meshc"
            harness=base/"build/candidate-build/target/debug/deps/e2e_context_derived_eq-fixture"
            source_root=base/"build/candidate-build/source"
            raw=base/"raw";raw.mkdir()
            compile_data=b"".join(c.encode({"reason":"compiler-artifact","target":{"name":name,"kind":[kind]},
                       "profile":{"test":test},"executable":str(path)},8*c.K)
                       for name,kind,test,path in (("meshc","bin",False,built),
                           ("e2e_context_derived_eq","test",True,harness)))
            (raw/(a.COMPILE+".stdout")).write_bytes(compile_data)
            tools={"rust":"1.99.0","llvm":"21.1.8",
                   "llvm_archive_sha256":c.LLVM_SHA,"receipts":{}}
            for name,data in (("rustc",b"rustc 1.99.0\nrelease: 1.99.0\n"),
                              ("cargo",b"cargo 1.99.0\n"),("llvm",b"21.1.8\n"),("prerequisites",b"synthetic\n")):
                (raw/(name+".stdout")).write_bytes(data);tools["receipts"][name]=c.digest(data)
            source={"commit":c.MESH,"tree":c.TREE,"composition":a.COMPOSITION,
                    "cargo_lock_sha256":"a"*64,"compile_receipt_sha256":c.digest(compile_data),
                    "built_target":str(built),"test_binary":str(harness),
                    "original_binary":binary_id,"test_binary_identity":binary_id,
                    "outer_adapter_sha256":a.AUDITED["outer_adapter_sha256"]}
            prov=a.provenance(source,tools,binary_id,common_api=api)
            self.assertFalse(prov["synthetic"])
            self.assertEqual(prov["source"],api.git_source_identity(c.MESH,c.TREE))
            p=target_root/"provenance.json";p.write_bytes(c.encode(prov,a.SHARED_META))
            target={"path":str(binary),"sha256":binary_id["sha256"],"source":prov["source"],
                    "toolchain":prov["toolchain"],"provenance":str(p),
                    "provenance_sha256":c.digest(p.read_bytes())}
            scratch=base/"proof";scratch.mkdir()
            temp=scratch/"tmp-synthetic";temp.mkdir()
            proofs=scratch/"nested-eq-output";proofs.mkdir()
            build=base/"build"
            env=a.target_env({"PATH":"/home/runner/.cargo/bin:/usr/local/bin:/usr/bin:/bin",
                   "HOME":str(build/"home"),"LD_LIBRARY_PATH":str(build/"llvm/lib"),"LANG":"C.UTF-8",
                   "RUSTUP_HOME":str(build/"rustup"),"CARGO_HOME":str(build/"cargo"),
                   "RUSTUP_TOOLCHAIN":"1.99.0","LLVM_SYS_211_PREFIX":str(build/"llvm"),
                   "CARGO_NET_OFFLINE":"true"},temp)
            owner={"cgroup":"0::/bind-nested-relay-123-derived-eq","mount_ns":"mnt:[1]",
                   "scratch_dev":1,"target_dev":2,"receipt_dev":3}
            outer={"cleanup":{"cgroup":"/sys/fs/cgroup/bind-nested-relay-123-derived-eq","removed":True,
                    "events_after_kill":{"populated":"0"},"members_after_kill":[]},
                    "returncode":0,"fsize_soft_hard":[a.FILE,a.FILE],"proof_slots":8,
                    "tmp_root":str(temp),"mount_namespace":owner["mount_ns"],"scratch_device":owner["scratch_dev"],"argv":[str(harness),"--test-threads=1"],"cwd":str(source_root)}
            (raw/(a.E2E+".json")).write_bytes(c.encode(outer,8*c.K))
            plan=a.exact_plan(target,owner,projects,proofs,scratch,env)
            api.schema(plan); self.assertLess(len(c.encode(plan,a.FILE)),a.FILE)
            self.assertEqual(len(plan["contexts"]),6)
            self.assertEqual(len(plan["calls"]),10)
            self.assertEqual(plan["proof_cap"],0)
            self.assertTrue(all(row["proof"] is None and row["total"]==a.FILE for row in plan["calls"].values()))
            receipt_dir=base/"relay-receipts";receipt_dir.mkdir()
            session=api.Session.create(receipt_dir/"session",plan)
            python={"path":"/usr/bin/python3","version":"synthetic-fixture-only",
                    "bytes":binary_id["bytes"],"sha256":binary_id["sha256"]}
            relay_path=str(target_root/a.SOURCE_PATHS[0])
            authority=api.outer_boundary.OuterAuthority(base/"authority",session.root,session.sha,
                        python["path"],relay_path,a.PLAN_SPEC).create()
            self.assertEqual(authority.anchor,a.anchor_bytes(str(session.root),session.sha,python["path"],relay_path))
            with self.assertRaisesRegex(c.Refusal,"missing-receipt"):
                authority.validate_session()
            state={"schema":1,"fault":None,"rows":{}}
            expected={}
            current=api.target_identity(plan)
            records=authority.root/"records"
            for label,row in a.PLAN_SPEC.items():
                streams={"stdout":b"synthetic-"+label.encode(),"stderr":b"synthetic-only"}
                record=a.record_shape(plan,label,{**current,"project_sha256":row["project_sha256"]},
                                      {k:{"bytes":len(v),"sha256":c.digest(v)} for k,v in streams.items()})
                # Source-interface fixture construction ONLY; no actual ACK,
                # delivery, caller, target execution or Linux authority.
                inner=c.encode(record,a.SHARED_META)
                for kind,data in {**streams,"json":inner}.items():
                    (session.raw/f"{label}.{kind}").write_bytes(data)
                    if kind!="json":(raw/f"relay-{label}.{kind}").write_bytes(data)
                    expected[f"{label}.{kind}"]=a.SHARED_META if kind=="json" else api.STREAM
                start,done=[authority.marker(label,phase) for phase in ("start","done")]
                self.assertEqual(start,a.marker_bytes(session.sha,label,"start"))
                (records/f"{label}.start").write_bytes(start)
                (records/f"{label}.done").write_bytes(done)
                (raw/f"relay-{label}.json").write_bytes(c.encode(a.wrap_record(inner,start,done),8*c.K))
                state["rows"][label]={"state":"complete","raw":sum(map(len,streams.values())),"proof":0}
            # Complete outer markers do not permit missing inner ACK.
            with self.assertRaisesRegex(c.Refusal,"incomplete-ledger"):
                authority.validate_session()
            (session.root/"state.json").write_bytes(c.encode(state,a.FILE))
            final=authority.validate_session()
            self.assertEqual(final["inner_members"],expected)
            self.assertEqual(final["outer"]["authority_scope"],"local-synthetic")
            self.assertEqual(final["outer"]["expected"],10)
            self.assertEqual(len(final["outer"]["records"]),21)
            trip=(records/"trip").read_bytes()
            self.assertEqual(trip,api.outer_boundary.CLEAR_TRIP)
            # Explicit synthetic Linux-shaped projection fixture, not actual
            # external validation. Production still requires null-gated
            # source/scale authorization and real externally-owned result.
            outer_final={**final["outer"],"authority_scope":"externally-owned"}
            final_projection={"outer":outer_final,"inner_members":expected}
            journal_files=[authority.root/"anchor",*records.iterdir()]
            journal={"files":len(journal_files),"logical":sum(p.stat().st_size for p in journal_files),
                     "allocated":sum((p.stat().st_size+a.PAGE-1)//a.PAGE*a.PAGE for p in journal_files),
                     "inodes":len(journal_files)+2}
            self.assertEqual((journal["files"],journal["inodes"]),(22,24))
            self.assertLessEqual(journal["logical"],a.JOURNAL_LOGICAL)
            self.assertLessEqual(journal["allocated"],a.JOURNAL_ALLOCATED)
            storage={}
            for prefix,dev,live,inodes,limit in (
                ("target",owner["target_dev"],a.STORAGE_PROFILE["target_live"],a.STORAGE_PROFILE["target_inodes"],None),
                ("receipts",owner["receipt_dev"],a.STORAGE_PROFILE["nested_receipts_live"],a.STORAGE_PROFILE["nested_receipts_inodes"],a.FILE),
                ("journal",4,a.STORAGE_PROFILE["journal_live"],a.STORAGE_PROFILE["journal_inodes"],None)):
                mount={"id":prefix,"device":f"{os.major(dev)}:{os.minor(dev)}","type":"tmpfs",
                       "options":"rw,nosuid,nodev"+(",noexec" if prefix!="target" else ""),
                       "root":"/","super":f"rw,size={live//1024}k,nr_inodes={inodes}"}
                v={"capacity":live,"available":live,"allocated":0,"block":4096,"inodes":inodes,"inodes_free":inodes-1}
                storage[prefix+"_initial"]={"mount":mount,"statvfs":v,"file_limit":limit,
                   "logical_live_upper_bound":limit*inodes if limit else None}
                storage[prefix+"_final"]=dict(v,allocated=4096,inodes_free=inodes-2)
                if prefix=="target":storage["target_frozen_mount"]=dict(mount,options="ro,nosuid,nodev")
                if prefix=="journal":
                    storage[prefix+"_final"]=dict(v,allocated=journal["allocated"],
                        available=live-journal["allocated"],inodes_free=inodes-1-journal["inodes"])
            fake_pin={k:a.AUDITED[k] for k in ("commit","tree","run",*a.SOURCE_KEYS)}
            fake_pin.update(actual_audit_sha256="1"*64,consumer_source_review_sha256="2"*64)
            fake_audit={"run":"123","commit":"a"*40,"audit_sha256":"3"*64,"profile":a.STORAGE_PROFILE}
            info={"schema":1,"shared":a.pin_receipt(fake_pin),"storage_audit":a.storage_receipt(fake_audit),
                  "target":target,"binary":binary_id,"source_record":source,"toolchain_record":tools,
                  "projects":str(projects),"proofs":str(proofs),"scratch":str(scratch),"target_env":env,
                  "owner":owner,"plan_sha256":session.sha,"state_sha256":c.digest(c.encode(state,a.FILE)),
                  "shared_validated":True,"unexpected_proof_entries":0,"storage":storage,"python":python,
                  "outer":{"authority":"/run/bind-m17-derived-eq-journal-123/authority",
                           "session":str(session.root),"anchor":authority.anchor.decode("ascii"),
                           "anchor_sha256":c.digest(authority.anchor),"trip_hex":trip.hex(),"trip_sha256":c.digest(trip),
                           "scope":"externally-owned","expected":10,"complete":10,
                           "finalization_sha256":c.digest(c.encode(final_projection,64*c.K)),"journal":journal}}
            path=raw/"relay-identity.json";path.write_bytes(c.encode(info,8*c.K))
            a.verify_projection(raw,fake_pin,fake_audit,c.MESH,c.TREE)
            for key,value in (("state_sha256","0"*64),("plan_sha256","0"*64),("unexpected_proof_entries",1)):
                bad=dict(info,**{key:value});path.write_bytes(c.encode(bad,8*c.K))
                with self.assertRaises(c.Refusal):a.verify_projection(raw,fake_pin,fake_audit,c.MESH,c.TREE)
            path.write_bytes(c.encode(info,8*c.K))
            for key,value in (("reason","stream-limit"),("target_exit",125),("cwd","/wrong"),
                              ("env",{}),("identity_after",None),("argv",["wrong"])):
                p=raw/"relay-original-list.json";original=p.read_bytes()
                record=json.loads(original);record["inner"][key]=value
                record["inner_sha256"]=c.digest(c.encode(record["inner"],a.SHARED_META))
                p.write_bytes(c.encode(record,8*c.K))
                with self.assertRaises(c.Refusal):a.verify_projection(raw,fake_pin,fake_audit,c.MESH,c.TREE)
                p.write_bytes(original)
            # Marker or trip tampering is rejected by both actual common
            # external finalization and normalized projection.
            p=raw/"relay-original-list.json";saved=p.read_bytes()
            wrapped=json.loads(saved);wrapped["done"]=wrapped["start"];p.write_bytes(c.encode(wrapped,8*c.K))
            with self.assertRaises(c.Refusal):a.verify_projection(raw,fake_pin,fake_audit,c.MESH,c.TREE)
            p.write_bytes(saved)
            for key,value in (("trip_hex","00"*a.MARKER),("finalization_sha256","0"*64),("complete",9)):
                bad={**info,"outer":dict(info["outer"],**{key:value})}
                path.write_bytes(c.encode(bad,8*c.K))
                with self.assertRaises(c.Refusal):a.verify_projection(raw,fake_pin,fake_audit,c.MESH,c.TREE)
            path.write_bytes(c.encode(info,8*c.K))
            # Test actual source-only common finalization order.
            marker=records/"original-list.done";done=marker.read_bytes();marker.unlink()
            with self.assertRaisesRegex(c.Refusal,"missing-receipt"):authority.validate_session()
            marker.write_bytes(done)
            (records/"trip").write_bytes(b"FAULT-fixture".ljust(a.MARKER,b"\0"))
            with self.assertRaisesRegex(c.Refusal,"outer-fault"):authority.validate_session()
            (records/"trip").write_bytes(trip)
            (session.raw/"extra").write_text("synthetic")
            with self.assertRaisesRegex(c.Refusal,"unexpected-receipt"):authority.validate_session()
            (session.raw/"extra").unlink()
            (session.root/"state.json").write_bytes(c.encode(dict(state,fault="unexpected-call"),a.FILE))
            with self.assertRaisesRegex(c.Refusal,"incomplete-ledger"):authority.validate_session()
            upper={**info,"outer":{**info["outer"],"journal":{"files":a.JOURNAL_FILES,
                    "logical":a.JOURNAL_LOGICAL,"allocated":a.JOURNAL_ALLOCATED,"inodes":a.JOURNAL_INODES}},
                    "storage":dict(info["storage"])}
            for group in ("target","receipts","journal"):
                v=upper["storage"][group+"_initial"]["statvfs"]
                upper["storage"][group+"_final"]=dict(v,allocated=v["capacity"],available=v["capacity"],inodes_free=v["inodes"])
            upper_bytes=len(c.encode(upper,8*c.K))
            print(json.dumps({"scope":"synthetic-source-control-only","raw_members":len(c.CAPS),
                "identity_bytes":path.stat().st_size,"identity_upper_fixture_bytes":upper_bytes,
                "max_projected_id_metadata":max((raw/f"relay-{label}.json").stat().st_size for label in a.PLAN_SPEC),
                "journal_fixture":journal,"journal_reserve":{"logical":a.JOURNAL_LOGICAL,
                "allocated":a.JOURNAL_ALLOCATED,"inodes":a.JOURNAL_INODES+1},
                "receipt_reserve":{"allocated":a.RECEIPT_ALLOCATED,"inodes":a.RECEIPT_INODES},
                "outer_reserve":{"metadata_files":a.OUTER_METADATA_FILES,
                     "publication_logical":a.OUTER_PUBLICATION_BOUND,"allocated":a.OUTER_WORK_ALLOCATED_BOUND,
                     "inodes":a.OUTER_WORK_INODE_BOUND}},sort_keys=True))
            # No actual shared source qualification can be conferred by the
            # synthetic fixture, irrespective of its normalized shape.
            with self.assertRaises(c.Refusal):c.verify_relay_receipts(raw)


if __name__=="__main__":
    unittest.main()
