"""Metadata-only manual one-shot scope guard (embedded into the workflow)."""
import json
import os
import re
import stat
from pathlib import Path

BRANCH = "diagnostic/m17-eq-capacity-metadata-19adfd7d"
BASE = "bind-m17-eq-capacity-metadata"
REPOSITORY = "snowdamiz/bind"
REPOSITORY_ID = "1473591843"
WORKFLOW = "Mesh toolchain"
WORKFLOW_REF = REPOSITORY + "/.github/workflows/mesh-toolchain.yml@refs/heads/" + BRANCH
EXPECTED = {
    "LC_ALL": "C.UTF-8",
    "GITHUB_REPOSITORY": REPOSITORY,
    "GITHUB_REPOSITORY_ID": REPOSITORY_ID,
    "GITHUB_EVENT_NAME": "workflow_dispatch",
    "GITHUB_REF_TYPE": "branch",
    "GITHUB_REF_NAME": BRANCH,
    "GITHUB_REF": "refs/heads/" + BRANCH,
    "GITHUB_WORKFLOW": WORKFLOW,
    "GITHUB_WORKFLOW_REF": WORKFLOW_REF,
    "GITHUB_RUN_ATTEMPT": "1",
    "GITHUB_SERVER_URL": "https://github.com",
    "GITHUB_API_URL": "https://api.github.com",
    "RUNNER_ENVIRONMENT": "github-hosted",
    "RUNNER_OS": "Linux",
    "RUNNER_ARCH": "X64",
    "ImageOS": "ubuntu24",
}
DYNAMIC = {"EXPECTED_HEAD", "GITHUB_SHA", "GITHUB_WORKFLOW_SHA", "GITHUB_RUN_ID",
           "ImageVersion", "RUNNER_NAME", "RUNNER_TEMP", "GITHUB_EVENT_PATH"}


class Refusal(Exception):
    pass


def require(ok, reason):
    if not ok:
        raise Refusal(reason)


def strict(raw):
    def pairs(items):
        result = {}
        for key, value in items:
            require(key not in result, "duplicate-json-key")
            result[key] = value
        return result
    return json.loads(raw, object_pairs_hook=pairs,
                      parse_constant=lambda _: (_ for _ in ()).throw(Refusal("json-constant")))


def encode(value, maximum):
    raw = (json.dumps(value, sort_keys=True, separators=(",", ":"), allow_nan=False)+"\n").encode()
    require(len(raw) <= maximum, "receipt-cap")
    return raw


def exact_context(env, event):
    require(set(env) == set(EXPECTED) | DYNAMIC, "non-whitelisted-environment")
    require(all(env.get(k) == v for k, v in EXPECTED.items()), "non-exact-scope")
    head = env["EXPECTED_HEAD"]
    require(re.fullmatch(r"[0-9a-f]{40}", head) and head == env["GITHUB_SHA"] == env["GITHUB_WORKFLOW_SHA"],
            "non-exact-head")
    require(re.fullmatch(r"[1-9][0-9]{0,19}", env["GITHUB_RUN_ID"]), "invalid-run-id")
    require(re.fullmatch(r"[0-9.]{1,60}", env["ImageVersion"])
            and re.fullmatch(r"[A-Za-z0-9_. -]{1,128}", env["RUNNER_NAME"]), "runner-image")
    require(event["repository"]["full_name"] == REPOSITORY
            and event["repository"]["id"] == int(REPOSITORY_ID)
            and event["ref"] in (BRANCH, "refs/heads/"+BRANCH)
            and event["inputs"] == {"expected_head": head}, "non-exact-event")
    temp=env["RUNNER_TEMP"]
    require(len(temp)<=1024 and re.fullmatch(r"/[A-Za-z0-9_./-]+",temp), "runner-temp-path")
    return {"schema":1,"head":head,"workflow_sha":env["GITHUB_WORKFLOW_SHA"],
            "run_id":env["GITHUB_RUN_ID"],"attempt":"1","repository":REPOSITORY,
            "repository_id":REPOSITORY_ID,"event":"workflow_dispatch","ref":"refs/heads/"+BRANCH,
            "workflow":WORKFLOW,"workflow_ref":WORKFLOW_REF,
            "runner":"github-hosted","runner_name":env["RUNNER_NAME"],"runner_os":"Linux",
            "runner_arch":"X64","image_os":"ubuntu24","image_version":env["ImageVersion"],
            "runner_temp":temp}


def regular_read(path, cap):
    fd=os.open(path,os.O_RDONLY|os.O_NOFOLLOW|os.O_NONBLOCK)
    with os.fdopen(fd,"rb") as f:
        st=os.fstat(f.fileno())
        require(stat.S_ISREG(st.st_mode) and 0<=st.st_size<=cap,"input-file")
        raw=f.read(cap+1)
        after=os.fstat(f.fileno())
        require(len(raw)==st.st_size and (st.st_dev,st.st_ino,st.st_size,st.st_mtime_ns,st.st_ctime_ns)==
                (after.st_dev,after.st_ino,after.st_size,after.st_mtime_ns,after.st_ctime_ns),"input-changed")
    return raw


def write_exclusive(path, value, cap):
    raw=encode(value,cap)
    with path.open("xb") as f:
        f.write(raw);f.flush();os.fsync(f.fileno())


def main():
    # Only selected nonsecret metadata was passed by env -i.
    env=dict(os.environ)
    require(set(env)==set(EXPECTED)|DYNAMIC and all(env.get(k)==v for k,v in EXPECTED.items()),
            "non-exact-scope")
    temp=Path(env["RUNNER_TEMP"])
    require(temp.is_absolute() and temp.resolve(strict=True)==temp and temp.is_dir(),"runner-temp")
    event=Path(env["GITHUB_EVENT_PATH"])
    require(event.is_absolute() and event.resolve(strict=True)==event
            and event.is_relative_to(temp),"event-path")
    context=exact_context(env,strict(regular_read(event,128*1024)))
    require(os.geteuid()>0,"metadata-nonprivileged-only")
    base=temp/BASE
    require(not os.path.lexists(base),"fresh-metadata-root")
    base.mkdir(mode=0o700);(base/"failure").mkdir(mode=0o700)
    marker={"schema":1,"status":"HOLD","sample_complete":False,"qualification":False,
            "scope":"capacity-metadata-only","reason":"complete-observation-absent",
            "head":context["head"],"run_id":context["run_id"]}
    write_exclusive(base/"failure/status.json",marker,4096)
    write_exclusive(base/"context.json",context,4096)


if __name__=="__main__":
    main()
