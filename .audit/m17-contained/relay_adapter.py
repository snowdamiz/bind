"""Derived-Eq plan/provenance/projection adapter. Not a subprocess relay.

The central shared Session owns admission, capture, delivery, ack and sticky
faults. This module only binds this consumer's exact ten invocations.
"""
import importlib.util
import json
import os
import re
import stat
import sys
import platform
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
SOURCE_PATHS = (".audit/nested-relay/relay.py", ".audit/diagnostic-containment/containment.py",
                ".audit/nested-relay/outer_boundary.py", ".audit/nested-relay/outer_adapter.rs")
SOURCE_KEYS = ("relay_sha256","containment_sha256","outer_boundary_sha256","outer_adapter_sha256")
RUST_ADAPTER = Path("compiler/meshc/tests/support/m17_outer_adapter.rs")
PAGE, MARKER = 4096, 256
JOURNAL_FILES = 2 + 2*len(PLAN_SPEC)
JOURNAL_LOGICAL = SHARED_PLAN + (1+2*len(PLAN_SPEC))*MARKER
JOURNAL_ALLOCATED = SHARED_PLAN + (1+2*len(PLAN_SPEC))*PAGE
JOURNAL_INODES = JOURNAL_FILES + 2
# Runtime receipt bound uses separate rounding for two variable streams,
# per-call shared metadata, old/new state, plan, hold and temp overhead.
RECEIPT_ALLOCATED = len(PLAN_SPEC)*((TOTAL+PAGE-1)//PAGE*PAGE+PAGE+SHARED_META) + 3*((FILE+PAGE-1)//PAGE*PAGE) + SHARED_META + 2*PAGE
RECEIPT_INODES = 30+2+4+3
OUTER_METADATA_FILES = 1463 - (2*397+2*10) - 212
OUTER_PUBLICATION_BOUND = (16*M - 2*len(PLAN_SPEC)*FILE + RAW_CAP + 8*M
                           + OUTER_METADATA_FILES*8*K + 128*K + 512*K + 4*K)
OUTER_WORK_ALLOCATED_BOUND = 2*32*M + (1463+1465)*(PAGE-1) + 4*PAGE
OUTER_WORK_INODE_BOUND = 1463+1465+4
FIXTURE = Path("compiler/meshc/tests/fixtures/context/bind_miner_first_route")


def qualified_authority():
    successor = AUTHORITY["qualified_successor"]
    audit = AUTHORITY["consumer_storage_audit"]
    require(successor is not None and audit is not None,
            "shared-relay-corrected-source-and-consumer-storage-unqualified")
    # The synthetic PASS is an observation, never activation. This exact
    # adapter is for v3 only; a packed/later ABI needs separate source review.
    require(set(successor) == {"commit","tree","run",*SOURCE_KEYS,
                               "actual_audit_sha256","consumer_source_review_sha256"}
            and all(successor[k] == AUDITED[k] for k in ("commit","tree","run",*SOURCE_KEYS))
            and all(re.fullmatch(r"[0-9a-f]{64}",successor[k]) for k in
                    ("actual_audit_sha256","consumer_source_review_sha256")), "shared-v3-pin")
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
    "journal_live": 256*K, "journal_inodes": 64,
    "journal_files": JOURNAL_FILES, "journal_logical_reserve": JOURNAL_LOGICAL,
    "journal_allocated_reserve": JOURNAL_ALLOCATED, "journal_inode_reserve": JOURNAL_INODES+1,
    "nested_receipts_allocated_reserve": RECEIPT_ALLOCATED,
    "nested_receipts_inode_reserve": RECEIPT_INODES,
    "outer_metadata_files": OUTER_METADATA_FILES,
    "outer_publication_bound": OUTER_PUBLICATION_BOUND,
    "outer_work_allocated_reserve": OUTER_WORK_ALLOCATED_BOUND,
    "outer_work_inode_reserve": OUTER_WORK_INODE_BOUND,
}


