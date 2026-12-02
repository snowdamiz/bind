"""Consumer adaptation of audited tmpfs/cgroup and bounded receipt mechanisms."""
import hashlib
import json
import os
import re
import resource
import selectors
import signal
import stat
import subprocess
import time
from pathlib import Path

import containment as c
import preflight as p

K = 1024
M = 1024 * K
FILE = STREAM = M                     # inherited hard file size, direct stream
TEMP_LIVE, TEMP_INODES = 4 * M, 32    # separate mounted checker temp/home
TEMP_LOGICAL = FILE * (TEMP_INODES - 1)  # kernel inode + hard file-size upper bound
PROOF_LIVE, PROOF_INODES = 2 * M, 3   # root + at most two logical files
PROOF_RESERVATION = 2 * M             # hard logical maximum from FILE * (inodes - 1)
RAW_TOTAL, PROOF_TOTAL = 96 * M, 64 * M
COMMAND_TOTAL = 2 * M
META_TOTAL, COMMAND_META = 16 * M, 32 * K
META, STATUS, MANIFEST, UPLOAD = 128 * K, M, M, 192 * M
FAILURE = 512 * K
assert PROOF_RESERVATION == FILE * (PROOF_INODES - 1)
assert RAW_TOTAL + PROOF_TOTAL + META_TOTAL + STATUS + MANIFEST <= UPLOAD
# Exact audited helper code is not edited. Its single-owner collector and
# mount operation are parameterized here; synthetic fixture globals unchanged.
c.STREAM = STREAM
p.FILE = FILE

DRAFT_FUNCTIONS = ("scalar_end", "uuid_end", "hex_end", "ip_hole_end", "time_hole_end",
                   "quoted_end", "quoted_value", "json_end", "find_literal", "text_capture")
PENDING_FUNCTIONS = ("number_end", "seconds_milliseconds", "unix_integer")
LAW_LAYOUTS = tuple("draft-" + x for x in DRAFT_FUNCTIONS) + tuple("control-" + x for x in PENDING_FUNCTIONS)
ROOT_LAYOUTS = ("reviewed-ordinary-root", "trusted-ordinary-root")
LAYOUTS = LAW_LAYOUTS + ROOT_LAYOUTS
PREFLIGHT = ("scaled-limits", "scaled-nested-exact", "scaled-nested-out", "scaled-nested-err",
             "scaled-dense", "scaled-sparse", "scaled-inodes", "scaled-proof-dense",
             "scaled-proof-sparse", "scaled-direct-out", "scaled-direct-err",
             "scaled-owner-overflow", "scaled-owner-timeout", "scaled-owner-failure")
API = tuple("api-" + x for x in ("run", "workflow", "one-shot", "branch-ref", "jobs", "artifacts", "toolchain-artifact"))
VERSIONS = ("meshc-version", "z3-version", "lean-version", "lean-prefix")
MODES = tuple(f"{layout}-{backend}-{mode}" for layout in LAYOUTS
              for backend in ("native", "reference") for mode in ("inventory", "ordinary", "independent"))
REPLAYS = tuple(f"{layout}-native-replay-{kind}" for layout in LAW_LAYOUTS for kind in ("detached", "project")) + tuple(
    layout + "-reference-export-replay" for layout in LAW_LAYOUTS)
COMMANDS = PREFLIGHT + API + VERSIONS + MODES + REPLAYS
PROOF_COMMANDS = tuple(f"{layout}-{backend}-independent" for layout in LAW_LAYOUTS for backend in ("native", "reference"))
METADATA = {
    "dispatch-scope.json": META, "identity.json": META, "toolchain-hashes.json": META,
    "toolchain-mesh-pin.txt": 256, "toolchain-meshc-version.txt": 4096,
    "toolchain-build-toolchain.txt": 64*K, "toolchain-SHA256SUMS": 16*K,
    "reference-checker-status.json": META, "reviewed-source-manifest.json": META,
    "trusted-source-manifest.json": META, "reviewed-draft-manifest.json": META,
    "reviewed-draft-requirements.md": META, "original-pending-requirements.md": META,
    "expected-targets.json": META, "summary.json": 512*K, "ledger.json": 512*K,
}
CAPS = dict(METADATA)
CAPS.update({x + ".json": COMMAND_META for x in COMMANDS})
CAPS.update({x + "." + stream: (4096 if x in VERSIONS else STREAM) for x in COMMANDS for stream in ("stdout", "stderr")})
CAPS.update({x + f".proof-{i}.raw": FILE for x in PROOF_COMMANDS for i in range(2)})
assert len(set(COMMANDS)) == len(COMMANDS) and len(LAYOUTS) == 15
assert len(set(CAPS)) == len(CAPS)
assert sum(v for k,v in CAPS.items() if not k.endswith((".stdout",".stderr",".raw"))) <= META_TOTAL
assert (26 + 2) * PROOF_RESERVATION <= PROOF_TOTAL


