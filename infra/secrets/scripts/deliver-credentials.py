#!/usr/bin/env python3
"""Prepare a host-only payload on the controller; install/rollback encrypted generations on the host."""
from __future__ import annotations

import argparse
import fcntl
import json
import os
import re
import resource
import shutil
import stat
import subprocess
import sys
import tempfile
from pathlib import Path

sys.dont_write_bytecode = True
from secret_contract import (ContractError, HOSTS, MANIFEST, MAX_DOCUMENT, fingerprint, load_manifest,
                             read_json, require, select_host, strict_json, validate_payload, validate_sops)

GENERATIONS = ".bind-generations"
CURRENT = "bind-current"
META = ".generation.json"
LOCK = ".bind-delivery.lock"


def decrypt(encrypted, age_key_file):
    # Errors from SOPS can contain input material; never relay subprocess output on failure.
    # In particular do not use --ignore-mac or supply the key via argv.
    env = {"PATH": os.environ.get("PATH", "/usr/local/bin:/usr/bin:/bin"), "LANG": "C",
           "SOPS_AGE_KEY_FILE": str(age_key_file)}
    proc = subprocess.run(["sops", "--decrypt", "--input-type", "json", "--output-type", "json", "/dev/stdin"],
                          input=encrypted, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, env=env, check=False)
    require(proc.returncode == 0, "SOPS decryption or MAC verification failed")
    return strict_json(proc.stdout)


def prepare(manifest, host, sops_file, age_key_file):
    require(sops_file.name.endswith(".sops.json"), "expected an encrypted .sops.json file")
    with sops_file.open("rb") as stream:
        encrypted = stream.read(MAX_DOCUMENT + 1)
    validate_sops(strict_json(encrypted), manifest)
    return select_host(decrypt(encrypted, age_key_file), manifest, host)


def fsync_dir(path):
    fd = os.open(path, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
    try:
        os.fsync(fd)
    finally:
        os.close(fd)


def private_dir(path, create=False):
    if create:
        try:
            path.mkdir(mode=0o700)
        except FileExistsError:
            pass
    st = path.lstat()
    require(stat.S_ISDIR(st.st_mode) and st.st_uid == os.geteuid() and stat.S_IMODE(st.st_mode) == 0o700,
            "credential storage directory must be owner-only and not a symlink")


def private_file(path, mode):
    st = path.lstat()
    require(stat.S_ISREG(st.st_mode) and st.st_uid == os.geteuid() and stat.S_IMODE(st.st_mode) == mode
            and st.st_nlink == 1 and st.st_size > 0, "invalid encrypted credential generation file")


def encrypt_file(path, name, value):
    # Host key is mandatory: never permit auto/TPM fallback or null encryption.
    # No plaintext in args, files, stderr or environment. Only the child's stdin carries it.
    proc = subprocess.run(["systemd-creds", "encrypt", "--with-key=host", f"--name={name}", "-", "-"],
                          input=value.encode("utf-8"), stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
                          env={"PATH": "/usr/sbin:/usr/bin:/sbin:/bin", "LANG": "C"}, check=False)
    require(proc.returncode == 0 and bool(proc.stdout), f"host encryption failed: {name}")
    write_file(path, proc.stdout, 0o400)


def write_file(path, contents, mode):
    fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, mode)
    with os.fdopen(fd, "wb") as stream:
        stream.write(contents)
        stream.flush()
        os.fsync(stream.fileno())


def generation_name(name):
    return isinstance(name, str) and re.fullmatch(r"generation-[a-z0-9_]{8}", name) is not None


def current_name(root):
    path = root / CURRENT
    try:
        target = os.readlink(path)
    except FileNotFoundError:
        return None
    parts = target.split("/")
    require(len(parts) == 2 and parts[0] == GENERATIONS and generation_name(parts[1]),
            "invalid active generation pointer")
    return parts[1]


def inspect_generation(root, name, manifest, host):
    require(generation_name(name), "invalid generation identifier")
    generation = root / GENERATIONS / name
    private_dir(generation)
    private_file(generation / META, 0o400)
    metadata = read_json(generation / META)
    require(isinstance(metadata, dict) and set(metadata) == {"host", "manifest_sha256", "previous"}
            and metadata["host"] == host and metadata["manifest_sha256"] == fingerprint(manifest)
            and (metadata["previous"] is None or (generation_name(metadata["previous"]) and metadata["previous"] != name)),
            "generation belongs to a different host or manifest")
    require({p.name for p in generation.iterdir()} == {META, *HOSTS[host]}, "invalid generation layout")
    for unit in HOSTS[host]:
        unit_dir = generation / unit
        private_dir(unit_dir)
        expected = {c["name"] + ".cred" for c in manifest["units"][unit]["credentials"]}
        require({p.name for p in unit_dir.iterdir()} == expected, f"invalid encrypted credential set: {unit}")
        for path in unit_dir.iterdir():
            private_file(path, 0o400)
    return metadata


def switch(root, name):
    # The only commit point is a single same-filesystem rename. Never mutate the target generation.
    # The lock serializes writers; deployment must also quiesce unit starts across this boundary.
    with tempfile.TemporaryDirectory(prefix=".switch-", dir=root) as temp:
        link = Path(temp) / "next"
        os.symlink(f"{GENERATIONS}/{name}", link)
        os.replace(link, root / CURRENT)
    fsync_dir(root)


