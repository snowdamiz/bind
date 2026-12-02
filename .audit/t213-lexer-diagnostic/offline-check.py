"""Cheap offline source/receipt controls. No Linux mount, compiler or network."""
import ast, io, json, os, resource, subprocess, sys, tarfile, tempfile, time
from pathlib import Path
import containment as c
import runtime as r
import consumer as x

def check_bearer_boundary():
    import api_reader as api
    import http.client
    from unittest.mock import patch

    endpoint="repos/"+api.REPO+"/actions/runs/123"
    argv=["api_reader.py","run",endpoint,"123"]

    class Response(io.BytesIO):
        status,version,chunked,length=200,11,False,2

        def __init__(self):
            super().__init__(b"{}")
            self.headers=http.client.HTTPMessage()
            self.headers["Content-Type"]="application/json"
            self.headers["Content-Length"]="2"

    def invoke(token):
        stdout=io.BytesIO()
        stderr=io.StringIO()
        with patch.dict(os.environ,{"T213_API_TOKEN":token},clear=True), \
                patch.object(sys,"argv",argv), \
                patch.object(sys,"stdout",io.TextIOWrapper(stdout,encoding="utf-8")), \
                patch.object(sys,"stderr",stderr), \
                patch.object(http.client,"HTTPSConnection") as transport:
            conn=transport.return_value
            conn.getresponse.return_value=Response()
            status=api.main()
            assert "T213_API_TOKEN" not in os.environ
            result=(status,stdout.getvalue(),stderr.getvalue())
            if status==0:
                transport.assert_called_once()
                host,port=transport.call_args.args
                assert (host,port)==(api.HOST,443)
                assert transport.call_args.kwargs["context"].check_hostname
                conn.request.assert_called_once()
                method,path=conn.request.call_args.args
                assert (method,path)==("GET","/"+endpoint)
                assert conn.request.call_args.kwargs["headers"]["Authorization"]=="Bearer "+token
                conn.close.assert_called_once()
            else:
                transport.assert_not_called()
            return result

    # Opaque synthetic values only; no provider prefix, secret or network.
    accepted=("synthetic-token","synthetic.opaque","synthetic~opaque",
              "synthetic+opaque/part==","synthetic_opaque","x","x"*4096)
    for token in accepted:
        assert invoke(token)==(0,b"{}",""),"valid opaque bearer refused"
    refused=("","x"*4097," ","synthetic space","synthetic\tvalue",
             "synthetic\nvalue","synthetic\rvalue","synthetic\x7fvalue",
             "synthetic\x1fvalue","syntheticé","synthetic=value","=",'"synthetic"')
    for token in refused:
        assert invoke(token)==(1,b"","api-token\n"),"invalid opaque bearer admitted"
    # NUL cannot occur in an OS environment; test the actual fetch boundary.
    with patch.object(http.client,"HTTPSConnection") as transport:
        try:api.fetch("run",endpoint,"123","synthetic\x00value")
        except api.Refusal as exc:assert str(exc)=="api-token"
        else:raise AssertionError("NUL admitted")
        transport.assert_not_called()
    # Exercise the unchanged supervisor-to-child environment route with a
    # fake runner; the subprocess itself is replaced by the parser above.
    from types import SimpleNamespace
    token="synthetic.opaque+value=="
    runner=SimpleNamespace(base=Path("/offline"),ledger=SimpleNamespace(raw=Path("/offline/raw")))

    def observe(owner,label,argv,cwd,seconds,env,*,validate):
        assert owner is runner and label=="api-run" and cwd==runner.base and seconds==30
        assert argv[:3]==["/usr/bin/python3","-I","-B"]
        assert argv[3]==Path(x.SOURCE_DIR).resolve()/"api_reader.py"
        assert argv[4:]==["run",endpoint,"123"] and env=={"T213_API_TOKEN":token}
        status,body,err=invoke(env["T213_API_TOKEN"])
        meta={"returncode":status}
        observed=validate(meta,{"stdout":body,"stderr":err.encode()},[])
        assert observed=={"status":"bounded-api-response","sha256":x.digest(body)}
        return observed,meta,[]

    with patch.object(x,"observed_command",side_effect=observe), \
            patch.object(c,"bounded_read",return_value=b"{}"):
        assert x.api_client(runner,{"GITHUB_RUN_ID":"123"},token)("run",endpoint)=={}
    print("PASS real API child bearer boundary: 7 accepted, 14 refused; synthetic supervisor env route; no network or secret")


check_bearer_boundary()
if sys.argv[1:]==["--bearer-only"]:
    sys.exit(0)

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

