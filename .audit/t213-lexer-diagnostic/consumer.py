"""Exact T2.1.3 diagnostic: source/receipt routing only, qualification false."""
import hashlib, json, os, platform, re, shutil, signal, subprocess, sys, tarfile, time, tomllib
from pathlib import Path
from urllib.parse import quote, urlencode
import containment as c
import preflight as p
import runtime as r
import api_reader as api_wire

OWNER = Path("lib/parser")
DEPENDENCY = Path("lib/record")
DRAFT = "law-candidates-t213"
PENDING = "laws-pending"
PARENT = "9863a4b1356405295281b54eaefc246dfb7bf973"
PARENT_TREE = "d74a8a3105e1da72b48f61e87daa480cd72ef062"
BASE = "2808d0af50f51790d4e0a0f396e3d0a66fbff27a"
BASE_TREE = "2afa708641fa40d34fd66f8f90e179fd38fabf14"
PIN = "ebd49fece6a0d000604eb2c4c7e4b1b20c587469"
BRANCH = api_wire.BRANCH
DIAGNOSTIC_PARENT = "fe6a241670c60274a5c8e4dd2c076459a3fe5a1e"
DIAGNOSTIC_PARENT_TREE = "e83db3b46b5ab62b1e35b617ac36c6bd314175d7"
PREVIOUS_DIAGNOSTIC = "4e59ef5faba23db6d80dec58ec354c2d1f6de6ca"
PREVIOUS_DIAGNOSTIC_TREE = "c22657f060dc71f49b68cae6ef80dab4217cdd21"
PREFLIGHT_JOB = "diagnostic-preflight"
PRODUCER_GATE = b"    needs: diagnostic-preflight\n    if: ${{ success() && needs.diagnostic-preflight.result == 'success' && needs.diagnostic-preflight.outputs.admitted == github.sha && needs.diagnostic-preflight.outputs.run_id == github.run_id && needs.diagnostic-preflight.outputs.artifact_id != '' && needs.diagnostic-preflight.outputs.artifact_digest != '' && needs.diagnostic-preflight.outputs.marker_id != '' && needs.diagnostic-preflight.outputs.marker_digest != '' && github.repository == 'snowdamiz/bind' && github.workflow_ref == 'snowdamiz/bind/.github/workflows/mesh-toolchain.yml@refs/heads/diagnostic/t213-lexer-laws-r4-fe6a241-d1366108' && github.event_name == 'workflow_dispatch' && github.run_attempt == 1 && github.ref == 'refs/heads/diagnostic/t213-lexer-laws-r4-fe6a241-d1366108' }}\n"
WORKFLOW = ".github/workflows/mesh-toolchain.yml"
WORKFLOW_SHA = "627cc8621233ffc71828330b26073be7f91f65ebb43608aae26f64327c8a8ba3"
JOB = "t213-lexer-laws-diagnostic"
REPO = "snowdamiz/bind"
REPO_ID = 1473591843
PARENT_PACKAGES = {"lib/parser": "994e28e4e806646fcca638e02ac72411dcd1305a",
                   "lib/record": "d19b2920e83f425befaecb81d7323f1675fbb32c"}
BASE_PACKAGES = {"lib/parser": "03f32f0fa05f638176f78a593b7cf4958c2d8ec1",
                 "lib/record": PARENT_PACKAGES["lib/record"]}
DRAFT_TREE = "2364b67e3fb640bce2e20f901f72a5252ebfc2c7"
DRAFT_MANIFEST_SHA = "b779f642c5e5a0fac58d171bfd8ceb66c8f17a3271f0ff2442b6412f38574145"
SHA40 = re.compile(r"[0-9a-f]{40}")
SHA64 = re.compile(r"[0-9a-f]{64}")
Z3_ARCHIVE = "z3-4.15.7-x64-glibc-2.39.zip"
LEAN_ARCHIVE = "lean-4.36.0-linux.tar.zst"
Z3_SHA = "4436ab6381f0b9c68075a267ab13a5f3ad25f7c25f7626dec959c76805c9f2cb"
LEAN_SHA = "2b7ab1ed8b92d2e6abfaf41344823b510064dbc9c0260cac73eb496ab2dea6eb"


def digest(raw):
    return hashlib.sha256(raw).hexdigest()


def sha(path):
    with path.open("rb") as stream:
        return hashlib.file_digest(stream, "sha256").hexdigest()


def unique_object(raw):
    def unique(pairs):
        obj = {}
        for k, v in pairs:
            if k in obj:
                raise ValueError("duplicate JSON key: " + k)
            obj[k] = v
        return obj
    def invalid(value):
        raise ValueError("invalid JSON constant " + value)
    value = json.loads(raw, object_pairs_hook=unique, parse_constant=invalid)
    assert isinstance(value, dict)
    return value


def git(*args):
    return subprocess.check_output(["/usr/bin/git", "-c", "safe.directory="+str(Path.cwd()), "--no-replace-objects", *map(str, args)], timeout=15)


def g(*args):
    return git(*args).decode("utf-8").strip()


def snapshot(ref, directory, trees):
    directory.mkdir()
    manifest, total = {}, 0
    for row in git("ls-tree", "-r", "-z", "--full-tree", ref, OWNER, DEPENDENCY).split(b"\0"):
        if not row:
            continue
        header, raw = row.split(b"\t", 1)
        mode, kind, oid = header.decode("ascii").split()
        path = raw.decode("utf-8")
        assert path.startswith(("lib/parser/", "lib/record/")) and not Path(path).is_absolute()
        assert all(x not in ("", ".", "..", ".git") for x in path.split("/"))
        assert "\\" not in path and ":" not in path
        assert mode == "100644" and kind == "blob" and SHA40.fullmatch(oid)
        assert path not in manifest and len(manifest) < 100
        size = int(g("cat-file", "-s", oid))
        assert 0 <= size <= 2 * 1024 * 1024 and total + size <= 4 * 1024 * 1024
        blob = git("cat-file", "blob", oid)
        assert len(blob) == size
        total += size
        dest = directory / path
        dest.parent.mkdir(parents=True, exist_ok=True)
        dest.write_bytes(blob)
        manifest[path] = dict(blob=oid, sha256=digest(blob), bytes=size)
    for path, oid in trees.items():
        assert g("rev-parse", ref + ":" + path) == oid
    parser = tomllib.loads((directory / OWNER / "mesh.toml").read_text())
    record = tomllib.loads((directory / DEPENDENCY / "mesh.toml").read_text())
    assert parser["package"] == {"name": "bind-parser", "version": "0.1.0"}
    assert parser["dependencies"] == {"bind-record": {"path": "../record"}}
    assert parser["verify"] == {"law_roots": ["laws"]}
    assert (directory / OWNER / parser["dependencies"]["bind-record"]["path"]).resolve() == (directory / DEPENDENCY).resolve()
    assert record["package"] == {"name": "bind-record", "version": "0.1.0"} and not record.get("dependencies")
    consumer = tomllib.loads((directory / OWNER / "tests/consumer/mesh.toml").read_text())
    assert consumer["dependencies"] == {"bind-parser": {"path": "../.."}}
    return manifest


