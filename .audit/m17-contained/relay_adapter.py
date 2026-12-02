"""Derived-Eq plan/provenance/projection adapter. Not a subprocess relay.

The central shared Session owns admission, capture, delivery, ack and sticky
faults. This module only binds this consumer's exact ten invocations.
"""
import importlib.util
import json
import os
import re
import stat
from pathlib import Path

from containment import atom, bounded_read, digest, encode, require, inventory, Refusal

K = 1024
M = K*K
HERE = Path(__file__).resolve().parent
AUTHORITY = json.loads(bounded_read(HERE/"relay-authority.json", 16*K))
PLAN_SPEC = json.loads(bounded_read(HERE/"relay-plan.json", 32*K))
AUDITED = AUTHORITY["audited_synthetic"]
FILE = 30*K
TOTAL = FILE  # conservative combined lower tier, so neither file can exceed fsize
RAW_CAP = len(PLAN_SPEC)*TOTAL
SECONDS = 20
SHARED_META = 4*K
SHARED_PLAN = 64*K
BINARY_LIMIT = 512*M
E2E = "candidate-eq-e2e-e2e_context_derived_eq"
COMPILE = "candidate-eq-e2e-compile"
COMPOSITION = "4d54847736de14ae8a73ccb60063fa667e7d88ec"
SOURCE_PATHS = (".audit/nested-relay/relay.py", ".audit/diagnostic-containment/containment.py")
FIXTURE = Path("compiler/meshc/tests/fixtures/context/bind_miner_first_route")


def qualified_authority():
    successor = AUTHORITY["qualified_successor"]
    audit = AUTHORITY["consumer_storage_audit"]
    require(successor is not None and audit is not None,
            "shared-relay-corrected-source-and-consumer-storage-unqualified")
    require(set(successor) == {"commit", "tree", "relay_sha256", "containment_sha256",
                               "startup_sticky_actual_run", "startup_sticky_audit_sha256"}
            and successor["commit"] != AUDITED["commit"]
            and all(re.fullmatch(r"[0-9a-f]{40}", successor[k]) for k in ("commit","tree"))
            and all(re.fullmatch(r"[0-9a-f]{64}", successor[k]) for k in
                    ("relay_sha256","containment_sha256","startup_sticky_audit_sha256"))
            and re.fullmatch(r"[1-9][0-9]{0,19}", successor["startup_sticky_actual_run"])
            and successor["containment_sha256"] == AUDITED["containment_sha256"],
            "shared-successor-pin")
    # Scope, not merely an arbitrary audit file name. The exact profile
    # requires a fresh independently audited actual synthetic Linux run.
    require(set(audit) == {"run", "commit", "audit_sha256", "profile"}
            and re.fullmatch(r"[1-9][0-9]{0,19}", audit["run"])
            and re.fullmatch(r"[0-9a-f]{40}", audit["commit"])
            and re.fullmatch(r"[0-9a-f]{64}", audit["audit_sha256"])
            and audit["profile"] == STORAGE_PROFILE, "consumer-storage-pin")
    return successor, audit


STORAGE_PROFILE = {
    "target_live": 513*M, "target_inodes": 128, "binary_max": BINARY_LIMIT,
    "nested_receipts_live": 2*M, "nested_receipts_inodes": 128,
    "nested_file": FILE, "nested_call_total": TOTAL, "nested_raw": RAW_CAP,
    "proof_live": 8*M, "proof_inodes": 256, "proof_file": FILE,
    "build_live": 12*1024*M, "build_inodes": 262144, "build_file": 2*1024*M,
    "raw_members": 1463, "sealed_members": 1465,
    "outer_upload_logical": 32*M, "outer_status": 128*K,
    "outer_manifest": 512*K, "failure_reserve": 4*K,
    "outer_work_required_live": 80*M, "outer_work_required_inodes": 4096,
}


