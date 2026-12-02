"""Disposable systemd gate driver. Only run via roundtrip-test.sh on a fresh VM."""
import grp
import hashlib
import json
import os
from pathlib import Path
import pwd
import shutil
import subprocess
import sys
import tempfile
from contextlib import ExitStack

from test_contract import HOSTS, audit, load_manifest, map_shape, render, select_host, shape, synthetic


def run(*args, **kwargs):
    return subprocess.run(args, check=True, **kwargs)


def absent(lookup, name):
    try:
        lookup(name)
    except KeyError:
        return True
    return False


def instances(spec):
    unit = spec["systemd_unit"]
    return [unit.replace("@.service", f"@{instance}.service") for instance in spec["instances"]] or [unit]


def digest(value):
    return hashlib.sha256(value.encode("utf-8")).hexdigest()


def render_fixture(manifest, host, credstore, directory, probe, source):
    """Use the real renderer, changing only the credstore root for synthetic data."""
    expected = {}
    for unit, values in select_host(source, manifest, host)["units"].items():
        spec = manifest["units"][unit]
        base = directory / spec["systemd_unit"]
        base.write_text(f"[Service]\nType=exec\nUser={spec['user']}\nGroup={spec['user']}\n"
                        f"ExecStartPre=/usr/bin/python3 -I {probe} %n\n"
                        "ExecStart=/usr/bin/sleep infinity\n"
                        f"ExecReload=/usr/bin/python3 -I {probe} %n --check-isolation\n")
        dropin = directory / f"{base.name}.d" / manifest["dropin_filename"]
        dropin.parent.mkdir()
        dropin.write_text(render.render_dropin(manifest, unit, str(credstore)))
        for instance in instances(spec):
            expected[instance] = {
                "user": spec["user"],
                "credentials": {name: digest(value) for name, value in values.items()},
                "file_env": spec.get("file_env", {}),
                "encrypted_dir": str(credstore / manifest["generation_link"] / unit),
            }
    findings = audit.audit_systemd_dir(directory, manifest, str(credstore), host, require_base=True)
    assert not findings, "\n".join(findings)
    return expected


def check_name_binding(expected):
    for unit in expected.values():
        for name, expected_digest in unit["credentials"].items():
            path = Path(unit["encrypted_dir"]) / f"{name}.cred"
            decoded = run("systemd-creds", "decrypt", f"--name={name}", str(path), "-",
                          stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
            assert hashlib.sha256(decoded.stdout).hexdigest() == expected_digest
            wrong = subprocess.run(["systemd-creds", "decrypt", "--name=wrong_name", str(path), "-"],
                                   stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            assert wrong.returncode != 0


def delete_group(name):
    # userdel may remove its matching private group automatically.
    if not absent(grp.getgrnam, name):
        run("groupdel", name)


def verify(work, revision):
    manifest = load_manifest()
    source = map_shape(shape(manifest), lambda c: synthetic(c, "first" if revision == "rollback" else revision))
    users = [spec["user"] for spec in manifest["units"].values()]
    base_names = {spec["systemd_unit"] for spec in manifest["units"].values()}
    # Refuse to touch preexisting service identities or units, even on a VM.
    assert all(absent(pwd.getpwnam, u) and absent(grp.getgrnam, u) for u in users)
    runtime = Path("/run/systemd/system")
    with tempfile.TemporaryDirectory(prefix="bind-credential-probe-", dir="/run") as public, \
            tempfile.TemporaryDirectory(dir=work) as rendered, ExitStack() as cleanup:
        public, rendered = Path(public), Path(rendered)
        public.chmod(0o755)
        probe = public / "probe.py"
        shutil.copyfile(Path(__file__).with_name("systemd_roundtrip_probe.py"), probe)
        probe.chmod(0o644)
        expected = {}
        for host in HOSTS:
            directory = rendered / host
            directory.mkdir()
            expected.update(render_fixture(manifest, host, work / host, directory, probe, source))
        fixture = public / "expected.json"
        fixture.write_text(json.dumps(expected))
        fixture.chmod(0o644)  # Only synthetic hashes, identity and path names.
        names = list(expected)
        listed = run("systemctl", "list-unit-files", "--no-legend", "--no-pager", capture_output=True, text=True)
        existing = {line.split()[0] for line in listed.stdout.splitlines() if line.strip()}
        listed = run("systemctl", "list-units", "--all", "--plain", "--no-legend", "--no-pager",
                     capture_output=True, text=True)
        # A removed test unit can still have a cached not-found, inactive entry.
        existing.update(fields[0] for line in listed.stdout.splitlines() if (fields := line.split())
                        and fields[1:3] != ["not-found", "inactive"])
        assert not existing & (base_names | set(names)), "preexisting Bind units on disposable VM"
        for name in base_names:
            assert not os.path.lexists(runtime / name) and not os.path.lexists(runtime / f"{name}.d")

        check_name_binding(expected)
        for user in users:
            run("groupadd", "--system", user)
            cleanup.callback(delete_group, user)
            run("useradd", "--system", "--gid", user, "--no-user-group", "--no-create-home",
                "--shell", "/usr/sbin/nologin", user)
            cleanup.callback(run, "userdel", user)
        uids = {pwd.getpwnam(u).pw_uid for u in users}
        gids = {grp.getgrnam(u).gr_gid for u in users}
        assert len(uids) == len(gids) == len(users) and 0 not in uids and 0 not in gids

        # Install the generated drop-in files themselves next to the corresponding
        # synthetic base units. No transient --property copies of the directives.
        cleanup.callback(run, "systemctl", "daemon-reload")
        for host in HOSTS:
            for path in sorted((rendered / host).iterdir()):
                target = runtime / path.name
                if path.is_dir():
                    target.mkdir(mode=0o755)
                    cleanup.callback(shutil.rmtree, target)
                    for child in path.iterdir():
                        destination = target / child.name
                        destination.write_bytes(child.read_bytes())
                        destination.chmod(0o644)
                else:
                    with target.open("xb") as stream:
                        cleanup.callback(target.unlink)
                        stream.write(path.read_bytes())
                    target.chmod(0o644)
        run("systemctl", "daemon-reload")
        cleanup.callback(subprocess.run, ["systemctl", "reset-failed", *names], check=False)
        cleanup.callback(run, "systemctl", "stop", *names)
        run("systemctl", "start", *names)
        # Each start checks actual UID/GID, credential bytes and generated %d
        # environment mappings. Keep all units alive for the cross-unit check.
        for name in names:
            run("systemctl", "is-active", "--quiet", name)
        run("systemctl", "reload", *names)
    print(f"PASS: {revision}: generated drop-ins, {len(names)} live instances, {len(users)} dedicated identities and isolation")


if __name__ == "__main__":
    if (not __debug__ or len(sys.argv) != 4 or sys.argv[1] != "--disposable-host"
            or sys.argv[3] not in ("first", "second", "rollback")
            or os.geteuid() != 0 or Path("/proc/1/comm").read_text().strip() != "systemd"):
        sys.exit("Requires explicit --disposable-host on a fresh root systemd VM.")
    verify(Path(sys.argv[2]), sys.argv[3])