def make_cases(draft, parent_manifest, base_manifest):
    # Expectations are exact signatures from production declarations, not
    # expected verifier outcomes or invented requirement digests.
    signatures = {
        "scalar_end": "(ScanInput, Int, ParserHoleClass, Int) -> Int",
        "uuid_end": "(ScanInput, Int) -> Int",
        "hex_end": "(ScanInput, Int, Int) -> Int",
        "ip_hole_end": "(ScanInput, Int, Int) -> Int",
        "time_hole_end": "(ScanInput, Int) -> Int",
        "quoted_end": "(ScanInput, Int, Int) -> Int",
        "quoted_value": "(ScanInput, Int, Int, Int) -> Result<String, String>",
        "json_end": "(ScanInput, Int, Int) -> Int",
        "find_literal": "(ScanInput, Int, String, Int, Int) -> Result<Int, String>",
        "text_capture": "(ScanInput, Int, Int) -> Result<(Int, ParserCapture), String>",
    }
    cases = []
    def add(label, snapshot_name, root, file, module, function, arity, signature, access, declaration, item):
        cases.append(dict(label=label, snapshot=snapshot_name, root=root, file=file, source=item,
                          access=access, declaration=declaration,
                          target=dict(package="bind-parser", module=module, function=function, arity=arity, signature=signature)))
    assert len(draft["classes"]) == 9
    assert draft["status"] == "source-only_unclassified"
    for entry in draft["classes"]:
        for spec in entry["targets"]:
            target, arity = spec["target"].rsplit("/", 1)
            module, function = target.rsplit(".", 1)
            file = DRAFT + "/" + spec["file"]
            item = parent_manifest[str(OWNER / file)]
            assert item["sha256"] == spec["sha256"] and spec["classification"] == "not_run"
            add("draft-" + function, "reviewed", DRAFT, file, module, function, int(arity),
                signatures[function], spec["visibility"], str(Path(spec["production_source"]).relative_to(OWNER)), item)
    assert len(cases) == 10 and {x["target"]["function"] for x in cases} == set(signatures)
    for function, module, arity, signature, access, declaration in (
        ("number_end", "ParserRuntime.Cursor", 4, "(ScanInput, Int, Int, Bool) -> Int", "public", "parser_runtime/cursor.mpl"),
        ("seconds_milliseconds", "ParserRuntime.Value", 1, "(String) -> Result<Int, String>", "public", "parser_runtime/value.mpl"),
        ("unix_integer", "ParserRuntime.Transform", 1, "(FieldValue) -> Result<Int, String>", "private", "parser_runtime/transform.mpl"),
    ):
        file = PENDING + "/" + function + ".law"
        item = base_manifest[str(OWNER / file)]
        old = draft["existing_pending_source_hashes"][str(OWNER / file)]
        assert item["blob"] == old["git_blob"] and item["sha256"] == old["sha256"]
        add("control-" + function, "trusted", PENDING, file, module, function, arity, signature, access, declaration, item)
    assert len(cases) == 13
    for name in ("reviewed", "trusted"):
        cases.append(dict(label=name + "-ordinary-root", snapshot=name, root="laws", file=None))
    for root, manifest in ((DRAFT, parent_manifest), (PENDING, base_manifest)):
        expected = {str(OWNER / c["file"]) for c in cases if c["root"] == root}
        actual = {p for p in manifest if p.startswith(str(OWNER / root) + "/") and p.endswith(".law")}
        assert actual == expected
    return cases


def intact(tree, manifest, changed, removed):
    nodes = []
    for p in tree.rglob("*"):
        assert len(nodes) < 256 and not p.is_symlink() and (p.is_file() or p.is_dir())
        nodes.append(p)
    expected_inputs = {p for p in manifest if p.endswith((".mpl", ".law", "/mesh.toml"))}
    actual_inputs = {p.relative_to(tree).as_posix() for p in nodes if p.is_file()
                     and (p.suffix in (".mpl", ".law") or p.name == "mesh.toml")}
    assert actual_inputs == expected_inputs - removed
    for p, meta in manifest.items():
        dest = tree / p
        if p in removed:
            assert not dest.exists() and not dest.is_symlink()
        else:
            assert dest.is_file() and not dest.is_symlink() and sha(dest) == changed.get(p, meta["sha256"])


def project_copy(scratch, out, label, case, snapshots, manifests):
    name, root = case["snapshot"], case["root"]
    tree = scratch / ("project-" + label)
    shutil.copytree(snapshots[name], tree)
    manifest = manifests[name]
    project = tree / OWNER
    modified = str(OWNER / "mesh.toml")
    changed, removed = {}, set()
    if case["file"] is not None:
        assert root in (DRAFT, PENDING)
        before = (project / "mesh.toml").read_bytes()
        token = b'law_roots = ["laws"]'
        assert before.count(token) == 1
        after = before.replace(token, f'law_roots = ["{root}"]'.encode())
        semantic = tomllib.loads(before.decode())
        semantic["verify"] = {"law_roots": [root]}
        assert tomllib.loads(after.decode()) == semantic
        (project / "mesh.toml").write_bytes(after)
        changed[modified] = digest(after)
        removed = {p for p in manifest if p.startswith(str(OWNER / root) + "/")
                   and p.endswith(".law") and p != str(OWNER / case["file"])}
        for p in removed:
            (tree / p).unlink()
        assert list((project / root).rglob("*.law")) == [project / case["file"]]
        assert sha(project / case["file"]) == case["source"]["sha256"]
    else:
        assert root == "laws" and not list((project / root).rglob("*.law"))
    assert (project / "../record").resolve() == (tree / DEPENDENCY).resolve()
    intact(tree, manifest, changed, removed)
    return tree, project, manifest, changed, removed


def location(entry, project, path, name, production):
    assert isinstance(entry, dict) and set(entry) == {"path", "line", "column", "start", "end"} and entry["path"] == path
    assert all(type(entry[k]) is int for k in ("line", "column", "start", "end"))
    assert entry["line"] >= 1 and entry["column"] >= 1 and 0 <= entry["start"] < entry["end"]
    source = (project / path).read_bytes()
    assert entry["end"] <= len(source)
    part = source[entry["start"]:entry["end"]]
    prefix = rb"(?:pub +)?fn\s+" if production else rb"law\s+"
    assert re.search(prefix + re.escape(name.encode()) + rb"\s*\(", part)


