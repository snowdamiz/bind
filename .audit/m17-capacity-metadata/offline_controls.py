"""Pure synthetic guards/arithmetic and tiny ordinary-file receipt fixtures."""
import ast
import copy
import json
import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

import scope
import sample
import render_workflow as render

HERE=Path(__file__).resolve().parent
ROOT=HERE.parents[1]
sys.path.insert(0,str(HERE.parent/"m17-consumer-scale"))
import scale_profile as reviewed
from containment import Refusal as ProfileRefusal


def env_for(temp):
    return dict(scope.EXPECTED,EXPECTED_HEAD="a"*40,GITHUB_SHA="a"*40,
        GITHUB_WORKFLOW_SHA="a"*40,GITHUB_RUN_ID="12345",ImageVersion="20261129.29.1",
        RUNNER_NAME="GitHub Actions 1000036774",RUNNER_TEMP=str(temp),GITHUB_EVENT_PATH=str(temp/"event.json"))


def event_for(env):
    return {"repository":{"full_name":scope.REPOSITORY,"id":int(scope.REPOSITORY_ID)},
            "ref":scope.BRANCH,"inputs":{"expected_head":env["EXPECTED_HEAD"]}}


def snapshot():
    return {"mem_total":16*sample.G,"mem_available":sample.RAM_REQUIRED,
            "swap_total":8*sample.G,"swap_free":8*sample.G,
            "ancestors":[{"path":"/test.slice","current":sample.G,
                          "max":sample.RAM_REQUIRED+sample.G,"high":"max"}],
            "export_available":sample.host_export_need(4096),
            "export_inodes":sample.INODES_REQUIRED,"export_fragment":4096}


def verify_seal(path):
    names={"context.json","capacity.json","status.json","manifest.json"}
    assert {x.name for x in path.iterdir()}==names
    manifest=json.loads((path/"manifest.json").read_bytes())
    assert set(manifest["files"])==names-{"manifest.json"}
    for name,entry in manifest["files"].items():
        raw=(path/name).read_bytes()
        assert entry=={"bytes":len(raw),"sha256":sample.sha(raw)}
    assert manifest["payload_bytes"]==sum(x["bytes"] for x in manifest["files"].values())
    assert sum(x.stat().st_size for x in path.iterdir())+sample.FAILURE<=sample.UPLOAD
    return json.loads((path/"status.json").read_bytes())


