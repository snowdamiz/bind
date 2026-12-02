"""One nonprivileged metadata observation, no producer or profile allocation."""
import hashlib
import json
import os
import re
import stat
import sys
import time
from datetime import datetime, timezone
from pathlib import Path

BRANCH="diagnostic/m17-eq-capacity-metadata-19adfd7d"
BASE="bind-m17-eq-capacity-metadata"
REPO="snowdamiz/bind"
WORKFLOW_REF=REPO+"/.github/workflows/mesh-toolchain.yml@refs/heads/"+BRANCH
K=1024; M=1024**2; G=1024**3; PAGE=4096
PROFILE={
    "bind_profile_commit":"ab387bedb6d1e30abcd190052c88aa1e3a42d754",
    "bind_profile_tree":"3bf22f1fee47d304ad210be23be0eaabd63cdb11",
    "scale_profile_sha256":"292a571916db09e92a0d4b5f6388f6aa9be8bacfb7728b57fe439394f79af1b9",
    "profile_authority_sha256":"b2857b3f25f1196b8f8c397a02e0fe792aef3a706aee8cd4662c77cd7083f69f",
    "consumer_adapter_sha256":"a33233787d92e742effa568fefb1c6cddd02da3bf911e29dbf0db6dd7a6e897e",
    "volume_live_bytes":{"target":513*M,"receipts":2*M,"journal":256*K,"proof":8*M,"build":12*G,"outer":80*M},
    "ram_headroom":2*G,"host_disk_headroom":64*M,"host_inode_headroom":128,
    "raw_members":1463,"sealed_members":1465,"outer_upload":32*M,
}
FULL=sum(PROFILE["volume_live_bytes"].values())
RAM_REQUIRED=FULL+PROFILE["ram_headroom"]
HOST_FILES=PROFILE["raw_members"]+PROFILE["sealed_members"]+4
INODES_REQUIRED=HOST_FILES+PROFILE["host_inode_headroom"]
CTX=4*K; OBS=48*K; STATUS=4*K; MANIFEST=4*K; FAILURE=4*K; UPLOAD=64*K
RAW_CAPS={"context.json":CTX,"capacity.json":OBS,"status.json":STATUS}


class Refusal(Exception):
    pass


def require(ok, reason):
    if not ok:raise Refusal(reason)


def encode(value,cap):
    raw=(json.dumps(value,sort_keys=True,separators=(",",":"),allow_nan=False)+"\n").encode()
    require(len(raw)<=cap,"receipt-cap")
    return raw


def strict(raw):
    def pairs(items):
        result={}
        for k,v in items:
            require(k not in result,"duplicate-json-key")
            result[k]=v
        return result
    return json.loads(raw,object_pairs_hook=pairs,
                      parse_constant=lambda _: (_ for _ in ()).throw(Refusal("json-constant")))


def sha(raw):return hashlib.sha256(raw).hexdigest()


def uint(value):
    require(type(value) is int and 0<=value<2**64,"nonnegative-integer")
    return value


def host_export_need(fragment):
    require(type(fragment) is int and PAGE<=fragment<=64*K and fragment&(fragment-1)==0,
            "export-fragment")
    return (2*PROFILE["outer_upload"]+
            (PROFILE["raw_members"]+PROFILE["sealed_members"])*(fragment-1)
            +4*fragment+PROFILE["host_disk_headroom"])


