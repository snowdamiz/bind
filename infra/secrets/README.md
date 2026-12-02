# Bind secrets — T0.4.4

Secret source documents are encrypted in Git using SOPS + age. The deploy
controller decrypts and validates the complete document **in memory**, selects
one reviewed destination profile, and sends only the credentials required by
that destination. On the destination, root uses `systemd-creds encrypt
--with-key=host --name=<credential>` to write host- and name-bound ciphertext.
Each service receives its own files through `LoadCredentialEncrypted=` and
systemd's `$CREDENTIALS_DIRECTORY`. No plaintext credential is an environment
variable, an environment file, a command-line argument, or a deploy artifact.

This is a contract and synthetic verification deliverable, not a staging
deployment. The current recovered health-only binaries do not yet consume
these files. Consumer names below are from the integrated historical release
`6459afa` (including the GitHub App client secret improvement `9829396`), the
plan §§14–15, and the [direct Mesh staging topology](../tofu/README.md)
landed through #48 (`0c9a011`). Restoring
and qualifying consumers, direct Mesh TLS, DB role grants, and provider access
is independent work. Do not start public traffic based on this check.

## Layout

| File | Contract |
| --- | --- |
| `manifest.json` | Version 2: unit identity, exact active SOPS paths, formats, destination profiles, rotation intervals and future credential inventory. |
| `examples/staging.schema.example.json` | Placeholder-only exact active schema. Not usable secret material. |
| `.sops.yaml` | All-leaf encryption rules. Actual environment recipient rules are intentionally disabled. |
| `environments/` | Only the two fixed encrypted JSON source filenames may be added after founder setup. |
| `systemd/*/20-credentials.conf` | Generated checked-in drop-ins; no inline secrets. |
| `scripts/secret_contract.py` | Shared strict JSON schema, manifest, SOPS metadata and host-wire validation. |
| `scripts/deliver-credentials.py` | Controller-only prepare; destination-only receive/rollback. |
| `scripts/render-dropins.py` | Deterministic generation and parity check. |
| `scripts/audit-secrets.py` | Structural SOPS audit and strict audit of rendered service units/drop-ins. |
| `tests/test_contract.py` | Focused synthetic tests, no keys or network. |
| `tests/systemd_roundtrip*.py` | Disposable VM fixtures and non-root service probes for generated drop-ins. |
| `scripts/roundtrip-test.sh` | Opt-in real SOPS/name-bound encryption/systemd test, on a fresh disposable VM only. |

The historical YAML examples and direct full-document SSH pipe are superseded.
Version 2 deliberately uses **SOPS JSON**, so the controller and audit can
reject duplicate keys, nulls, lists, unexpected fields, and plaintext leaves
without a permissive YAML parser or additional dependency. SOPS metadata must
contain age recipients, authenticated ciphertext and a MAC, with no alternate
key backends or plaintext-selection rules. The static audit checks structure,
not ciphertext authenticity; the prepare step invokes SOPS with its ordinary
MAC verification enabled. PEM validation checks framing/base64 only, not
certificate/key pairing, expiry, trust or algorithm. The host gate must check
those separately with the Mesh listener and real (disposable synthetic) TLS.

## Destination and unit inventory

The staging host profile names match the OpenTofu `servers` keys on `main`, not arbitrary
SSH hostnames. The operator pairs each profile with its pinned SSH host
identity in the approved public inventory. There is no `--all`, arbitrary
unit selection, or target-side SOPS decryption. Prepare and receive must both
use the same profile and manifest digest. Production host expansion (edge/app/
dedicated sandbox) requires a reviewed explicit mapping change; the current
two-host schema is not a production inventory.