def safe_code(exc):
    text = str(exc) if isinstance(exc, c.Refusal) else type(exc).__name__
    return text if re.fullmatch(r"[A-Za-z0-9_-]{1,80}", text) else "unclassified"


def bounded_json(path, limit):
    return json.loads(c.bounded_read(path, limit))


class Ledger:
    """One root owner, exact expected slots fixed before first command."""
    def __init__(self, base, context, resume=False):
        self.base, self.context = base, context
        self.raw = base / "raw"
        self.path = base / "progress.json"
        self.marker = base / "failure" / "status.json"
        self.caps = CAPS
        if resume:
            state = bounded_json(self.path, STATUS)
            c.require(state["context"] == context and set(state["rows"]) == set(COMMANDS), "resume-identity")
            self.rows = state["rows"]
            self.first_failure = state.get("first_failure")
            self.raw_budget, self.meta_budget, self.proof_budget = (c.Budget(x) for x in (RAW_TOTAL,META_TOTAL,PROOF_TOTAL))
            self.raw_budget.reserve(state["raw_used"])
            self.meta_budget.reserve(state["meta_used"])
            self.proof_budget.reserve(state["proof_reserved"])
            self.files = set(state["files"])
            c.inventory(self.raw, self.files)
            raw_bytes = sum((self.raw / n).stat().st_size for n in self.files if n.endswith((".stdout",".stderr")))
            meta_bytes = sum((self.raw/n).stat().st_size for n in self.files if not n.endswith((".stdout",".stderr",".raw")))
            c.require(raw_bytes == self.raw_budget.used and meta_bytes == self.meta_budget.used, "resume-budget")
        else:
            self.raw.mkdir(mode=0o700)
            self.rows = {name: {"state":"missing","executed":False,"cleanup":"not-run","reason":"not-executed"} for name in COMMANDS}
            self.raw_budget, self.meta_budget, self.proof_budget = (c.Budget(x) for x in (RAW_TOTAL,META_TOTAL,PROOF_TOTAL))
            self.files = set()
            self.first_failure = None
            self.save()

    def state(self):
        return dict(context=self.context, rows=self.rows, files=sorted(self.files),
                    raw_used=self.raw_budget.used, meta_used=self.meta_budget.used,
                    proof_reserved=self.proof_budget.used,first_failure=self.first_failure)

    def save(self):
        c.atom(self.path, c.encode(self.state(), STATUS))

    def put(self, name, raw):
        c.require(name in self.caps and name not in self.files and len(raw) <= self.caps[name], "receipt-file-limit")
        # Direct pipes reserved by audited collector; optional proof bytes
        # reserved BEFORE command launch. Metadata reserve is independent.
        if not name.endswith((".stdout",".stderr",".raw")):
            self.meta_budget.reserve(len(raw))
        c.atom(self.raw / name, raw)
        self.files.add(name)
        self.save()

    def put_json(self, name, value):
        self.put(name, c.encode(value, self.caps[name]))

    def put_file(self, name, path):
        cap = self.caps[name]
        self.put(name, c.bounded_read(path, cap))

    def begin(self, label):
        c.require(label in self.rows and self.rows[label]["state"] == "missing", "ledger-duplicate")
        self.rows[label] = {"state":"failed","executed":False,"cleanup":"unverified","reason":"admitted-not-complete"}
        self.save()

    def started(self,label):
        self.rows[label]["executed"] = True
        self.save()

    def complete(self, label, meta, streams, proofs=None, observed="complete"):
        c.require(self.rows[label]["state"] == "failed" and self.rows[label]["executed"], "ledger-not-started")
        c.require(meta["cleanup"] == "verified", "cleanup-unverified")
        for name in ("stdout","stderr"):
            self.put(label+"."+name, streams[name])
        if label in PROOF_COMMANDS:
            proofs = proofs or []
            c.require(len(proofs)<=2,"proof-count")
            for i in range(2):
                self.put(label+f".proof-{i}.raw", proofs[i] if i<len(proofs) else b"")
        self.put_json(label+".json", meta)
        self.rows[label] = {"state":"executed","executed":True,"cleanup":"verified","reason":observed}
        self.save()

    def skip(self,label,reason):
        c.require(self.rows[label]["state"] == "missing" and reason in
                  {"unbound-inventory","ordinary-root-no-law","no-export","not-applicable"}, "invalid-skip")
        self.put(label+".stdout",b"")
        self.put(label+".stderr",b"")
        if label in PROOF_COMMANDS:
            for i in range(2): self.put(label+f".proof-{i}.raw",b"")
        self.put_json(label+".json",{"label":label,"executed":False,"state":"skipped","reason":reason})
        self.rows[label]={"state":"skipped","executed":False,"cleanup":"not-run","reason":reason}
        self.save()

    def failed(self,label,reason,cleanup,detail=None):
        if self.first_failure is None:
            self.first_failure=dict(label=label,reason=reason,cleanup=cleanup,detail=detail)
        if label in self.rows:
            self.rows[label].update(state="failed",reason=reason,cleanup=cleanup)
        self.hold(reason,cleanup,label)
        try:
            self.save()
        except BaseException:
            pass

    def hold(self, reason, cleanup, phase):
        # Independent default HOLD marker exists before any root work.
        # If atomic replacement fails, the default remains nonqualifying.
        marker=dict(schema=1,qualification=False,status="hold",reason=reason,
                    cleanup=cleanup,phase=phase,head=self.context["GITHUB_SHA"],
                    run_id=self.context["GITHUB_RUN_ID"],rows=self.rows,first_failure=self.first_failure)
        try:
            c.atom(self.marker,c.encode(marker,FAILURE),mode=0o644)
        except BaseException:
            pass

    def seal(self, final_validator):
        final_validator(self.rows)
        c.require(all(row["state"] in ("executed","skipped") and
                      ((row["executed"] and row["cleanup"]=="verified") or
                       (not row["executed"] and row["cleanup"]=="not-run"))
                      for row in self.rows.values()),"incomplete-ledger")
        expected_proofs=sum(row["executed"] for label,row in self.rows.items()
                            if label in PROOF_COMMANDS or label in ("scaled-proof-dense","scaled-proof-sparse"))
        c.require(expected_proofs*PROOF_RESERVATION==self.proof_budget.used,"proof-reservation-ledger")
        c.require(sum((self.raw/n).stat().st_size for n in self.files if n.endswith(".raw"))<=self.proof_budget.used,"proof-retention-ledger")
        c.require(sum((self.raw/n).stat().st_size for n in self.files if n.endswith((".stdout",".stderr")))==self.raw_budget.used,"raw-ledger")
        c.require(self.files==set(CAPS)-{"ledger.json"},"missing-before-ledger")
        self.put_json("ledger.json",dict(rows=self.rows,expected_members=sorted(CAPS),
            raw_bytes=self.raw_budget.used,proof_reserved=self.proof_budget.used,
            metadata_before_ledger=self.meta_budget.used,metadata_limit=META_TOTAL,qualification=False))
        c.inventory(self.raw,CAPS)
        c.require(self.files==set(CAPS),"receipt-inventory")
        # Exact closed flat inventory, reserved metadata/status/manifest
        # allowance before any copy. Publication is one sibling rename.
        staging,published=self.base/"staging",self.base/"sealed"
        c.require(not os.path.lexists(staging) and not os.path.lexists(published),"publication-exists")
        staging.mkdir(mode=0o700)
        files,spent={},0
        for name,cap in sorted(CAPS.items()):
            data=c.bounded_read(self.raw/name,min(cap,UPLOAD-STATUS-MANIFEST-spent))
            spent+=len(data)
            c.atom(staging/name,data)
            files[name]={"bytes":len(data),"sha256":c.digest(data)}
        status=c.encode(dict(schema=1,status="diagnostic-only",qualification=False,
                             complete_receipts=True,head=self.context["GITHUB_SHA"],
                             run_id=self.context["GITHUB_RUN_ID"],rows=self.rows,first_failure=self.first_failure),STATUS)
        c.atom(staging/"status.json",status)
        files["status.json"]={"bytes":len(status),"sha256":c.digest(status)}
        manifest=c.encode(dict(schema=1,files=files,payload_bytes=spent+len(status)),MANIFEST)
        c.atom(staging/"manifest.json",manifest)
        c.require(spent+len(status)+len(manifest)<=UPLOAD,"upload-limit")
        c.inventory(staging,set(CAPS)|{"status.json","manifest.json"})
        for name,item in files.items():
            c.require(c.digest(c.bounded_read(staging/name,item["bytes"]))==item["sha256"],"staged-hash")
        for file in staging.iterdir(): file.chmod(0o644)
        staging.chmod(0o755)
        staging.rename(published)


