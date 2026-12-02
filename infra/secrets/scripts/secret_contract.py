"""Shared, value-redacting validation of Bind's JSON secret contract."""
from __future__ import annotations

import base64
import binascii
import hashlib
import json
import re
from datetime import datetime
from pathlib import Path
from urllib.parse import parse_qs, urlsplit

ROOT = Path(__file__).resolve().parent.parent
MANIFEST = ROOT / "manifest.json"
MAX_DOCUMENT = 2 * 1024 * 1024
MAX_CREDENTIAL = 32 * 1024
UNITS = {
    "bind-gateway": "bind-gateway@.service",
    "bind-loader": "bind-loader@.service",
    "bind-api": "bind-api@.service",
    "bind-worker": "bind-worker.service",
    "bind-worker-sandbox": "bind-worker-sandbox.service",
}
HOSTS = {
    "gateway": ["bind-gateway", "bind-loader"],
    "api": ["bind-api", "bind-worker", "bind-worker-sandbox"],
}
FORMATS = {"string", "postgres_url", "pem", "certificate_pem", "base64_32b"}
NAME = re.compile(r"[a-z][a-z0-9_]*")
ENV_NAME = re.compile(r"(?:BIND_[A-Z0-9_]+_FILE|BIND_TLS_CERT|BIND_TLS_KEY_PATH)")
ENC = re.compile(r"ENC\[AES256_GCM,data:([^,]+),iv:([^,]+),tag:([^,]+),type:str\]")


class ContractError(ValueError):
    """Safe to report; never includes credential values or untrusted key names."""


def require(condition, message):
    if not condition:
        raise ContractError(message)


def strict_json(raw):
    def object_pairs(pairs):
        result = {}
        for key, value in pairs:
            require(key not in result, "duplicate JSON key")
            result[key] = value
        return result

    try:
        require(len(raw) <= MAX_DOCUMENT, "document exceeds size limit")
        return json.loads(raw, object_pairs_hook=object_pairs,
                          parse_constant=lambda _: (_ for _ in ()).throw(ContractError("invalid JSON constant")))
    except (UnicodeError, json.JSONDecodeError, RecursionError):
        raise ContractError("invalid JSON document") from None


def read_json(path):
    with Path(path).open("rb") as stream:
        return strict_json(stream.read(MAX_DOCUMENT + 1))


def exact_keys(obj, keys, message):
    require(isinstance(obj, dict) and set(obj) == set(keys), message)


def load_manifest(path=MANIFEST):
    doc = read_json(path)
    exact_keys(doc, {"schema_version", "credstore_root", "generation_link",
                     "dropin_filename", "delivery_directive", "host_profiles", "units",
                     "future_credentials"}, "invalid manifest fields")
    require(type(doc["schema_version"]) is int and doc["schema_version"] == 2, "invalid manifest version")
    require(doc["credstore_root"] == "/etc/credstore.encrypted" and doc["generation_link"] == "bind-current"
            and doc["dropin_filename"] == "20-credentials.conf"
            and doc["delivery_directive"] == "LoadCredentialEncrypted", "invalid credential storage contract")
    require(doc["host_profiles"] == HOSTS, "invalid #48 host mapping")
    exact_keys(doc["units"], UNITS, "invalid manifest unit set")
    paths = {}
    for unit, spec in doc["units"].items():
        required = {"systemd_unit", "user", "instances", "description", "credentials"}
        require(isinstance(spec, dict) and required <= set(spec) <= required | {"file_env", "optional_file_env"},
                f"invalid unit fields: {unit}")
        require(spec["systemd_unit"] == UNITS[unit] and spec["user"] == unit, f"invalid unit identity: {unit}")
        expected_instances = ["a", "b"] if unit in ("bind-api", "bind-gateway") else ["0"] if unit == "bind-loader" else []
        require(spec["instances"] == expected_instances, f"invalid unit instances: {unit}")
        require(isinstance(spec["description"], str) and spec["description"], f"missing description: {unit}")
        names = validate_entries(unit, spec["credentials"], paths)
        if unit == "bind-worker-sandbox":
            require(names == {"postgres_password"} and spec["credentials"][0]["sops_path"] ==
                    "services.bind_worker_sandbox.postgres_password", "sandbox must have only its own PostgreSQL password")
        for key in ("file_env", "optional_file_env"):
            env = spec.get(key, {})
            require(isinstance(env, dict) and all(ENV_NAME.fullmatch(k) and isinstance(v, str) and v in names
                                                 for k, v in env.items()), f"invalid file environment map: {unit}")
        require(not (set(spec.get("file_env", {})) & set(spec.get("optional_file_env", {}))),
                f"duplicate file environment mapping: {unit}")
    sharing = {p: owners for p, owners in paths.items() if len(owners) > 1}
    require(sharing == {"shared.stream_register_token": {"bind-gateway", "bind-loader"}},
            "invalid cross-unit credential sharing")
    future = doc["future_credentials"]
    require(isinstance(future, dict) and set(future) <= set(UNITS) - {"bind-worker-sandbox"},
            "invalid future credential mapping")
    for unit, entries in future.items():
        names = validate_entries(unit, entries, {}, future=True)
        require(not names & {c["name"] for c in doc["units"][unit]["credentials"]},
                f"future credential is already deployed: {unit}")
    return doc


