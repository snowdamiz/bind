"""Held source-only adapter for the exact central v3 helpers.

No workflow or executable entrypoint. Future protected source review must
bind authority and an already authenticated inert native fixture; this file
has no compiler/build/download action.
"""
import importlib
import hashlib
import json
import os
import platform
import re
import resource
import shutil
import stat
import subprocess
import sys
from pathlib import Path
from types import SimpleNamespace

import scale_profile as p
from containment import atom, bounded_read, digest, encode, inventory, require, Refusal

K,M,G,PAGE=p.K,p.M,p.G,p.PAGE
C=p.consumer
PIN=p.AUTHORITY["central"]
WRITER=Path(__file__).resolve().with_name("inert_writer.py")
# Exact existing raw slots, ALL synthetic-only and never actual task evidence.
VOLUME_RECEIPTS={
    "target":"base-identity.json","receipts":"return-identity.json",
    "journal":"candidate-identity.json","proof":"base-active-summary.json",
    "build":"return-active-summary.json","outer":"candidate-active-summary.json",
}
SPECIAL=set(VOLUME_RECEIPTS.values())|{"context.json","capabilities.json","identity.json",
    "source-reads.json","cleanup.json","qualification-result.json","relay-identity.json",
    "first-route-baseline-span.json","whitespace-inventory.json"}
require(SPECIAL<=set(C.CAPS) and all(C.CAPS[n]==C.META for n in SPECIAL),"scale-receipt-names")


def load_central(root):
    """Load exact authenticated modules, not copies of their mechanisms."""
    root=Path(root).resolve(strict=True)
    for rel,sha in PIN["files"].items():
        require(digest(bounded_read(root/rel,128*K))==sha,"central-source-hash")
    dirs=[str(root/".audit/nested-relay"),str(root/".audit/diagnostic-containment")]
    sys.path[:0]=dirs
    # consumer imports the exact prior containment/preflight copies. Require
    # byte parity even if loaded; no unknown module can become an owner.
    modules={}
    for name,rel in (
        ("containment",".audit/diagnostic-containment/containment.py"),
        ("controls",".audit/diagnostic-containment/controls.py"),
        ("preflight",".audit/diagnostic-containment/preflight.py"),
        ("relay",".audit/nested-relay/relay.py"),
        ("relay_controls",".audit/nested-relay/relay_controls.py"),
        ("outer_boundary",".audit/nested-relay/outer_boundary.py"),
        ("hosted",".audit/nested-relay/hosted.py"),
        ("correction_hosted",".audit/nested-relay/correction_hosted.py"),
    ):
        module=importlib.import_module(name)
        require(digest(bounded_read(Path(module.__file__).resolve(),128*K))==PIN["files"][rel],
                "loaded-central-source")
        modules[name]=module
    api=SimpleNamespace(**modules)
    require((api.relay.STREAM,api.relay.COMMAND,api.relay.LANE)==(64*K,128*K,16*M)
            and api.outer_boundary.MARKER==256 and api.hosted.Owner is api.preflight.Owner
            and callable(api.outer_boundary.OuterAuthority.validate_session),"central-interface")
    return api


def checked_fixture(api,binary,provenance_path,binding):
    """Exact already authenticated inert fixture only; no construction here."""
    require(set(binding)=={"binary_sha256","binary_bytes","provenance_sha256","source_digest",
                          "independent_fixture_receipt_sha256"},"inert-fixture-binding")
    require(all(re.fullmatch(r"[0-9a-f]{64}",binding[k]) for k in
        ("binary_sha256","provenance_sha256","source_digest","independent_fixture_receipt_sha256")),
        "inert-fixture-digest")
    binary,provenance_path=map(lambda x:Path(x).resolve(strict=True),(binary,provenance_path))
    got=api.relay.hash_file(binary,8*M)
    require(got=={"bytes":binding["binary_bytes"],"sha256":binding["binary_sha256"]}
            and got["bytes"]>0 and os.access(binary,os.X_OK),"inert-fixture-binary")
    raw=bounded_read(provenance_path,api.relay.META)
    known=api.relay.strict(raw)
    source,files=api.relay_controls.source_identity()
    require(digest(raw)==binding["provenance_sha256"] and source==binding["source_digest"]
            and known["synthetic"] is True and known["source"]==source
            and known["source_files"]==files and known["binary"]==got
            and re.fullmatch(r"[0-9a-f]{64}",known["toolchain"]),"inert-fixture-provenance")
    return binary,raw,known


