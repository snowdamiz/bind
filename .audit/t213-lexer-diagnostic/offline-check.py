"""Cheap offline source/receipt controls. No Linux mount, compiler or network."""
import ast, io, json, os, resource, subprocess, sys, tarfile, tempfile, time
from pathlib import Path
import containment as c
import runtime as r
import consumer as x

HERE=Path(__file__).resolve().parent
REPO=HERE.parents[1]
os.chdir(REPO)
for file in HERE.glob("*.py"):ast.parse(file.read_text())
for file,digest in x.HELPER_HASHES.items():
    assert c.digest((HERE/file).read_bytes())==digest
assert len(r.LAYOUTS)==15 and len(r.LAW_LAYOUTS)==13 and len(r.PROOF_COMMANDS)==26
assert len(r.COMMANDS)==len(set(r.COMMANDS)) and len(r.CAPS)==len(set(r.CAPS))
assert (26+2)*r.PROOF_RESERVATION<=r.PROOF_TOTAL
assert sum(v for k,v in r.CAPS.items() if not k.endswith((".stdout",".stderr",".raw")))<=r.META_TOTAL
assert r.RAW_TOTAL+r.PROOF_TOTAL+r.META_TOTAL+r.STATUS+r.MANIFEST<=r.UPLOAD
print("PASS exact reviewed helper hashes, source AST, scaled cap arithmetic and exact 15-layout ledger schema")

# Exact actual source scratch layouts; no target execution.
with tempfile.TemporaryDirectory() as t:
    base=Path(t).resolve()
    snapshots={k:base/k for k in ("reviewed","trusted")}
    manifests={"reviewed":x.snapshot(x.PARENT,snapshots["reviewed"],x.PARENT_PACKAGES),
               "trusted":x.snapshot(x.BASE,snapshots["trusted"],x.BASE_PACKAGES)}
    assert manifests["trusted"]=={p:v for p,v in manifests["reviewed"].items() if not p.startswith("lib/parser/law-candidates-t213/")}
    draft=json.loads((snapshots["reviewed"]/x.OWNER/x.DRAFT/"manifest.json").read_text())
    cases=x.make_cases(draft,manifests["reviewed"],manifests["trusted"])
    assert tuple(a["label"] for a in cases)==r.LAYOUTS
    for case in cases:
        tree,project,manifest,changed,removed=x.project_copy(base,None,case["label"],case,snapshots,manifests)
        assert (project/"../record").resolve()==(tree/x.DEPENDENCY).resolve()
        x.intact(tree,manifest,changed,removed)
print("PASS exact 10 draft + 3 pending + 2 ordinary source/dependency copies")

# Scaled inherited nested file bound on the local kernel. Does not
# demonstrate hosted tmpfs/cgroup; that remains an actual runtime guard.
with tempfile.TemporaryDirectory() as t:
    root=Path(t).resolve()
    env={**os.environ,**{k:str(root) for k in ("TMPDIR","TMP","TEMP","HOME")}}
    for mode,rc in (("exact",0),("out",42),("err",42)):
        for p in root.iterdir():p.unlink()
        child=subprocess.Popen([sys.executable,"-I","-B",str(HERE/"scaled-fixture.py"),"nested",mode],
                               cwd=root,env=env,stdout=subprocess.PIPE,stderr=subprocess.PIPE,
                               preexec_fn=lambda:resource.setrlimit(resource.RLIMIT_FSIZE,(r.FILE,r.FILE)))
        lane=c.Budget(2*r.FILE)
        reason,streams=c.collect([child],lane,2*r.FILE,8)
        assert child.wait(timeout=2)==rc and reason=="exit"
        assert streams=={(0,"stdout"):b"o"*r.FILE,(0,"stderr"):b"e"*r.FILE}
        assert sorted(p.stat().st_size for p in root.iterdir())==[r.FILE]*3
        child.stdout.close();child.stderr.close()
print("PASS scaled local nested stdin/stdout/stderr hard per-file exact and EFBIG controls (not hosted volume/cgroup)")

for fd in (1,2):
    child=subprocess.Popen([sys.executable,"-I","-B",str(HERE/"scaled-fixture.py"),"direct",str(fd)],
                            stdout=subprocess.PIPE,stderr=subprocess.PIPE)
    lane=c.Budget(2*r.FILE)
    try:
        reason,streams=c.collect([child],lane,2*r.FILE,4)
        assert reason=="stream-limit" and lane.used==r.STREAM
        assert streams[(0,"stdout" if fd==1 else "stderr")]==b"x"*r.STREAM
    finally:
        if child.poll() is None:child.kill()
        child.wait();child.stdout.close();child.stderr.close()
print("PASS audited selector scaled direct exact-prefix overflow (local stand-ins only)")

# Exact scaled API/version and cumulative raw boundaries, using only
# bounded synthetic pipes (pre-reservation exercises the cumulative edge
# without creating a 96 MiB fixture).
def pipe_boundary(cap,count,lane,expected,kept):
    previous=c.STREAM
    c.STREAM=cap
    child=subprocess.Popen([sys.executable,"-I","-B","-c",
                            "import sys;sys.stdout.buffer.write(b'x'*int(sys.argv[1]))",str(count)],
                           stdout=subprocess.PIPE,stderr=subprocess.PIPE)
    try:
        reason,streams=c.collect([child],lane,2*cap,4)
        assert reason==expected and streams[(0,"stdout")]==b"x"*kept
    finally:
        if child.poll() is None:child.kill()
        child.wait();child.stdout.close();child.stderr.close()
        c.STREAM=previous