def entry_identity(entry):
    return {k: entry.get(k) for k in ("target", "access", "requirement_digest", "location", "declaration", "proof_location")}


def requirement(entry):
    return {**entry["target"], "access": entry["access"], "requirement_digest": entry["requirement_digest"]}


def diagnostics(raw):
    result = []
    for line in raw.splitlines():
        if not line.strip():
            continue
        value = unique_object(line)
        assert value.get("severity") in ("error", "warning") and isinstance(value.get("code"), str)
        assert isinstance(value.get("message"), str) and len(value["code"]) <= 64
        if value["severity"] == "error":
            result.append(value)
    return result



SOURCE_DIR = ".audit/t213-lexer-diagnostic"
HELPER_HASHES = {
    "containment.py":"cab49c5d4cf334b06243642685a5fe25dd9b7679894c537dc4a62528bac50259",
    "preflight.py":"212f93103d390d2c5741cb2e509bc4ce70ce24f9b2286c0843cba9f80923b5f1",
    "controls.py":"2584eba3f106d472ca621bf99cf7898eac040d115799a32cb1c7fd06bcb51158",
    "fixture.py":"4ac1e72c7de8bf0a6647095eec7fb151c55c742fb0d672e2f036a98ba851eae0",
    "contract.md":"1ec3961e27b6d0f2d10741cfba09e8cabaf0e303abdf6f64df3a88bd88152657",
}
SOURCE_FILES = set(HELPER_HASHES) | {"runtime.py","consumer.py","scaled-fixture.py","offline-check.py","README.md","api_reader.py"}


def scope_expected():
    return {"GITHUB_REPOSITORY":REPO,"GITHUB_REPOSITORY_ID":str(REPO_ID),
            "GITHUB_EVENT_NAME":"workflow_dispatch","GITHUB_REF_TYPE":"branch",
            "GITHUB_REF_NAME":BRANCH,"GITHUB_REF":"refs/heads/"+BRANCH,
            "GITHUB_WORKFLOW":"Mesh toolchain","GITHUB_WORKFLOW_REF":REPO+"/"+WORKFLOW+"@refs/heads/"+BRANCH,
            "GITHUB_RUN_ATTEMPT":"1","GITHUB_SERVER_URL":"https://github.com",
            "GITHUB_API_URL":"https://api.github.com","RUNNER_OS":"Linux","RUNNER_ARCH":"X64",
            "RUNNER_ENVIRONMENT":"github-hosted","ImageOS":"ubuntu24"}


def workflow_contract(original,current):
    assert digest(original)==WORKFLOW_SHA
    _,body=original.split(b"\njobs:\n  toolchain:\n",1)
    assert current.startswith(b"name: Mesh toolchain\n\non:\n  workflow_dispatch:\n\npermissions:\n  contents: read\n\njobs:\n  diagnostic-preflight:\n")
    producer=current.split(b"\n  toolchain:\n",1)[1].split(("\n  "+JOB+":\n").encode(),1)[0]
    assert producer==PRODUCER_GATE+body
    assert current.count(b"\n  toolchain:\n")==1 and current.count(b"\n  diagnostic-preflight:\n")==1
    jobs=current.split(b"\njobs:\n",1)[1]
    assert re.findall(rb"(?m)^  ([a-z0-9-]+):$",jobs)==[b"diagnostic-preflight",b"toolchain",JOB.encode()]
    early=jobs.split(b"\n  toolchain:\n",1)[0]
    ids=[b"scope",b"source",b"preflight",b"admission_upload",b"marker_upload",b"admit"]
    assert re.findall(rb"(?m)^        id: ([a-z_]+)$",early)==ids
    assert b"        if: always() && steps.scope.outcome == 'success'\n" in early
    assert b"        if: success() && steps.preflight.outcome == 'success' && steps.admission_upload.outcome == 'success' && steps.marker_upload.outcome == 'success'\n" in early
    assert b"    needs: [diagnostic-preflight, toolchain]\n" in jobs


def source_identity(context):
    assert all(context.get(k)==v for k,v in scope_expected().items())
    commit=context["GITHUB_SHA"]
    assert SHA40.fullmatch(commit) and commit==context["GITHUB_WORKFLOW_SHA"]
    assert re.fullmatch(r"[1-9][0-9]{0,19}",context["GITHUB_RUN_ID"])
    assert re.fullmatch(r"[0-9.]{1,60}",context["ImageVersion"])
    assert 0<len(context["RUNNER_NAME"])<=128
    assert g("rev-parse","HEAD^{commit}")==commit
    assert g("rev-list","--parents","-n","1",commit).split()==[commit,DIAGNOSTIC_PARENT]
    assert g("rev-parse",DIAGNOSTIC_PARENT+"^{tree}")==DIAGNOSTIC_PARENT_TREE
    assert g("rev-list","--parents","-n","1",DIAGNOSTIC_PARENT).split()==[DIAGNOSTIC_PARENT,PREVIOUS_DIAGNOSTIC]
    assert g("rev-parse",PREVIOUS_DIAGNOSTIC+"^{tree}")==PREVIOUS_DIAGNOSTIC_TREE
    assert g("rev-list","--parents","-n","1",PREVIOUS_DIAGNOSTIC).split()==[PREVIOUS_DIAGNOSTIC,PARENT]
    delta=set(g("diff-tree","--no-commit-id","--name-status","-r","--no-renames",DIAGNOSTIC_PARENT,commit).splitlines())
    assert delta=={"M\t"+WORKFLOW}|{"M\t"+SOURCE_DIR+"/"+x for x in ("README.md","api_reader.py","consumer.py","offline-check.py")}
    assert g("rev-parse",PARENT+"^{tree}")==PARENT_TREE
    assert g("rev-parse",BASE+"^{tree}")==BASE_TREE
    assert g("rev-list","--parents","-n","1",PARENT).split()==[PARENT,"aee5b0c660e5b6f8debc07f0dcfc470f49dd9122"]
    assert g("rev-list","--parents","-n","1","aee5b0c660e5b6f8debc07f0dcfc470f49dd9122").split()==["aee5b0c660e5b6f8debc07f0dcfc470f49dd9122",BASE]
    changes=set(g("diff-tree","--no-commit-id","--name-status","-r","--no-renames",PARENT,commit).splitlines())
    assert changes=={"M\t"+WORKFLOW}|{"A\t"+SOURCE_DIR+"/"+x for x in SOURCE_FILES}
    original,current=git("show",PARENT+":"+WORKFLOW),git("show",commit+":"+WORKFLOW)
    workflow_contract(original,current)
    assert c.bounded_read(Path(WORKFLOW),256*r.K)==current and not git("status","--porcelain")
    for ref,packages in ((commit,PARENT_PACKAGES),(PARENT,PARENT_PACKAGES),(BASE,BASE_PACKAGES)):
        assert g("ls-tree",ref,"vendor/mesh")=="160000 commit "+PIN+"\tvendor/mesh"
        for path,oid in packages.items():assert g("rev-parse",ref+":"+path)==oid
    assert g("rev-parse",commit+":"+str(OWNER/DRAFT))==DRAFT_TREE
    assert digest(git("show",commit+":"+str(OWNER/DRAFT/"manifest.json")))==DRAFT_MANIFEST_SHA
    source_hashes={}
    for name in SOURCE_FILES:
        path=Path(SOURCE_DIR)/name
        raw=c.bounded_read(path,256*r.K)
        assert raw==git("show",commit+":"+str(path))
        source_hashes[name]=digest(raw)
        if name in HELPER_HASHES:assert source_hashes[name]==HELPER_HASHES[name]
    return dict(candidate_commit=commit,candidate_tree=g("rev-parse",commit+"^{tree}"),parent=PARENT,
                parent_tree=PARENT_TREE,diagnostic_parent=DIAGNOSTIC_PARENT,diagnostic_parent_tree=DIAGNOSTIC_PARENT_TREE,trusted_base=BASE,trusted_tree=BASE_TREE,mesh_pin=PIN,
                package_trees=PARENT_PACKAGES,trusted_package_trees=BASE_PACKAGES,draft_tree=DRAFT_TREE,
                draft_manifest_sha256=DRAFT_MANIFEST_SHA,source_hashes=source_hashes,
                reviewed_helper_commit="a91cb81b64c73e5299aeca39aaae93ef02bc83ec",
                reviewed_preflight_run=46941306428,workflow_blob=g("rev-parse",commit+":"+WORKFLOW),
                workflow_sha256=digest(current),original_workflow_sha256=WORKFLOW_SHA,
                qualification=False)


