"""External expected-invocation authority, independent of the inner plan parser.

Create once outside the session; retain the exact expected anchor with the
supervisor. Records are bounded, exclusive and independently reconciled.
"""
import os
import stat
import sys
from pathlib import Path

from relay import (HEX, LABEL, MAX_CALLS, PLAN, Refusal, Session, atom, bounded_read,
                   digest, inventory, require)

MARKER = 256
CLEAR_TRIP = b"outer-clear-v1\n".ljust(MARKER, b"\0")


class OuterAuthority:
    def __init__(self, root, session, plan_sha, python, relay, labels, *, writer=None):
        self.root, self.session, self.sha = Path(root), Path(session), plan_sha
        self.labels = tuple(sorted(labels))
        # Linux consumer authorities must be installed by the external owner,
        # not by the test process. Darwin None is a local synthetic control.
        self.writer = writer
        require((writer is None and sys.platform == "darwin") or
                (isinstance(writer, tuple) and len(writer) == 2
                 and all(type(v) is int and v > 0 for v in writer)), "outer-writer")
        paths = (self.root, self.session, Path(python), Path(relay))
        require(all(p.is_absolute() and "\n" not in str(p) and "\r" not in str(p)
                    and "\0" not in str(p) and len(str(p)) <= 4096 for p in paths)
                and self.root != self.session and self.session not in self.root.parents
                and self.root not in self.session.parents, "outer-authority-path")
        require(HEX.fullmatch(plan_sha) and 1 <= len(self.labels) <= MAX_CALLS
                and len(set(self.labels)) == len(self.labels)
                and all(LABEL.fullmatch(label) for label in self.labels), "outer-authority-schema")
        self.anchor = ("\n".join(("outer-authority-v1", str(self.session), plan_sha, str(python),
                                  str(relay), *self.labels)) + "\n").encode()
        require(len(self.anchor) <= PLAN, "outer-anchor-limit")

    def protected_ancestry(self):
        for parent in self.root.parents:
            s = parent.lstat()
            require(stat.S_ISDIR(s.st_mode) and s.st_uid == 0 and not s.st_mode & 0o022,
                    "outer-authority-ancestry")

    def check_owner(self):
        if self.writer is None:
            return
        self.protected_ancestry()
        require(self.root.resolve(strict=True) == self.root, "outer-authority-path")
        root = self.root.lstat()
        anchor = (self.root / "anchor").lstat()
        records = (self.root / "records").lstat()
        require(stat.S_ISDIR(root.st_mode) and root.st_uid == 0 and not root.st_mode & 0o022
                and stat.S_ISREG(anchor.st_mode) and anchor.st_uid == 0 and stat.S_IMODE(anchor.st_mode) == 0o444
                and stat.S_ISDIR(records.st_mode) and (records.st_uid, records.st_gid) == self.writer
                and stat.S_IMODE(records.st_mode) == 0o700, "outer-authority-owner")

    def create(self):
        if self.writer is not None:
            require(sys.platform == "linux" and os.getuid() == 0, "outer-external-owner-required")
            self.protected_ancestry()
        self.root.mkdir(mode=0o700)
        (self.root / "records").mkdir(mode=0o700)
        atom(self.root / "anchor", self.anchor, mode=0o444)
        atom(self.root / "records" / "trip", CLEAR_TRIP)
        if self.writer is not None:
            os.chown(self.root / "records" / "trip", *self.writer)
            (self.root / "records" / "trip").chmod(0o600)
            os.chown(self.root / "records", *self.writer)
            self.root.chmod(0o755)
            self.check_owner()
        return self

    def marker(self, label, state):
        return f"outer-attempt-v1\n{self.sha}\n{label}\n{state}\n".encode()

    def validate(self):
        # Do NOT consult session/plan.json until the independent boundary
        # passes. A successful inner ledger cannot erase a startup fault.
        root_entries = set()
        for path in self.root.iterdir():
            require(path.name in {"anchor", "records"}, "outer-root-inventory")
            root_entries.add(path.name)
        require(root_entries == {"anchor", "records"} and not (self.root / "records").is_symlink(),
                "outer-root-inventory")
        self.check_owner()
        require(bounded_read(self.root / "anchor", PLAN) == self.anchor, "outer-anchor-identity")
        records = self.root / "records"
        require(bounded_read(records / "trip", MARKER) == CLEAR_TRIP, "outer-fault")
        names = {"trip"} | {f"{label}.{state}" for label in self.labels for state in ("start", "done")}
        inventory(records, names)
        for label in self.labels:
            for state in ("start", "done"):
                path = records / f"{label}.{state}"
                require(bounded_read(path, MARKER) == self.marker(label, state), "outer-marker-identity")
        return {"anchor_sha256": digest(self.anchor), "plan_sha256": self.sha,
                "authority_scope": "local-synthetic" if self.writer is None else "externally-owned",
                "expected": len(self.labels), "complete": len(self.labels),
                "records": {name: digest(bounded_read(records / name, MARKER)) for name in sorted(names)}}

    def validate_session(self):
        outer = self.validate()
        session = Session(self.session, self.sha)
        require(set(session.plan["calls"]) == set(self.labels), "outer-inner-inventory")
        return {"outer": outer, "inner_members": session.validate_inner()}