for cap in (4096,r.STREAM):
    pipe_boundary(cap,cap,c.Budget(r.RAW_TOTAL),"exit",cap)
    pipe_boundary(cap,cap+1,c.Budget(r.RAW_TOTAL),"stream-limit",cap)
lane=c.Budget(r.RAW_TOTAL);lane.reserve(r.RAW_TOTAL-1)
pipe_boundary(r.STREAM,2,lane,"lane-total-limit",1)
assert lane.used==r.RAW_TOTAL
proof=c.Budget(r.PROOF_TOTAL)
for i in range(r.PROOF_TOTAL//r.PROOF_RESERVATION):proof.reserve(r.PROOF_RESERVATION)
try:proof.reserve(r.PROOF_RESERVATION)
except c.Refusal as exc:assert str(exc)=="cumulative-limit"
else:raise AssertionError("proof reservation exceeded cumulative cap")
print("PASS exact scaled version/API pipe boundaries, cumulative raw and proof reservation refusal")


def new_ledger(root):
    (root/"failure").mkdir()
    (root/"failure/status.json").write_text('{"status":"hold","qualification":false}')
    return r.Ledger(root,{"GITHUB_SHA":"a"*40,"GITHUB_RUN_ID":"123"})

# Metadata member cap before extraction/copy; real oversized predecessor
# witness was 193 MiB. Test the exact new 64 KiB+1 header boundary.
with tempfile.TemporaryDirectory() as t:
    root=Path(t).resolve();ledger=new_ledger(root)
    temp=root/"input";temp.mkdir()
    arcdir=temp/"t213-r2-toolchain-artifact";arcdir.mkdir()
    archive=arcdir/"synthetic.tar.gz"
    with tarfile.open(archive,"w:gz") as tar:
        item=tarfile.TarInfo("build-toolchain.txt");item.size=64*r.K+1
        tar.addfile(item,io.BytesIO(b"x"*item.size))
    ident=dict(artifact_name=archive.name,artifact_bytes=archive.stat().st_size,artifact_digest="sha256:"+x.sha(archive))
    scratch=root/"input-extracted";scratch.mkdir()
    try:x.unpack_toolchain(temp,scratch,ledger,ident)
    except c.Refusal as exc:assert str(exc)=="toolchain-member-limit"
    else:raise AssertionError("metadata overflow admitted")
    assert not (scratch/"toolchain/build-toolchain.txt").exists() and not (ledger.raw/"toolchain-build-toolchain.txt").exists()
print("PASS authenticated-archive header overflow refused before metadata extraction/copy")

with tempfile.TemporaryDirectory() as t:
    root=Path(t).resolve();ledger=new_ledger(root)
    ledger.begin(r.PREFLIGHT[0])
    ledger.started(r.PREFLIGHT[0])
    # Failure receipt independent of ordinary raw files and not sealable.
    ledger.failed(r.PREFLIGHT[0],"PermissionError","unverified",detail={"fixture":"injected-owner-cleanup"})
    marker=json.loads((root/"failure/status.json").read_text())
    assert marker["first_failure"]["reason"]=="PermissionError" and marker["rows"][r.PREFLIGHT[0]]["state"]=="failed"
    try:ledger.seal(lambda rows:None)
    except c.Refusal as exc:assert str(exc)=="incomplete-ledger"
    else:raise AssertionError("incomplete seal")
    assert not (root/"sealed").exists()
print("PASS failed/missing receipt and teardown failure marker cannot seal")

# Synthetic complete ledger fixture, not actual command evidence. Exercise
# consumer's flat exact inventory, no proof budget refund and atomic publish.
def fill(ledger):
    for label in r.COMMANDS:
        if label in r.PREFLIGHT or label in r.API or label in r.VERSIONS:
            ledger.begin(label);ledger.started(label)
            if label in ("scaled-proof-dense","scaled-proof-sparse"):
                ledger.proof_budget.reserve(r.PROOF_RESERVATION)
            ledger.complete(label,{"cleanup":"verified","synthetic_fixture":True},{"stdout":b"","stderr":b""})
        else:ledger.skip(label,"not-applicable")
    for name in set(r.METADATA)-{"ledger.json"}:ledger.put(name,b"{}")
with tempfile.TemporaryDirectory() as t:
    root=Path(t).resolve();ledger=new_ledger(root);fill(ledger)
    original=c.atom
    def fail_stage(path,data,mode=None):
        if path.parent.name=="staging":raise PermissionError("synthetic staging interruption")
        return original(path,data,mode)
    c.atom=fail_stage
    try:
        try:ledger.seal(lambda rows:None)
        except PermissionError:pass
        else:raise AssertionError("interrupted seal succeeded")
    finally:c.atom=original
    assert not (root/"sealed").exists() and (root/"failure/status.json").exists()
with tempfile.TemporaryDirectory() as t:
    root=Path(t).resolve();ledger=new_ledger(root);fill(ledger);ledger.seal(lambda rows:None)
    sealed=root/"sealed"
    assert {p.name for p in sealed.iterdir()}==set(r.CAPS)|{"status.json","manifest.json"}
    manifest=json.loads((sealed/"manifest.json").read_text())
    assert all(c.digest((sealed/name).read_bytes())==meta["sha256"] for name,meta in manifest["files"].items())
    assert sum(p.stat().st_size for p in sealed.iterdir())<=r.UPLOAD
    assert json.loads((sealed/"status.json").read_text())["qualification"] is False
print("PASS full flat synthetic ledger/checksum seal and interrupted pre-publication refusal")
print("No hosted/Linux kernel scale proof, actual Mesh, compiler, law or qualification. Runtime scaled preflight is mandatory.")