def check_source_files(root, pin):
    for path, key in zip(SOURCE_PATHS, SOURCE_KEYS):
        require(digest(bounded_read(root/path, 128*K)) == pin[key], "shared-source-bytes")


def load_api(root, pin):
    # No local implementation, no PATH lookup, no environment pin.
    check_source_files(root, pin)
    spec = importlib.util.spec_from_file_location("relay", root/SOURCE_PATHS[0])
    api = importlib.util.module_from_spec(spec)
    # outer_boundary imports the same already authenticated relay module.
    # No fallback to a PATH/sys.path-selected implementation.
    previous = sys.modules.get("relay")
    sys.modules["relay"] = api
    try:
        spec.loader.exec_module(api)
        outer_spec = importlib.util.spec_from_file_location("m17_shared_outer_boundary",root/SOURCE_PATHS[2])
        outer = importlib.util.module_from_spec(outer_spec)
        outer_spec.loader.exec_module(outer)
    finally:
        if previous is None:
            sys.modules.pop("relay",None)
        else:
            sys.modules["relay"] = previous
    api.outer_boundary = outer
    require((api.STREAM, api.COMMAND, api.LANE) ==
            (AUDITED["scope"]["stream"], AUDITED["scope"]["command"], AUDITED["scope"]["lane"])
            and api.META == SHARED_META and api.PLAN == SHARED_PLAN and api.REFUSED == 125
            and outer.MARKER == MARKER and callable(outer.OuterAuthority.validate_session)
            and callable(api.git_source_identity),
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


def git_source_digest(commit, tree):
    # Independent reconstruction of the common normative v1 representation.
    require(all(isinstance(v,str) and re.fullmatch(r"[0-9a-f]{40}",v) for v in (commit,tree)),
            "git-source-identity")
    return digest(b"bind.mesh.source.v1\0"+commit.encode("ascii")+b"\0"+tree.encode("ascii")+b"\0")


def provenance(source_record, toolchain_record, binary, *, common_api=None):
    commit, tree = source_record["commit"], source_record["tree"]
    source = git_source_digest(commit,tree)
    if common_api is not None:
        require(common_api.git_source_identity(commit,tree)==source, "common-source-digest")
    return {"synthetic":False,"source_commit":commit,"source_tree":tree,"source":source,
            "toolchain":digest(encode(toolchain_record, SHARED_META)),
            "source_record":source_record, "toolchain_record":toolchain_record, "binary":binary}


def pin_receipt(pin):
    # Full immutable source pin stays in relay-authority.json. Preserve the
    # exact commitment and reviewed source IDs without duplicating it inside
    # the 8 KiB consumer identity receipt.
    return {"commit":pin["commit"],"tree":pin["tree"],"run":pin["run"],
            "pin_sha256":digest(encode(pin,16*K))}


def storage_receipt(audit):
    return {"commit":audit["commit"],"run":audit["run"],"audit_sha256":audit["audit_sha256"],
            "profile_sha256":digest(encode(audit["profile"],16*K)),
            "pin_sha256":digest(encode(audit,16*K))}


def marker_bytes(plan_sha,label,state):
    return f"outer-attempt-v1\n{plan_sha}\n{label}\n{state}\n".encode()


def anchor_bytes(session,plan_sha,python,relay_path):
    return ("\n".join(("outer-authority-v1",session,plan_sha,python,relay_path,*sorted(PLAN_SPEC)))+"\n").encode()


def wrap_record(inner_raw,start,done):
    inner=json.loads(inner_raw)
    require(inner_raw==encode(inner,SHARED_META), "shared-record-canonical")
    require(len(start)<=MARKER and len(done)<=MARKER, "outer-marker-cap")
    return {"inner":inner,"inner_sha256":digest(inner_raw),
            "start":start.decode("ascii"),"done":done.decode("ascii")}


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
        self.journal_initial = diagnostic.relay_journal_fs.open()
        require(self.journal_initial["statvfs"]["available"] >= JOURNAL_ALLOCATED
                and self.journal_initial["statvfs"]["inodes_free"] >= JOURNAL_INODES+1
                and self.receipts_initial["statvfs"]["available"] >= RECEIPT_ALLOCATED
                and self.receipts_initial["statvfs"]["inodes_free"] >= RECEIPT_INODES,
                "relay-storage-reservation")
        self.frozen_root = diagnostic.relay_target_fs.path
        for path in SOURCE_PATHS:
            dest = self.frozen_root/path
            dest.parent.mkdir(parents=True,exist_ok=True)
            atom(dest,bounded_read(checkout/path,128*K),mode=0o444)
        for directory in (self.frozen_root/".audit",self.frozen_root/".audit/nested-relay",
                          self.frozen_root/".audit/diagnostic-containment"):
            directory.chmod(0o755)
        self.api = load_api(self.frozen_root, self.pin)
        require(digest(bounded_read(source_root/RUST_ADAPTER,128*K))==self.pin["outer_adapter_sha256"],
                "compiled-shared-outer-source")
        python = Path("/usr/bin/python3").resolve(strict=True)
        require(Path(sys.executable).resolve(strict=True)==python and python.stat().st_uid==0
                and not python.stat().st_mode & 0o022 and os.access(python,os.X_OK), "shared-python-identity")
        self.python = {"path":str(python),"version":platform.python_version(),
                       **self.api.hash_file(python,64*M)}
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
            "original_binary":self.original_identity,"test_binary_identity":self.test_identity,
            "outer_adapter_sha256":self.pin["outer_adapter_sha256"]}
        self.toolchain_record = {"rust":"1.99.0","llvm":"21.1.8",
            "llvm_archive_sha256":"b3b7f2801d15d50736acea3c73982994d025b01c2f035b91ae3b49d1b575732b",
            "receipts":{name:self.api.hash_file(diagnostic.raw/(name+".stdout"),2*M)["sha256"]
                        for name in ("rustc","cargo","llvm","prerequisites")}}
        p = provenance(self.source_record,self.toolchain_record,self.original_identity,common_api=self.api)
        raw = encode(p,SHARED_META)
        atom(self.frozen_root/"provenance.json",raw,mode=0o444)
        self.target={"path":str(self.frozen_root/"meshc"),"sha256":self.original_identity["sha256"],
            "source":p["source"],"toolchain":p["toolchain"],
            "provenance":str(self.frozen_root/"provenance.json"),"provenance_sha256":digest(raw)}
        self.target_frozen = diagnostic.relay_target_fs.readonly()
        require(self.api.target_identity({"target":self.target})["target"] == self.original_identity,
                "frozen-target")
        self.session = None
        self.authority = None

    def prepare(self, owner, temp):
        require(self.session is None and not any(self.proofs.iterdir()), "relay-prepare-once")
        owner_desc={"cgroup":"0::/"+owner.path.name,"mount_ns":os.readlink("/proc/self/ns/mnt"),
            "scratch_dev":self.d.proof_root.stat().st_dev,"target_dev":self.frozen_root.stat().st_dev,
            "receipt_dev":self.d.relay_receipt_fs.path.stat().st_dev}
        require(len({owner_desc["scratch_dev"],owner_desc["target_dev"],owner_desc["receipt_dev"],
                     self.d.relay_journal_fs.path.stat().st_dev})==4,"relay-device-separation")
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
        self.authority=self.api.outer_boundary.OuterAuthority(
            self.d.relay_journal_fs.path/"authority",self.session.root,self.session.sha,
            self.python["path"],str(self.frozen_root/SOURCE_PATHS[0]),PLAN_SPEC,
            writer=(self.d.uid,self.d.gid)).create()
        require(self.authority.anchor==anchor_bytes(str(self.session.root),self.session.sha,
                  self.python["path"],str(self.frozen_root/SOURCE_PATHS[0])), "outer-anchor-common")
        # Exact ready geometry and worst-case projection sizes before launch.
        for label,row in PLAN_SPEC.items():
            sample=record_shape(self.plan,label,{**identity,"project_sha256":row["project_sha256"]},
                {k:{"bytes":FILE,"sha256":"f"*64} for k in ("stdout","stderr")})
            encode(wrap_record(encode(sample,SHARED_META),self.authority.marker(label,"start"),
                               self.authority.marker(label,"done")),8*K)
        # All numeric final-state fields are conservatively bounded by their
        # capacity/inode maxima; identity encoding must fit before launch.
        sample_journal={"files":JOURNAL_FILES,"logical":JOURNAL_LOGICAL,
                        "allocated":JOURNAL_ALLOCATED,"inodes":JOURNAL_INODES}
        sample_outer={"anchor_sha256":digest(self.authority.anchor),"plan_sha256":self.session.sha,
            "authority_scope":"externally-owned","expected":len(PLAN_SPEC),"complete":len(PLAN_SPEC),
            "records":{"trip":digest(self.api.outer_boundary.CLEAR_TRIP),**{
                f"{label}.{state}":digest(self.authority.marker(label,state))
                for label in PLAN_SPEC for state in ("start","done")}}}
        sample_final={"outer":sample_outer,"inner_members":{f"{label}.{kind}":cap for label in PLAN_SPEC
                      for kind,cap in (("json",SHARED_META),("stdout",self.api.STREAM),("stderr",self.api.STREAM))}}
        encode(self.identity_record("f"*64,sample_final,self.authority.anchor,
               self.api.outer_boundary.CLEAR_TRIP,sample_journal,upper=True),8*K)
        return {"M17_NESTED_RELAY_REQUIRED":"1","M17_RELAY_PYTHON":self.python["path"],
            "M17_OUTER_AUTHORITY":str(self.authority.root),
            "M17_NESTED_RELAY":str(self.frozen_root/SOURCE_PATHS[0]),
            "M17_RELAY_SESSION":str(self.session.root),"M17_RELAY_PLAN_SHA":self.session.sha,
            "M17_RELAY_TARGET":self.target["path"],"M17_RELAY_BUILT_TARGET":str(self.companion),
            "M17_RELAY_PROJECTS":str(self.projects),"M17_RELAY_PROOFS":str(self.proofs)}

    def identity_record(self,state_sha,final,anchor,trip,journal,*,upper=False):
        def snap(mount):
            v=mount.snapshot()
            if upper:
                v=dict(v,allocated=mount.live,inodes_free=mount.inodes,available=mount.live)
            return v
        outer=final["outer"]
        return {"schema":1,"shared":pin_receipt(self.pin),"storage_audit":storage_receipt(self.storage_audit),
            "target":self.target,"binary":self.original_identity,
            "source_record":self.source_record,"toolchain_record":self.toolchain_record,
            "projects":str(self.projects),"proofs":str(self.proofs),"scratch":str(self.d.proof_root),
            "target_env":self.runtime_env,"owner":self.plan["owner"],"plan_sha256":self.session.sha,
            "state_sha256":state_sha,"shared_validated":True,"unexpected_proof_entries":0,
            "python":self.python,
            "outer":{"authority":str(self.authority.root),"session":str(self.session.root),
                     "anchor":anchor.decode("ascii"),"anchor_sha256":outer["anchor_sha256"],
                     "trip_hex":trip.hex(),"trip_sha256":outer["records"]["trip"],
                     "scope":outer["authority_scope"],"expected":outer["expected"],"complete":outer["complete"],
                     "finalization_sha256":digest(encode(final,64*K)),"journal":journal},
            "storage":{"target_initial":self.target_initial,"target_frozen_mount":self.d.relay_target_fs.identity,
                       "target_final":snap(self.d.relay_target_fs),
                       "receipts_initial":self.receipts_initial,"receipts_final":snap(self.d.relay_receipt_fs),
                       "journal_initial":self.journal_initial,"journal_final":snap(self.d.relay_journal_fs)}}

    def reconcile(self, companion, test_binary, revision, tree):
        require(self.authority is not None and self.session is not None and (companion,test_binary,revision,tree) ==
                (self.companion,self.test_binary,self.revision,self.tree), "relay-reconcile-identity")
        check_source_files(self.frozen_root,self.pin)
        require(self.api.hash_file(companion,BINARY_LIMIT)==self.original_identity
                and self.api.hash_file(test_binary,BINARY_LIMIT)==self.test_identity
                and self.api.hash_file(Path(self.python["path"]),64*M)=={k:self.python[k] for k in ("bytes","sha256")},
                "source-built-identity-after")
        require(not any(self.proofs.iterdir()), "nested-unexpected-proof-output")
        for row in PLAN_SPEC.values():
            require(self.api.project_digest(self.projects/row["project_id"])==row["project_sha256"],
                    "nested-project-after")
        # Shared authoritative finalization, OUTER before inner. The enclosing
        # cgroup is already empty/removed; no direct validate_inner bypass.
        expected={f"{label}.{kind}":cap for label in PLAN_SPEC
                  for kind,cap in (("json",SHARED_META),("stdout",self.api.STREAM),("stderr",self.api.STREAM))}
        final=self.authority.validate_session()
        require(final["inner_members"]==expected and final["outer"]["expected"]==final["outer"]["complete"]==len(PLAN_SPEC)
                and final["outer"]["authority_scope"]=="externally-owned","shared-finalization-inventory")
        anchor=bounded_read(self.authority.root/"anchor",SHARED_PLAN)
        records=self.authority.root/"records"
        trip=bounded_read(records/"trip",MARKER)
        require(trip==self.api.outer_boundary.CLEAR_TRIP
                and final["outer"]["records"]["trip"]==digest(trip)
                and final["outer"]["anchor_sha256"]==digest(anchor),"outer-finalization-trip")
        names={"trip"}|{f"{label}.{state}" for label in PLAN_SPEC for state in ("start","done")}
        inventory(records,names)
        require(set(final["outer"]["records"])==names and set(p.name for p in self.d.relay_journal_fs.path.iterdir())=={"authority"},
                "journal-closed-inventory")
        journal_files=[self.authority.root/"anchor",*[records/name for name in sorted(names)]]
        journal={"files":len(journal_files),"logical":sum(p.stat().st_size for p in journal_files),
                 "allocated":sum(p.stat().st_blocks*512 for p in journal_files),"inodes":len(journal_files)+2}
        jf=self.d.relay_journal_fs.snapshot(); ji=self.journal_initial["statvfs"]
        rf=self.d.relay_receipt_fs.snapshot();ri=self.receipts_initial["statvfs"]
        require(journal["files"]==JOURNAL_FILES and journal["logical"]<=JOURNAL_LOGICAL
                and journal["logical"]<=journal["allocated"]<=jf["allocated"]<=JOURNAL_ALLOCATED
                and ji["inodes_free"]-jf["inodes_free"]==journal["inodes"]==JOURNAL_INODES
                and rf["allocated"]<=RECEIPT_ALLOCATED
                and 0<=ri["inodes_free"]-rf["inodes_free"]<=RECEIPT_INODES,"relay-journal-receipt-accounting")
        plan_raw=bounded_read(self.session.root/"plan.json",FILE)
        state_raw=bounded_read(self.session.root/"state.json",FILE)
        require(digest(plan_raw)==self.session.sha==digest(encode(self.plan,FILE)), "shared-plan-after")
        identity=self.identity_record(digest(state_raw),final,anchor,trip,journal)
        # Keep the established 31 members. Journal pairs are embedded in
        # existing per-ID metadata; actual exact anchor/trip in identity.
        for label in PLAN_SPEC:
            inner=bounded_read(self.session.raw/f"{label}.json",SHARED_META)
            start=bounded_read(records/f"{label}.start",MARKER)
            done=bounded_read(records/f"{label}.done",MARKER)
            require(all(final["outer"]["records"][f"{label}.{phase}"]==digest(data)
                        for phase,data in (("start",start),("done",done))),"outer-marker-finalization")
            atom(self.d.raw/f"relay-{label}.json",encode(wrap_record(inner,start,done),8*K))
            for kind in ("stdout","stderr"):
                atom(self.d.raw/f"relay-{label}.{kind}",bounded_read(self.session.raw/f"{label}.{kind}",FILE))
        atom(self.d.raw/"relay-identity.json",encode(identity,8*K))
        verify_projection(self.d.raw,self.pin,self.storage_audit,revision,tree)
        self.proofs.rmdir()
        self.d.relay_journal_fs.close()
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
        "unexpected_proof_entries","storage","python","outer"} and info["schema"]==1 and info["shared"]==pin_receipt(pin)
        and info["storage_audit"]==storage_receipt(storage_audit) and info["shared_validated"] is True
        and info["unexpected_proof_entries"]==0, "relay-projection-identity")
    source=info["source_record"]; tools=info["toolchain_record"]; target=info["target"]
    require(source["commit"]==revision and source["tree"]==tree and source["composition"]==COMPOSITION
            and source["outer_adapter_sha256"]==pin["outer_adapter_sha256"]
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
                           "receipts_initial","receipts_final","journal_initial","journal_final"}, "relay-storage-inventory")
    ti,tf=storage["target_initial"],storage["target_final"]
    ri,rf=storage["receipts_initial"],storage["receipts_final"]
    ji,jf=storage["journal_initial"],storage["journal_final"]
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
    require(ji["file_limit"] is None and ji["logical_live_upper_bound"] is None
            and ji["mount"]["type"]=="tmpfs" and "noexec" in ji["mount"]["options"].split(",")
            and len({frozen["device"],ri["mount"]["device"],ji["mount"]["device"],
               f'{os.major(info["owner"]["scratch_dev"])}:{os.minor(info["owner"]["scratch_dev"])}'})==4,
            "relay-journal-mount-identity")
    for initial, final, live, inodes in (
        (ti["statvfs"],tf,STORAGE_PROFILE["target_live"],STORAGE_PROFILE["target_inodes"]),
        (ri["statvfs"],rf,STORAGE_PROFILE["nested_receipts_live"],STORAGE_PROFILE["nested_receipts_inodes"]),
        (ji["statvfs"],jf,STORAGE_PROFILE["journal_live"],STORAGE_PROFILE["journal_inodes"])):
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
    # Reconstruct the exact externally validated journal, not just the
    # inner complete state. Each marker is actual bytes projected into an
    # existing receipt; no extra top-level raw member or cap increase.
    boundary=info["outer"]; python=info["python"]
    require(set(python)=={"path","version","bytes","sha256"} and Path(python["path"]).is_absolute()
            and isinstance(python["version"],str) and 0<python["bytes"]<=64*M
            and re.fullmatch(r"[0-9a-f]{64}",python["sha256"]), "relay-python-identity")
    require(set(boundary)=={"authority","session","anchor","anchor_sha256","trip_hex","trip_sha256",
                            "scope","expected","complete","finalization_sha256","journal"}
            and boundary["scope"]=="externally-owned" and boundary["expected"]==boundary["complete"]==len(PLAN_SPEC),
            "relay-outer-authority")
    run=re.fullmatch(r"0::/bind-nested-relay-([1-9][0-9]{0,19})-derived-eq",info["owner"]["cgroup"])
    require(run is not None and boundary["authority"]==f"/run/bind-m17-derived-eq-journal-{run.group(1)}/authority"
            and boundary["session"]==str(base/"relay-receipts/session"),"relay-authority-path")
    anchor=anchor_bytes(boundary["session"],info["plan_sha256"],python["path"],
                        str(base/"relay-target"/SOURCE_PATHS[0]))
    trip=b"outer-clear-v1\n".ljust(MARKER,b"\0")
    require(boundary["anchor"].encode("ascii")==anchor and len(anchor)<=SHARED_PLAN
            and boundary["anchor_sha256"]==digest(anchor)
            and boundary["trip_hex"]==trip.hex() and boundary["trip_sha256"]==digest(trip),
            "relay-outer-anchor-trip")
    marker_hashes={"trip":digest(trip)}
    journal_logical=len(anchor)+len(trip)
    state={"schema":1,"fault":None,"rows":{}}
    actual_bytes=0
    for label,row in PLAN_SPEC.items():
        record_raw=bounded_read(raw/f"relay-{label}.json",8*K)
        wrapped=json.loads(record_raw)
        require(set(wrapped)=={"inner","inner_sha256","start","done"}
                and record_raw==encode(wrapped,8*K),"relay-outer-record-canonical")
        record=wrapped["inner"]
        for phase in ("start","done"):
            marker=marker_bytes(info["plan_sha256"],label,phase)
            require(wrapped[phase].encode("ascii")==marker and len(marker)<=MARKER,"relay-outer-marker")
            marker_hashes[f"{label}.{phase}"]=digest(marker)
            journal_logical+=len(marker)
        streams={k:bounded_read(raw/f"relay-{label}.{k}",FILE) for k in ("stdout","stderr")}
        sizes={k:{"bytes":len(v),"sha256":digest(v)} for k,v in streams.items()}
        identity={"target": info["binary"],"source":target["source"],"toolchain":target["toolchain"],
                  "provenance_sha256":target["provenance_sha256"],"project_sha256":row["project_sha256"]}
        expected=record_shape(plan,label,identity,sizes)
        require(record==expected and wrapped["inner_sha256"]==digest(encode(expected,SHARED_META)),
                "relay-projected-record")
        count=sum(map(len,streams.values()))
        require(count<=TOTAL,"relay-call-cap")
        actual_bytes+=count
        state["rows"][label]={"state":"complete","raw":count,"proof":0}
    require(actual_bytes<=RAW_CAP and digest(encode(state,FILE))==info["state_sha256"],
            "relay-ack-ledger-binding")
    final={"outer":{"anchor_sha256":digest(anchor),"plan_sha256":info["plan_sha256"],
                    "authority_scope":"externally-owned","expected":len(PLAN_SPEC),"complete":len(PLAN_SPEC),
                    "records":marker_hashes},
           "inner_members":{f"{label}.{kind}":cap for label in PLAN_SPEC
                  for kind,cap in (("json",SHARED_META),("stdout",AUDITED["scope"]["stream"]),
                                   ("stderr",AUDITED["scope"]["stream"]))}}
    require(digest(encode(final,64*K))==boundary["finalization_sha256"],"relay-external-finalization-binding")
    journal=boundary["journal"]
    require(set(journal)=={"files","logical","allocated","inodes"} and journal["files"]==JOURNAL_FILES
            and journal["logical"]==journal_logical<=JOURNAL_LOGICAL
            and journal_logical<=journal["allocated"]<=JOURNAL_ALLOCATED
            and journal["inodes"]==JOURNAL_INODES
            and ji["statvfs"]["inodes_free"]-jf["inodes_free"]==JOURNAL_INODES
            and journal["allocated"]<=jf["allocated"]<=JOURNAL_ALLOCATED
            and rf["allocated"]<=RECEIPT_ALLOCATED
            and 0<=ri["statvfs"]["inodes_free"]-rf["inodes_free"]<=RECEIPT_INODES,
            "relay-projected-journal-reservation")