class Volume(p.Scratch):
    """Use the exact audited mount/open/close path with consumer bounds."""
    def __init__(self, base, uid, gid, live, inodes):
        base.mkdir(mode=0o755)
        super().__init__(base,uid,gid)
        self.live,self.inodes=live,inodes

    def open(self):
        p.LIVE,p.INODES=self.live,self.inodes
        return super().open()

    def scan(self):
        c.require(p.mount_at(self.path)==self.identity,"scratch-mount-changed")
        state=p.fs_state(self.path)
        c.require(state["capacity"]==self.live and state["inodes"]==self.inodes
                  and 0<=state["allocated"]<=self.live,"scratch-capacity-changed")
        nodes={}
        def visit(directory):
            with os.scandir(directory) as entries:
                for ent in entries:
                    c.require(len(nodes)<self.inodes,"scratch-inode-inventory")
                    s=ent.stat(follow_symlinks=False)
                    rel=Path(ent.path).relative_to(self.path).as_posix()
                    c.require(s.st_dev==self.path.stat().st_dev and
                              (stat.S_ISDIR(s.st_mode) or stat.S_ISREG(s.st_mode)),"scratch-entry")
                    if stat.S_ISREG(s.st_mode):
                        c.require(0<=s.st_size<=FILE and s.st_nlink==1,"scratch-file-limit")
                    nodes[rel]={"kind":"dir" if stat.S_ISDIR(s.st_mode) else "file",
                                "logical":s.st_size if stat.S_ISREG(s.st_mode) else 0,
                                "allocated":s.st_blocks*512}
                    if stat.S_ISDIR(s.st_mode): visit(Path(ent.path))
        visit(self.path)
        logical=sum(x["logical"] for x in nodes.values())
        c.require(logical<=FILE*(self.inodes-1),"scratch-logical-bound")
        return dict(fs=state,nodes=nodes,logical=logical)


