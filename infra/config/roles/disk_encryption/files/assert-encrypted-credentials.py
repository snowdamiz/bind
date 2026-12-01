#!/usr/bin/python3
"""Read-only guard for the T0.4.4 credential storage contract."""
import os
import re
import stat
import subprocess
import sys
from pathlib import Path

DATA = Path("/srv/bind")
MAPPER = Path("/dev/mapper/bind-data")
STORE = Path("/etc/credstore.encrypted")
HOST_KEY = Path("/var/lib/systemd/credential.secret")
ENV = {"PATH": "/usr/sbin:/usr/bin:/sbin:/bin", "LC_ALL": "C"}
FINDMNT_ARGS = ["findmnt", "--kernel", "--all", "--raw", "--noheadings", "--output", "TARGET"]


def require(condition, message):
    if not condition:
        raise ValueError(message)


def verify_paths(device_id, mount_targets, *, lstat=Path.lstat):
    """Verify metadata only, never open or read a credential."""
    # No symlink or writable ancestor may redirect either fixed path.
    for path in (DATA, STORE, HOST_KEY.parent):
        for parent in (*reversed(path.parents), path):
            st = lstat(parent)
            require(stat.S_ISDIR(st.st_mode) and st.st_uid == 0 and not (st.st_mode & 0o022),
                    f"unsafe directory in credential storage path: {parent}")

    for path in (DATA, STORE, HOST_KEY.parent, HOST_KEY):
        st = lstat(path)
        require(st.st_dev == device_id, f"not backed by the approved LUKS2 mapper: {path}")

    store = lstat(STORE)
    require(store.st_gid == 0 and stat.S_IMODE(store.st_mode) == 0o700,
            "credential store must be a root:root 0700 directory")
    key = lstat(HOST_KEY)
    require(stat.S_ISREG(key.st_mode) and key.st_uid == key.st_gid == 0
            and stat.S_IMODE(key.st_mode) in (0o400, 0o600)
            and key.st_nlink == 1 and key.st_size > 0,
            "systemd host key must be an existing private, regular root-owned file")

    # A nested mount could send a generation or its files to another volume,
    # even though the credential store root itself has the correct st_dev.
    require("/" in mount_targets and str(DATA) in mount_targets, "incomplete kernel mount table")
    require(not any(target.startswith(str(STORE) + "/") for target in mount_targets),
            "nested mounts inside the credential store are not permitted")


def verify(device, uuid):
    require(re.fullmatch(r"/dev/disk/by-id/[A-Za-z0-9_.:+-]+", device), "invalid approved device path")
    require(re.fullmatch(r"[0-9a-fA-F]{8}(?:-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}", uuid),
            "invalid approved LUKS UUID")
    # Recheck the stable device, LUKS2 UUID, mapper, and exact ext4 data mount.
    subprocess.run(["/usr/local/sbin/bind-assert-encrypted-mount", str(DATA),
                    MAPPER.name, device, uuid], check=True, env=ENV)
    mapper = MAPPER.stat()
    require(stat.S_ISBLK(mapper.st_mode), "approved mapper is not a block device")
    targets = subprocess.check_output(FINDMNT_ARGS, text=True, env=ENV).splitlines()
    # st_dev is the actual kernel filesystem device, including through bind
    # mounts; comparing it to st_rdev of the verified mapper rules out an
    # ordinary directory on the OS disk and mounts of unrelated filesystems.
    # The host key's parent must also be encrypted so a future atomic key
    # replacement cannot write temporary key material onto the OS disk.
    verify_paths(mapper.st_rdev, targets)


def main():
    if len(sys.argv) != 3 or os.geteuid() != 0:
        print("Usage (root): bind-assert-encrypted-credentials DEVICE LUKS_UUID", file=sys.stderr)
        return 1
    try:
        verify(*sys.argv[1:])
    except ValueError as error:
        print(f"Encrypted credential storage refused: {error}", file=sys.stderr)
        return 1
    except (OSError, subprocess.SubprocessError):
        print("Encrypted credential storage refused: missing path or unverified LUKS mount", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