def membrane_manifest(directory):
    caps=C.CAPS
    inventory(directory,set(caps)|{"status.json","manifest.json"})
    manifest_raw=bounded_read(directory/"manifest.json",C.MANIFEST)
    manifest=json.loads(manifest_raw)
    require(manifest_raw==encode(manifest,C.MANIFEST) and set(manifest)=={"schema","files","payload_bytes"}
            and manifest["schema"]==1,"scale-manifest-canonical")
    require(set(manifest["files"])==set(caps)|{"status.json"},"scale-manifest-inventory")
    total=0
    for name,rec in manifest["files"].items():
        data=bounded_read(directory/name,C.STATUS if name=="status.json" else caps[name])
        require(rec=={"bytes":len(data),"sha256":digest(data)},"scale-manifest-binding")
        total+=len(data)
    require(manifest["payload_bytes"]==total and total+len(manifest_raw)+C.FAILURE<=C.UPLOAD,
            "scale-manifest-size")
    status_raw=bounded_read(directory/"status.json",C.STATUS)
    status=json.loads(status_raw)
    require(status_raw==encode(status,C.STATUS) and status["qualification"] is False and status["scope"]=="inert-consumer-scale-only",
            "scale-manifest-status")
    return {"sha256":digest(manifest_raw),"payload":total,"total":total+len(manifest_raw)}


def export_raw(raw,dest,reference):
    """Private root-owned normal-disk export, bounded before each write.

    The destination filesystem is not represented as a kernel quota.
    """
    inventory(raw,C.CAPS)
    require(not os.path.lexists(dest),"export-fresh")
    membrane_manifest(reference)
    witness=json.loads(bounded_read(reference/"manifest.json",C.MANIFEST))["files"]
    dest.mkdir(mode=0o700)
    require(dest.stat().st_uid==os.geteuid() and stat.S_IMODE(dest.stat().st_mode)==0o700
            and dest.stat().st_dev==dest.parent.stat().st_dev, "export-private-owner")
    used=0; entries={}
    for name,cap in sorted(C.CAPS.items()):
        data=bounded_read(raw/name,min(cap,C.UPLOAD-C.STATUS-C.MANIFEST-C.FAILURE-used))
        require(witness[name]=={"bytes":len(data),"sha256":digest(data)},"export-work-manifest-binding")
        used+=len(data)
        atom(dest/name,data,mode=0o600)
        require(bounded_read(dest/name,cap)==data,"export-copy-binding")
        entries[name]={"bytes":len(data),"sha256":digest(data)}
    inventory(dest,C.CAPS)
    require(used<=p.PROFILE["outer_publication_bound"]-C.STATUS-C.MANIFEST-C.FAILURE,"export-total")
    return {"bytes":used,"files":len(entries),"manifest_sha256":digest(encode(entries,C.MANIFEST))}