# Real production API response parser on offline synthetic HTTP wire
# bytes; no socket connect, token or GitHub API access.
import api_reader as api
import http.client
from unittest.mock import patch

class TrackingRaw(io.BytesIO):
    def __init__(self, raw):
        super().__init__(raw)
        self.total, self.largest = 0,0
    def read(self, n=-1):
        assert 0<=n<=api.CHUNK
        value=super().read(n)
        self.total+=len(value);self.largest=max(self.largest,n)
        return value

class WireSock:
    def __init__(self, raw):
        self.data=raw
        self.raw=None
    def makefile(self, mode, buffering=-1):
        if buffering==0:
            self.raw=TrackingRaw(self.data)
            return self.raw
        return io.BytesIO(self.data)  # superclass discarded before read
    def settimeout(self, seconds):assert 0<seconds<=5

def wire_response(raw):
    sock=WireSock(raw)
    response=api.BoundedResponse(sock,deadline=time.monotonic()+30,method="GET")
    response.begin()
    return sock,response

def refuse(code,action):
    try:action()
    except api.Refusal as exc:assert str(exc)==code,(code,str(exc))
    else:raise AssertionError("API refusal missing: "+code)

base=b"HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n"
def fixed(n, actual=None, extra=b""):
    header=base+b"Content-Length: "+str(n).encode()+b"\r\n"+extra+b"\r\n"
    return header,header+b"a"*(n if actual is None else actual)
def chunked(n):
    header=base+b"Transfer-Encoding: chunked\r\n\r\n"
    framing=f"{n:x}\r\n".encode()
    return header+framing+b"a"*n+b"\r\n0\r\n\r\n",len(header)+len(framing)

header,raw=fixed(api.BODY)
sock,response=wire_response(raw)
assert api.stream_body(response)==b"a"*api.BODY
assert sock.raw.total==len(header)+api.BODY and sock.raw.largest<=4096
header,raw=fixed(api.BODY+1)
sock,response=wire_response(raw)
refuse("api-body-limit",lambda:api.stream_body(response))
assert sock.raw.total==len(header), "oversize fixed body read before refusal"
response.close()
for n in (api.BODY,api.BODY+1):
    raw,prefix=chunked(n)
    sock,response=wire_response(raw)
    if n==api.BODY:
        assert api.stream_body(response)==b"a"*n and sock.raw.total==len(raw)
    else:
        refuse("api-body-limit",lambda:api.stream_body(response))
        assert sock.raw.total==prefix+api.BODY+1
    assert sock.raw.largest<=4096
    response.close()
_,raw=fixed(100,actual=99)
sock,response=wire_response(raw)
refuse("api-truncated-body",lambda:api.stream_body(response))
response.close()
_,raw=fixed(0,extra=b"Content-Length: 0\r\n")
sock,response=wire_response(raw)
refuse("api-duplicate-header",lambda:api.stream_body(response))
response.close()
large=base+b"X-A: "+b"a"*40000+b"\r\nX-B: "+b"b"*40000+b"\r\nContent-Length: 0\r\n\r\n"
sock=WireSock(large)
response=api.BoundedResponse(sock,deadline=time.monotonic()+30,method="GET")
refuse("api-framing-limit",response.begin)
assert sock.raw.total==api.CONTROL
response.close()
wire=api.BoundedWire(io.BytesIO(b"x"),WireSock(b""),time.monotonic()-1)
refuse("api-deadline",lambda:wire.read(1))
refuse("api-unbounded-read",lambda:wire.read(-1))

# The real fetch function must refuse wrong endpoints before creating a
# connection; on a synthetic redirect, exactly one TLS-host GET occurs.
class FakeHTTPS:
    requests=[]
    def __init__(self,host,port,timeout,context):
        assert (host,port,timeout)==(api.HOST,443,5)
        assert context.check_hostname and context.verify_mode!=0
    def request(self,method,path,headers):
        self.requests.append((method,path,headers))
    def getresponse(self):
        raw=b"HTTP/1.1 302 Found\r\nLocation: https://wrong.invalid/\r\nContent-Type: application/json\r\nContent-Length: 0\r\n\r\n"
        return wire_response(raw)[1]
    def close(self):pass
endpoint="repos/"+api.REPO+"/actions/runs/123"
with patch.object(http.client,"HTTPSConnection",FakeHTTPS):
    refuse("api-endpoint",lambda:api.fetch("run","https://wrong.invalid/","123","synthetic-token"))
    assert not FakeHTTPS.requests
    refuse("api-status",lambda:api.fetch("run",endpoint,"123","synthetic-token"))
    assert len(FakeHTTPS.requests)==1
    method,path,headers=FakeHTTPS.requests[0]
    assert (method,path)==("GET","/"+endpoint)
    assert headers["Authorization"]=="Bearer synthetic-token" and headers["Accept-Encoding"]=="identity"