def observed_command(runner,label,argv,cwd,seconds,env=None,proof=False,validate=None):
    try:
        meta,streams,proofs=runner.run(label,argv,cwd,seconds,env,proof=proof)
        c.require(meta["reason"]=="exit" and meta["returncode"] in (0,1),"command-incomplete")
        for data in streams.values():data.decode("utf-8")
        observed=validate(meta,streams,proofs) if validate else {}
        meta["observation"]=observed
        runner.ledger.complete(label,meta,streams,proofs,observed="actual-command-receipt")
        return observed,meta,proofs
    except BaseException as exc:
        runner.ledger.failed(label,r.safe_code(exc),meta.get("cleanup","unverified") if "meta" in locals() else "unverified",
                             detail=meta if "meta" in locals() else None)
        raise


def api_client(runner,context,token):
    rid=context["GITHUB_RUN_ID"]
    script=Path(SOURCE_DIR).resolve()/"api_reader.py"
    assert api_wire.BODY==r.STREAM
    def api(name,endpoint):
        assert api_wire.valid_endpoint(name,endpoint,rid)
        def validate(meta,streams,proofs):
            if meta["returncode"]!=0:
                code=streams["stderr"].decode().strip()
                c.require(False,code if re.fullmatch(r"api-[a-z-]{1,40}",code) else "api-refused")
            assert not streams["stderr"]
            return {"status":"bounded-api-response","sha256":digest(streams["stdout"])}
        label="api-"+name
        observed,meta,_=observed_command(runner,label,["/usr/bin/python3","-I","-B",script,name,endpoint,rid],
                      runner.base,30,{"T213_API_TOKEN":token},validate=validate)
        return unique_object(c.bounded_read(runner.ledger.raw/(label+".stdout"),r.STREAM))
    return api


def authenticate_scope(context,identity,api):
    rid=int(context["GITHUB_RUN_ID"])
    root="repos/"+REPO+"/actions/"
    run=api("run",root+f"runs/{rid}")
    workflow=api("workflow",root+"workflows/mesh-toolchain.yml")
    commit,tree=identity["candidate_commit"],identity["candidate_tree"]
    assert run["id"]==rid and run["run_attempt"]==1 and run["event"]=="workflow_dispatch"
    assert run["head_branch"]==BRANCH and run["head_sha"]==run["head_commit"]["id"]==commit
    assert run["head_commit"]["tree_id"]==tree and run["path"]==WORKFLOW and run["name"]=="Mesh toolchain"
    assert run["workflow_id"]==workflow["id"] and workflow["path"]==WORKFLOW
    assert workflow["name"]=="Mesh toolchain" and workflow["state"]=="active"
    for key in ("repository","head_repository"):
        assert run[key]["full_name"]==REPO and run[key]["id"]==REPO_ID
    query=urlencode({"branch":BRANCH,"event":"workflow_dispatch","per_page":100})
    runs=api("one-shot",root+f"workflows/{workflow['id']}/runs?"+query)
    assert runs["total_count"]==len(runs["workflow_runs"])==1
    only=runs["workflow_runs"][0]
    assert only["id"]==rid and only["head_sha"]==commit and only["run_attempt"]==1
    ref=api("branch-ref","repos/"+REPO+"/git/ref/heads/"+quote(BRANCH,safe="/"))
    assert ref["ref"]=="refs/heads/"+BRANCH and ref["object"]["type"]=="commit" and ref["object"]["sha"]==commit
    return workflow


def scaled_runner(context,base,ledger,uid,gid,token):
    runner=r.Runner(base,uid,gid,ledger,["/usr/bin/python3"],time.monotonic()+300)
    # Must run on each consumer VM; separate pre-producer proof is not
    # a substitute for this same-VM containment admission.
    r.scaled_preflight(runner,Path(SOURCE_DIR).resolve()/"scaled-fixture.py")
    return runner,api_client(runner,context,token)