class Adapter:
    def __init__(self,api,base,uid,gid,context,fixture,fixture_raw,fixture_provenance,initial):
        self.a,self.base,self.uid,self.gid,self.context=api,base,uid,gid,context
        self.fixture,self.fixture_raw,self.fixture_provenance=fixture,fixture_raw,fixture_provenance
        self.initial=initial
        self.prefix="bind-nested-relay-"+context["run_id"]
        self.mounts={}; self.geometry={}; self.probes={}; self.active=None; self.removed=[]
        self.rechecks=[];self.relay_bytes={};self.evidence={}
        self.python=api.correction_hosted.root_identity(Path("/usr/bin/python3"),64*M)
        require(Path(sys.executable).resolve(strict=True)==Path(self.python["path"]),"scale-python")
        self.writer_source_sha=digest(bounded_read(WRITER,16*K))
        for name,row in p.VOLUMES.items():
            # Protected root-only journal ancestry, distinct from RUNNER_TEMP.
            path=Path("/run")/("bind-m17-eq-scale-"+context["run_id"]) if name=="journal" else base/name
            owner=(0,0) if row["root_owned"] else (uid,gid)
            mode="0755" if row["root_owned"] or row["executable"] else "0700"
            self.mounts[name]=api.hosted.OwnedMount(path,row["live"],row["inodes"],
                *owner,executable=row["executable"],mode=mode)

    def recheck(self,stage):
        stages=p.recheck_stages()
        require(len(self.rechecks)<len(stages) and stage==stages[len(self.rechecks)],"capacity-recheck-inventory")
        allocated=sum(self.a.hosted.fs_state(m.path)["allocated"]
                      for m in self.mounts.values() if m.created)
        info=p.assess(p.read_admission(self.base),already_allocated=allocated)
        self.rechecks.append({"stage":stage,"allocated":allocated,"credited":info["credited_own_allocated"],
            "swap_used":info["observed"]["swap_total"]-info["observed"]["swap_free"],
            "export_inodes":info["observed"]["export_inodes"],"host_available":info["observed"]["mem_available"],
            "required":info["required_host_available"],
            "finite_min":min((r["headroom"] for r in info["observed_finite_ancestor_limits"]),default=None),
            "export_available":info["observed"]["export_available"]})
        require(len(self.rechecks)<=len(stages),"capacity-recheck-inventory")

    def open_mounts(self):
        for name,m in self.mounts.items():
            self.recheck("mount-"+name)
            self.geometry[name]=m.open()
            st=m.path.stat()
            self.geometry[name]["actual_root"]={"uid":st.st_uid,"gid":st.st_gid,
                "mode":stat.S_IMODE(st.st_mode),"device":st.st_dev}
        require(len({m.path.stat().st_dev for m in self.mounts.values()})==len(self.mounts),
                "scale-distinct-devices")
        # Root-only writer copy is bounded and source-bound, not part of
        # any workload mount. No task/compile/download executable.
        self.writer=self.base/"inert-writer.py"
        atom(self.writer,bounded_read(WRITER,16*K),mode=0o444)
        require(digest(bounded_read(self.writer,16*K))==self.writer_source_sha,"inert-writer-source")

    def launch(self,owner,argv,cwd,limit):
        # Exact central launch_control pre-exec ownership/drop ordering.
        # Scope its module-local fsize operand for this single supervised
        # spawn; the central relay's capture constants never change.
        hosted=self.a.hosted
        old=hosted.STREAM
        require(old==self.a.relay.STREAM and limit in (30*K,2*G),"scale-launch-profile")
        try:
            hosted.STREAM=limit
            return hosted.launch_control(owner,argv,self.uid,self.gid,self.mounts["proof"],cwd=cwd)
        finally:
            hosted.STREAM=old

    def capture(self,child,cap=8*K,seconds=20):
        reason,streams=self.a.relay.capture(child,cap,seconds)
        require(reason=="exit" and child.wait(timeout=3)==0 and not streams["stderr"],"scale-child")
        child.stdout.close();child.stderr.close()
        return streams["stdout"]

    def close_owner(self,owner):
        cleanup=owner.close()
        require(cleanup is not None and cleanup["removed"] and cleanup["members_after_kill"]==[]
                and cleanup["events_after_kill"]["populated"]=="0","scale-owned-cleanup")
        self.active=None
        self.removed.append(cleanup["cgroup"])
        return cleanup

    def writer_probe(self,volume,mode,limit,*,args=(),cwd=None):
        mount=self.mounts[volume]
        self.recheck(volume+"-"+mode)
        owner=self.a.hosted.Owner(self.prefix,volume+"-"+mode,self.mounts["proof"])
        self.active=owner
        cwd=cwd or mount.path
        try:
            owner.open()
            argv=[self.python["path"],"-I","-B",str(self.writer),mode,*map(str,args)]
            child=self.launch(owner,argv,cwd,limit)
            data=self.capture(child,seconds=30)
        finally:
            cleanup=self.close_owner(owner)
        value=self.a.relay.strict(data)
        require(value["mode"]==mode and value["cwd"]==str(cwd) and value["device"]==cwd.stat().st_dev
                and (value["uid"],value["gid"],value["groups"])==(self.uid,self.gid,[])
                and value["fsize"]==[limit,limit] and value["core"]==[0,0]
                and value["cgroup"]=="0::/"+owner.path.name
                and value["namespace"]==os.readlink("/proc/self/ns/mnt"),"scale-writer-enrollment")
        return {"writer":value,"cleanup":cleanup}

    def geometry_probes(self):
        for name,row in p.VOLUMES.items():
            m=self.mounts[name]
            before=self.a.hosted.fs_state(m.path)
            probe=m.path/"probe";probe.mkdir(mode=0o700);os.chown(probe,self.uid,self.gid)
            receipts={}
            limit=row["child_file"]
            receipts["file"]=self.writer_probe(name,"file",limit,cwd=probe)
            # Exact small-volume inode exhaustion. Large 262144-inode build
            # role samples 32 real inode changes only, not full exhaustion.
            mode="inode-sample" if name=="build" else "inodes"
            receipts["inodes"]=self.writer_probe(name,mode,limit,cwd=probe)
            if name in ("receipts","journal","proof","outer"):
                # Root-only inert allocated filler, not a proof producer.
                # It reserves all but one actual data page; dropped 30KiB
                # writer then demonstrates ENOSPC before file-size limit.
                self.recheck(name+"-allocated-filler")
                available=self.a.hosted.fs_state(m.path)["available"]
                require(available==row["live"],"empty-allocated-probe")
                filler=m.path/"root-inert-fill"
                fd=os.open(filler,os.O_CREAT|os.O_EXCL|os.O_RDWR,0o600)
                try:
                    os.posix_fallocate(fd,0,available-PAGE)
                    st=os.fstat(fd)
                    require(st.st_size==st.st_blocks*512==available-PAGE,"root-fallocate-bytes")
                    receipts["allocated"]=self.writer_probe(name,"allocated",limit,cwd=probe)
                finally:
                    os.close(fd);filler.unlink()
            probe.rmdir()
            require(self.a.hosted.fs_state(m.path)==before,"scale-probe-clean")
            receipts["build_full_dense_exhaustion"]=False
            # Only build role is explicitly geometry/sparse/inode sample;
            # target max binary-equivalent allocation and readonly later.
            self.probes[name]=receipts

    def freeze_target(self):
        self.recheck("target-fixture")
        target=self.mounts["target"];root=target.path
        self.binary=root/"fixture"
        got=C.relay.target_copy(self.a.relay,self.fixture,self.binary)
        require(got==self.fixture_provenance["binary"],"scale-copied-fixture")
        self.provenance=root/"provenance.json"
        atom(self.provenance,self.fixture_raw,mode=0o444)
        # Exact shared helper bytes from the authenticated checkout.
        for origin,dest in ((Path(self.a.relay.__file__),root/"nested-relay/relay.py"),
                            (Path(self.a.containment.__file__),root/"diagnostic-containment/containment.py")):
            dest.parent.mkdir(mode=0o755);dest.parent.chmod(0o755)
            atom(dest,bounded_read(origin,128*K),mode=0o444)
        self.relay_path=root/"nested-relay/relay.py"
        self.project_root=root/"projects";self.project_root.mkdir(mode=0o755);self.project_root.chmod(0o755)
        self.projects={}
        for case in sorted({r["case"] for r in p.inert_calls().values()}):
            project=self.project_root/case;project.mkdir(mode=0o755);project.chmod(0o755)
            atom(project/"input.txt",b"exact-project\n",mode=0o444)
            atom(project/"case.txt",(case+"\n").encode(),mode=0o444)
            self.projects[case]=self.a.relay.project_digest(project)
        # Allocate a binary-equivalent maximum (not a giant executable).
        # No 12GiB or 2GiB dense write; inert zero extent on target only.
        self.recheck("target-inert-equivalent")
        binary_blocks=self.binary.stat().st_blocks*512
        require(0<binary_blocks<=8*M and binary_blocks%PAGE==0,"fixture-allocated")
        length=512*M-binary_blocks
        fill=root/"inert-binary-envelope"
        fd=os.open(fill,os.O_CREAT|os.O_EXCL|os.O_RDWR,0o600)
        try:
            os.posix_fallocate(fd,0,length)
            st=os.fstat(fd)
            require(st.st_size==st.st_blocks*512==length,"target-equivalent-allocation")
        finally:
            os.close(fd)
        fill.chmod(0o444)
        self.fill=fill
        self.fill_id=self.a.relay.hash_file(fill,512*M)
        zero=hashlib.sha256()
        left=length
        chunk=bytes(64*K)
        while left:
            n=min(left,len(chunk));zero.update(chunk[:n]);left-=n
        require(self.fill_id=={"bytes":length,"sha256":zero.hexdigest()},"target-inert-identity")
        self.frozen=target.readonly()
        state=self.frozen["statvfs"]
        require(512*M<=state["allocated"]<=513*M and state["capacity"]==513*M,
                "target-allocated-envelope")
        self.target={"path":str(self.binary),"sha256":got["sha256"],
                     "source":self.fixture_provenance["source"],"toolchain":self.fixture_provenance["toolchain"],
                     "provenance":str(self.provenance),"provenance_sha256":digest(self.fixture_raw)}

    def plan(self,owner,calls):
        contexts={}; rows={}
        for label,row in calls.items():
            project=self.project_root/row["case"]
            # Same consumer env shape plus the harmless target's required
            # synthetic marker; no compiler/toolchain command is invoked.
            build=self.mounts["build"].path
            env=C.relay.target_env({"PATH":"/home/runner/.cargo/bin:/usr/local/bin:/usr/bin:/bin",
                "HOME":str(build/"home"),"LD_LIBRARY_PATH":str(build/"llvm/lib"),"LANG":"C.UTF-8",
                "RUSTUP_HOME":str(build/"rustup"),"CARGO_HOME":str(build/"cargo"),
                "RUSTUP_TOOLCHAIN":"1.99.0","LLVM_SYS_211_PREFIX":str(build/"llvm"),
                "CARGO_NET_OFFLINE":"true"},self.mounts["proof"].path)
            env["RELAY_TEST_MARKER"]="fixed-synthetic"
            contexts[row["case"]]={"cwd":str(project),"project":str(project),
                "project_sha256":self.projects[row["case"]],"env":env}
            rows[label]={"args":["target","emit",str(row["out"]),str(row["err"]),str(row["exit"])],
                         "context":row["case"],"total":row["total"],"seconds":20,"exit":row["exit"],"proof":None}
        desc={"cgroup":"0::/"+owner.path.name,"mount_ns":os.readlink("/proc/self/ns/mnt"),
              "scratch_dev":self.mounts["proof"].path.stat().st_dev,
              "target_dev":self.binary.stat().st_dev,"receipt_dev":self.mounts["receipts"].path.stat().st_dev}
        plan={"schema":1,"target":self.target,"contexts":contexts,"owner":desc,
              "scratch":str(self.mounts["proof"].path),"raw_cap":sum(r["total"] for r in calls.values()),
              "proof_cap":0,"calls":rows}
        self.a.relay.schema(plan);encode(plan,30*K)
        return plan

    def relay_suite(self,name,calls,negative=False):
        self.recheck("relay-"+name)
        for volume,allocated,inodes in (("journal",p.PROFILE["journal_allocated_reserve"],p.PROFILE["journal_inode_reserve"]),
            ("receipts",p.PROFILE["nested_receipts_allocated_reserve"],p.PROFILE["nested_receipts_inode_reserve"])):
            now=self.a.hosted.fs_state(self.mounts[volume].path)
            require(now==self.geometry[volume]["statvfs"] and now["available"]>=allocated
                    and now["inodes_free"]>=inodes,"scale-relay-preallocation")
        owner=self.a.hosted.Owner(self.prefix,"scale-"+name,self.mounts["proof"])
        self.active=owner
        plan=self.plan(owner,calls)
        session=self.a.relay.Session.create(self.mounts["receipts"].path/name,plan)
        authority=self.a.outer_boundary.OuterAuthority(self.mounts["journal"].path/name,session.root,session.sha,
            self.python["path"],str(self.relay_path),calls,writer=(self.uid,self.gid)).create()
        for path in (session.root,session.raw,session.root/"state.json",session.root/"lock"):
            os.chown(path,self.uid,self.gid)
        (session.root/"plan.json").chmod(0o444)
        current=self.a.relay.target_identity(plan)
        # Bound actual runtime path and env metadata before starting any
        # caller. This is source capacity arithmetic, not an actual result.
        for label,row in calls.items():
            context=plan["contexts"][row["case"]]
            sample=C.relay.record_shape(plan,label,{**current,"project_sha256":context["project_sha256"]},
                {k:{"bytes":30*K,"sha256":"f"*64} for k in ("stdout","stderr")})
            inner=encode(sample,4*K)
            wrapper=C.relay.wrap_record(inner,authority.marker(label,"start"),authority.marker(label,"done"))
            p.padded_metadata(f"relay-{label}.json",{"shared":wrapper,"caller":{
                "argv":[str(self.binary),"guarded",str(authority.root),label,"complete",
                    self.python["path"],str(self.relay_path),str(session.root),session.sha,
                    str(self.binary),str(self.project_root/row["case"]),*plan["calls"][label]["args"]],
                "stdout_sha256":"f"*64,"stdout":f"{label} guarded 1 30720 30720\n"},
                "harness_cwd":str(self.mounts["proof"].path)})
        observed={}
        try:
            owner.open()
            # Actual dropped caller permissions and exact inherited file cap.
            permission=self.launch(owner,[self.python["path"],"-I","-B",str(self.writer),"permissions",
                str(self.mounts["target"].path),str(authority.root)],self.mounts["proof"].path,30*K)
            permission_receipt=self.a.relay.strict(self.capture(permission))
            require(permission_receipt["fsize"]==[30*K,30*K]
                    and permission_receipt["cgroup"]==plan["owner"]["cgroup"]
                    and permission_receipt["namespace"]==plan["owner"]["mount_ns"]
                    and (permission_receipt["uid"],permission_receipt["gid"],permission_receipt["groups"])==
                        (self.uid,self.gid,[]),"relay-actual-permissions")
            for label,row in calls.items():
                argv=[str(self.binary),"guarded",str(authority.root),label,
                      "startup-config" if negative else "complete"]
                if not negative:
                    argv += [self.python["path"],str(self.relay_path),str(session.root),session.sha,
                             str(self.binary),str(self.project_root/row["case"]),*plan["calls"][label]["args"]]
                # Distinct harness cwd, explicit project cwd by common adapter.
                child=self.launch(owner,argv,self.mounts["proof"].path,30*K)
                out=self.capture(child,cap=2*K)
                wanted=(f"{label} guarded-refused startup-config outer=0\n" if negative else
                        f"{label} guarded {row['exit']} {row['out']} {row['err']}\n").encode()
                require(out==wanted,"scale-guarded-caller")
                observed[label]={"argv":argv,"stdout_sha256":digest(out),"stdout":out.decode()}
        finally:
            cleanup=self.close_owner(owner)
        records=authority.root/"records"
        trip=bounded_read(records/"trip",256)
        if negative:
            label=next(iter(calls))
            require(trip==f"FAULT-outer-v1\n{label}\nstartup-config\n".encode().ljust(256,b"\0"),
                    "scale-sticky-trip")
            inventory(records,{"trip",label+".start"})
            inventory(session.raw,set())
            pending=bounded_read(session.root/"state.json",30*K)
            require(self.a.relay.strict(pending)=={"schema":1,"fault":None,
                "rows":{label:{"state":"pending","raw":0,"proof":0}}}
                and bounded_read(records/(label+".start"),256)==authority.marker(label,"start"),
                "scale-negative-inner-untouched")
            try:authority.validate_session()
            except Refusal as exc:require(str(exc)=="outer-fault","scale-wrong-finalization-refusal")
            else:raise Refusal("scale-negative-qualified")
            evidence={"scope":"inert-negative-only","trip":trip.hex(),
                      "start":bounded_read(records/(label+".start"),256).decode(),
                      "inner_pending_sha256":digest(pending),"cleanup":cleanup,"observed":observed,"permissions":permission_receipt}
        else:
            final=authority.validate_session() # external gate first, no inner bypass
            expected={f"{label}.{kind}":cap for label in calls for kind,cap in
                      (("json",4*K),("stdout",64*K),("stderr",64*K))}
            require(final["inner_members"]==expected and final["outer"]["expected"]==final["outer"]["complete"]==10
                    and final["outer"]["authority_scope"]=="externally-owned"
                    and trip==self.a.outer_boundary.CLEAR_TRIP,"scale-external-finalization")
            require(set(final["outer"]["records"])=={"trip"}|{f"{label}.{phase}" for label in calls for phase in ("start","done")}
                    and final["outer"]["records"]["trip"]==digest(trip)
                    and final["outer"]["anchor_sha256"]==digest(bounded_read(authority.root/"anchor",64*K)),
                    "scale-exact-journal-finalization")
            for label,row in calls.items():
                start,done=[bounded_read(records/f"{label}.{phase}",256) for phase in ("start","done")]
                require(start==authority.marker(label,"start") and done==authority.marker(label,"done"),"scale-markers")
                inner=bounded_read(session.raw/f"{label}.json",4*K)
                require(final["outer"]["records"][label+".start"]==digest(start)
                        and final["outer"]["records"][label+".done"]==digest(done),"scale-marker-digest")
                self.relay_bytes[f"relay-{label}.json"]=p.padded_metadata(f"relay-{label}.json",
                    {"shared":C.relay.wrap_record(inner,start,done),"caller":observed[label],
                     "harness_cwd":str(self.mounts["proof"].path)})
                for kind,byte,count in (("stdout",b"\xff",row["out"]),("stderr",b"\0",row["err"])):
                    data=bounded_read(session.raw/f"{label}.{kind}",30*K)
                    require(data==byte*count,"scale-exact-inert-stream")
                    self.relay_bytes[f"relay-{label}.{kind}"]=data
            journal_files=[authority.root/"anchor",*records.iterdir()]
            journal={"files":len(journal_files),"logical":sum(x.stat().st_size for x in journal_files),
                "allocated":sum(x.stat().st_blocks*512 for x in journal_files),"inodes":len(journal_files)+2}
            jf=self.a.hosted.fs_state(self.mounts["journal"].path);rf=self.a.hosted.fs_state(self.mounts["receipts"].path)
            require(journal["files"]==22 and journal["logical"]<=p.PROFILE["journal_logical_reserve"]
                    and journal["logical"]<=journal["allocated"]<=jf["allocated"]<=p.PROFILE["journal_allocated_reserve"]
                    and self.geometry["journal"]["statvfs"]["inodes_free"]-jf["inodes_free"]==24
                    and rf["allocated"]<=p.PROFILE["nested_receipts_allocated_reserve"]
                    and self.geometry["receipts"]["statvfs"]["inodes_free"]-rf["inodes_free"]<=p.PROFILE["nested_receipts_inode_reserve"],
                    "scale-actual-journal-receipt")
            evidence={"scope":"inert-ten-call-only","plan_sha256":session.sha,
                "state_sha256":digest(bounded_read(session.root/"state.json",30*K)),
                "anchor":authority.anchor.decode(),"trip":trip.hex(),
                "finalization_sha256":digest(encode(final,64*K)),"journal":journal,
                "journal_fs":jf,"receipt_fs":rf,"cleanup":cleanup,"permissions":permission_receipt,
                "caller_stdout_hashes":{label:v["stdout_sha256"] for label,v in observed.items()}}
        # Exact positive/negative receipts are copied before independent
        # sequential cleanup; the negative never borrows positive slots.
        shutil.rmtree(authority.root);shutil.rmtree(session.root)
        require(self.a.hosted.fs_state(self.mounts["journal"].path)==self.geometry["journal"]["statvfs"]
                and self.a.hosted.fs_state(self.mounts["receipts"].path)==self.geometry["receipts"]["statvfs"],
                "scale-session-clean")
        return evidence

    def synthesize_outer(self):
        self.recheck("outer-raw")
        outer=self.mounts["outer"].path
        before=self.a.hosted.fs_state(outer)
        require(before==self.geometry["outer"]["statvfs"]
                and before["available"]>=p.PROFILE["outer_work_allocated_reserve"]
                and before["inodes_free"]>=p.PROFILE["outer_work_inode_reserve"],"scale-outer-preallocation")
        raw=outer/"raw";raw.mkdir(mode=0o700)
        self.evidence.update({"context.json":self.initial,"capabilities.json":self.geometry,
            "identity.json":p.exact_profile(),
            "qualification-result.json":{"qualification":False,"scope":"inert-consumer-scale-only",
                "allocated_build_12gib":False,"compiler_executed":False,"geometry_only_build":True},
            "cleanup.json":{"scope":"work-geometry-only","actual_cleanup_pending":True}})
        for volume,name in VOLUME_RECEIPTS.items():self.evidence[name]=self.probes[volume]
        sizes=p.inert_stream_sizes()
        require(set(self.relay_bytes)=={f"relay-{label}.{kind}" for label in p.CALLS
                    for kind in ("json","stdout","stderr")},"scale-relay-projection")
        spent=0
        for name,cap in sorted(C.CAPS.items()):
            if name in self.relay_bytes:data=self.relay_bytes[name]
            elif name in sizes:data=b"I"*sizes[name]
            else:data=p.padded_metadata(name,self.evidence.get(name))
            require(len(data)<=cap and spent+len(data)<=p.PROFILE["outer_publication_bound"]-C.STATUS-C.MANIFEST-C.FAILURE,
                    "scale-raw-budget")
            atom(raw/name,data,mode=0o600);spent+=len(data)
        inventory(raw,C.CAPS)
        require(spent==p.inert_payload_bytes(),"scale-exact-synthetic-payload")
        status={"schema":1,"qualification":False,"scope":"inert-consumer-scale-only",
                "phase":"work-mount-geometry","raw_members":p.FILES,"sealed_members":p.SEALED,"fixture_rows":p.ROW_COUNT}
        self.recheck("outer-private-stage")
        stage=outer/"stage-private";sealed=outer/"sealed-work"
        # Require an interrupted staging path never appears as published.
        def interrupt():raise Refusal("synthetic-stage-interruption")
        try:C.seal_inert_profile(raw,C.CAPS,status,stage,sealed,after_copy=interrupt)
        except Refusal as exc:require(str(exc)=="synthetic-stage-interruption","scale-seal-negative")
        else:raise Refusal("scale-interrupted-published")
        require(stage.is_dir() and not sealed.exists(),"scale-private-stage")
        shutil.rmtree(stage)
        C.seal_inert_profile(raw,C.CAPS,status,stage,sealed)
        receipt=membrane_manifest(sealed)
        fs=self.a.hosted.fs_state(self.mounts["outer"].path)
        require(fs["allocated"]<=p.PROFILE["outer_work_allocated_reserve"]
                and self.geometry["outer"]["statvfs"]["inodes_free"]-fs["inodes_free"]<=p.PROFILE["outer_work_inode_reserve"],
                "scale-outer-live-account")
        self.recheck("host-export-raw")
        export=self.base/"export-private"
        require(raw.stat().st_dev!=self.base.stat().st_dev,"scale-export-device-separation")
        exported=export_raw(raw,export,sealed)
        return export,{"work_manifest":receipt,"work_fs":fs,"raw_export":exported,"private_interruption":True}

    def teardown(self):
        require(self.active is None,"scale-active-owner")
        self.final_fs={name:self.a.hosted.fs_state(m.path) for name,m in self.mounts.items() if m.created}
        for m in reversed(list(self.mounts.values())):
            require(self.a.hosted.mount_at(m.path)==m.entry,"scale-mount-identity-before-close")
            m.close()
        require(all(not m.created and not m.path.exists() and self.a.hosted.mount_at(m.path) is None
                    for m in self.mounts.values()),"scale-all-mounts-absent")
        require(all(not Path(name).exists() for name in self.removed),"scale-all-cgroups-absent")
        return {"all_mounts_absent":True,"all_cgroups_absent":True,"removed_cgroups":self.removed,
                "final_statvfs":self.final_fs}

    def work(self):
        self.open_mounts()
        self.geometry_probes()
        self.freeze_target()
        calls=p.inert_calls()
        positive=self.relay_suite("ten",calls)
        self.evidence["relay-identity.json"]=positive
        negative=self.relay_suite("sticky",{"original-list":calls["original-list"]},negative=True)
        self.evidence["first-route-baseline-span.json"]=negative
        require(self.a.relay.hash_file(self.binary,8*M)==self.fixture_provenance["binary"]
                and self.a.relay.hash_file(self.fill,512*M)==self.fill_id
                and all(self.a.relay.project_digest(self.project_root/case)==sha for case,sha in self.projects.items())
                and self.a.correction_hosted.root_identity(Path(self.python["path"]),64*M)==self.python,
                "scale-frozen-after")
        self.evidence["source-reads.json"]={"central":PIN,"fixture":self.fixture_provenance["binary"],
            "python":self.python,"target_frozen":self.frozen,"inert_extent":self.fill_id,
            "writer_sha256":self.writer_source_sha}
        export,work=self.synthesize_outer()
        cleanup=self.teardown()
        # Cleanup is actual after the final owned mount is gone. Replace only
        # the predeclared placeholder in root-private raw export before seal.
        atom(export/"cleanup.json",p.padded_metadata("cleanup.json",{**cleanup,"work":work}))
        # Retain exact compact before-each-phase observations in a separate
        # fixed raw slot; actual initial geometry remains unchanged.
        self.recheck("final-host-seal")
        require([row["stage"] for row in self.rechecks]==p.recheck_stages(),"capacity-recheck-inventory")
        atom(export/"qualification-result.json",p.padded_metadata("qualification-result.json",
            {"qualification":False,"scope":"inert-consumer-scale-only",
             "allocated_build_12gib":False,"compiler_executed":False,"geometry_only_build":True,
             "rechecks":self.rechecks[:17]}))
        atom(export/"whitespace-inventory.json",p.padded_metadata("whitespace-inventory.json",
            {"scope":"inert-capacity-rechecks-only","rechecks":self.rechecks[17:]}))
        status={"schema":1,"qualification":False,"scope":"inert-consumer-scale-only",
            "status":"complete-synthetic-profile","raw_members":p.FILES,"sealed_members":p.SEALED,
            "fixture_rows":p.ROW_COUNT,"build_geometry_only":True,"build_allocated_12gib":False,
            "actual_compiler_build":False}
        C.seal_inert_profile(export,C.CAPS,status,self.base/"host-stage-private",self.base/"sealed")
        return membrane_manifest(self.base/"sealed")

    def abort(self):
        errors=[]
        actions=([self.active.close] if self.active else [])+[m.close for m in reversed(list(self.mounts.values()))]
        for action in actions:
            try:action()
            except BaseException as e:errors.append(type(e).__name__)
        return errors


