"""Held Eq consumer-scale contract. Pure admission/sizing and read-only probes.

No process, mount, fixture, build, download or publication is started here.
"""
import json
import os
import re
import sys
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parent/"m17-contained"))
import consumer as consumer
from containment import bounded_read, digest, encode, require, Refusal

K, M, G, PAGE = 1024, 1024**2, 1024**3, 4096
AUTHORITY = json.loads(bounded_read(HERE/"profile-authority.json",16*K))
PROFILE = consumer.relay.STORAGE_PROFILE
# Exact simultaneous potential live allocation, not measured usage.
# root-file means root-only copy is bounded in source; no inherited child
# fsize assertion for those root writes.
VOLUMES = {
    "target": {"live":513*M,"inodes":128,"child_file":30*K,"root_file":512*M,
               "executable":True,"root_owned":True},
    "receipts":{"live":2*M,"inodes":128,"child_file":30*K,"root_file":30*K,
                "executable":False,"root_owned":False},
    "journal":{"live":256*K,"inodes":64,"child_file":30*K,"root_file":64*K,
               "executable":False,"root_owned":True},
    "proof":{"live":8*M,"inodes":256,"child_file":30*K,"root_file":None,
             "executable":False,"root_owned":False},
    "build":{"live":12*G,"inodes":262144,"child_file":2*G,"root_file":None,
             "executable":True,"root_owned":False},
    "outer":{"live":80*M,"inodes":4096,"child_file":30*K,"root_file":None,
             "executable":False,"root_owned":True},
}
FULL_LIVE = sum(v["live"] for v in VOLUMES.values())
RAM_HEADROOM = 2*G
RAM_REQUIRED = FULL_LIVE + RAM_HEADROOM
HOST_DISK_HEADROOM = 64*M
HOST_INODE_HEADROOM = 128
# Actual normal-disk raw export + final staging can coexist up to two
# publication envelopes. This is an observed disk admission, not a quota.
HOST_FILES = len(consumer.CAPS)+(len(consumer.CAPS)+2)+4
ROW_COUNT = len(consumer.COMMANDS)
CALLS = consumer.RELAY_PLAN
FILES = len(consumer.CAPS)
SEALED = FILES+2


def exact_profile():
    require((FULL_LIVE,RAM_REQUIRED)==(13517455360,15664939008),"live-envelope")
    require((ROW_COUNT,FILES,SEALED,len(CALLS))==(397,1463,1465,10),"inventory")
    require(sum(v["proof_slots"] for v in CALLS.values())==8
            and consumer.PROOF_TOTAL==8*M,"proof-reserve")
    for label,key in (("target","target"),("receipts","nested_receipts"),
                      ("journal","journal"),("proof","proof"),("build","build"),
                      ("outer","outer_work_required")):
        require(VOLUMES[label]["live"]==PROFILE[key+"_live"]
                and VOLUMES[label]["inodes"]==PROFILE[key+"_inodes"],"profile-drift")
    require(VOLUMES["build"]["child_file"]==PROFILE["build_file"]
            and VOLUMES["proof"]["child_file"]==PROFILE["proof_file"],"file-profile")
    require(PROFILE["outer_publication_bound"]<=consumer.UPLOAD
            and PROFILE["outer_work_allocated_reserve"]<=VOLUMES["outer"]["live"]
            and PROFILE["outer_work_inode_reserve"]<=VOLUMES["outer"]["inodes"],"outer-reservation")
    return {"volumes":VOLUMES,"potential_live_bytes":FULL_LIVE,"ram_headroom":RAM_HEADROOM,
            "ram_required_before_allocation":RAM_REQUIRED,"raw_members":FILES,
            "sealed_members":SEALED,"commands":ROW_COUNT,"relay_calls":len(CALLS),
            "consumer_profile":PROFILE}


def authorize():
    # A deliberate source change and separate exact protected review are
    # required. No runtime arguments/env can fill these authority fields.
    require(AUTHORITY["actual_run_authorization"] is not None
            and AUTHORITY["fixture_binary_binding"] is not None,
            "HOLD: exact consumer-scale profile and inert fixture are not authorized")
    require(AUTHORITY["consumer_activation"] is None
            and consumer.SHARED_RELAY_SOURCE is None
            and consumer.SCALED_LIMITS_ACTUAL_AUDIT is None
            and consumer.OUTER_STORAGE_SOURCE is None,"consumer-must-remain-held")
    return AUTHORITY["actual_run_authorization"],AUTHORITY["fixture_binary_binding"]