print("PASS real bounded response reader: exact and overflow Content-Length/chunked, truncation, header cap, deadline and redirect/host refusal (offline wire)")

# Separate early seal: no actual kernel/producer execution. Synthetic
# receipts use the exact early terminal schema; no general consumer seal.
def fill_early(ledger, omit=None):
    for label in r.PREPRODUCER_COMMANDS:
        if label==omit:continue
        ledger.begin(label);ledger.started(label)
        if label in ("scaled-proof-dense","scaled-proof-sparse"):
            ledger.proof_budget.reserve(r.PROOF_RESERVATION)
        ledger.complete(label,{"cleanup":"verified","synthetic_fixture":True},{"stdout":b"","stderr":b""})
    for name in ("identity.json","dispatch-scope.json"):ledger.put(name,b"{}")

with tempfile.TemporaryDirectory() as t:
    root=Path(t).resolve();ledger=new_ledger(root)
    fill_early(ledger,omit=r.PREPRODUCER_COMMANDS[-1])
    try:r.seal_preproducer(ledger)
    except c.Refusal as exc:assert str(exc)=="preflight-missing-command"
    else:raise AssertionError("missing early API command admitted")
    assert not (root/"preflight-sealed").exists() and (root/"failure/status.json").exists()

with tempfile.TemporaryDirectory() as t:
    root=Path(t).resolve();ledger=new_ledger(root);fill_early(ledger)
    fake_kernel=root/"synthetic-cgroup";fake_kernel.mkdir()
    with patch.object(r.p,"CGROOT",fake_kernel), patch.object(r.p,"mount_at",lambda path:None):
        r.seal_preproducer(ledger)
    sealed=root/"preflight-sealed"
    assert len(list(sealed.iterdir()))==58
    assert {f.name for f in sealed.iterdir()}==r.PREPRODUCER_MEMBERS|{"status.json","manifest.json"}
    status=json.loads((sealed/"status.json").read_bytes())
    marker=json.loads(ledger.marker.read_bytes())
    assert set(status["rows"])==set(r.PREPRODUCER_COMMANDS) and status["consumer_qualification"] is False
    assert marker["status"]=="hold" and marker["pre_producer_manifest_sha256"]==c.digest((sealed/"manifest.json").read_bytes())
    assert not (root/"sealed").exists()
print("PASS separate synthetic 18-command/58-member pre-producer seal, missing receipt refusal, linked independent HOLD marker")

# Exercise actual HTTPConnection response ownership/connection-close on
# a local socketpair, not a network service. The body remains readable
# under deadline after HTTPConnection releases its socket reference.
import socket
client,peer=socket.socketpair()
connection=http.client.HTTPConnection("offline.invalid",timeout=1)
connection.sock=client
connection.response_class=lambda sock,**kwargs:api.BoundedResponse(sock,deadline=time.monotonic()+3,**kwargs)
try:
    connection.request("GET","/offline",headers={"Connection":"close"})
    assert peer.recv(4096).startswith(b"GET /offline HTTP/1.1")
    _,response_bytes=fixed(3,extra=b"Connection: close\r\n")
    peer.sendall(response_bytes)
    with connection.getresponse() as response:
        assert api.stream_body(response)==b"aaa"
finally:
    connection.close();client.close();peer.close()
print("PASS real HTTPConnection local socketpair response lifecycle")

# The exact protected-review failure must be rejected by the same
# committed workflow identity guard, not merely a simulated schedule.
original=x.git("show",x.PARENT+":"+x.WORKFLOW)
failed=x.git("show",x.PREVIOUS_DIAGNOSTIC+":"+x.WORKFLOW)
old_scope=x.git("show",x.DIAGNOSTIC_PARENT+":"+x.WORKFLOW)
current=Path(x.WORKFLOW).read_bytes()
x.workflow_contract(original,current)
for invalid in (failed,old_scope,current.replace(x.PRODUCER_GATE,b"",1),
                current.replace(b"needs: diagnostic-preflight",b"needs: []",1),
                current.replace(b"    if: ${{ success() && needs.diagnostic-preflight.result",b"    if: ${{ always() && needs.diagnostic-preflight.result",1)):
    assert invalid!=current
    try:x.workflow_contract(original,invalid)
    except AssertionError:pass
    else:raise AssertionError("producer-before-preflight path admitted")
print("PASS exact 4e59ef5f producer-first negative, fe6a241 old scope and missing/always dependency mutations refused; original producer body exact")