def check_source_files(root, pin):
    for path, key in zip(SOURCE_PATHS, ("relay_sha256", "containment_sha256")):
        require(digest(bounded_read(root/path, 128*K)) == pin[key], "shared-source-bytes")


def load_api(root, pin):
    # No local implementation, no PATH lookup, no environment pin.
    check_source_files(root, pin)
    spec = importlib.util.spec_from_file_location("m17_shared_relay", root/SOURCE_PATHS[0])
    api = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(api)
    require((api.STREAM, api.COMMAND, api.LANE) ==
            (AUDITED["scope"]["stream"], AUDITED["scope"]["command"], AUDITED["scope"]["lane"])
            and api.META == SHARED_META and api.PLAN == SHARED_PLAN and api.REFUSED == 125,
            "shared-interface-drift")
    return api


def fixture_files(source):
    tokens, miner, law = [bounded_read(source/FIXTURE/name, 16*K)
                           for name in ("miner_tokens.mpl","miner.mpl","first-route.law")]
    base = {"mesh.toml": b'[package]\nname = "bind-miner"\nversion = "0.1.0"\n',
            "miner_tokens.mpl": tokens, "miner.mpl": miner, "laws/first-route.law": law}
    return {
        "original": base,
        "implicit-list": dict(base, **{"miner_tokens.mpl": tokens.replace(b" deriving(Eq)",b"")}),
        "manual-list": dict(base, **{"miner_tokens.mpl": tokens.replace(b"end deriving(Eq)",
            b"end deriving()\n\nimpl Eq for TokenKind do\n  fn eq(self, other :: TokenKind) -> Bool = true\nend")}),
        "payload-list": dict(base, **{"miner_tokens.mpl": tokens.replace(b"  Number\n",b"  Number(Int)\n")}),
        "unselected-list": dict(base, **{"laws/first-route.law": law.replace(b"context from MinerTokens import TokenKind\n",b"")}),
        "collision-list": dict(base, **{"zzz_collision.mpl": b"pub type TokenKind do\n  Foreign\nend deriving()\n"}),
    }


def stage_projects(source, projects, api):
    projects.mkdir(mode=0o755)
    projects.chmod(0o755)
    for case, files in fixture_files(source).items():
        root = projects/case
        (root/"laws").mkdir(parents=True)
        root.chmod(0o755)
        (root/"laws").chmod(0o755)
        for name, data in files.items():
            atom(root/name, data, mode=0o444)
        rows = [r for r in PLAN_SPEC.values() if r["project_id"] == case]
        require(rows and all(r["project_files"] == {name:digest(data) for name,data in files.items()}
                             and r["project_sha256"] == api.project_digest(root)
                             for r in rows), "exact-project-fixture")
    require(set(p.name for p in projects.iterdir()) == {r["project_id"] for r in PLAN_SPEC.values()},
            "project-case-inventory")


def exact_plan(target, owner, projects, proofs, scratch, env):
    contexts, calls = {}, {}
    for label, row in PLAN_SPEC.items():
        case = row["project_id"]
        project = str(Path(projects)/case)
        context = {"cwd": project, "project": project, "project_sha256": row["project_sha256"], "env": env}
        if case in contexts:
            require(contexts[case] == context, "context-conflict")
        contexts[case] = context
        args = [a.replace("<project>", project).replace("<proof>", str(proofs)) for a in row["argv"]]
        require(not any("<project>" in a or "<proof>" in a for a in args), "unresolved-argv")
        calls[label] = {"args":args, "context":case, "total":TOTAL, "seconds":SECONDS,
                        "exit":row["expected_rc"], "proof":None}
    # Refusals must emit nothing; shared single proof-file retention is NOT
    # the eight generation slots. The outer command reserves eight slots
    # before the enclosing caller is admitted, and never refunds them.
    require(len(calls) == 10 and sum(x["proof_slots"] for x in PLAN_SPEC.values()) == 8,
            "nested-generation-inventory")
    return {"schema":1, "target":target, "contexts":contexts, "owner":owner,
            "scratch":str(scratch), "raw_cap":RAW_CAP, "proof_cap":0, "calls":calls}


