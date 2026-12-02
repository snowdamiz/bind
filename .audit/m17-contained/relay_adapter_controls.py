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
                    "original_binary":binary_id,"test_binary_identity":binary_id}
            prov=a.provenance(source,tools,binary_id)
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
            session=api.Session.create(base/"session",plan)
            with self.assertRaisesRegex(c.Refusal,"incomplete-ledger"):
                session.validate()
            state={"schema":1,"fault":None,"rows":{}}
            expected={}
            current=api.target_identity(plan)
            for label,row in a.PLAN_SPEC.items():
                streams={"stdout":b"synthetic-"+label.encode(),"stderr":b"synthetic-only"}
                record=a.record_shape(plan,label,{**current,"project_sha256":row["project_sha256"]},
                                      {k:{"bytes":len(v),"sha256":c.digest(v)} for k,v in streams.items()})
                # This is source-interface fixture construction, not ack or delivery.
                for kind,data in {**streams,"json":c.encode(record,a.SHARED_META)}.items():
                    (session.raw/f"{label}.{kind}").write_bytes(data)
                    (raw/f"relay-{label}.{kind}").write_bytes(data)
                    expected[f"{label}.{kind}"]=a.SHARED_META if kind=="json" else api.STREAM
                state["rows"][label]={"state":"complete","raw":sum(map(len,streams.values())),"proof":0}
            (session.root/"state.json").write_bytes(c.encode(state,a.FILE))
            self.assertEqual(session.validate(),expected)
            storage={}
            for prefix,dev,live,inodes,limit in (
                ("target",owner["target_dev"],a.STORAGE_PROFILE["target_live"],a.STORAGE_PROFILE["target_inodes"],None),
                ("receipts",owner["receipt_dev"],a.STORAGE_PROFILE["nested_receipts_live"],a.STORAGE_PROFILE["nested_receipts_inodes"],a.FILE)):
                mount={"id":prefix,"device":f"{os.major(dev)}:{os.minor(dev)}","type":"tmpfs",
                       "options":"rw,nosuid,nodev"+(",noexec" if limit else "")}
                v={"capacity":live,"available":live,"allocated":0,"inodes":inodes,"inodes_free":inodes-1}
                storage[prefix+"_initial"]={"mount":mount,"statvfs":v,"file_limit":limit,
                   "logical_live_upper_bound":limit*inodes if limit else None}
                storage[prefix+"_final"]=dict(v,allocated=4096,inodes_free=inodes-2)
                if prefix=="target":storage["target_frozen_mount"]=dict(mount,options="ro,nosuid,nodev")
            info={"schema":1,"shared":a.AUDITED,"storage_audit":{"synthetic":"fixture-only"},
                  "target":target,"binary":binary_id,"source_record":source,"toolchain_record":tools,
                  "projects":str(projects),"proofs":str(proofs),"scratch":str(scratch),"target_env":env,
                  "owner":owner,"plan_sha256":session.sha,"state_sha256":c.digest(c.encode(state,a.FILE)),
                  "shared_validated":True,"unexpected_proof_entries":0,"storage":storage}
            path=raw/"relay-identity.json";path.write_bytes(c.encode(info,8*c.K))
            a.verify_projection(raw,a.AUDITED,info["storage_audit"],c.MESH,c.TREE)
            for key,value in (("state_sha256","0"*64),("plan_sha256","0"*64),("unexpected_proof_entries",1)):
                bad=dict(info,**{key:value});path.write_bytes(c.encode(bad,8*c.K))
                with self.assertRaises(c.Refusal):a.verify_projection(raw,a.AUDITED,info["storage_audit"],c.MESH,c.TREE)
            path.write_bytes(c.encode(info,8*c.K))
            for key,value in (("reason","stream-limit"),("target_exit",125),("cwd","/wrong"),
                              ("env",{}),("identity_after",None),("argv",["wrong"])):
                p=raw/"relay-original-list.json";original=p.read_bytes()
                record=json.loads(original);record[key]=value;p.write_bytes(c.encode(record,a.SHARED_META))
                with self.assertRaises(c.Refusal):a.verify_projection(raw,a.AUDITED,info["storage_audit"],c.MESH,c.TREE)
                p.write_bytes(original)
            (session.raw/"extra").write_text("synthetic")
            with self.assertRaisesRegex(c.Refusal,"unexpected-receipt"):session.validate()
            (session.raw/"extra").unlink()
            (session.root/"state.json").write_bytes(c.encode(dict(state,fault="unexpected-call"),a.FILE))
            with self.assertRaisesRegex(c.Refusal,"incomplete-ledger"):session.validate()
            # No actual shared source qualification can be conferred by the
            # synthetic fixture, irrespective of its normalized shape.
            with self.assertRaises(c.Refusal):c.verify_relay_receipts(raw)


if __name__=="__main__":
    unittest.main()