def decide(snapshot):
    """Exact reviewed initial-admission arithmetic; record all known failures.

    No allocation credit, swap allowance or other future stage is sampled.
    """
    require((FULL,RAM_REQUIRED,INODES_REQUIRED)==(13517455360,15664939008,3060)
            and host_export_need(PAGE)==146224272,"profile-arithmetic-drift")
    require(set(snapshot)=={"mem_total","mem_available","swap_total","swap_free","ancestors",
                            "export_available","export_inodes","export_fragment"},"capacity-schema")
    total,available=uint(snapshot["mem_total"]),uint(snapshot["mem_available"])
    require(available<=total and uint(snapshot["swap_free"])<=uint(snapshot["swap_total"]),
            "capacity-observation")
    checks=[]; limits=[]; structural=[]
    def check(reason,actual,required,**extra):
        ok=actual>=required
        checks.append({"reason":reason,"actual":actual,"required":required,"pass":ok,**extra})
    check("host-total-below-full-profile",total,RAM_REQUIRED)
    if total<RAM_REQUIRED:structural.append("observed-host-total")
    check("host-available-below-full-profile",available,RAM_REQUIRED)
    rows=snapshot["ancestors"]
    require(isinstance(rows,list) and len(rows)<=32,"memory-ancestor-schema")
    for index,row in enumerate(rows):
        require(set(row)=={"path","current","max","high"} and isinstance(row["path"],str)
                and row["path"].startswith("/") and row["path"]!="/" and len(row["path"])<=512,"memory-ancestor")
        current=uint(row["current"])
        for kind in ("max","high"):
            limit=row[kind]
            if limit=="max":
                limits.append({"ancestor_index":index,"kind":kind,"current":current,
                               "limit":"max","headroom":None,"finite":False})
                continue
            limit=uint(limit)
            headroom=max(0,limit-current)
            limits.append({"ancestor_index":index,"kind":kind,"current":current,
                           "limit":limit,"headroom":headroom,"finite":True})
            check("cgroup-memory-headroom",headroom,RAM_REQUIRED,ancestor_index=index,kind=kind)
            if limit<RAM_REQUIRED:structural.append({"ancestor_index":index,"kind":kind})
    disk=uint(snapshot["export_available"]);inodes=uint(snapshot["export_inodes"])
    fragment=uint(snapshot["export_fragment"])
    try:disk_need=host_export_need(fragment)
    except Refusal:
        disk_need=None
        checks.append({"reason":"export-fragment","actual":fragment,"pass":False})
    if disk_need is not None:
        check("host-export-space",disk,disk_need)
    check("host-export-inodes",inodes,INODES_REQUIRED)
    failures=[row["reason"] for row in checks if not row["pass"]]
    # Same first-failure order as the reviewed profile, while retaining
    # other measured checks instead of losing them behind an early raise.
    return {"sample_status":"HOLD" if failures else "PASS",
            "scope":"single-unprivileged-capacity-sample-only",
            "first_failure":failures[0] if failures else None,
            "failed_checks":failures,"checks":checks,"finite_and_unbounded_limits":limits,
            "observed_absolute_caps_below_requirement":structural,
            "required_host_memory_bytes":RAM_REQUIRED,"required_finite_headroom_bytes":RAM_REQUIRED,
            "potential_live_bytes":FULL,"required_export_bytes":disk_need,
            "required_export_inodes":INODES_REQUIRED,"already_allocated":0,"credited_own_allocated":0,
            "swap_counted":False,"geometry_qualified":False,"allocated_build_12gib":False,
            "physical_reservation":False,"rechecks_qualified":False,"qualification":False}


def parse_meminfo(text):
    wanted={"MemTotal":"mem_total","MemAvailable":"mem_available",
            "SwapTotal":"swap_total","SwapFree":"swap_free"}
    result={}
    for line in text.splitlines():
        name,sep,tail=line.partition(":")
        if name in wanted:
            require(sep and wanted[name] not in result,"meminfo-duplicate")
            match=re.fullmatch(r"\s*([0-9]+)\s+kB\s*",tail)
            require(match is not None,"meminfo-unit")
            result[wanted[name]]=int(match.group(1))*K
    require(set(result)==set(wanted.values()),"meminfo-required")
    return result


def parse_membership(text):
    require(re.fullmatch(r"0::/(?:[A-Za-z0-9_.@:+-]+/)*[A-Za-z0-9_.@:+-]*\n?",text) is not None,
            "unified-membership")
    path=Path(text.strip()[3:])
    require(path.is_absolute() and ".." not in path.parts and "." not in path.parts,
            "cgroup-path")
    require(len(str(path))<=512,"cgroup-path-bound")
    return path