| Profile | Unit | Active credential set |
| --- | --- | --- |
| gateway | `bind-gateway@.service` | `gateway_pg_url`, `stream_register_token`, segment R2 ID/secret, origin TLS certificate/private key |
| gateway | `bind-loader@.service` | `loader_database_url`, `stream_register_database_url`, `stream_register_token`, its own segment R2 ID/secret |
| api | `bind-api@.service` | `auth_database_url`, separate chat metering DSN, dashboard/chat short/long ClickHouse reader passwords, API OpenRouter key, OAuth client secret, GitHub App connect client secret, webhook secret, email API key, origin TLS certificate/private key |
| api | `bind-worker.service` | separate app-profile, field-stats, dashboard-runs, GitHub-redelivery and notifications DB DSNs (including appropriate queue DSNs), dashboard/field-stats ClickHouse reader passwords, worker OpenRouter/email keys, GitHub App private key |
| api | `bind-worker-sandbox.service` | **only** `postgres_password` for the restricted sandbox role |

The single explicitly shared source path is the authenticated stream registration
token, `shared.stream_register_token`. Both gateway and loader must receive the
same value in each host generation. The controller validates the complete source
against every consumer before partitioning, and the receiver rejects conflicting
copies before creating or switching any generation. Identically named credentials
with different source paths are not treated as shared. The loader receives no
ClickHouse write credential because the recovered
loader delegates write authority to a separately qualified dispatcher. The logs
reader in the recovered API uses `clickhouse_password` for `bind_dash`, not an
admin/writer role. API GitHub user OAuth and App connect secrets are distinct;
only trusted worker holds the App private key. Sandbox must run under its own
UID/GID, without shared private-key reader groups. The tarball extraction
helper itself must receive no credentials. Service-scoped external tokens
must have the least permissions needed for the respective consumer. In
particular, approve segment deletion separately from ordinary reads/writes.

The old planned Stripe keys, bundle signing key, environment column wrap
key, worker maintenance ClickHouse and R2 keys remain tracked under
`future_credentials` with rotation metadata: no recovered active consumer
was found. They are **not** accepted in this version's source document or
delivered simply because they were in the old manifest. Promote each to the
active schema only in the change restoring its consumer and role. The sandbox
password is retained from the plan even though the current sandbox worker stub
does not read it.

Every active field is required and must be a nonempty string with valid
format. PostgreSQL DSNs contain user/password and specify
`sslmode=verify-full` (supply the approved internal CA as needed); actual
authority, trust, hostname, and separate principal checks belong to the
database/consumer gates. Secret-bearing DSNs are encrypted credentials, not
public settings or separate password environment variables. The entire source
is validated before *any* host payload is emitted. Optional feature activation
and authority are controlled separately by explicit public runtime config.

## Integration contract for T0.4.3 and T0.4.5

- Install only each host's base units and generated drop-ins (plus any approved
  instance/public-config drop-ins). Keep dedicated `User=` / `Group=` in base
  units, and use explicit allowlisted `Environment=` settings for nonsecret
  ports, hostnames, public IDs, feature flags and public CA paths. Do **not**
  use `EnvironmentFile=`, `PassEnvironment=`, `ImportCredential=`, plaintext
  `LoadCredential=`, or inline `SetCredential*` for Bind.
- The generated API drop-in sets
  `BIND_AUTH_DATABASE_URL_FILE=%d/auth_database_url`, required by the recovered
  API server. To enable app profiles explicitly set
  `BIND_APP_PROFILE_DATABASE_URL_FILE=%d/app_profile_database_url` in the
  trusted worker's public drop-in along with the provider and budget settings.
  The long-range chat override is
  `BIND_CHAT_LONG_CLICKHOUSE_PASSWORD_FILE=%d/clickhouse_chat_long_password`.
  Other approved path overrides are in `optional_file_env` in the manifest;
  they may reference only their matching unit credential via systemd's `%d`.
- Direct TLS handoff for gateway/API: the generated drop-ins carry
  `BIND_TLS_CERT=%d/tls_certificate_pem` and
  `BIND_TLS_KEY_PATH=%d/tls_private_key_pem`. These names are a **pending
  direct Mesh TLS integration contract**, not a claim that the historical
  HTTP/health binaries honor them. Neither an intermediary proxy nor a shared
  origin private key file is authorized. Internal CA and Cloudflare origin-pull
  CA certificates are public files; database-server private keys, WireGuard
  host keys and pgBackRest key provisioning are separate OS/infrastructure
  consumers, not credentials for every Bind service. Their founder-approved
  installation and role setup remain open.