def authenticate(context,base,ledger,uid,gid,identity,token):
    runner,api=scaled_runner(context,base,ledger,uid,gid,token)
    workflow=authenticate_scope(context,identity,api)
    rid=int(context["GITHUB_RUN_ID"])
    root="repos/"+REPO+"/actions/"
    commit=identity["candidate_commit"]
    jobs=api("jobs",root+f"runs/{rid}/attempts/1/jobs?per_page=100")
    assert jobs["total_count"]==len(jobs["jobs"])<=10
    earlier=[j for j in jobs["jobs"] if j["name"]==PREFLIGHT_JOB]
    assert len(earlier)==1
    early=earlier[0]
    assert early["head_sha"]==commit and early["run_id"]==rid and early["status"]=="completed" and early["conclusion"]=="success"
    for name in ("Require exact dispatch scope and reserve independent HOLD marker",
                 "Run scaled kernel preflight and authenticate one-shot scope",
                 "Upload only sealed pre-producer admission evidence",
                 "Upload independent pre-producer HOLD marker",
                 "Admit exact producer only after both uploads"):
        assert [step["conclusion"] for step in early["steps"] if step["name"]==name]==["success"]
    producers=[j for j in jobs["jobs"] if j["name"]=="toolchain"]
    assert len(producers)==1
    producer=producers[0]
    assert producer["head_sha"]==commit and producer["run_id"]==rid
    assert producer["status"]=="completed" and producer["conclusion"]=="success"
    from datetime import datetime
    def stamp(value):return datetime.strptime(value,"%Y-%m-%dT%H:%M:%SZ")
    # Seconds precision may coincide. The successful terminal dependency
    # is independently enforced by the workflow scheduler.
    assert stamp(early["started_at"])<=stamp(early["completed_at"])<=stamp(producer["started_at"])
    for name in ("Verify the Mesh checkout","Verify and package the toolchain","Run the Bind Mesh regression suites"):
        assert [s["conclusion"] for s in producer["steps"] if s["name"]==name]==["success"]
    name=f"mesh-toolchain-{PIN}-linux-x86_64.tar.gz"
    listing=api("artifacts",root+f"runs/{rid}/artifacts?per_page=100")
    assert listing["total_count"]==len(listing["artifacts"])<=10
    admission_name=f"t213-lexer-preflight-{rid}-1"
    marker_name=f"t213-lexer-preflight-hold-{rid}-1"
    admission=[a for a in listing["artifacts"] if a["name"]==admission_name]
    marker=[a for a in listing["artifacts"] if a["name"]==marker_name]
    assert len(admission)==len(marker)==1
    admission,marker=admission[0],marker[0]
    for item,key,ceiling in ((admission,"PREFLIGHT_ARTIFACT",32*r.M),(marker,"PREFLIGHT_MARKER",2*r.M)):
        assert not item["expired"] and 0<item["size_in_bytes"]<=ceiling
        assert str(item["id"])==context[key+"_ID"]
        assert item["digest"]=="sha256:"+context[key+"_DIGEST"]
    assert stamp(admission["created_at"])<=stamp(early["completed_at"])
    assert stamp(marker["created_at"])<=stamp(early["completed_at"])
    matches=[a for a in listing["artifacts"] if a["name"]==name]
    assert len(matches)==1
    artifact=api("toolchain-artifact",root+f"artifacts/{matches[0]['id']}")
    assert artifact["id"]==matches[0]["id"] and artifact["name"]==name and not artifact["expired"]
    assert artifact["digest"]==matches[0]["digest"] and re.fullmatch(r"sha256:[0-9a-f]{64}",artifact["digest"])
    assert 0<artifact["size_in_bytes"]<=256*r.M
    origin=artifact["workflow_run"]
    assert origin["id"]==rid and origin["head_sha"]==commit and origin["head_branch"]==BRANCH
    assert origin["repository_id"]==origin["head_repository_id"]==REPO_ID
    identity.update(workflow_id=workflow["id"],run_id=rid,run_attempt=1,producer_job=producer["id"],
                    artifact_id=artifact["id"],artifact_name=name,artifact_digest=artifact["digest"],
                    artifact_bytes=artifact["size_in_bytes"],scaled_preflight=True,
                    pre_producer_job=early["id"],pre_producer_completed_at=early["completed_at"],
                    producer_started_at=producer["started_at"],
                    pre_producer_admission_artifact=admission,pre_producer_hold_artifact=marker)
    ledger.put_json("identity.json",identity)


def early_preflight(context,base,ledger,uid,gid,identity,token):
    runner,api=scaled_runner(context,base,ledger,uid,gid,token)
    workflow=authenticate_scope(context,identity,api)
    identity.update(workflow_id=workflow["id"],run_id=int(context["GITHUB_RUN_ID"]),
                    run_attempt=1,pre_producer_admission=True,consumer_qualification=False)
    ledger.put_json("identity.json",identity)
    r.seal_preproducer(ledger)


def unpack_toolchain(temp,scratch,ledger,identity):
    directory=temp/"t213-r2-toolchain-artifact"
    archive=directory/identity["artifact_name"]
    assert list(directory.iterdir())==[archive] and archive.is_file() and not archive.is_symlink()
    assert archive.stat().st_size==identity["artifact_bytes"] and "sha256:"+sha(archive)==identity["artifact_digest"]
    root=scratch/"toolchain";root.mkdir()
    # Separate extraction allowance for binaries/runtime; tiny metadata
    # member caps enforced at tar header BEFORE extraction/copy.
    caps={"bin/meshc":768*r.M,"lib/libmesh_rt.a":768*r.M,"lib/libmesh_test_rt.a":768*r.M,
          "mesh-pin.txt":256,"meshc-version.txt":4096,"build-toolchain.txt":64*r.K,"SHA256SUMS":16*r.K}
    seen,total=set(),0
    with tarfile.open(archive,"r:gz") as tar:
        for member in tar:
            name=member.name
            assert name not in seen and len(seen)<9
            seen.add(name);dest=root/name
            if member.isdir():
                assert name in {"bin","lib"};dest.mkdir(exist_ok=True);continue
            c.require(member.isreg() and name in caps and 0<member.size<=caps[name],"toolchain-member-limit")
            total+=member.size
            c.require(total<=1024*r.M,"toolchain-input-limit")
            dest.parent.mkdir(exist_ok=True)
            with tar.extractfile(member) as src,dest.open("xb") as dst:
                remaining=member.size
                while remaining:
                    chunk=src.read(min(r.M,remaining))
                    c.require(0<len(chunk)<=remaining,"toolchain-short-read")
                    dst.write(chunk);remaining-=len(chunk)
                c.require(not src.read(1),"toolchain-long-read")
            assert dest.stat().st_size==member.size
    assert seen==set(caps)|{"bin","lib"}
    sums={}
    for row in c.bounded_read(root/"SHA256SUMS",caps["SHA256SUMS"]).decode().splitlines():
        m=re.fullmatch(r"([0-9a-f]{64})  (.+)",row)
        assert m and m[2] not in sums;sums[m[2]]=m[1]
    assert set(sums)==set(caps)-{"SHA256SUMS"}
    assert all(sha(root/name)==h for name,h in sums.items())
    assert c.bounded_read(root/"mesh-pin.txt",256)==(PIN+"\n").encode()
    meshc=root/"bin/meshc";meshc.chmod(0o755)
    ledger.put_json("toolchain-hashes.json",dict(archive_sha256=sha(archive),files=sums,input_bytes=total))
    for name in ("mesh-pin.txt","meshc-version.txt","build-toolchain.txt","SHA256SUMS"):
        ledger.put_file("toolchain-"+name,root/name)
    return root,meshc