def record_shape(plan, label, identity, streams):
    call = plan["calls"][label]
    context = plan["contexts"][call["context"]]
    return {"label":label, "argv":[plan["target"]["path"],*call["args"]],
            "cwd":context["cwd"], "env":context["env"],
            "identity_before":identity, "identity_after":identity,
            "owner_before":plan["owner"], "owner_after":plan["owner"],
            "target_exit":call["exit"], "reason":"exit", "proof":None,
            "streams":streams, "reserved":TOTAL, "proof_reserved":0}


def provenance(source_record, toolchain_record, binary):
    return {"source":digest(encode(source_record, SHARED_META)),
            "toolchain":digest(encode(toolchain_record, SHARED_META)),
            "source_record":source_record, "toolchain_record":toolchain_record, "binary":binary}


def target_env(env, temp):
    # Fixed runtime projection of the previously pinned source-build env.
    # No user credentials, MESH_VERIFY override, or relay env reach meshc.
    keys = ("PATH","HOME","LD_LIBRARY_PATH","LANG","RUSTUP_HOME","CARGO_HOME",
            "RUSTUP_TOOLCHAIN","LLVM_SYS_211_PREFIX","CARGO_NET_OFFLINE")
    result = {key:env[key] for key in keys}
    result.update({key:str(temp) for key in ("TMPDIR","TMP","TEMP")})
    require(len(result) == 12, "target-env")
    return result


def target_copy(api, source, dest):
    expected = api.hash_file(source, BINARY_LIMIT)
    require(expected["bytes"] > 0 and not os.path.lexists(dest), "companion-binary")
    left = expected["bytes"]
    with source.open("rb") as src, dest.open("xb") as out:
        while left:
            data = src.read(min(left, 64*K))
            require(bool(data), "companion-short-read")
            out.write(data)
            left -= len(data)
        require(not src.read(1), "companion-growth")
    dest.chmod(0o555)
    require(api.hash_file(source, BINARY_LIMIT) == api.hash_file(dest, BINARY_LIMIT) == expected,
            "companion-copy-identity")
    return expected