class Owner(p.Owner):
    """Audited cgroup creation/teardown; adapt only fixed consumer command launch."""
    def members(self):
        with (self.path/"cgroup.procs").open("rb") as f:
            raw=f.read(8193)
        c.require(len(raw)<=8192,"cgroup-members-limit")
        ids=raw.decode().split()
        c.require(len(ids)<=256 and all(re.fullmatch(r"[1-9][0-9]{0,9}",x) for x in ids),"cgroup-members")
        return sorted(set(map(int,ids)))

    def launch(self, argv, cwd, env):
        scratch=self.scratch
        blocked={signal.SIGINT,signal.SIGTERM}
        mask=signal.pthread_sigmask(signal.SIG_BLOCK,blocked)
        def enroll():
            (self.path/"cgroup.procs").write_text(str(os.getpid()))
            resource.setrlimit(resource.RLIMIT_FSIZE,(FILE,FILE))
            resource.setrlimit(resource.RLIMIT_CORE,(0,0))
            os.setgroups([])
            os.setgid(scratch.gid)
            os.setuid(scratch.uid)
            os.umask(0o077)
            signal.pthread_sigmask(signal.SIG_SETMASK,mask)
        try:
            child=subprocess.Popen(list(map(str,argv)),cwd=cwd,env=env,stdin=subprocess.DEVNULL,
                                   stdout=subprocess.PIPE,stderr=subprocess.PIPE,
                                   start_new_session=True,preexec_fn=enroll)
            self.children.append(child)
            return child
        finally:
            signal.pthread_sigmask(signal.SIG_SETMASK,mask)