def checker_tools(temp):
    root=temp/"t213-r2-reference"
    z3=root/Z3_ARCHIVE.removesuffix(".zip")/"bin/z3"
    lean=root/LEAN_ARCHIVE.removesuffix(".tar.zst")/"bin/lean"
    tools=(z3,lean,lean.parent/"con-leche",lean.parent/"leanexport")
    assert (root/Z3_ARCHIVE).stat().st_size<=100*r.M and (root/LEAN_ARCHIVE).stat().st_size<=1024*r.M
    assert sha(root/Z3_ARCHIVE)==Z3_SHA and sha(root/LEAN_ARCHIVE)==LEAN_SHA
    assert all(p.is_file() and p.resolve().is_relative_to(root.resolve()) for p in tools)
    hashes=unique_object(c.bounded_read(root/"tool-hashes.json",16*r.K))
    assert hashes=={str(p):sha(p) for p in tools}
    return tools,hashes


def validate_versions(runner,toolchain,meshc,tools,hashes):
    z3,lean,con,export=tools
    native={"MESH_RT_LIB_PATH":str(toolchain/"lib/libmesh_rt.a"),
            "MESH_TEST_RT_LIB_PATH":str(toolchain/"lib/libmesh_test_rt.a")}
    reference={**native,"MESH_VERIFY_Z3":str(z3),"MESH_VERIFY_LEAN":str(lean)}
    for label,exe,args in (("meshc-version",meshc,["--version"]),("z3-version",z3,["--version"]),
                           ("lean-version",lean,["--version"]),("lean-prefix",lean,["--print-prefix"])):
        def validate(meta,streams,proofs):
            assert meta["returncode"]==0 and len(streams["stdout"])<=4096 and len(streams["stderr"])<=4096
            value=streams["stdout"]
            if label=="meshc-version":
                assert value==c.bounded_read(toolchain/"meshc-version.txt",4096) and value.decode().strip().endswith("(git "+PIN+")")
            elif label=="z3-version":assert b"4.15.7" in value
            elif label=="lean-version":assert b"4.36.0" in value
            else:assert Path(value.decode().strip()).resolve()==lean.parent.parent.resolve()
            return {"observed_sha256":digest(value),"version_bytes":len(value)}
        observed_command(runner,label,[exe,*args],runner.base,15,native,validate=validate)
    runner.ledger.put_json("reference-checker-status.json",dict(authenticated=True,hashes=hashes,
                z3_archive=Z3_SHA,lean_archive=LEAN_SHA,z3=str(z3),lean=str(lean),qualification=False))
    return {"native":native,"reference":reference}


def report(case,project,backend,mode,inventory,meta,streams):
    raw,err=streams["stdout"],streams["stderr"]
    errors=diagnostics(err)
    # Any actual containment-related refusal is incomplete evidence,
    # rather than a law status. Current unauthored laws cannot reach
    # the authored Lean export route; Z3 (if admitted) reads at 64 KiB.
    combined=(raw+err).lower()
    for marker in (b"file too large",b"no space left on device",b"os error 27",b"os error 28",
                   b"checker output exceeded",b"sigxfsz"):
        c.require(marker not in combined,"nested-boundary-refused")
    result=dict(bound=False,returncode=meta["returncode"],diagnostic_codes=[x["code"] for x in errors][:100])
    if case["file"] is None:
        assert meta["returncode"]==1 and not raw.strip() and len(errors)==1
        assert errors[0]["code"]=="V0002" and errors[0]["message"]=="No laws found under the effective law roots"
        return {**result,"ordinary_no_laws_observed":True}
    if mode=="inventory" and meta["returncode"]!=0:
        assert meta["returncode"]==1 and errors
        return {**result,"actual_inventory_failure":True}
    data=unique_object(raw)
    assert data["schema_version"]==1 and data["law_roots"]==[case["root"]] and data["preservation"] is None
    assert isinstance(data["laws"],list) and len(data["laws"])==1
    law=data["laws"][0]
    assert law["target"]==case["target"] and law["access"]==case["access"]
    assert SHA64.fullmatch(law["requirement_digest"]) and "proof_location" not in law
    name=case["target"]["function"]
    location(law["location"],project,case["file"],name,False)
    location(law["declaration"],project,case["declaration"],name,True)
    result.update(bound=True,identity=entry_identity(law))
    if mode=="inventory":
        assert meta["returncode"]==0 and not errors
        assert not any(k in law for k in ("status","backend","assurance"))
        return result
    assert inventory["bound"] and result["identity"]==inventory["identity"]
    status=law["status"]
    assert status in ("verified","unverified","falsified")
    assert law.get("backend")==("native" if backend=="native" else None)
    assert meta["returncode"]==(0 if status=="verified" else 1)
    if status=="verified":
        assert not errors
        assurance=("native_second_checker" if mode=="independent" else "native_checked") if backend=="native" else None
        assert law.get("assurance")==assurance
    else:
        assert errors and law.get("assurance") is None
    result.update(actual_status=status,actual_assurance=law.get("assurance"))
    return result


def proof_requirements(value):
    if "requirement" in value and "requirements" not in value:return [value["requirement"]]
    if "requirements" in value and "requirement" not in value:return [x["requirement"] for x in value["requirements"]]
    raise ValueError("ambiguous proof requirement")