def parse_mountinfo(text):
    found=[]
    for line in text.splitlines():
        left,sep,right=line.partition(" - ")
        require(sep,"mountinfo-schema")
        fields=left.split();fs=right.split()
        require(len(fields)>=6 and len(fs)>=3,"mountinfo-fields")
        if fields[4]=="/sys/fs/cgroup":
            found.append({"id":fields[0],"device":fields[2],"root":fields[3],
                          "mountpoint":fields[4],"options":fields[5],"type":fs[0]})
    require(len(found)==1 and found[0]["root"]=="/" and found[0]["type"]=="cgroup2",
            "cgroup2-root-mount")
    value=found[0]
    require(re.fullmatch(r"[0-9]{1,16}",value["id"])
            and re.fullmatch(r"[0-9]{1,12}:[0-9]{1,12}",value["device"])
            and 0<len(value["options"])<=256,"cgroup-mount-metadata-bound")
    return value


def parse_os_release(text):
    selected={}
    for line in text.splitlines():
        key,sep,value=line.partition("=")
        if key not in {"ID","VERSION_ID","PRETTY_NAME","VERSION_CODENAME"}:continue
        require(sep and key not in selected,"os-release-field")
        if value.startswith('"'):
            require(value.endswith('"') and len(value)>=2,"os-release-quoted")
            value=value[1:-1]
        require(0<len(value)<=160 and re.fullmatch(r"[A-Za-z0-9_. -]+",value),"os-release-value")
        selected[key]=value
    require(selected.get("ID")=="ubuntu" and selected.get("VERSION_ID")=="24.04",
            "actual-ubuntu-24.04")
    return selected


def memory_value(text,key):
    raw=text.strip()
    require((raw=="max" and key!="current") or re.fullmatch(r"[0-9]+",raw),
            "memory-"+key+"-value")
    return raw if raw=="max" else int(raw)


def kernel_text(path,cap,reason):
    # proc/sys pseudo-files often have st_size=0; only read bounded bytes,
    # not an arbitrary device or a file selected from user input.
    try:
        with Path(path).open("rb") as f:raw=f.read(cap+1)
        require(len(raw)<=cap,reason+"-cap")
        return raw.decode("ascii")
    except (OSError,UnicodeError):
        raise Refusal(reason+"-unavailable") from None


def collect(temp):
    require(sys.platform=="linux" and os.geteuid()>0 and os.getuid()>0
            and os.sysconf("SC_PAGE_SIZE")==PAGE,"nonprivileged-linux-page-size")
    uname=os.uname()
    require(uname.sysname=="Linux" and uname.machine=="x86_64","actual-linux-x64")
    require(len(uname.release)<=256 and len(uname.version)<=512,"kernel-identity-bound")
    started=datetime.now(timezone.utc).isoformat()
    clock=time.monotonic()
    release=parse_os_release(kernel_text("/etc/os-release",8192,"os-release"))
    snapshot=parse_meminfo(kernel_text("/proc/meminfo",16*K,"meminfo"))
    mount=parse_mountinfo(kernel_text("/proc/self/mountinfo",128*K,"mountinfo"))
    member=parse_membership(kernel_text("/proc/self/cgroup",4*K,"self-cgroup"))
    root=Path("/sys/fs/cgroup")
    require(root.resolve(strict=True)==root,"cgroup-root-canonical")
    ancestors=[]
    chain=[path for path in (member,*member.parents) if path!=Path("/")]
    require(len(chain)<=32,"cgroup-ancestor-count")
    for path in chain:
        full=root/path.relative_to("/")
        require(full.resolve(strict=True)==full and full.is_dir(),"cgroup-ancestor")
        row={"path":str(path)}
        for key in ("current","max","high"):
            row[key]=memory_value(kernel_text(full/("memory."+key),64,"memory-"+key),key)
        ancestors.append(row)
    # Read the actual filesystem to be used by future root export, not an
    # advertised disk size. No allocation or write probe.
    fs=os.statvfs(temp)
    fields={key:uint(getattr(fs,key)) for key in ("f_bavail","f_favail","f_frsize","f_bsize",
                                                  "f_blocks","f_bfree","f_files","f_ffree","f_flag")}
    snapshot.update(ancestors=ancestors,export_available=fields["f_bavail"]*fields["f_frsize"],
                    export_inodes=fields["f_favail"],export_fragment=fields["f_frsize"])
    elapsed_ms=int((time.monotonic()-clock)*1000)
    require(0<=elapsed_ms<=20000,"observation-window")
    return {"measured_at_start":started,"measured_at_end":datetime.now(timezone.utc).isoformat(),
            "window_ms":elapsed_ms,"os_release":release,
            "kernel":{"system":uname.sysname,"release":uname.release,"version":uname.version,
                      "machine":uname.machine,"page_bytes":PAGE},
            "python":sys.version.split()[0],"uid":os.getuid(),"euid":os.geteuid(),
            "membership":str(member),"cgroup_mount":mount,
            "root_excluded_from_ancestor_limits":True,
            "export_filesystem":{"path":str(temp),"device":temp.stat().st_dev,**fields},
            "snapshot":snapshot}