def uint(v):
    require(type(v) is int and v>=0,"capacity-value")
    return v


def host_export_need(fragment):
    require(type(fragment)is int and PAGE<=fragment<=64*K and fragment & (fragment-1)==0,
            "export-fragment")
    # Explicit root write envelope including both logical copies and
    # per-file rounding; normal fs metadata/other consumers are not a
    # hard quota. Reserve independent extra disk/inode headroom.
    return 2*consumer.UPLOAD + (FILES+SEALED)*(fragment-1)+4*fragment+HOST_DISK_HEADROOM


def assess(snapshot, *, already_allocated=0):
    """Admission only. Never call a geometry result an allocated reservation."""
    exact_profile()
    require(set(snapshot)=={"mem_total","mem_available","swap_total","swap_free","ancestors",
                            "export_available","export_inodes","export_fragment"},"capacity-schema")
    require(0<=uint(already_allocated)<=FULL_LIVE,"own-allocation-account")
    memtotal, available = uint(snapshot["mem_total"]), uint(snapshot["mem_available"])
    require(available<=memtotal and uint(snapshot["swap_free"])<=uint(snapshot["swap_total"]),
            "capacity-observation")
    require(memtotal>=RAM_REQUIRED,"host-total-below-full-profile")
    # Do not assume allocated tmpfs pages remain resident if the host shows
    # any swap use. With observed unused swap, only measured own allocation
    # is credited; otherwise keep the full prospective host requirement.
    credited=already_allocated if snapshot["swap_total"]==snapshot["swap_free"] else 0
    remaining=FULL_LIVE-credited
    require(available>=remaining+RAM_HEADROOM,"host-available-below-full-profile")
    rows=snapshot["ancestors"]
    require(isinstance(rows,list) and len(rows)<=32,"memory-ancestor-schema")
    limits=[]
    for row in rows:
        require(set(row)=={"path","current","max","high"} and isinstance(row["path"],str)
                and row["path"].startswith("/") and row["path"]!="/","memory-ancestor")
        current=uint(row["current"])
        for key in ("max","high"):
            limit=row[key]
            if limit == "max":
                continue
            limit=uint(limit)
            headroom=max(0,limit-current)
            # Exact common Owner launches into fresh root cgroups. We cannot
            # infer that our tmpfs allocation is charged to the supervisor's
            # ancestor, so deliberately do not subtract it here.
            require(headroom>=RAM_REQUIRED,"cgroup-memory-headroom")
            limits.append({"path":row["path"],"kind":key,"headroom":headroom})
    fragment=uint(snapshot["export_fragment"])
    disk_need=host_export_need(fragment)
    require(uint(snapshot["export_available"])>=disk_need,"host-export-space")
    require(uint(snapshot["export_inodes"])>=HOST_FILES+HOST_INODE_HEADROOM,"host-export-inodes")
    return {"scope":"prospective-capacity-observation-only","geometry":False,
            "allocated_build_12gib":False,"swap_counted":False,
            "observed_own_allocated":already_allocated,"credited_own_allocated":credited,
            "remaining_potential":remaining,"required_host_available":remaining+RAM_HEADROOM,
            "required_finite_ancestor_headroom":RAM_REQUIRED,
            "observed_finite_ancestor_limits":limits,"host_export_required":disk_need,
            "host_export_inode_required":HOST_FILES+HOST_INODE_HEADROOM,
            "observed":snapshot}


def read_kernel(path, cap):
    with Path(path).open("rb") as f:
        raw=f.read(cap+1)
    require(len(raw)<=cap,"kernel-metadata-limit")
    return raw.decode("ascii")


def parse_meminfo(text):
    wanted={"MemTotal":"mem_total","MemAvailable":"mem_available","SwapTotal":"swap_total","SwapFree":"swap_free"}
    value={}
    for line in text.splitlines():
        name,sep,tail=line.partition(":")
        if name in wanted:
            require(sep and wanted[name] not in value,"meminfo-duplicate")
            match=re.fullmatch(r"\s*([0-9]+)\s+kB\s*",tail)
            require(match is not None,"meminfo-unit")
            value[wanted[name]]=int(match.group(1))*K
    require(set(value)==set(wanted.values()),"meminfo-required")
    return value