class Metadata(unittest.TestCase):
    def test_exact_scope_and_no_credentials(self):
        env=env_for(Path("/synthetic-temp"));event=event_for(env)
        ctx=scope.exact_context(env,event)
        sample.verify_context(ctx,"a"*40,Path("/synthetic-temp"))
        for key,value in (
            ("GITHUB_REPOSITORY","Snowdamiz/bind"),("GITHUB_REPOSITORY_ID","999"),
            ("GITHUB_EVENT_NAME","push"),("GITHUB_REF","refs/heads/main"),
            ("GITHUB_REF_NAME","main"),("GITHUB_WORKFLOW_REF",scope.WORKFLOW_REF.upper()),
            ("GITHUB_RUN_ATTEMPT","2"),("EXPECTED_HEAD","A"*40),
            ("GITHUB_SHA","b"*40),("GITHUB_WORKFLOW_SHA","c"*40),("RUNNER_ENVIRONMENT","self-hosted"),
            ("RUNNER_ARCH","ARM64"),("ImageOS","ubuntu22"),("ImageVersion","invalid")):
            with self.subTest(key=key),self.assertRaises(scope.Refusal):
                scope.exact_context(dict(env,**{key:value}),event)
        with self.assertRaisesRegex(scope.Refusal,"environment"):
            scope.exact_context(dict(env,GITHUB_TOKEN="synthetic-never-read"),event)
        bad=copy.deepcopy(event);bad["inputs"]["secret"]="synthetic"
        with self.assertRaises(scope.Refusal):scope.exact_context(env,bad)
        bad=copy.deepcopy(event);bad["ref"]="main"
        with self.assertRaises(scope.Refusal):scope.exact_context(env,bad)
        with self.assertRaises(scope.Refusal):scope.strict(b'{"a":1,"a":2}')
        with self.assertRaises(sample.Refusal):sample.strict(b'{"a":1,"a":2}')

    def test_exact_reviewed_profile_and_arithmetic_parity(self):
        commit=sample.PROFILE["bind_profile_commit"]
        self.assertEqual(subprocess.check_output(["git","-C",ROOT,"rev-parse",commit+"^{tree}"],text=True).strip(),
                         sample.PROFILE["bind_profile_tree"])
        for path,key in (
            (".audit/m17-consumer-scale/scale_profile.py","scale_profile_sha256"),
            (".audit/m17-consumer-scale/profile-authority.json","profile_authority_sha256"),
            (".audit/m17-contained/relay_adapter.py","consumer_adapter_sha256")):
            raw=subprocess.check_output(["git","-C",ROOT,"show",f"{commit}:{path}"])
            self.assertEqual(sample.sha(raw),sample.PROFILE[key])
        self.assertEqual(sample.FULL,reviewed.FULL_LIVE)
        self.assertEqual(sample.RAM_REQUIRED,reviewed.RAM_REQUIRED)
        self.assertEqual(sample.INODES_REQUIRED,reviewed.HOST_FILES+reviewed.HOST_INODE_HEADROOM)
        for fragment in (4096,8192,16384,65536):
            self.assertEqual(sample.host_export_need(fragment),reviewed.host_export_need(fragment))
        good=snapshot();cases=[good]
        for key in ("mem_available","export_available","export_inodes"):
            x=copy.deepcopy(good);x[key]-=1;cases.append(x)
        x=copy.deepcopy(good);x["mem_total"]=sample.RAM_REQUIRED-1;x["mem_available"]=x["mem_total"];cases.append(x)
        for kind in ("max","high"):
            x=copy.deepcopy(good);x["ancestors"][0][kind]=sample.RAM_REQUIRED+sample.G-1;cases.append(x)
        x=copy.deepcopy(good);x["export_fragment"]=1024;cases.append(x)
        x=copy.deepcopy(good);x["ancestors"]=[];cases.append(x)
        x=copy.deepcopy(good);x["mem_available"]=12*sample.G;x["swap_total"]=x["swap_free"]=64*sample.G;cases.append(x)
        for x in cases:
            result=sample.decide(x)
            try:reviewed.assess(x)
            except ProfileRefusal as e:
                self.assertEqual(result["sample_status"],"HOLD")
                self.assertEqual(result["first_failure"],str(e))
            else:
                self.assertEqual(result["sample_status"],"PASS")
                self.assertIsNone(result["first_failure"])
            self.assertFalse(result["qualification"])
            self.assertFalse(result["physical_reservation"])
            self.assertFalse(result["allocated_build_12gib"])
            self.assertFalse(result["rechecks_qualified"])
            self.assertFalse(result["swap_counted"])
        # Preserve failed memory and disk/cgroup observations even when
        # the exact reviewed admission algorithm would stop at first failure.
        x=copy.deepcopy(good);x["mem_available"]=12*sample.G
        x["ancestors"][0]["max"]=sample.RAM_REQUIRED
        x["export_available"]=0;x["export_inodes"]=0
        result=sample.decide(x)
        self.assertEqual(result["failed_checks"],["host-available-below-full-profile",
                  "cgroup-memory-headroom","host-export-space","host-export-inodes"])

    def test_pseudo_file_parsers_and_bounds(self):
        self.assertEqual(sample.parse_meminfo("MemTotal: 16384 kB\nMemAvailable: 8192 kB\nSwapTotal: 0 kB\nSwapFree: 0 kB\n")["mem_total"],16*sample.M)
        with self.assertRaises(sample.Refusal):sample.parse_meminfo("MemTotal: 1 bytes\n")
        with self.assertRaises(sample.Refusal):sample.parse_meminfo("MemTotal: 1 kB\nMemTotal: 2 kB\n")
        self.assertEqual(sample.parse_membership("0::/test.slice/job\n"),Path("/test.slice/job"))
        self.assertEqual(sample.parse_membership("0::/\n"),Path("/"))
        for text in ("5:memory:/x\n","0::/../x\n","0::/x\n0::/y\n"):
            with self.assertRaises(sample.Refusal):sample.parse_membership(text)
        m="29 25 0:26 / /sys/fs/cgroup rw,nosuid,nodev,noexec - cgroup2 cgroup rw\n"
        self.assertEqual(sample.parse_mountinfo(m)["type"],"cgroup2")
        with self.assertRaises(sample.Refusal):sample.parse_mountinfo(m.replace("cgroup2","cgroup"))
        with self.assertRaises(sample.Refusal):sample.parse_mountinfo(m+m)
        self.assertEqual(sample.parse_os_release('ID=ubuntu\nVERSION_ID="24.04"\nPRETTY_NAME="Ubuntu 24.04.5 LTS"\n')["VERSION_ID"],"24.04")
        with self.assertRaises(sample.Refusal):sample.parse_os_release('ID=ubuntu\nVERSION_ID="22.04"')
        self.assertEqual(sample.memory_value("max\n","max"),"max")
        with self.assertRaises(sample.Refusal):sample.memory_value("max","current")
        # Worst compact reference geometry: 32 rows; no repeated long paths
        # in the per-limit arithmetic. Receipt budget is still fail-closed.
        x=snapshot();x["ancestors"]=[]
        for i in range(32):
            path="/"+("a"*500)+"/"+str(i)
            x["ancestors"].append({"path":path,"current":2**63,"max":2**64-1,"high":2**64-1})
        data={"schema":1,"scope":"synthetic-only","profile":sample.PROFILE,
              "measured":{"snapshot":x,"measured_at_start":"0"*40,"measured_at_end":"0"*40,
                "window_ms":20000,"os_release":{"ID":"ubuntu","VERSION_ID":"24.04",
                "PRETTY_NAME":"a"*160,"VERSION_CODENAME":"a"*160},
                "kernel":{"system":"Linux","release":"x"*256,"version":"y"*512,
                          "machine":"x86_64","page_bytes":4096},
                "python":"3.12.99","uid":1001,"euid":1001,"membership":"/"+"x"*511,
                "cgroup_mount":{"id":"9"*16,"device":"9"*12+":"+"9"*12,"root":"/",
                "mountpoint":"/sys/fs/cgroup","options":"x"*256,"type":"cgroup2"},
                "root_excluded_from_ancestor_limits":True,"export_filesystem":{"path":"/"+"x"*1023,
                    "device":2**64-1,**{k:2**64-1 for k in ("f_bavail","f_favail","f_frsize","f_bsize",
                      "f_blocks","f_bfree","f_files","f_ffree","f_flag")}}},
              "decision":sample.decide(x),"source_scope":{"mounts_created":0,"profile_allocations":0,
              "profile_writers":0,"compiler_executed":False,"build_executed":False,
              "consumer_executed":False,"credential_reads":False,
              "note":"only bounded receipt files, not profile or workload allocation"}}
        size=len(sample.encode(data,sample.OBS))
        self.assertLess(size,sample.OBS)
        print(json.dumps({"scope":"synthetic-arithmetic-only","max_ancestor_fixture_bytes":size,
            "potential_live_bytes":sample.FULL,"required_ram_bytes":sample.RAM_REQUIRED,
            "required_export_4k":sample.host_export_need(4096),"required_export_inodes":sample.INODES_REQUIRED},
            sort_keys=True))

    def test_complete_hold_and_incomplete_marker(self):
        # Ordinary local file fixtures only. Actual collect() is never
        # executed. A green sample step means evidence complete, not PASS.
        for outcome in ("HOLD","PASS","incomplete"):
            with self.subTest(outcome=outcome),tempfile.TemporaryDirectory() as td:
                temp=Path(td).resolve()
                env=env_for(temp)
                Path(env["GITHUB_EVENT_PATH"]).write_text(json.dumps(event_for(env)))
                with patch.dict(os.environ,env,clear=True):scope.main()
                base=temp/scope.BASE
                snap=snapshot()
                if outcome=="HOLD":snap["mem_available"]-=1
                args={"LC_ALL":"C.UTF-8","RUNNER_TEMP":str(temp),"EXPECTED_HEAD":env["EXPECTED_HEAD"]}
                with patch.dict(os.environ,args,clear=True):
                    if outcome=="incomplete":
                        with patch.object(sample,"collect",side_effect=sample.Refusal("memory-current-unavailable")):
                            with self.assertRaises(SystemExit):sample.main()
                        self.assertFalse((base/"sealed").exists())
                        marker=json.loads((base/"failure/status.json").read_bytes())
                        self.assertFalse(marker["sample_complete"])
                        self.assertEqual(marker["reason"],"memory-current-unavailable")
                    else:
                        with patch.object(sample,"collect",return_value={"scope":"synthetic fixture only","snapshot":snap}):
                            sample.main()
                        status=verify_seal(base/"sealed")
                        self.assertEqual(status["sample_status"],outcome)
                        self.assertTrue(status["sample_complete"])
                        self.assertFalse(status["qualification"])
        with tempfile.TemporaryDirectory() as td:
            base=Path(td);(base/"failure").mkdir()
            (base/"failure/status.json").write_bytes(b'{"status":"HOLD"}\n')
            result=sample.decide(snapshot())
            def interrupt():raise sample.Refusal("synthetic-interruption")
            with self.assertRaises(sample.Refusal):
                sample.seal(base,b"{}\n",{"synthetic":True},result,before_publish=interrupt)
            self.assertFalse((base/"sealed").exists())
            self.assertTrue((base/"stage-private").is_dir())
            self.assertEqual((base/"failure/status.json").read_bytes(),b'{"status":"HOLD"}\n')

    def test_workflow_exact_embeds_and_no_producer(self):
        import yaml
        raw=(ROOT/".github/workflows/mesh-toolchain.yml").read_text()
        self.assertEqual(raw,render.render())
        wf=yaml.load(raw,Loader=yaml.BaseLoader)
        self.assertEqual(list(wf["on"]),["workflow_dispatch"])
        self.assertEqual(wf["permissions"],{})
        self.assertEqual(set(wf["jobs"]),{"capacity-metadata"})
        job=wf["jobs"]["capacity-metadata"]
        self.assertEqual(job["runs-on"],"ubuntu-24.04")
        self.assertEqual(len(job["steps"]),4)
        for step,filename,tag in zip(job["steps"][:2],["scope.py","sample.py"],["PY_SCOPE","PY_SAMPLE"]):
            script=step["run"]
            subprocess.run(["bash","-n"],input=script,text=True,check=True)
            embedded=script.split("<<'"+tag+"'\n",1)[1].rsplit("\n"+tag+"\n",1)[0]+"\n"
            self.assertEqual(embedded,(HERE/filename).read_text())
            tree=ast.parse(embedded)
            imported={alias.name for node in ast.walk(tree) if isinstance(node,ast.Import) for alias in node.names}
            self.assertNotIn("subprocess",imported)
            self.assertNotIn("socket",imported)
            self.assertNotIn("requests",imported)
            self.assertNotIn("ctypes",imported)
        for step in job["steps"][2:]:
            self.assertEqual(step["uses"],"actions/upload-artifact@cf430e030ddbb5b0abf93d22962f4752f3646cd9")
        self.assertEqual(job["steps"][2]["with"]["path"],
                         "${{ runner.temp }}/bind-m17-eq-capacity-metadata/sealed")
        self.assertEqual(job["steps"][3]["with"]["path"],
                         "${{ runner.temp }}/bind-m17-eq-capacity-metadata/failure/status.json")
        self.assertNotIn("actions/checkout",raw)
        self.assertNotIn("sudo ",raw)
        self.assertNotIn("secrets.",raw)


if __name__=="__main__":
    unittest.main()