def regular_read(path,cap):
    fd=os.open(path,os.O_RDONLY|os.O_NOFOLLOW|os.O_NONBLOCK)
    with os.fdopen(fd,"rb") as f:
        before=os.fstat(f.fileno())
        require(stat.S_ISREG(before.st_mode) and 0<=before.st_size<=cap,"receipt-file")
        raw=f.read(cap+1);after=os.fstat(f.fileno())
        require(len(raw)==before.st_size and
            (before.st_dev,before.st_ino,before.st_size,before.st_mtime_ns,before.st_ctime_ns)==
            (after.st_dev,after.st_ino,after.st_size,after.st_mtime_ns,after.st_ctime_ns),"receipt-changed")
    return raw


def write_file(path,raw):
    with path.open("xb") as f:
        f.write(raw);f.flush();os.fsync(f.fileno())


def seal(base,ctx_raw,observation,decision,*,before_publish=None):
    raw={"context.json":ctx_raw,"capacity.json":encode(observation,OBS),
         "status.json":encode({"schema":1,"scope":"capacity-metadata-only",
            "sample_complete":True,"sample_status":decision["sample_status"],
            "first_failure":decision["first_failure"],"qualification":False,
            "geometry_qualified":False,"physical_reservation":False,
            "rechecks_qualified":False,"allocated_build_12gib":False},STATUS)}
    stage=base/"stage-private";sealed=base/"sealed"
    require(not os.path.lexists(stage) and not os.path.lexists(sealed),"publication-fresh")
    manifest={"schema":1,"scope":"capacity-metadata-only",
              "files":{name:{"bytes":len(data),"sha256":sha(data)} for name,data in raw.items()},
              "payload_bytes":sum(map(len,raw.values()))}
    manifest_raw=encode(manifest,MANIFEST)
    require(sum(map(len,raw.values()))+len(manifest_raw)+FAILURE<=UPLOAD,"publication-cap")
    stage.mkdir(mode=0o700)
    for name,data in raw.items():
        require(len(data)<=RAW_CAPS[name],"raw-cap")
        write_file(stage/name,data)
    write_file(stage/"manifest.json",manifest_raw)
    require(set(x.name for x in stage.iterdir())==set(RAW_CAPS)|{"manifest.json"},"sealed-inventory")
    for name,entry in manifest["files"].items():
        data=regular_read(stage/name,RAW_CAPS[name])
        require(entry=={"bytes":len(data),"sha256":sha(data)},"sealed-hash")
    require(regular_read(stage/"manifest.json",MANIFEST)==manifest_raw,"manifest-hash")
    if before_publish:before_publish()
    for path in stage.iterdir():path.chmod(0o644)
    stage.chmod(0o755);stage.rename(sealed)
    return {"manifest_sha256":sha(manifest_raw),"total_bytes":sum(map(len,raw.values()))+len(manifest_raw)}


