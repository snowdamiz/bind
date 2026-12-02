"""Fixed first-party future Linux probe, not a build or task producer."""
import errno
import json
import os
import resource
import stat
import sys
from pathlib import Path

PAGE=4096
SMALL=30*1024
BUILD=2*1024**3


def check(ok):
    if not ok:
        raise RuntimeError("inert-scale-probe-refused")


def error_code(fn, allowed):
    try:
        fn()
    except OSError as e:
        check(e.errno in allowed)
        return e.errno
    raise RuntimeError("expected-kernel-refusal")


def fs(path):
    v=os.statvfs(path)
    return {"capacity":v.f_blocks*v.f_frsize,"available":v.f_bavail*v.f_frsize,
            "allocated":(v.f_blocks-v.f_bfree)*v.f_frsize,"block":v.f_frsize,
            "inodes":v.f_files,"inodes_free":v.f_ffree}


def file_probe(limit):
    path=Path("sparse")
    fd=os.open(path,os.O_CREAT|os.O_EXCL|os.O_RDWR,0o600)
    try:
        os.ftruncate(fd,limit)
        sparse=os.fstat(fd)
        check(sparse.st_size==limit and sparse.st_blocks==0)
        # One actual byte at the last allowed offset; logical size and
        # allocated blocks are separate, even for the 2 GiB build file.
        check(os.pwrite(fd,b"x",limit-1)==1)
        st=os.fstat(fd)
        check(st.st_size==limit and 0<st.st_blocks*512<=PAGE)
        truncate=error_code(lambda:os.ftruncate(fd,limit+1),{errno.EFBIG})
        write=error_code(lambda:os.pwrite(fd,b"x",limit),{errno.EFBIG})
        check(os.fstat(fd).st_size==limit)
        return {"logical":st.st_size,"sparse_allocated":sparse.st_blocks*512,
                "allocated":st.st_blocks*512,"truncate_errno":truncate,"write_errno":write}
    finally:
        os.close(fd)
        path.unlink()


def allocated_probe():
    before=fs(Path.cwd())
    check(before["available"]==PAGE)
    path=Path("allocated")
    fd=os.open(path,os.O_CREAT|os.O_EXCL|os.O_RDWR,0o600)
    try:
        check(os.write(fd,b"x"*PAGE)==PAGE)
        refused=error_code(lambda:os.write(fd,b"x"*PAGE),{errno.ENOSPC})
        st=os.fstat(fd)
        after=fs(Path.cwd())
        check(st.st_size==PAGE and st.st_blocks*512==PAGE and after["available"]==0)
        return {"before":before,"after":after,"errno":refused,
                "logical":st.st_size,"allocated":st.st_blocks*512}
    finally:
        os.close(fd)
        path.unlink()


def inode_probe(exhaust):
    before=fs(Path.cwd())
    count=before["inodes_free"] if exhaust else 32
    check(0<count<=4096 and before["inodes_free"]>=count)
    made=[]
    try:
        for i in range(count):
            path=Path("inode-"+str(i))
            fd=os.open(path,os.O_CREAT|os.O_EXCL|os.O_WRONLY,0o600)
            os.close(fd)
            made.append(path)
        after=fs(Path.cwd())
        check(before["inodes_free"]-after["inodes_free"]==count)
        check(after["allocated"]==before["allocated"])
        refused=None
        if exhaust:
            check(after["inodes_free"]==0)
            def extra():
                fd=os.open("unexpected-extra",os.O_CREAT|os.O_EXCL|os.O_WRONLY,0o600)
                os.close(fd)
            refused=error_code(extra,{errno.ENOSPC})
        return {"count":count,"exhausted":exhaust,"errno":refused,"before":before,"after":after}
    finally:
        for path in made:path.unlink()
        check(fs(Path.cwd())==before)


def permission_probe(target,authority):
    target,authority=Path(target),Path(authority)
    check(target.is_absolute() and authority.is_absolute())
    check(os.statvfs(target).f_flag & os.ST_RDONLY)
    def writable(path):
        fd=os.open(path,os.O_WRONLY)
        os.close(fd)
    anchor=error_code(lambda:writable(authority/"anchor"),{errno.EACCES,errno.EPERM})
    frozen=error_code(lambda:writable(target/"fixture"),{errno.EACCES,errno.EPERM,errno.EROFS})
    check(not os.access(authority,os.W_OK) and not os.access(authority.parent,os.W_OK)
          and os.access(authority/"records",os.W_OK))
    return {"anchor_errno":anchor,"target_errno":frozen,"target_readonly":True,
            "authority_writable":False,"journal_writable":False,"records_writable":True}


def main():
    check(sys.platform=="linux" and os.getuid()>0 and os.getgid()>0 and os.getgroups()==[])
    check(os.sysconf("SC_PAGE_SIZE")==PAGE)
    limit=resource.getrlimit(resource.RLIMIT_FSIZE)
    check(limit in ((SMALL,SMALL),(BUILD,BUILD)) and resource.getrlimit(resource.RLIMIT_CORE)==(0,0))
    mode=sys.argv[1]
    if mode=="file":check(len(sys.argv)==2); value=file_probe(limit[0])
    elif mode=="allocated":check(len(sys.argv)==2 and limit[0]==SMALL); value=allocated_probe()
    elif mode=="inodes":check(len(sys.argv)==2 and limit[0]==SMALL); value=inode_probe(True)
    elif mode=="inode-sample":check(len(sys.argv)==2 and limit[0]==BUILD); value=inode_probe(False)
    elif mode=="permissions":check(len(sys.argv)==4 and limit[0]==SMALL); value=permission_probe(*sys.argv[2:])
    else:raise RuntimeError("unknown-inert-probe")
    with open("/proc/self/cgroup","rb") as f:membership=f.read(1025)
    check(len(membership)<=1024)
    receipt={"mode":mode,"cwd":str(Path.cwd()),"device":Path.cwd().stat().st_dev,
             "uid":os.getuid(),"gid":os.getgid(),"groups":os.getgroups(),"fsize":limit,
             "core":resource.getrlimit(resource.RLIMIT_CORE),"cgroup":membership.decode().strip(),
             "namespace":os.readlink("/proc/self/ns/mnt"),"observation":value}
    print(json.dumps(receipt,sort_keys=True,separators=(",",":")))


if __name__=="__main__":
    main()