def validate_entries(unit, entries, paths, future=False):
    require(isinstance(entries, list) and entries, f"missing credentials: {unit}")
    names = set()
    for c in entries:
        exact_keys(c, {"name", "sops_path", "format", "rotation_days", "description", "consumer_status"},
                   f"invalid credential fields: {unit}")
        name = c["name"]
        require(isinstance(name, str) and NAME.fullmatch(name) and name not in names,
                f"invalid or duplicate credential name: {unit}")
        names.add(name)
        require(isinstance(c["format"], str) and c["format"] in FORMATS, f"invalid credential format: {unit}/{name}")
        require(type(c["rotation_days"]) is int and c["rotation_days"] > 0 and
                isinstance(c["description"], str) and c["description"], f"invalid credential metadata: {unit}/{name}")
        expected = f"services.{unit.replace('-', '_')}.{name}"
        shared = {"stream_register_token": "shared.stream_register_token"} if unit in HOSTS["gateway"] else {}
        if future:
            shared = {"column_wrap_key": "shared.column_wrap_key"}
        path = c["sops_path"]
        require(path == shared.get(name, expected), f"invalid credential ownership: {unit}/{name}")
        status = c["consumer_status"]
        require(status == "planned" if future else status in ("historical", "direct_tls_contract", "planned"),
                f"invalid consumer status: {unit}/{name}")
        paths.setdefault(path, set()).add(unit)
    return names


def fingerprint(manifest):
    return hashlib.sha256(json.dumps(manifest, sort_keys=True, separators=(",", ":")).encode()).hexdigest()


def shape(manifest):
    tree = {}
    for spec in manifest["units"].values():
        for cred in spec["credentials"]:
            node = tree
            *parts, leaf = cred["sops_path"].split(".")
            for part in parts:
                node = node.setdefault(part, {})
            node[leaf] = cred
    return tree


def verify_shape(data, expected, validate, prefix=""):
    # Unknown input keys may themselves contain secret material. Only print schema-owned keys.
    exact_keys(data, expected, f"missing or unexpected field(s): {prefix or 'root'}")
    for key, item in expected.items():
        path = f"{prefix}.{key}" if prefix else key
        if "sops_path" in item:
            validate(data[key], item, path)
        else:
            verify_shape(data[key], item, validate, path)


def b64(value):
    try:
        return base64.b64decode(value, validate=True)
    except (ValueError, TypeError, binascii.Error):
        raise ContractError("invalid base64 encoding") from None


def validate_value(value, cred, path):
    message = f"invalid credential value: {path}"
    require(isinstance(value, str) and value.strip() and "\x00" not in value, message)
    try:
        require(len(value.encode("utf-8")) <= MAX_CREDENTIAL, message)
    except UnicodeError:
        raise ContractError(message) from None
    require(not value.startswith(("<set-via-sops:", "ENC[")), message)
    fmt = cred["format"]
    if fmt in ("pem", "certificate_pem"):
        kinds = "CERTIFICATE" if fmt == "certificate_pem" else "(?:RSA |EC )?PRIVATE KEY"
        pattern = rf"-----BEGIN ({kinds})-----\r?\n([A-Za-z0-9+/=\r\n]+)\r?\n-----END \1-----"
        blocks = list(re.finditer(pattern, value))
        require(bool(blocks) and (fmt == "certificate_pem" or len(blocks) == 1), message)
        cursor = 0
        for block in blocks:
            require(not value[cursor:block.start()].strip() and bool(b64("".join(block[2].splitlines()))), message)
            cursor = block.end()
        require(not value[cursor:].strip(), message)
    else:
        require(not any(ord(c) < 32 or ord(c) == 127 for c in value), message)
        if fmt == "base64_32b":
            require(len(b64(value)) == 32, message)
        elif fmt == "postgres_url":
            try:
                url = urlsplit(value)
                query = parse_qs(url.query, strict_parsing=True)
                require(url.scheme in ("postgres", "postgresql") and url.hostname and url.username and url.password
                        and url.path not in ("", "/") and not url.fragment and not any(c.isspace() for c in value)
                        and query.get("sslmode") == ["verify-full"], message)
                _ = url.port
            except ValueError:
                raise ContractError(message) from None