def collect(context,base,ledger,uid,gid):
    identity=unique_object(c.bounded_read(ledger.raw/"identity.json",r.META))
    assert identity["candidate_commit"]==context["GITHUB_SHA"] and identity["run_id"]==int(context["GITHUB_RUN_ID"])
    assert identity["scaled_preflight"] is True and identity["mesh_pin"]==PIN
    current=source_identity(context)
    assert all(identity[k]==v for k,v in current.items())
    temp=Path(context["RUNNER_TEMP"])
    inputs=base/"inputs";inputs.mkdir(mode=0o755)
    toolchain,meshc=unpack_toolchain(temp,inputs,ledger,identity)
    tools,hashes=checker_tools(temp)
    runner=r.Runner(base,uid,gid,ledger,[meshc,*tools],time.monotonic()+70*60)
    envs=validate_versions(runner,toolchain,meshc,tools,hashes)
    snapshots={k:inputs/(k+"-committed") for k in ("reviewed","trusted")}
    manifests={"reviewed":snapshot(PARENT,snapshots["reviewed"],PARENT_PACKAGES),
               "trusted":snapshot(BASE,snapshots["trusted"],BASE_PACKAGES)}
    assert manifests["trusted"]=={p:v for p,v in manifests["reviewed"].items() if not p.startswith(str(OWNER/DRAFT)+"/")}
    ledger.put_json("reviewed-source-manifest.json",manifests["reviewed"])
    ledger.put_json("trusted-source-manifest.json",manifests["trusted"])
    draft_dir=snapshots["reviewed"]/OWNER/DRAFT
    assert sha(draft_dir/"manifest.json")==DRAFT_MANIFEST_SHA
    draft=unique_object(c.bounded_read(draft_dir/"manifest.json",r.META))
    assert draft["bind_base"]==BASE and draft["mesh_gitlink"]==PIN
    assert draft["token_override_contract"]["status"]=="unbound composition; exact source requirement only"
    ledger.put_file("reviewed-draft-manifest.json",draft_dir/"manifest.json")
    ledger.put_file("reviewed-draft-requirements.md",draft_dir/"README.md")
    ledger.put_file("original-pending-requirements.md",snapshots["trusted"]/OWNER/PENDING/"README.md")
    cases=make_cases(draft,manifests["reviewed"],manifests["trusted"])
    assert tuple(case["label"] for case in cases)==r.LAYOUTS
    # The pinned authored-proof syntax is absent from each current law.
    # No contextual or private-helper refusal is assumed to reach Z3.
    for case in cases:
        if case["file"]:
            text=c.bounded_read(snapshots[case["snapshot"]]/OWNER/case["file"],r.META).decode()
            assert not re.search(r"(?m)^\s*(proof|theorem)\b",text)
    ledger.put_json("expected-targets.json",cases)
    summary={case["label"]:dict(spec=case,modes={},replays={}) for case in cases}
    expected={label:"executed" for label in (*r.PREFLIGHT,*r.API,*r.VERSIONS)}

    def invoke(case,backend,mode,inventory=None):
        label=f'{case["label"]}-{backend}-{mode}'
        tree,project,manifest,changed,removed=project_copy(inputs,None,label,case,snapshots,manifests)
        try:
            args=[meshc,"verify",project,"--backend",backend,"--json"]
            if mode=="inventory":args.append("--list")
            elif mode=="independent":args+=["--verdict","--emit-proof","@PROOF@"]
            def validate(meta,streams,proofs):
                intact(tree,manifest,changed,removed)
                meta["source_intact_after"]=True
                meta["inputs"]=dict(snapshot=case["snapshot"],root=case["root"],selected=case["file"],
                        changed_scratch_manifest=changed,removed_other_same_root_laws=sorted(removed),
                        dependency={"bind-record":"../record"})
                return report(case,project,backend,mode,inventory,meta,streams)
            observed,meta,proofs=observed_command(runner,label,args,project,45 if mode=="inventory" else 90,
                      envs[backend],proof=mode=="independent",validate=validate)
            expected[label]="executed"
            return observed,meta,proofs
        finally:
            shutil.rmtree(tree)

    def skip(label,reason):
        ledger.skip(label,reason);expected[label]="skipped"

    def replay_native(case,path,inventory):
        artifact=unique_object(c.bounded_read(path,r.FILE))
        req=requirement(inventory["identity"])
        assert path.name=="Proof_"+sha(path)+".mesh-proof.json"
        assert proof_requirements(artifact)==[req] and SHA64.fullmatch(artifact["obligation_digest"])
        results={}
        for kind in ("detached","project"):
            label=case["label"]+"-native-replay-"+kind
            tree=None
            args=[meshc,"replay",path,"--verdict","--json"];cwd=inputs
            try:
                if kind=="project":
                    tree,cwd,manifest,changed,removed=project_copy(inputs,None,label,case,snapshots,manifests)
                    args+=["--project",cwd]
                def validate(meta,streams,proofs):
                    if tree is not None:
                        intact(tree,manifest,changed,removed)
                        meta["source_intact_after"]=True
                    assert meta["returncode"]==0 and not diagnostics(streams["stderr"])
                    data=unique_object(streams["stdout"])
                    assert data["format"]=="mesh-native-replay-report" and data["schema_version"]==1
                    assert data["status"]=="verified" and data["independent_verdict"] is True
                    assert data["assurance"]=="native_second_checker" and data["preservation"] is None
                    assert data["project_match"]==("matched" if kind=="project" else "not_checked")
                    assert data["obligation_digest"]==artifact["obligation_digest"] and proof_requirements(data)==[req]
                    assert path.name=="Proof_"+sha(path)+".mesh-proof.json"
                    return dict(project_match=data["project_match"],obligation_digest=data["obligation_digest"],requirement=req)
                results[kind],_,_=observed_command(runner,label,args,cwd,75,envs["native"],validate=validate)
                expected[label]="executed"
            finally:
                if tree is not None:shutil.rmtree(tree)
        return results

    # Inventory every isolated case on both backends first, even after
    # an actual binding diagnostic; only infrastructure/containment failure HOLDS.
    for case in cases:
        modes=summary[case["label"]]["modes"]
        for backend in ("native","reference"):
            observed,_,_=invoke(case,backend,"inventory")
            modes[backend+"-inventory"]=observed
        n,ref=modes["native-inventory"],modes["reference-inventory"]
        if n["bound"] and ref["bound"]:assert n["identity"]==ref["identity"]

    for case in cases:
        label=case["label"];row=summary[label];modes=row["modes"]
        for backend in ("native","reference"):
            inventory=modes[backend+"-inventory"]
            if case["file"] is None:
                modes[backend+"-ordinary"],_,_=invoke(case,backend,"ordinary")
                skip(label+"-"+backend+"-independent","ordinary-root-no-law")
                continue
            if not inventory["bound"]:
                skip(label+"-"+backend+"-ordinary","unbound-inventory")
                skip(label+"-"+backend+"-independent","unbound-inventory")
                if backend=="native":
                    for kind in ("detached","project"):skip(label+"-native-replay-"+kind,"unbound-inventory")
                else:skip(label+"-reference-export-replay","unbound-inventory")
                continue
            modes[backend+"-ordinary"],_,_=invoke(case,backend,"ordinary",inventory)
            independent,meta,proofs=invoke(case,backend,"independent",inventory)
            modes[backend+"-independent"]=independent
            names=meta.get("proofs",[])
            assert len(names)==len(proofs)<=2
            retained=inputs/("retained-"+label+"-"+backend);retained.mkdir(mode=0o755)
            paths=[]
            for item,data in zip(names,proofs,strict=True):
                assert item["sha256"]==digest(data) and item["bytes"]==len(data)
                path=retained/item["name"]
                assert Path(item["name"]).name==item["name"]
                c.atom(path,data,mode=0o644);paths.append(path)
            if backend=="native":
                if paths:
                    assert len(paths)==1 and independent["actual_status"]=="verified"
                    row["replays"]["native"]=replay_native(case,paths[0],inventory)
                else:
                    assert independent["actual_status"]!="verified"
                    for kind in ("detached","project"):skip(label+"-native-replay-"+kind,"no-export")
            else:
                # This exact pin can refuse before Z3, including contextual
                # authored-proof requirement and private-helper admission.
                # No assumed reference result or proof artifact.
                exports=[x for x in paths if x.name.endswith(".ndjson")]
                if exports:
                    assert len(exports)==1 and independent["actual_status"]=="verified"
                    export=exports[0];assert export.name=="Proof_"+sha(export)+".ndjson"
                    replay_label=label+"-reference-export-replay"
                    def validate(meta,streams,proofs):
                        assert meta["returncode"]==0 and re.fullmatch(
                            rb"con-leche: accepted [1-9][0-9]* declarations \(--verified\)",streams["stdout"].strip())
                        return {"checked_export":export.name,"sha256":sha(export)}
                    row["replays"]["reference"],_,_=observed_command(runner,replay_label,
                                   [tools[2],"--verified","--jobs=1",export],inputs,75,envs["reference"],validate=validate)
                    expected[replay_label]="executed"
                else:
                    assert not paths  # unexpected partial reference export is incomplete
                    skip(label+"-reference-export-replay","no-export")
            shutil.rmtree(retained)
    assert sha(meshc)==unique_object(c.bounded_read(ledger.raw/"toolchain-hashes.json",r.META))["files"]["bin/meshc"]
    assert all(sha(p)==hashes[str(p)] for p in tools)
    # Cgroup ownership is removed per command; no mount may remain.
    assert not any(p.mount_at(path/"scratch") for path in base.iterdir() if path.name.startswith(("temp-","proof-")))
    prefix="bind-t213-"+context["GITHUB_RUN_ID"]+"-"
    assert not any(x.name.startswith(prefix) for x in p.CGROOT.iterdir())
    ledger.put_json("summary.json",dict(qualification=False,source=PARENT,diagnostic_head=context["GITHUB_SHA"],
                    reviewed_mechanisms_only=46941306428,scaled_preflight_observed=True,
                    draft_targets=10,pending_controls=3,ordinary_roots=2,cases=summary,
                    reference_route="actual invocations; pre-Z3 V0002/context/private-helper possible; no assumed solver",
                    receipt_collection_complete=True))
    def validate_final(rows):
        terminal={label:("executed",None) for label in (*r.PREFLIGHT,*r.API,*r.VERSIONS)}
        for case in cases:
            label=case["label"]
            for backend in ("native","reference"):
                label0=label+"-"+backend
                terminal[label0+"-inventory"]=("executed",None)
                inv=unique_object(c.bounded_read(ledger.raw/(label0+"-inventory.json"),r.COMMAND_META))["observation"]
                if case["file"] is None:
                    terminal[label0+"-ordinary"]=("executed",None)
                    terminal[label0+"-independent"]=("skipped","ordinary-root-no-law")
                    continue
                replay_labels=([label+"-native-replay-detached",label+"-native-replay-project"] if backend=="native"
                               else [label+"-reference-export-replay"])
                if not inv["bound"]:
                    for slot in [label0+"-ordinary",label0+"-independent",*replay_labels]:
                        terminal[slot]=("skipped","unbound-inventory")
                    continue
                terminal[label0+"-ordinary"]=terminal[label0+"-independent"]=("executed",None)
                ind=unique_object(c.bounded_read(ledger.raw/(label0+"-independent.json"),r.COMMAND_META))
                proof_names=[x["name"] for x in ind.get("proofs",[])]
                applicable=bool(proof_names) if backend=="native" else any(x.endswith(".ndjson") for x in proof_names)
                for slot in replay_labels:
                    terminal[slot]=("executed",None) if applicable else ("skipped","no-export")
        assert set(terminal)==set(expected)==set(r.COMMANDS)
        for label,(state,reason) in terminal.items():
            assert rows[label]["state"]==state==expected[label]
            if reason:assert rows[label]["reason"]==reason
    ledger.seal(validate_final)