def locked_store(root):
    private_dir(root, create=True)
    fd = os.open(root / LOCK, os.O_CREAT | os.O_RDWR | os.O_NOFOLLOW | os.O_NONBLOCK, 0o600)
    try:
        st = os.fstat(fd)
        require(stat.S_ISREG(st.st_mode) and st.st_uid == os.geteuid() and
                stat.S_IMODE(st.st_mode) == 0o600 and st.st_nlink == 1, "invalid credential delivery lock")
        fcntl.flock(fd, fcntl.LOCK_EX)
        private_dir(root / GENERATIONS, create=True)
        return fd
    except BaseException:
        os.close(fd)
        raise


def install(root, manifest, host, payload):
    values = validate_payload(payload, manifest, host)
    fd = locked_store(root)
    staged = None
    try:
        previous = current_name(root)
        if previous is not None:
            inspect_generation(root, previous, manifest, host)
        staged = Path(tempfile.mkdtemp(prefix="generation-", dir=root / GENERATIONS))
        for unit, credentials in values.items():
            unit_dir = staged / unit
            unit_dir.mkdir(mode=0o700)
            for name, value in credentials.items():
                encrypt_file(unit_dir / f"{name}.cred", name, value)
            fsync_dir(unit_dir)
        metadata = {"host": host, "manifest_sha256": fingerprint(manifest), "previous": previous}
        write_file(staged / META, json.dumps(metadata).encode(), 0o400)
        fsync_dir(staged)
        inspect_generation(root, staged.name, manifest, host)
        fsync_dir(root / GENERATIONS)
        fsync_dir(root)
        switch(root, staged.name)
        return staged.name
    except BaseException:
        # A failure after atomic rename (e.g. fsync failed) leaves the complete new generation.
        # Never delete it. The operator must inspect/rollback before restart.
        if staged is not None and current_name(root) != staged.name:
            shutil.rmtree(staged)
        raise
    finally:
        os.close(fd)


def rollback(root, manifest, host):
    fd = locked_store(root)
    try:
        current = current_name(root)
        require(current is not None, "no active generation")
        meta = inspect_generation(root, current, manifest, host)
        previous = meta["previous"]
        require(previous is not None, "no previous generation")
        inspect_generation(root, previous, manifest, host)
        switch(root, previous)
        return previous
    finally:
        os.close(fd)


def pipe_only(stream):
    mode = os.fstat(stream.fileno()).st_mode
    return stat.S_ISFIFO(mode) or stat.S_ISSOCK(mode)


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--manifest", type=Path, default=MANIFEST)
    parser.add_argument("--host", choices=HOSTS, required=True)
    modes = parser.add_mutually_exclusive_group(required=True)
    modes.add_argument("--prepare", action="store_true", help="controller: emit only this host's payload to a private pipe")
    modes.add_argument("--from-stdin-json", action="store_true", help="host: receive only the prepared host payload")
    modes.add_argument("--rollback", action="store_true", help="host: restore the previous encrypted generation")
    parser.add_argument("--sops-file", type=Path)
    parser.add_argument("--sops-age-key-file", type=Path)
    parser.add_argument("--credstore-dir", type=Path, help="disposable host gate override")
    parser.add_argument("--dry-run", action="store_true", help="validate, do not emit or install any credential")
    args = parser.parse_args(argv)
    os.umask(0o077)
    try:
        # Avoid core files containing controller or receiver plaintext; children inherit this limit.
        resource.setrlimit(resource.RLIMIT_CORE, (0, 0))
        manifest = load_manifest(args.manifest)
        if args.prepare:
            require(args.sops_file is not None and args.sops_age_key_file is not None and args.credstore_dir is None,
                    "prepare requires encrypted input and controller age key only")
            require(args.dry_run or pipe_only(sys.stdout), "secret payload output must be a private pipe or socket, not a file or terminal")
            payload = prepare(manifest, args.host, args.sops_file, args.sops_age_key_file)
            if not args.dry_run:
                json.dump(payload, sys.stdout, separators=(",", ":"))
                sys.stdout.write("\n")
            else:
                print(f"Validated host profile {args.host}", file=sys.stderr)
        else:
            require(args.sops_file is None and args.sops_age_key_file is None, "host must not receive any age key or SOPS file")
            root = args.credstore_dir or Path(manifest["credstore_root"])
            require(root.is_absolute(), "credential store must be absolute")
            if args.rollback:
                require(not args.dry_run, "rollback does not support dry run")
                require(os.geteuid() == 0, "credential installation requires root")
                result = rollback(root, manifest, args.host)
            else:
                require(pipe_only(sys.stdin), "host payload input must be a private pipe or socket")
                payload = strict_json(sys.stdin.buffer.read(MAX_DOCUMENT + 1))
                validate_payload(payload, manifest, args.host)
                if args.dry_run:
                    print(f"Validated host profile {args.host}", file=sys.stderr)
                    return 0
                require(os.geteuid() == 0, "credential installation requires root")
                result = install(root, manifest, args.host, payload)
            print(f"Active encrypted generation for {args.host}: {result}")
        return 0
    except ContractError as error:
        print(f"Credential delivery refused: {error}", file=sys.stderr)
    except (OSError, ValueError, TypeError, RecursionError):
        # Do not print exception arguments, paths derived from untrusted input, or subprocess stderr.
        print("Credential delivery failed; inspect the active encrypted generation before restarting units.", file=sys.stderr)
    return 1


if __name__ == "__main__":
    raise SystemExit(main())