def validate_encrypted(value, _cred, path):
    match = ENC.fullmatch(value) if isinstance(value, str) else None
    require(match is not None, f"missing SOPS ciphertext: {path}")
    ciphertext = b64(match[1])
    require(bool(ciphertext) and len(b64(match[2])) == 32 and len(b64(match[3])) == 16,
            f"invalid SOPS ciphertext envelope: {path}")
    if path == "sops.mac":
        require(len(ciphertext) == 128, "invalid SOPS MAC ciphertext length")


def validate_sops(doc, manifest):
    expected = shape(manifest)
    exact_keys(doc, set(expected) | {"sops"}, "invalid encrypted root fields")
    verify_shape({k: doc[k] for k in expected}, expected, validate_encrypted)
    metadata = doc["sops"]
    required = {"age", "mac", "lastmodified", "version"}
    empty_backends = {"kms", "gcp_kms", "azure_kv", "hc_vault", "pgp"}
    require(isinstance(metadata, dict) and required <= set(metadata) <= required | {"unencrypted_suffix", "mac_only_encrypted"} | empty_backends,
            "SOPS metadata must use age only and encrypt every leaf")
    require(all(metadata.get(key, []) == [] for key in empty_backends) and metadata.get("mac_only_encrypted", False) is False,
            "SOPS metadata must not configure other key backends or exclude plaintext from the MAC")
    require(metadata.get("unencrypted_suffix", "_unencrypted") == "_unencrypted",
            "unexpected SOPS encryption selector")
    require(isinstance(metadata["version"], str) and re.fullmatch(r"3\.\d+\.\d+", metadata["version"]),
            "invalid SOPS version")
    require(isinstance(metadata["lastmodified"], str) and
            re.fullmatch(r"\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z", metadata["lastmodified"]),
            "invalid SOPS timestamp")
    try:
        datetime.strptime(metadata["lastmodified"], "%Y-%m-%dT%H:%M:%SZ")
    except ValueError:
        raise ContractError("invalid SOPS timestamp") from None
    validate_encrypted(metadata["mac"], None, "sops.mac")
    recipients = metadata["age"]
    require(isinstance(recipients, list) and recipients, "missing SOPS age recipients")
    seen = set()
    for entry in recipients:
        exact_keys(entry, {"recipient", "enc"}, "invalid SOPS age entry")
        recipient = entry["recipient"]
        require(isinstance(recipient, str) and re.fullmatch(r"age1[023456789acdefghjklmnpqrstuvwxyz]{58}", recipient)
                and recipient not in seen, "invalid or duplicate SOPS age recipient")
        seen.add(recipient)
        enc = entry["enc"]
        require(isinstance(enc, str), "invalid SOPS age envelope")
        lines = enc.strip().splitlines()
        require(len(lines) >= 3 and lines[0] == "-----BEGIN AGE ENCRYPTED FILE-----"
                and lines[-1] == "-----END AGE ENCRYPTED FILE-----", "invalid SOPS age armor")
        require(b64("".join(lines[1:-1])).startswith(b"age-encryption.org/v1\n"), "invalid SOPS age envelope")


def select_host(doc, manifest, host):
    require(host in HOSTS, "unknown host profile")
    # Validate the exact source shape, then project and validate every consumer's
    # values before partitioning. One shared source leaf feeds all its consumers.
    verify_shape(doc, shape(manifest), lambda *_: None)
    units = {}
    for unit, spec in manifest["units"].items():
        units[unit] = {}
        for cred in spec["credentials"]:
            value = doc
            for part in cred["sops_path"].split("."):
                value = value[part]
            units[unit][cred["name"]] = value
    validate_unit_values(units, manifest)
    return {"schema_version": 2, "manifest_sha256": fingerprint(manifest), "host": host,
            "units": {unit: units[unit] for unit in HOSTS[host]}}


def validate_unit_values(units, manifest):
    by_path = {}
    for unit, values in units.items():
        specs = {c["name"]: c for c in manifest["units"][unit]["credentials"]}
        exact_keys(values, specs, f"unexpected or missing credentials for {unit}")
        for name, value in values.items():
            cred = specs[name]
            validate_value(value, cred, f"{unit}/{name}")
            path = cred["sops_path"]
            # Shared source paths must have identical values on the wire. Do not
            # confuse independent credentials that happen to have the same name.
            require(path not in by_path or by_path[path] == value,
                    f"inconsistent shared credential: {path}")
            by_path[path] = value


def validate_payload(payload, manifest, host):
    exact_keys(payload, {"schema_version", "manifest_sha256", "host", "units"}, "invalid host payload envelope")
    require(type(payload["schema_version"]) is int and payload["schema_version"] == 2 and
            payload["manifest_sha256"] == fingerprint(manifest) and payload["host"] == host,
            "host payload identity or manifest mismatch")
    require(host in HOSTS, "unknown host profile")
    exact_keys(payload["units"], HOSTS[host], "unexpected or missing host units")
    validate_unit_values(payload["units"], manifest)
    return payload["units"]