def verify_context(context,head,temp):
    fixed={"schema":1,"repository":REPO,"repository_id":"1473591843","event":"workflow_dispatch",
           "ref":"refs/heads/"+BRANCH,"workflow":"Mesh toolchain","workflow_ref":WORKFLOW_REF,
           "attempt":"1","runner":"github-hosted","runner_os":"Linux","runner_arch":"X64",
           "image_os":"ubuntu24","runner_temp":str(temp)}
    require(set(context)==set(fixed)|{"head","workflow_sha","run_id","runner_name","image_version"},
            "context-schema")
    require(all(context[k]==v for k,v in fixed.items()),"context-scope")
    require(re.fullmatch(r"[0-9a-f]{40}",head) and context["head"]==context["workflow_sha"]==head,
            "context-head")
    require(re.fullmatch(r"[1-9][0-9]{0,19}",context["run_id"])
            and re.fullmatch(r"[0-9.]{1,60}",context["image_version"])
            and re.fullmatch(r"[A-Za-z0-9_. -]{1,128}",context["runner_name"]),"context-image")


def failure_marker(base,context,phase,exc):
    # Independent scope marker is the only failure upload path. No private
    # staging content can turn an incomplete sample into a complete one.
    try:
        marker=base/"failure/status.json"
        regular_read(marker,FAILURE)
        reason=str(exc) if isinstance(exc,Refusal) and re.fullmatch(r"[a-zA-Z0-9_.-]{1,128}",str(exc)) else type(exc).__name__
        value={"schema":1,"scope":"capacity-metadata-only","status":"HOLD",
               "sample_complete":False,"qualification":False,"phase":phase,"reason":reason,
               "head":context["head"],"run_id":context["run_id"]}
        tmp=marker.with_name("status.new")
        write_file(tmp,encode(value,FAILURE));os.replace(tmp,marker)
    except BaseException:
        pass # original independent HOLD marker or no qualifying evidence


def main():
    env=dict(os.environ)
    require(set(env)=={"LC_ALL","RUNNER_TEMP","EXPECTED_HEAD"} and env["LC_ALL"]=="C.UTF-8",
            "sample-non-whitelisted-environment")
    temp=Path(env["RUNNER_TEMP"])
    require(temp.resolve(strict=True)==temp and temp.is_dir(),"sample-runner-temp")
    base=temp/BASE
    require(base.resolve(strict=True)==base and base.is_dir()
            and base.stat().st_uid==os.geteuid() and stat.S_IMODE(base.stat().st_mode)==0o700,
            "sample-owned-root")
    failure=base/"failure"
    require(failure.resolve(strict=True)==failure and failure.is_dir()
            and failure.stat().st_uid==os.geteuid() and stat.S_IMODE(failure.stat().st_mode)==0o700,
            "sample-owned-failure")
    ctx_raw=regular_read(base/"context.json",CTX);context=strict(ctx_raw)
    require(ctx_raw==encode(context,CTX),"context-canonical")
    verify_context(context,env["EXPECTED_HEAD"],temp)
    require(set(x.name for x in base.iterdir())=={"context.json","failure"}
            and set(x.name for x in (base/"failure").iterdir())=={"status.json"},"sample-fresh-base")
    phase="collect"
    try:
        measured=collect(temp)
        phase="assess"
        decision=decide(measured["snapshot"])
        observation={"schema":1,"scope":"capacity-metadata-only","profile":PROFILE,
                     "measured":measured,"decision":decision,
                     "source_scope":{"mounts_created":0,"profile_allocations":0,
                         "profile_writers":0,"compiler_executed":False,"build_executed":False,
                         "consumer_executed":False,"credential_reads":False,
                         "note":"only bounded receipt files, not profile or workload allocation"}}
        phase="seal"
        result=seal(base,ctx_raw,observation,decision)
        # Green step means complete sample only. A complete capacity HOLD
        # is uploaded with explicit HOLD status; never a profile gate.
        print(json.dumps({"scope":"capacity-metadata-only","sample_status":decision["sample_status"],
                          "first_failure":decision["first_failure"],**result},sort_keys=True))
    except BaseException as exc:
        failure_marker(base,context,phase,exc)
        raise SystemExit(1)


if __name__=="__main__":
    main()