class BoundRelay:
    """Prepare the *shared* Session after the actual E2E owner exists."""
    def __init__(self, diagnostic, companion, test_binary, revision, tree, source_root, env):
        self.d = diagnostic
        self.pin, self.storage_audit = qualified_authority()
        self.companion, self.test_binary, self.source_root = companion, test_binary, source_root
        self.revision, self.tree, self.env = revision, tree, dict(env)
        checkout = diagnostic.bind/".diagnostic/relay-source"
        # The future exact workflow must fetch the independently reviewed
        # successor to this fixed location and authenticate its commit/tree.
        def git(obj):
            return diagnostic.source_command(["git","-C",str(checkout),"rev-parse",obj],checkout,30).stdout.decode().strip()
        require(git("HEAD") == self.pin["commit"] and git("HEAD^{tree}") == self.pin["tree"],
                "shared-checkout-identity")
        check_source_files(checkout, self.pin)
        self.target_initial = diagnostic.relay_target_fs.open()
        self.receipts_initial = diagnostic.relay_receipt_fs.open()
        self.frozen_root = diagnostic.relay_target_fs.path
        for path in SOURCE_PATHS:
            dest = self.frozen_root/path
            dest.parent.mkdir(parents=True,exist_ok=True)
            atom(dest,bounded_read(checkout/path,128*K),mode=0o444)
        for directory in (self.frozen_root/".audit",self.frozen_root/".audit/nested-relay",
                          self.frozen_root/".audit/diagnostic-containment"):
            directory.chmod(0o755)
        self.api = load_api(self.frozen_root, self.pin)
        self.original_identity = target_copy(self.api, companion, self.frozen_root/"meshc")
        self.test_identity = self.api.hash_file(test_binary, BINARY_LIMIT)
        self.projects = self.frozen_root/"projects"
        stage_projects(source_root,self.projects,self.api)
        self.proofs = diagnostic.proof_root/"nested-eq-output"
        self.proofs.mkdir(mode=0o700)
        diagnostic.make_writable(self.proofs)
        self.source_record = {"commit":revision,"tree":tree,"composition":COMPOSITION,
            "cargo_lock_sha256":self.api.hash_file(source_root/"Cargo.lock",8*M)["sha256"],
            "compile_receipt_sha256":self.api.hash_file(diagnostic.raw/(COMPILE+".stdout"),2*M)["sha256"],
            "built_target":str(companion),"test_binary":str(test_binary),
            "original_binary":self.original_identity,"test_binary_identity":self.test_identity}
        self.toolchain_record = {"rust":"1.99.0","llvm":"21.1.8",
            "llvm_archive_sha256":"b3b7f2801d15d50736acea3c73982994d025b01c2f035b91ae3b49d1b575732b",
            "receipts":{name:self.api.hash_file(diagnostic.raw/(name+".stdout"),2*M)["sha256"]
                        for name in ("rustc","cargo","llvm","prerequisites")}}
        p = provenance(self.source_record,self.toolchain_record,self.original_identity)
        raw = encode(p,SHARED_META)
        atom(self.frozen_root/"provenance.json",raw,mode=0o444)
        self.target={"path":str(self.frozen_root/"meshc"),"sha256":self.original_identity["sha256"],
            "source":p["source"],"toolchain":p["toolchain"],
            "provenance":str(self.frozen_root/"provenance.json"),"provenance_sha256":digest(raw)}
        self.target_frozen = diagnostic.relay_target_fs.readonly()
        require(self.api.target_identity({"target":self.target})["target"] == self.original_identity,
                "frozen-target")
        self.session = None

    def prepare(self, owner, temp):
        require(self.session is None and not any(self.proofs.iterdir()), "relay-prepare-once")
        owner_desc={"cgroup":"0::/"+owner.path.name,"mount_ns":os.readlink("/proc/self/ns/mnt"),
            "scratch_dev":self.d.proof_root.stat().st_dev,"target_dev":self.frozen_root.stat().st_dev,
            "receipt_dev":self.d.relay_receipt_fs.path.stat().st_dev}
        self.runtime_env=target_env(self.env,temp)
        self.plan=exact_plan(self.target,owner_desc,self.projects,self.proofs,self.d.proof_root,self.runtime_env)
        self.api.schema(self.plan)
        # All files created by the dropped caller inherit FILE, including
        # the shared ledger's atomic state rewrite; cap the exact plan and
        # worst-case record before any launch. No shared constant increase.
        encode(self.plan,FILE)
        identity=self.api.target_identity(self.plan)
        for label, row in PLAN_SPEC.items():
            sample=record_shape(self.plan,label,{**identity,"project_sha256":row["project_sha256"]},
                {k:{"bytes":FILE,"sha256":"f"*64} for k in ("stdout","stderr")})
            encode(sample,SHARED_META)
        self.session=self.api.Session.create(self.d.relay_receipt_fs.path/"session",self.plan)
        # Exact audited interface. If the central startup correction adds
        # files or changes schema, the final protected review must adapt
        # this ownership binding rather than silently allow extra members.
        require(set(p.name for p in self.session.root.iterdir()) ==
                {"raw","lock","plan.json","state.json","hold.json"}, "shared-session-layout-drift")
        # The shared helper writes raw/lock/state in its private session.
        # The immutable plan bytes are independently hash-bound before/after.
        for p in (self.session.root,self.session.raw,self.session.root/"lock",
                  self.session.root/"state.json",self.session.root/"hold.json"):
            self.d.make_writable(p)
        (self.session.root/"plan.json").chmod(0o444)
        return {"M17_NESTED_RELAY_REQUIRED":"1","M17_RELAY_PYTHON":"/usr/bin/python3",
            "M17_NESTED_RELAY":str(self.frozen_root/SOURCE_PATHS[0]),
            "M17_RELAY_SESSION":str(self.session.root),"M17_RELAY_PLAN_SHA":self.session.sha,
            "M17_RELAY_TARGET":self.target["path"],"M17_RELAY_BUILT_TARGET":str(self.companion),
            "M17_RELAY_PROJECTS":str(self.projects),"M17_RELAY_PROOFS":str(self.proofs)}

    def reconcile(self, companion, test_binary, revision, tree):
        require(self.session is not None and (companion,test_binary,revision,tree) ==
                (self.companion,self.test_binary,self.revision,self.tree), "relay-reconcile-identity")
        check_source_files(self.frozen_root,self.pin)
        require(self.api.hash_file(companion,BINARY_LIMIT)==self.original_identity
                and self.api.hash_file(test_binary,BINARY_LIMIT)==self.test_identity,
                "source-built-identity-after")
        require(not any(self.proofs.iterdir()), "nested-unexpected-proof-output")
        for row in PLAN_SPEC.values():
            require(self.api.project_digest(self.projects/row["project_id"])==row["project_sha256"],
                    "nested-project-after")
        # The outer cgroup has already been emptied/removed. The exact
        # shared implementation, not this adapter, judges its sticky fault,
        # admission, ack and closed receipt inventory.
        expected={f"{label}.{kind}":cap for label in PLAN_SPEC
                  for kind,cap in (("json",SHARED_META),("stdout",self.api.STREAM),("stderr",self.api.STREAM))}
        require(self.session.validate()==expected, "shared-validate-inventory")
        plan_raw=bounded_read(self.session.root/"plan.json",FILE)
        state_raw=bounded_read(self.session.root/"state.json",FILE)
        require(digest(plan_raw)==self.session.sha==digest(encode(self.plan,FILE)), "shared-plan-after")
        identity={"schema":1,"shared":self.pin,"storage_audit":self.storage_audit,
            "target":self.target,"binary":self.original_identity,
            "source_record":self.source_record,"toolchain_record":self.toolchain_record,
            "projects":str(self.projects),"proofs":str(self.proofs),"scratch":str(self.d.proof_root),
            "target_env":self.runtime_env,"owner":self.plan["owner"],"plan_sha256":self.session.sha,
            "state_sha256":digest(state_raw),"shared_validated":True,"unexpected_proof_entries":0,
            "storage":{"target_initial":self.target_initial,"target_frozen_mount":self.d.relay_target_fs.identity,
                       "target_final":self.d.relay_target_fs.snapshot(),
                       "receipts_initial":self.receipts_initial,"receipts_final":self.d.relay_receipt_fs.snapshot()}}
        # Check all shared receipts with the independent normalizer before
        # either mount is closed; publish no partial projection as success.
        for label in PLAN_SPEC:
            for kind, cap in (("json",SHARED_META),("stdout",FILE),("stderr",FILE)):
                atom(self.d.raw/f"relay-{label}.{kind}",bounded_read(self.session.raw/f"{label}.{kind}",cap))
        atom(self.d.raw/"relay-identity.json",encode(identity,8*K))
        verify_projection(self.d.raw,self.pin,self.storage_audit,revision,tree)
        self.proofs.rmdir()
        self.d.relay_receipt_fs.close()
        self.d.relay_target_fs.close()