def failure_marker(base,context,phase,exc,observed,cleanup):
    # Only the pre-reserved separate scope marker can be updated; private raw
    # or staging paths are never selected. A failed marker write must leave
    # the independent original HOLD marker, or no qualifying artifact.
    marker=base/"failure/status.json"
    try:
        bounded_read(marker,C.FAILURE)
        summary=None if observed is None else {k:observed.get(k) for k in
            ("mem_total","mem_available","swap_total","swap_free","export_available","export_inodes","export_fragment")}
        if summary is not None:
            finite=[{"path":row["path"],"kind":key,"headroom":max(0,row[key]-row["current"])}
                    for row in observed.get("ancestors",[]) for key in ("max","high")
                    if type(row.get(key)) is int and type(row.get("current")) is int]
            summary["least_finite_headroom"]=min(finite,key=lambda row:row["headroom"],default=None)
        marker_value={"schema":1,"qualification":False,"status":"hold","scope":"inert-consumer-scale-only",
            "phase":phase,"head":context["head"],"run_id":context["run_id"],
            "reason":str(exc)[:512],"observed_capacity":summary,
            "required_potential_bytes":p.FULL_LIVE,"required_host_bytes":p.RAM_REQUIRED,
            "required_host_export_bytes":p.host_export_need(summary["export_fragment"]) if summary
                and isinstance(summary.get("export_fragment"),int) and PAGE<=summary["export_fragment"]<=64*K
                and summary["export_fragment"] & (summary["export_fragment"]-1)==0 else None,
            "required_host_export_inodes":p.HOST_FILES+p.HOST_INODE_HEADROOM,
            "geometry_qualified":False,"allocated_build_12gib":False,"cleanup":cleanup}
        atom(marker,encode(marker_value,C.FAILURE),mode=0o644)
    except BaseException:
        pass


