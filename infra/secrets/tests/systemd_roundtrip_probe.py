"""Runs as a dedicated test service user, on disposable synthetic data only."""
import grp
import hashlib
import json
import os
from pathlib import Path
import pwd
import sys


def verify(expected, instance, check_isolation):
    own = expected[instance]
    uid = pwd.getpwnam(own["user"]).pw_uid
    gid = grp.getgrnam(own["user"]).gr_gid
    assert os.getuid() == os.geteuid() == uid != 0
    assert os.getgid() == os.getegid() == gid != 0
    assert set(os.getgroups()) <= {gid}
    directory = Path(os.environ["CREDENTIALS_DIRECTORY"])
    assert directory.name == instance
    assert {p.name for p in directory.iterdir()} == set(own["credentials"])
    for name, digest in own["credentials"].items():
        assert hashlib.sha256((directory / name).read_bytes()).hexdigest() == digest
    assert {key: value for key, value in os.environ.items() if key.startswith("BIND_")} == {
        key: str(directory / name) for key, name in own["file_env"].items()}
    assert not os.access(own["encrypted_dir"], os.R_OK)
    if check_isolation:
        for other, spec in expected.items():
            # Replicas intentionally have the same dedicated unit identity.
            if spec["user"] == own["user"]:
                continue
            for name in spec["credentials"]:
                assert not os.access(directory.parent / other / name, os.R_OK), "foreign credential readable"


if __name__ == "__main__":
    verify(json.loads(Path(__file__).with_name("expected.json").read_text()), sys.argv[1],
           len(sys.argv) == 3 and sys.argv[2] == "--check-isolation")
