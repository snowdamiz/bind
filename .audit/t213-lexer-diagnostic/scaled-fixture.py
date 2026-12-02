"""Synthetic first-party controls at exact T2.1.3 consumer limits; no compiler."""
import errno
import json
import os
import resource
import subprocess
import sys
import tempfile
import time
from pathlib import Path

M=1024*1024
FILE=M
PY=[sys.executable,"-I","-B",str(Path(__file__).resolve())]


def emit(fd,count,byte):
    try:
        while count:
            n=os.write(fd,byte*min(count,4096))
            count-=n
        return 0
    except OSError as exc:
        if exc.errno==errno.EFBIG:return 42
        if exc.errno==errno.ENOSPC:return 43
        raise


def detached():
    Path("detached.json").write_text(json.dumps({"pid":os.getpid(),"sid":os.getsid(0),"pgrp":os.getpgrp()}))
    time.sleep(12)


def main(a):
    mode=a[0]
    if mode=="limits":
        print(json.dumps(dict(uid=os.getuid(),gid=os.getgid(),groups=os.getgroups(),
                              fsize=resource.getrlimit(resource.RLIMIT_FSIZE),core=resource.getrlimit(resource.RLIMIT_CORE),
                              cwd=os.getcwd(),tmpdir=tempfile.gettempdir())))
        return 0
    if mode=="nested-child":
        x=emit(1,FILE+(a[1]=="out"),b"o")
        y=emit(2,FILE+(a[1]=="err"),b"e")
        return x or y
    if mode=="nested":
        with tempfile.NamedTemporaryFile(prefix="nested-in-",delete=False) as inp, tempfile.NamedTemporaryFile(prefix="nested-out-",delete=False) as out, tempfile.NamedTemporaryFile(prefix="nested-err-",delete=False) as err:
            inp.write(b"i"*FILE)
            inp.flush()
            inp.seek(0)
            r=subprocess.run(PY+["nested-child",a[1]],stdin=inp,stdout=out,stderr=err,timeout=6)
            assert os.fstat(inp.fileno()).st_size==FILE and os.fstat(inp.fileno()).st_dev==os.stat(".").st_dev
            for f,fd,byte in ((out,1,b"o"),(err,2,b"e")):
                st=os.fstat(f.fileno())
                assert st.st_dev==os.stat(".").st_dev and st.st_size==FILE
                f.seek(0)
                data=f.read(FILE+1)
                assert data==byte*FILE and emit(fd,len(data),byte)==0
            return r.returncode
    if mode in ("dense","sparse","inodes","proof-dense","proof-sparse"):
        proof=mode.startswith("proof-")
        root=Path(a[1]) if proof else Path(".")
        if mode=="inodes":
            for i in range(34):
                try:(root/f"entry-{i}").touch(exist_ok=False)
                except OSError as exc:
                    if exc.errno==errno.ENOSPC:return 43
                    raise
            return 1
        for i in range(3 if proof else 5):
            try:
                with (root/f"entry-{i}").open("xb",buffering=0) as f:
                    if mode.endswith("sparse"):
                        os.ftruncate(f.fileno(),FILE)
                        try:os.ftruncate(f.fileno(),FILE+1)
                        except OSError as exc:
                            if exc.errno!=errno.EFBIG:raise
                        else:return 1
                    else:
                        r=emit(f.fileno(),FILE,b"d")
                        if r:return r
            except OSError as exc:
                if exc.errno==errno.ENOSPC:return 43
                raise
        return 42 if mode=="sparse" else 1
    if mode=="direct":
        return emit(int(a[1]),FILE+1,b"x")
    if mode=="detached":
        detached();return 0
    if mode=="owner":
        child=subprocess.Popen(PY+["detached"],start_new_session=True,stdin=subprocess.DEVNULL,
                               stdout=subprocess.DEVNULL,stderr=subprocess.DEVNULL)
        end=time.monotonic()+3
        while time.monotonic()<end:
            try:
                if json.loads(Path("detached.json").read_text())["pid"]==child.pid:break
            except (OSError,ValueError,KeyError):pass
            time.sleep(.01)
        else:return 1
        if a[1]=="failure":return 17
        if a[1]=="overflow":emit(1,FILE+1,b"x")
        time.sleep(10)
        return 0
    return 2

if __name__=="__main__":sys.exit(main(sys.argv[1:]))
