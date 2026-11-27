# Bind Secrets Management (`infra/secrets/`)

Implements **T0.4.4** per sections 14 and 15 of the Bind plan:

- Secrets live **encrypted in Git** using **SOPS + `age`** (no secret manager daemon runs at launch).
- At deploy time, the configuration/deploy tool decrypts SOPS in memory and delivers each secret to its target host as a **host-encrypted systemd credential** (`systemd-creds encrypt` -> `LoadCredentialEncrypted=`).
- Each Bind process reads its credentials from `$CREDENTIALS_DIRECTORY/<name>` (held by systemd in non-swappable memory, restricted to the unit's user) into Mesh's zeroized `Secret` type.
- **No process reads any secret from an `EnvironmentFile=` or `Environment=` variable.**

## Layout

| Path | Purpose |
| --- | --- |
| `.sops.yaml` | SOPS + `age` creation rules (encrypts all leaf values by default; fails closed for real environments until founder adds real `age1...` public keys). |
| `manifest.json` | Single source of truth mapping SOPS paths to systemd unit credentials, `$CREDENTIALS_DIRECTORY` filenames, rotation periods, and `bind-worker-sandbox` isolation rules. |
| `systemd/<unit>.d/20-credentials.conf` | Generated systemd drop-in fragments using `LoadCredentialEncrypted=` only (kept in sync with `manifest.json` via `scripts/render-dropins.py`). |
| `examples/staging.schema.example.yaml` | Unencrypted schema template with non-secret placeholders showing every key path in `manifest.json`. |
| `examples/staging.example.sops.yaml` | Real SOPS + `age` encrypted example generated from `staging.schema.example.yaml` with a discarded ephemeral test key (no real secrets). |
| `environments/` | Destination for real `staging.sops.yaml` and `production.sops.yaml` (not committed in T0.4.4). |
| `scripts/render-dropins.py` | Renders or verifies (`--check`) `systemd/*/20-credentials.conf` from `manifest.json`. |
| `scripts/deliver-credentials.py` | Decrypts SOPS (or reads decrypted JSON from stdin over SSH) and atomically writes `0400` `systemd-creds` `.cred` files into `/etc/credstore.encrypted/<unit>/` (`0700`). |
| `scripts/audit-secrets.py` | Audits `infra/secrets/` and any systemd unit directory (`--systemd-dir`) for T0.4.4 compliance: no `EnvironmentFile=`, no secret `Environment=`, no unencrypted `LoadCredential=`, valid SOPS encryption, no leaked private keys, and strict `bind-worker-sandbox` isolation. |
| `scripts/roundtrip-test.sh` | End-to-end test using freshly generated ephemeral `age` keys + `sops` + `systemd-creds`. |
| `scripts/run-roundtrip-docker.sh` | Runs `scripts/roundtrip-test.sh` inside Ubuntu 24.04 (`systemd` 255, `age`, SHA-256-verified `sops` v3.13.3). |

## Units and Credential Matrix (Sections 14 & 15)

| Service / Unit | User | Credentials (`$CREDENTIALS_DIRECTORY/<name>`) | Rotation |
| --- | --- | --- | --- |
| `bind-gateway@.service` (`a`, `b`) | `bind-gateway` | `postgres_password`, `r2_segments_access_key_id`, `r2_segments_secret_access_key`, `column_wrap_key` | DB/wrap 180d; R2 90d |
| `bind-loader@.service` (`0`, ...) | `bind-loader` | `postgres_password`, `clickhouse_password`, `r2_segments_access_key_id`, `r2_segments_secret_access_key`, `column_wrap_key` | DB/wrap 180d; R2 90d |
| `bind-api@.service` (`a`, `b`) | `bind-api` | `postgres_password`, `clickhouse_password`, `openrouter_api_key`, `github_oauth_client_secret`, `github_app_client_secret`, `github_webhook_secret`, `stripe_api_key`, `stripe_webhook_secret`, `email_api_key`, `bundle_signing_key`, `column_wrap_key` | DB/wrap 180d; OpenRouter/bundle 90d (re-sign every 60d); GitHub/Stripe/email 365d |
| `bind-worker.service` | `bind-worker` | `postgres_password`, `clickhouse_password`, `openrouter_api_key`, `github_app_private_key_pem`, `r2_segments_{access_key_id,secret_access_key}`, `r2_exports_{access_key_id,secret_access_key}`, `r2_backups_{access_key_id,secret_access_key}`, `stripe_api_key`, `email_api_key`, `column_wrap_key` | DB/wrap 180d; OpenRouter/R2 90d; GitHub/Stripe/email 365d |
| `bind-worker-sandbox.service` | `bind-worker-sandbox` | **`postgres_password` ONLY** | 180d |

### Least-Privilege Separation

- **Per-process & per-bucket tokens:** `bind-gateway` holds a write-only R2 token for `segments`, `bind-loader` holds a read-only R2 token for `segments`, and `bind-worker` holds separate tokens for janitor (`segments`), `exports`, and `backups`. `bind-api` and `bind-worker` each hold their own OpenRouter API key.
- **Sandbox isolation (section 14):** `bind-worker-sandbox` runs untrusted tarball unpacking (`mesh-archive`) and tree-sitter parsing. It receives ONLY its restricted Postgres role password (job tables and call-site tables) and is explicitly blocked from receiving `github_app_private_key_pem`, `clickhouse_password`, `openrouter_api_key`, any R2 key, Stripe/email keys, or `column_wrap_key`. Both `deliver-credentials.py` and `audit-secrets.py` enforce this invariant.

## Key Management & Operator Onboarding

1. **Generate separate `age` keypairs (founder only):**
   - One **founder offline recovery key** (stored offline / hardware-backed backup).
   - One **staging deploy key** (control node only; never stored on target servers).
   - One **production deploy key** (founder-controlled only; agent credentials never reach production keys per section 14).
   ```sh
   age-keygen -o ~/.config/bind/age/staging-deploy.agekey
   chmod 0600 ~/.config/bind/age/staging-deploy.agekey
   ```
2. **Register public keys in `infra/secrets/.sops.yaml`:**
   Uncomment the `environments/staging.sops.yaml` and `environments/production.sops.yaml` rules and insert the real `age1...` public keys.
3. **Create encrypted environment files:**
   ```sh
   sops --config infra/secrets/.sops.yaml \
     --encrypt \
     --filename-override infra/secrets/environments/staging.sops.yaml \
     --input-type yaml --output-type yaml \
     /path/outside/repo/staging.plain.yaml \
     > infra/secrets/environments/staging.sops.yaml
   shred -u /path/outside/repo/staging.plain.yaml
   ```
4. **Verify before committing:**
   ```sh
   python3 infra/secrets/scripts/audit-secrets.py
   ```

### Configure GitHub App connect

1. In the GitHub App registration for the environment, enable **Request user authorization (OAuth) during installation**. Set **Callback URL** to the public API origin followed by `/v1/github/connect/callback`, for example `https://api.staging.bind.example/v1/github/connect/callback`. [GitHub App registration settings](https://docs.github.com/en/apps/maintaining-github-apps/modifying-a-github-app-registration#requesting-user-authorization-oauth-during-installation)
2. Set `bind_services_github_app_slug` and `bind_services_github_app_client_id` in the Ansible app-host inventory or override vars file. Use the slug from `https://github.com/apps/<slug>` and the client ID from the same GitHub App registration. Ansible writes them as `BIND_GITHUB_APP_SLUG` and `BIND_GITHUB_APP_CLIENT_ID` in both API slot configuration files.
3. Generate a client secret in that GitHub App registration and add it at `services.bind_api.github_app_client_secret` in the encrypted SOPS file for each environment that runs `bind-api`. Deliver the credential and install the updated API drop-in before restarting either slot. Systemd exposes the credential as `$CREDENTIALS_DIRECTORY/github_app_client_secret`. [Generate a GitHub App client secret](https://docs.github.com/en/apps/creating-github-apps/writing-code-for-a-github-app/building-a-login-with-github-button-with-a-github-app)

The connect callback uses `github_app_client_secret` for the authorization code exchange. GitHub sign-in uses the separate OAuth App's `github_oauth_client_secret`. The webhook handler uses `github_webhook_secret` to verify deliveries.

## Delivery Integration (Consumed by T0.4.3 / T0.4.5)

Host configuration (Ansible, T0.4.3) and deployment (T0.4.5) integrate with `infra/secrets/` without storing any `age` private key on target hosts:

1. **Host prerequisite (once per host during T0.4.3 provisioning):**
   - Ensure LUKS-backed `/var/lib/systemd/credential.secret` is initialized (`systemd-creds setup`).
   - Install `infra/secrets/systemd/<unit>.d/20-credentials.conf` into `/etc/systemd/system/<unit>.d/20-credentials.conf` for the units hosted on that server and run `systemctl daemon-reload`.
2. **Control-node decrypt -> SSH stdin pipe -> host `systemd-creds encrypt`:**
   ```sh
   SOPS_AGE_KEY_FILE=~/.config/bind/age/staging-deploy.agekey \
     sops --config infra/secrets/.sops.yaml \
       --decrypt --output-type json \
       infra/secrets/environments/staging.sops.yaml \
   | ssh root@<host> \
       python3 /opt/bind/secrets/deliver-credentials.py \
         --manifest /opt/bind/secrets/manifest.json \
         --from-stdin-json \
         --unit bind-gateway --unit bind-api \
         --with-key auto \
         --prune
   ```
   - Plaintext never touches disk on the control node or the target host.
   - `.cred` files are atomically installed at `/etc/credstore.encrypted/<unit>/<name>.cred` (`0400`, directory `0700`), bound to both the host key and the exact credential name (`--name=<name>`).
   - Restart or roll over the target unit (`bind-gateway@a`/`b`, etc.) so systemd decrypts the updated credentials into `$CREDENTIALS_DIRECTORY`.
3. **CI / Host Audit:**
   Run `audit-secrets.py --systemd-dir <ansible-or-host-systemd-dir>` to verify no Bind unit reads a secret from `EnvironmentFile=` or `Environment=`.

## Verification

- **On Ubuntu 24.04 with `sops`, `age`, `systemd-creds`, `python3`:**
  ```sh
  ./infra/secrets/scripts/roundtrip-test.sh
  ```
- **On macOS or any Linux host with Docker (runs inside Ubuntu 24.04):**
  ```sh
  ./infra/secrets/scripts/run-roundtrip-docker.sh
  ```
- **Static repo and drop-in audit (Python 3 stdlib only, no Docker/SOPS required):**
  ```sh
  python3 infra/secrets/scripts/audit-secrets.py
  ```