- Provision a root-only (0700) encrypted credstore on the qualified encrypted
  host volume and ensure the systemd host credential key at
  `/var/lib/systemd/credential.secret` is LUKS-backed, then initialize it
  (Ubuntu 24.04, systemd 255). No age private key on a target. The credential scripts
  and manifest must be root-owned, not writable by service users, and
  installed at the same version on controller and target. Do not reuse a root
  used by the old per-file writer without migrating it on a drained host.

### Founder/controller preparation (not yet performed)

1. Generate separate age keypairs: offline founder recovery; staging controller;
   production controller (never available to agents). Keep private keys out of
   the repo and out of host service processes. Add *public* recipients to the
   two disabled environment creation rules.
2. Obtain real role-scoped credentials, separate origin keys/certificates for
   the two public services, provider credentials and the shared registration
   token. Populate the exact placeholder schema on the authorized controller
   using an in-memory editor or controlled private temporary storage (not Git,
   shell history, logs, or an environment file). Encrypt all fields with SOPS;
   for example the following command takes JSON from a private pipe, not from
   a repo plaintext file:

   ```sh
   # Run from infra/secrets with the approved founder-created creation rules.
   # <private JSON pipe> is the operator's secure input mechanism, not a file in Git.
   sops --config .sops.yaml --encrypt --input-type json --output-type json \
     --filename-override environments/staging.sops.json /dev/stdin \
     > environments/staging.sops.json
   ```

   Validate and review ciphertext before publication; never commit failed or
   partial output. The only checked-in example is a placeholder schema; the
   disposable gate generates and encrypts its own synthetic values.
3. Run the repository audit and controller `--prepare --dry-run` for both
   profiles on the approved controller. Dry run never emits values.

### Delivery

The following is the **operator interface** (no SSH or deployment is performed
by the implementation/tests). Set the shell to fail on any broken pipe, never
enable shell tracing or log stdin/stdout, use authenticated SSH with a pinned
host identity and no port-forwarding or agent forwarding. Follow #25's SSH
contract: connect only over the approved WireGuard admin path, as the configured
non-root `base_admin_user` with a short-lived SSH certificate. Root login,
password authentication and public SSH remain disabled. Verify the controller's
profile-to-host mapping before sending.

Delivery requires a separately reviewed and approved scoped sudo policy for
the admin account, permitting only the exact receive and rollback commands for
that host's profile and the installed root-owned scripts/manifest. Do not grant
arbitrary Python execution, unrestricted arguments, alternate credential store
or manifest paths, unsanitized environment overrides, or a root shell. The
approval must also ensure the payload pipe is not recorded by SSH or sudo I/O
logging, while preserving command and
authorization audit records. If noninteractive scoped sudo is not approved or
available, stop delivery; do not change the SSH restrictions or fall back to
root SSH. Example only, after that approval:

```sh
set -o pipefail
python3 infra/secrets/scripts/deliver-credentials.py --host gateway --prepare \
  --sops-file infra/secrets/environments/staging.sops.json \
  --sops-age-key-file /secure/controller/staging.agekey \
| ssh -T -o StrictHostKeyChecking=yes -o ForwardAgent=no -o ClearAllForwardings=yes \
    <approved-admin-user>@<approved-gateway-ssh-alias> \
    sudo -n -- /usr/bin/python3 -E -s /opt/bind/secrets/scripts/deliver-credentials.py \
      --host gateway --from-stdin-json
```

Repeat with the reviewed API host alias and `--host api` on both ends. Never
pipe raw `sops --decrypt` to SSH. The receive path rejects the full document,
wrong profile/digest, missing/extra unit or credential, malformed types,
scope mismatch and conflicting copies of the shared token before writing
anything. Plaintext stdout/stdin is restricted to
a pipe/socket, never a regular file or a terminal. That cannot protect a
malicious receiver or a misdirected SSH connection: authentication and mapping
verification are mandatory. Plaintext is in controller/receiver process
memory; the CLI disables core dumps, but Python does not guarantee secure zeroization. No environment file,
plaintext intermediate file, or stderr from tools containing input is used.
The actual Mesh `Secret` lifecycle still needs consumer qualification.