def parse_membership(text):
    require(re.fullmatch(r"0::/(?:[A-Za-z0-9_.@:+-]+/)*[A-Za-z0-9_.@:+-]*\n?",text) is not None,
            "unified-membership")
    path=Path(text.strip()[3:])
    require(path.is_absolute() and ".." not in path.parts and "." not in path.parts,
            "cgroup-path")
    return path


def read_admission(export_parent):
    """Future Linux supervisor only; exact read-only capacities before mounts."""
    require(sys.platform=="linux" and os.sysconf("SC_PAGE_SIZE")==PAGE,"linux-capacity")
    value=parse_meminfo(read_kernel("/proc/meminfo",16*K))
    member=parse_membership(read_kernel("/proc/self/cgroup",4*K))
    root=Path("/sys/fs/cgroup")
    require(root.resolve(strict=True)==root,"cgroup-root")
    ancestors=[]
    for path in (member,*member.parents):
        if path==Path("/"):
            continue # root cgroup has no ancestor max; host available still required
        full=root/path.relative_to("/")
        require(full.resolve(strict=True)==full and full.is_dir(),"cgroup-ancestor")
        row={"path":str(path)}
        for key in ("current","max","high"):
            raw=read_kernel(full/("memory."+key),64).strip()
            require(raw=="max" and key!="current" or re.fullmatch(r"[0-9]+",raw),"memory-value")
            row[key]="max" if raw=="max" else int(raw)
        ancestors.append(row)
    fs=os.statvfs(export_parent)
    value.update(ancestors=ancestors,export_available=fs.f_bavail*fs.f_frsize,
                 export_inodes=fs.f_favail,export_fragment=fs.f_frsize)
    return value


def recheck_stages():
    stages=["mount-"+name for name in VOLUMES]
    for name in VOLUMES:
        stages.extend((name+"-file",name+("-inode-sample" if name=="build" else "-inodes")))
        if name in ("receipts","journal","proof","outer"):
            stages.extend((name+"-allocated-filler",name+"-allocated"))
    stages.extend(("target-fixture","target-inert-equivalent","relay-ten","relay-sticky",
                   "outer-raw","outer-private-stage","host-export-raw","final-host-seal"))
    require(len(stages)==34 and len(set(stages))==34,"capacity-recheck-plan")
    return stages


def inert_stream_sizes():
    """Exact names and budget use, never compiler command output."""
    caps=consumer.CAPS
    result={}
    left={"workflow":consumer.WORKFLOW,"qualification":consumer.QUALIFICATION-consumer.RELAY_RESERVED}
    for label in consumer.COMMANDS:
        lane="workflow" if label in consumer.WORKFLOW_COMMANDS else "qualification"
        count=min(consumer.COMMAND,left[lane])
        out=min(consumer.STREAM,count)
        err=count-out
        result[label+".stdout"]=out;result[label+".stderr"]=err
        left[lane]-=count
    require(left=={"workflow":0,"qualification":0},"synthetic-direct-lane")
    for name in caps:
        if name.endswith(".mesh-proof.json"):
            result[name]=caps[name] # inert bytes, not proofs
    return result


def inert_calls():
    """Ten exact IDs, source fixture-only argv and project cwd projection."""
    rows={}
    for i,(label,row) in enumerate(sorted(CALLS.items())):
        # Exercise both single-stream and split combined boundaries.
        out=(30*K,0,15*K)[i%3]
        rows[label]={"case":row["project_id"],"out":out,"err":30*K-out,
                     "exit":row["expected_rc"],"total":30*K}
    require(len(rows)==10 and sum(r["total"] for r in rows.values())==300*K,"calls")
    return rows


def inert_payload_bytes():
    total=sum(inert_stream_sizes().values())+sum(r["total"] for r in inert_calls().values())+437*consumer.META
    require(total==26562560 and total+consumer.STATUS+consumer.MANIFEST+consumer.FAILURE
            <=PROFILE["outer_publication_bound"],"exact-synthetic-payload")
    return total


def padded_metadata(name, evidence=None):
    # Known synthetic-only structured metadata, padded to full existing 8KiB
    # cap without ever pretending an actual command/proof result.
    value={"scope":"inert-consumer-scale-only","name":name,"qualification":False,
           "evidence":evidence,"padding":""}
    base=encode(value,consumer.META)
    value["padding"]="x"*(consumer.META-len(base))
    raw=encode(value,consumer.META)
    require(len(raw)==consumer.META,"metadata-cap-fixture")
    return raw