def run_profile(base,central_root,fixture_binary,fixture_provenance,uid,gid,context):
    # No direct executable entrypoint. Future separate protected review
    # binds an exact workflow/scope and both central/inert binary authorities.
    auth,binding=p.authorize() # current source unconditionally HOLD
    require(sys.platform=="linux" and platform.machine()=="x86_64" and os.geteuid()==0
            and uid>0 and gid>0 and re.fullmatch(r"[1-9][0-9]{0,19}",context["run_id"]),"scale-context")
    # The eventual independently reviewed workflow must bind the actual
    # head/tree externally; do not try to self-reference a Git commit or
    # precompute the hosted run ID inside this source file.
    require(set(auth)=={"reviewed_profile_parent","review_sha256","workflow_ref"}
            and context["expected_head"]==context["head"]==context["workflow_sha"]
            and context["parent"]==auth["reviewed_profile_parent"]
            and context["workflow_ref"]==auth["workflow_ref"]
            and context["attempt"]=="1" and context["repository"]=="snowdamiz/bind"
            and context["runner"]=="github-hosted" and context["central_commit"]==PIN["commit"]
            and context["central_tree"]==PIN["tree"]
            and all(re.fullmatch(r"[0-9a-f]{40}",context[k]) for k in ("head","tree","parent"))
            and re.fullmatch(r"[0-9a-f]{64}",auth["review_sha256"]),"scale-authorized-context")
    base=Path(base).resolve(strict=True)
    # Existing independent reserved failure marker is supplied by the future
    # reviewed scope; no profile allocations happen until capacity admission.
    require(set(x.name for x in base.iterdir())=={"context.json","failure"}
            and (base/"failure/status.json").is_file(),"scale-fresh-reserved-base")
    adapter=None;observed=None;phase="capacity-admission"
    try:
        observed=p.read_admission(base)
        initial=p.assess(observed)
        p.padded_metadata("context.json",initial)
        phase="source-and-geometry-readiness"
        a=load_central(central_root)
        cg=a.hosted.mount_at(a.hosted.CGROOT)
        require(cg is not None and cg["type"]=="cgroup2" and cg["root"]=="/" and "rw" in cg["options"].split(",")
                and os.readlink("/proc/self/ns/mnt")!=os.readlink("/proc/1/ns/mnt")
                and hasattr(os,"pidfd_open"),"scale-linux-capability")
        # Privileged copied target/geometry filler must be admissible under
        # existing root file ceiling. Never change root limits for a pass.
        require(all(x==resource.RLIM_INFINITY or x>=2*G for x in resource.getrlimit(resource.RLIMIT_FSIZE)),
                "scale-root-file-capacity")
        fixture,raw,provenance=checked_fixture(a,fixture_binary,fixture_provenance,binding)
        adapter=Adapter(a,base,uid,gid,context,fixture,raw,provenance,initial)
        phase="synthetic-profile"
        return adapter.work()
    except BaseException as exc:
        errors=adapter.abort() if adapter else []
        failure_marker(base,context,phase,exc,observed,
                       "never-started" if adapter is None else ("unverified" if errors else "owned-teardown-attempted"))
        raise