def verify_projection(raw, pin, storage_audit, revision, tree):
    """Reconstruct exactly the shared plan/state from the 31 projected members.

    No relay execution here. The actual shared Session.validate was a required
    preceding boundary and the outer command must attest owned cleanup.
    """
    identity_raw=bounded_read(raw/"relay-identity.json",8*K)
    info=json.loads(identity_raw)
    require(identity_raw == encode(info,8*K), "relay-identity-canonical")
    require(set(info)=={"schema","shared","storage_audit","target","binary","source_record","toolchain_record",
        "projects","proofs","scratch","target_env","owner","plan_sha256","state_sha256","shared_validated",
        "unexpected_proof_entries","storage"} and info["schema"]==1 and info["shared"]==pin
        and info["storage_audit"]==storage_audit and info["shared_validated"] is True
        and info["unexpected_proof_entries"]==0, "relay-projection-identity")
    source=info["source_record"]; tools=info["toolchain_record"]; target=info["target"]
    require(source["commit"]==revision and source["tree"]==tree and source["composition"]==COMPOSITION
            and source["original_binary"]==info["binary"] and info["binary"]["sha256"]==target["sha256"]
            and source["compile_receipt_sha256"]==digest(bounded_read(raw/(COMPILE+".stdout"),2*M))
            and all(tools["receipts"][name]==digest(bounded_read(raw/(name+".stdout"),2*M))
                    for name in ("rustc","cargo","llvm","prerequisites")), "relay-source-toolchain")
    p=provenance(source,tools,info["binary"])
    require(target["source"]==p["source"] and target["toolchain"]==p["toolchain"]
            and target["provenance_sha256"]==digest(encode(p,SHARED_META)), "relay-provenance")
    outer=json.loads(bounded_read(raw/(E2E+".json"),8*K))
    require(info["owner"]["cgroup"]=="0::"+outer["cleanup"]["cgroup"].removeprefix("/sys/fs/cgroup")
            and outer["cleanup"]["removed"] is True and outer["cleanup"]["events_after_kill"]["populated"]=="0"
            and outer["cleanup"]["members_after_kill"]==[] and outer["returncode"]==0
            and outer["fsize_soft_hard"]==[FILE,FILE] and outer["proof_slots"]==8
            and info["owner"]["mount_ns"]==outer["mount_namespace"]
            and info["owner"]["scratch_dev"]==outer["scratch_device"]
            and str(Path(info["target_env"]["TMPDIR"]).parent)==info["scratch"]
            and all(info["target_env"][k]==outer["tmp_root"] for k in ("TMPDIR","TMP","TEMP")),
            "relay-outer-owner")
    storage=info["storage"]
    require(set(storage)=={"target_initial","target_frozen_mount","target_final",
                           "receipts_initial","receipts_final"}, "relay-storage-inventory")
    ti,tf=storage["target_initial"],storage["target_final"]
    ri,rf=storage["receipts_initial"],storage["receipts_final"]
    frozen=storage["target_frozen_mount"]
    require(ti["file_limit"] is None and ti["logical_live_upper_bound"] is None
            and ri["file_limit"]==FILE and ri["logical_live_upper_bound"]==FILE*STORAGE_PROFILE["nested_receipts_inodes"]
            and ti["mount"]["id"]==frozen["id"] and ti["mount"]["device"]==frozen["device"]
            and ti["mount"]["type"]==frozen["type"]=="tmpfs"
            and "ro" in frozen["options"].split(",") and "noexec" not in frozen["options"].split(",")
            and ri["mount"]["type"]=="tmpfs" and "noexec" in ri["mount"]["options"].split(",")
            and frozen["device"]==f'{os.major(info["owner"]["target_dev"])}:{os.minor(info["owner"]["target_dev"])}'
            and ri["mount"]["device"]==f'{os.major(info["owner"]["receipt_dev"])}:{os.minor(info["owner"]["receipt_dev"])}',
            "relay-mount-identity")
    for initial, final, live, inodes in (
        (ti["statvfs"],tf,STORAGE_PROFILE["target_live"],STORAGE_PROFILE["target_inodes"]),
        (ri["statvfs"],rf,STORAGE_PROFILE["nested_receipts_live"],STORAGE_PROFILE["nested_receipts_inodes"])):
        require(initial["capacity"]==initial["available"]==final["capacity"]==live
                and initial["inodes"]==final["inodes"]==inodes and initial["allocated"]==0
                and 0<=final["allocated"]<=live and 0<=final["inodes_free"]<=inodes,
                "relay-allocated-inode-bounds")
    base=Path(info["scratch"]).parent
    build=base/"build"
    require(Path(info["scratch"])==base/"proof" and Path(info["proofs"])==base/"proof/nested-eq-output"
            and Path(info["projects"])==base/"relay-target/projects"
            and Path(target["path"])==base/"relay-target/meshc"
            and Path(target["provenance"])==base/"relay-target/provenance.json"
            and source["test_binary"]==outer["argv"][0]
            and Path(source["built_target"])==Path(outer["cwd"]).parent/"target/debug/meshc"
            and info["target_env"]==target_env({
                "PATH":"/home/runner/.cargo/bin:/usr/local/bin:/usr/bin:/bin",
                "HOME":str(build/"home"),"LD_LIBRARY_PATH":str(build/"llvm/lib"),
                "LANG":"C.UTF-8","RUSTUP_HOME":str(build/"rustup"),"CARGO_HOME":str(build/"cargo"),
                "RUSTUP_TOOLCHAIN":"1.99.0","LLVM_SYS_211_PREFIX":str(build/"llvm"),
                "CARGO_NET_OFFLINE":"true"},outer["tmp_root"]), "relay-exact-runtime-env")
    compile_receipt=bounded_read(raw/(COMPILE+".stdout"),2*M)
    artifacts=[json.loads(line) for line in compile_receipt.splitlines()]
    def exact_artifact(name, kind, is_test, path):
        matches=[a for a in artifacts if a.get("reason")=="compiler-artifact"
                 and a.get("target",{}).get("name")==name
                 and a.get("target",{}).get("kind")==[kind]
                 and a.get("profile",{}).get("test") is is_test
                 and a.get("executable")]
        require(len(matches)==1 and matches[0]["executable"]==path, "relay-cargo-artifact")
    exact_artifact("meshc","bin",False,source["built_target"])
    exact_artifact("e2e_context_derived_eq","test",True,source["test_binary"])
    require(tools["rust"]=="1.99.0" and tools["llvm"]=="21.1.8"
            and tools["llvm_archive_sha256"]=="b3b7f2801d15d50736acea3c73982994d025b01c2f035b91ae3b49d1b575732b"
            and b"release: 1.99.0" in bounded_read(raw/"rustc.stdout",2*M).splitlines()
            and bounded_read(raw/"llvm.stdout",2*M).strip()==b"21.1.8"
            and bounded_read(raw/"cargo.stdout",2*M).split()[:2]==[b"cargo",b"1.99.0"],
            "relay-toolchain-version")
    plan=exact_plan(target,info["owner"],info["projects"],info["proofs"],info["scratch"],info["target_env"])
    require(digest(encode(plan,FILE))==info["plan_sha256"],"relay-projected-plan")
    state={"schema":1,"fault":None,"rows":{}}
    actual_bytes=0
    for label,row in PLAN_SPEC.items():
        record_raw=bounded_read(raw/f"relay-{label}.json",SHARED_META)
        record=json.loads(record_raw)
        streams={k:bounded_read(raw/f"relay-{label}.{k}",FILE) for k in ("stdout","stderr")}
        sizes={k:{"bytes":len(v),"sha256":digest(v)} for k,v in streams.items()}
        identity={"target": info["binary"],"source":target["source"],"toolchain":target["toolchain"],
                  "provenance_sha256":target["provenance_sha256"],"project_sha256":row["project_sha256"]}
        expected=record_shape(plan,label,identity,sizes)
        require(record==expected and record_raw==encode(expected,SHARED_META),"relay-projected-record")
        count=sum(map(len,streams.values()))
        require(count<=TOTAL,"relay-call-cap")
        actual_bytes+=count
        state["rows"][label]={"state":"complete","raw":count,"proof":0}
    require(actual_bytes<=RAW_CAP and digest(encode(state,FILE))==info["state_sha256"],
            "relay-ack-ledger-binding")