class Runner:
    def __init__(self, base, uid, gid, ledger, allowed, deadline):
        self.base,self.uid,self.gid,self.ledger=base,uid,gid,ledger
        self.allowed={str(Path(x).resolve()) for x in allowed}
        self.deadline=deadline
        self.prefix="bind-t213-"+ledger.context["GITHUB_RUN_ID"]

    def run(self,label,argv,cwd,seconds,env=None,proof=False,fixture=False,detached=False):
        c.require(label in COMMANDS,"undeclared-command")
        c.require(str(Path(argv[0]).resolve()) in self.allowed,"executable-unadmitted")
        self.ledger.begin(label)
        temp=Volume(self.base/("temp-"+label),self.uid,self.gid,TEMP_LIVE,TEMP_INODES)
        proofvol=None
        owner=None
        detached_fd=None
        cleanup="unverified"
        error=None
        streams={"stdout":b"","stderr":b""}
        proofs=[]
        meta={"label":label,"qualification":False,"cleanup":"unverified"}
        try:
            if proof:
                c.require(label in PROOF_COMMANDS or fixture,"unexpected-proof-command")
                # Never refund a reservation, even if command emits nothing.
                self.ledger.proof_budget.reserve(PROOF_RESERVATION)
                self.ledger.save()
                proofvol=Volume(self.base/("proof-"+label),self.uid,self.gid,PROOF_LIVE,PROOF_INODES)
                meta["proof_mount"]=proofvol.open()
            meta["temp_mount"]=temp.open()
            owner=Owner(self.prefix,label,temp)
            owner.open()
            childenv={"PATH":"/usr/bin:/bin"}
            if env:
                # Caller constructs exact allowlisted values; no inherited
                # home, verifier or token except the specific API command.
                childenv.update(env)
            childenv.update({k:str(temp.path) for k in ("TMPDIR","TMP","TEMP","HOME")})
            actual=[str(x).replace("@PROOF@",str(proofvol.path)) if str(x)=="@PROOF@" and proofvol else str(x)
                    for x in argv]
            c.require("@PROOF@" not in actual,"missing-proof-volume")
            actual_cwd=temp.path if fixture else cwd
            meta.update(argv=actual,cwd=str(actual_cwd),temp_root=str(temp.path),
                        limits=dict(file=FILE,stream=STREAM,command=COMMAND_TOTAL,seconds=seconds,
                                    raw_total=RAW_TOTAL,proof_total=PROOF_TOTAL))
            allowance=min(seconds,self.deadline-time.monotonic())
            c.require(allowance>0,"global-deadline")
            child=owner.launch(actual,actual_cwd,childenv)
            self.ledger.started(label)
            stream_cap=4096 if label in VERSIONS else STREAM
            c.STREAM=stream_cap
            try:
                reason,values=c.collect(owner.children,self.ledger.raw_budget,min(COMMAND_TOTAL,2*stream_cap),allowance)
            finally:
                c.STREAM=STREAM
            meta["limits"].update(stream=stream_cap,command=min(COMMAND_TOTAL,2*stream_cap))
            streams={kind:values[(0,kind)] for kind in ("stdout","stderr")}
            meta.update(reason=reason,rc_before_cleanup=child.poll())
            if detached:
                identity,detached_fd=owner.detached_identity()
                meta["detached"]=identity
        except BaseException as exc:
            error=safe_code(exc)
        finally:
            # The audited external cgroup owner, not process group, tears
            # down all enrolled processes. If diagnostics/teardown fail,
            # try the same owned cgroup kill once and leave HOLD, never seal.
            try:
                if owner is not None and owner.created:
                    details=owner.close(detached_fd)
                    detached_fd=None
                    c.require(details and details["removed"] and not details["populated_after_kill"]
                              and not details["members_after_kill"],"owner-cleanup")
                    meta["owner_cleanup"]=details
                if owner is not None and owner.children:
                    meta["returncode"]=owner.children[0].returncode
                if temp.created and hasattr(temp,"identity"):
                    meta["temp_after"]=temp.scan()
                    if not fixture:
                        c.require(meta["temp_after"]["logical"]<=TEMP_LIVE,"scratch-logical-retention")
                if proofvol is not None and proofvol.created and hasattr(proofvol,"identity"):
                    scan=proofvol.scan()
                    meta["proof_after"]=scan
                    c.require(len(scan["nodes"])<=2 and scan["logical"]<=PROOF_RESERVATION,"proof-logical-limit")
                    names=[]
                    for name,entry in sorted(scan["nodes"].items()):
                        c.require(entry["kind"]=="file" and Path(name).name==name,"proof-entry")
                        if not fixture:
                            c.require(re.fullmatch(r"Proof_[0-9a-f]{64}\.(mesh-proof\.json|lean|ndjson)",name),"proof-name")
                        data=c.bounded_read(proofvol.path/name,FILE)
                        names.append({"name":name,"bytes":len(data),"sha256":c.digest(data)})
                        proofs.append(data)
                    meta["proofs"]=names
                cleanup="verified"
            except BaseException as exc:
                error=error or safe_code(exc)
                cleanup="unverified"
                try:
                    if owner is not None and owner.created:
                        # Same root-owned cgroup, not a heuristic fallback.
                        (owner.path/"cgroup.kill").write_text("1")
                        end=time.monotonic()+5
                        for child in owner.children:
                            child.wait(timeout=max(.1,end-time.monotonic()))
                        while owner.populated() and time.monotonic()<end:
                            time.sleep(.01)
                        c.require(not owner.populated() and not owner.members(),"owned-processes-remain")
                        owner.path.rmdir()
                        owner.created=False
                        meta["emergency_owner_cleanup"]="removed-after-initial-failure"
                except BaseException:
                    meta["emergency_owner_cleanup"]="unverified"
            finally:
                mount_errors=[]
                for volume in (proofvol,temp):
                    if volume is None:continue
                    try:
                        volume.close()
                        c.require(p.mount_at(volume.path) is None,"mount-remains")
                    except BaseException as exc:
                        mount_errors.append(safe_code(exc))
                if mount_errors:
                    cleanup="unverified"
                    error=error or mount_errors[0]
                    meta["mount_cleanup_errors"]=mount_errors
                else:
                    meta["mount_cleanup"]="verified"
        meta["cleanup"]=cleanup
        meta["raw"]={k:{"bytes":len(v),"sha256":c.digest(v)} for k,v in streams.items()}
        # Capped failure marker survives any collector/cleanup failure.
        if error or cleanup!="verified":
            self.ledger.failed(label,error or "cleanup-unverified",cleanup,detail=meta)
            raise c.Refusal(error or "cleanup-unverified")
        return meta,streams,proofs