def interrupt(_signum,_frame):
    raise c.Refusal("interrupted")


def main():
    assert sys.platform=="linux" and platform.machine()=="x86_64" and os.getuid()==0
    assert sys.argv[1] in ("preflight","auth","collect") and len(sys.argv)==5
    operation,base,uid,gid=sys.argv[1],Path(sys.argv[2]).resolve(),int(sys.argv[3]),int(sys.argv[4])
    assert uid>0 and gid>0 and base.name==("bind-t213-lexer-r4-preflight" if operation=="preflight" else "bind-t213-lexer-r4")
    assert re.fullmatch(r"/[A-Za-z0-9_./-]+",str(base))
    context=unique_object(c.bounded_read(base/"context.json",r.META))
    assert context["RUNNER_TEMP"]==str(base.parent) and context["GITHUB_WORKSPACE"]==str(Path.cwd().resolve())
    assert all(context.get(k)==v for k,v in scope_expected().items())
    for key in ("PREFLIGHT_ARTIFACT","PREFLIGHT_MARKER"):
        if operation=="preflight":
            assert key+"_ID" not in context and key+"_DIGEST" not in context
        else:
            assert re.fullmatch(api_wire.ID,context[key+"_ID"])
            assert SHA64.fullmatch(context[key+"_DIGEST"])
    signal.signal(signal.SIGINT,interrupt);signal.signal(signal.SIGTERM,interrupt)
    os.umask(0o022)
    ledger=None
    try:
        if operation in ("preflight","auth"):
            os.chown(base,0,0);base.chmod(0o755)
            os.chown(base/"failure",0,0);(base/"failure").chmod(0o755)
        else:
            assert base.stat().st_uid==0 and (base/"failure").stat().st_uid==0
        ledger=r.Ledger(base,context,resume=operation=="collect")
        mount=p.mount_at(p.CGROOT)
        c.require(mount is not None and mount["type"]=="cgroup2" and mount["root"]=="/"
                  and "rw" in mount["options"].split(",") and hasattr(os,"pidfd_open"),"cgroup-v2-unavailable")
        c.require(os.sysconf("SC_PAGE_SIZE")==4096,"page-size")
        release=c.bounded_read(Path("/usr/lib/os-release"),r.META).decode()
        c.require('ID=ubuntu' in release.splitlines() and 'VERSION_ID="24.04"' in release.splitlines(),"ubuntu-version")
        if operation in ("preflight","auth"):
            identity=source_identity(context)
            ledger.put_json("dispatch-scope.json",context)
            raw=sys.stdin.buffer.read(4097)
            assert 0<len(raw)<=4096 and b"\n" not in raw
            token=raw.decode("utf-8")
            if operation=="preflight":
                early_preflight(context,base,ledger,uid,gid,identity,token)
            else:
                authenticate(context,base,ledger,uid,gid,identity,token)
                ledger.hold("awaiting-consumer","verified","auth-complete")
        else:
            collect(context,base,ledger,uid,gid)
        return 0
    except BaseException as exc:
        if ledger is not None:ledger.hold(r.safe_code(exc),"unverified",operation)
        print("T2.1.3 HOLD:",r.safe_code(exc),flush=True)
        return 1


if __name__=="__main__":sys.exit(main())