### Rotation and rollback

On approval (§15 level 2), drain/coordinate restarts and inhibit service
starts across the credential generation switch. Each host receiver takes an
exclusive lock and validates all credentials before writing. It writes a
complete private generation of name-bound, host-encrypted 0400 files into a
0700 directory, fsyncs files/directories, then atomically renames one
`bind-current` symlink. The drop-ins always reference
`/etc/credstore.encrypted/bind-current/<unit>/<name>.cred`; the pointer never
exposes a partially encrypted generation. Any failure before that rename
preserves the previous active snapshot. If interrupted after the rename, the
complete new snapshot may already be active; inspect before restarting.
Systemd reads credential files separately at unit start, so the host must
prevent starts/restarts during rotation to avoid a unit reading across the
switch. Existing processes keep their already-loaded credentials.

Restart/roll each service with the new snapshot and perform the corresponding
auth/provider/TLS health checks before revoking the prior external credential.
If any check fails, while drained, the approved admin account can restore the
previous snapshot through the same scoped sudo contract with
`sudo -n -- /usr/bin/python3 -E -s /opt/bind/secrets/scripts/deliver-credentials.py --host <profile> --rollback`
and restart the affected
units. The previous snapshot is immutable, encrypted and host-specific.
Rollback validates both generations' layout and manifest digest; schema
updates need a separate coordinated migration. Retain old encrypted
generations only for the approved rollback window, and remove inactive
generations under the same delivery lock after rollback is no longer needed.
This tool does not revoke provider credentials, alter DB passwords, restart
services, prune live files, or coordinate cross-host transactions. External
rotation and any previous credential validity window remain operator actions.
If an old external credential was revoked, reverting the files alone cannot
restore service. The shared registration token rotates on the staging gateway/
loader host as one snapshot; any future cross-host mapping needs coordinated
rotation.

## Qualification evidence

Fast, synthetic and standard-library-only:

```sh
python3 -B -m unittest discover -s infra/secrets/tests -v
python3 -B infra/secrets/scripts/render-dropins.py --check
python3 -B infra/secrets/scripts/audit-secrets.py
# After T0.4.3 renders real (or synthetic) base units + generated drop-ins:
python3 -B infra/secrets/scripts/audit-secrets.py --systemd-only \
  --host gateway --systemd-dir /path/to/rendered/gateway/systemd
python3 -B infra/secrets/scripts/audit-secrets.py --systemd-only \
  --host api --systemd-dir /path/to/rendered/api/systemd
```

Static unit audit checks explicit allowlisted nonsecret configuration, generated
drop-in parity, credential path/name grants, template/instance/inherited
credential overrides, and base unit identity. It is not a complete systemd
parser, nor can it infer whether an arbitrary public-setting *value* is a
credential. Inspect the effective systemd configuration and service identities
on the qualified host too; do not put any secret in public settings.

The later **disposable Ubuntu 24.04 systemd VM** gate is
`scripts/roundtrip-test.sh --disposable-host` (root; tools already installed).
It generates fresh synthetic age keys/values, checks authorized and
unauthorized SOPS decryption, stages two host generations, rolls back, and
checks each revision and the rollback using the generated drop-ins themselves
with a disposable credstore root. Temporary synthetic base units and distinct
dedicated non-root users/groups exercise every declared instance, the actual
credential filenames and bytes, name binding, expanded credential-file
environment paths and cross-unit isolation while the units are active. It
refuses preexisting Bind identities or units and removes its temporary units
and identities after each check. It does not read repository environment
documents. Do not run it on the actual staging or production hosts.
After that, verify actual rendered units with `systemd-analyze verify`,
`systemctl cat/show` and actual unit users, sandbox absence of trusted/runtime
keys, direct Mesh TLS with the correct origin cert, DB and R2 role restrictions,
and no secret in service environment or logs. Capture redacted evidence in
the [qualification report](../../docs/gates/staging-credentials.md).
The current integration reran the focused synthetic checks only. The earlier
Docker result is historical evidence, not a fresh systemd qualification.
Founder credential setup and host acceptance remain open.