def scaled_preflight(runner,fixture):
    """Real scaled synthetic controls must pass in the consumer VM first."""
    ledger=runner.ledger
    for label,args,expect,rc,proof,detached in (
        ("scaled-limits",["limits"],"exit",0,False,False),
        ("scaled-nested-exact",["nested","exact"],"exit",0,False,False),
        ("scaled-nested-out",["nested","out"],"exit",42,False,False),
        ("scaled-nested-err",["nested","err"],"exit",42,False,False),
        ("scaled-dense",["dense"],"exit",43,False,False),
        ("scaled-sparse",["sparse"],"exit",42,False,False),
        ("scaled-inodes",["inodes"],"exit",43,False,False),
        ("scaled-proof-dense",["proof-dense","@PROOF@"],"exit",43,True,False),
        ("scaled-proof-sparse",["proof-sparse","@PROOF@"],"exit",43,True,False),
        ("scaled-direct-out",["direct","1"],"stream-limit",None,False,False),
        ("scaled-direct-err",["direct","2"],"stream-limit",None,False,False),
        ("scaled-owner-overflow",["owner","overflow"],"stream-limit",None,False,True),
        ("scaled-owner-timeout",["owner","timeout"],"timeout",None,False,True),
        ("scaled-owner-failure",["owner","failure"],"exit",17,False,True),
    ):
        try:
            meta,streams,proofs=runner.run(label,["/usr/bin/python3","-I","-B",fixture,*args],runner.base,
                                        4 if detached else 12,proof=proof,fixture=True,detached=detached)
            c.require(meta["reason"]==expect and (rc is None or meta["returncode"]==rc),"scaled-outcome")
            if label=="scaled-limits":
                value=json.loads(streams["stdout"])
                root=meta["temp_root"]
                c.require(value==dict(uid=runner.uid,gid=runner.gid,groups=[],fsize=[FILE,FILE],core=[0,0],cwd=root,tmpdir=root),
                          "scaled-inherited-limits")
            if label.startswith("scaled-nested"):
                c.require(streams=={"stdout":b"o"*FILE,"stderr":b"e"*FILE}
                          and len(meta["temp_after"]["nodes"])==3
                          and meta["temp_after"]["logical"]==3*FILE,"scaled-nested-boundary")
            if label=="scaled-dense":
                c.require(meta["temp_after"]["fs"]["allocated"]==TEMP_LIVE,"scaled-dense")
            if label=="scaled-sparse":
                after=meta["temp_after"]
                c.require(after["logical"]==5*FILE and after["fs"]["allocated"]==0,"scaled-sparse")
                try:c.Budget(TEMP_LIVE).reserve(after["logical"])
                except c.Refusal as exc:c.require(str(exc)=="cumulative-limit","scaled-sparse-refusal")
                else:raise c.Refusal("scaled-sparse-retention")
            if label=="scaled-inodes":
                c.require(meta["temp_after"]["fs"]["inodes_free"]==0,"scaled-inode")
            if proof:
                after=meta["proof_after"]
                c.require(after["logical"]==PROOF_RESERVATION and len(proofs)==2 and
                          after["fs"]["inodes_free"]==0 and
                          after["fs"]["allocated"]==(0 if label.endswith("sparse") else PROOF_LIVE),"scaled-proof-boundary")
                c.require(all(x==(b"\x00" if label.endswith("sparse") else b"d")*FILE for x in proofs),"scaled-proof-bytes")
            if label.startswith("scaled-direct"):
                stream="stdout" if label.endswith("out") else "stderr"
                c.require(streams[stream]==b"x"*STREAM,"scaled-direct-prefix")
            if detached:
                cleanup=meta["owner_cleanup"]
                c.require(cleanup["detached_pidfd_exit"] and cleanup["removed"] and
                          meta["detached"]["pid"] in cleanup["members_before_kill"],"scaled-detached")
            ledger.complete(label,meta,streams,observed="scaled-synthetic-observed")
        except BaseException as exc:
            ledger.failed(label,safe_code(exc),"unverified")
            raise


# Separate pre-producer job receipt. The original consumer schema and
# budgets are untouched; this independent job has its own fresh ledger.
PREPRODUCER_COMMANDS = PREFLIGHT + API[:4]
PREPRODUCER_MEMBERS = {"dispatch-scope.json", "identity.json"} | {
    label + "." + kind for label in PREPRODUCER_COMMANDS for kind in ("stdout", "stderr", "json")
}
PREPRODUCER_UPLOAD = 32 * M
assert len(PREPRODUCER_COMMANDS) == 18 and len(PREPRODUCER_MEMBERS) == 56


def seal_preproducer(ledger):
    selected = set(PREPRODUCER_COMMANDS)
    c.require(ledger.first_failure is None, "preflight-prior-failure")
    c.require(all(row["state"] == "executed" and row["executed"] and row["cleanup"] == "verified"
                  for name,row in ledger.rows.items() if name in selected), "preflight-missing-command")
    c.require(all(row["state"] == "missing" and not row["executed"] and row["cleanup"] == "not-run"
                  for name,row in ledger.rows.items() if name not in selected), "preflight-unexpected-command")
    c.require(ledger.files == PREPRODUCER_MEMBERS, "preflight-receipt-inventory")
    c.inventory(ledger.raw, PREPRODUCER_MEMBERS)
    c.require(ledger.proof_budget.used == 2 * PROOF_RESERVATION, "preflight-proof-reservation")
    c.require(sum((ledger.raw/n).stat().st_size for n in ledger.files if n.endswith((".stdout",".stderr")))
              == ledger.raw_budget.used, "preflight-raw-accounting")
    c.require(sum((ledger.raw/n).stat().st_size for n in ledger.files if not n.endswith((".stdout",".stderr")))
              == ledger.meta_budget.used, "preflight-metadata-accounting")
    prefix="bind-t213-"+ledger.context["GITHUB_RUN_ID"]+"-"
    # Source of proof is each actual command receipt and final owner census.
    c.require(not any(p.mount_at(path/"scratch") for path in ledger.base.iterdir()
                      if path.name.startswith(("temp-","proof-"))), "preflight-mount-remains")
    c.require(not any(path.name.startswith(prefix) for path in p.CGROOT.iterdir()), "preflight-owner-remains")
    stage,final=ledger.base/"preflight-staging",ledger.base/"preflight-sealed"
    c.require(not os.path.lexists(stage) and not os.path.lexists(final), "preflight-publication-exists")
    stage.mkdir(mode=0o700)
    files,spent={},0
    for name in sorted(PREPRODUCER_MEMBERS):
        raw=c.bounded_read(ledger.raw/name,min(CAPS[name],PREPRODUCER_UPLOAD-STATUS-MANIFEST-spent))
        spent+=len(raw)
        c.atom(stage/name,raw)
        files[name]={"bytes":len(raw),"sha256":c.digest(raw)}
    status=c.encode(dict(schema=1,status="pre-producer-admission-only",qualification=False,
                         consumer_qualification=False,head=ledger.context["GITHUB_SHA"],
                         run_id=ledger.context["GITHUB_RUN_ID"],rows={k:ledger.rows[k] for k in PREPRODUCER_COMMANDS},
                         expected_commands=list(PREPRODUCER_COMMANDS),raw_bytes=ledger.raw_budget.used,
                         proof_reserved=ledger.proof_budget.used,metadata_bytes=ledger.meta_budget.used),STATUS)
    c.atom(stage/"status.json",status)
    files["status.json"]={"bytes":len(status),"sha256":c.digest(status)}
    manifest=c.encode(dict(schema=1,files=files,payload_bytes=spent+len(status)),MANIFEST)
    c.atom(stage/"manifest.json",manifest)
    c.require(spent+len(status)+len(manifest)<=PREPRODUCER_UPLOAD,"preflight-upload-limit")
    c.inventory(stage,PREPRODUCER_MEMBERS|{"status.json","manifest.json"})
    for name,item in files.items():
        c.require(c.digest(c.bounded_read(stage/name,item["bytes"]))==item["sha256"],"preflight-staged-hash")
    for path in stage.iterdir():path.chmod(0o644)
    stage.chmod(0o755)
    stage.rename(final)
    # Marker remains a HOLD even after preflight; the producer or consumer
    # can fail later. Unlike failure updates, this admission write is strict.
    marker=c.encode(dict(schema=1,qualification=False,status="hold",
                         reason="preflight-sealed-awaiting-producer",cleanup="verified",
                         phase="pre-producer-complete",head=ledger.context["GITHUB_SHA"],
                         run_id=ledger.context["GITHUB_RUN_ID"],rows=ledger.rows,
                         pre_producer_manifest_sha256=c.digest(manifest)),FAILURE)
    c.atom(ledger.marker,marker,mode=0o644)
    c.require(c.bounded_read(ledger.marker,FAILURE)==marker,"preflight-marker-unverified")
