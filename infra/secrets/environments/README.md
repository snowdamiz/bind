# Environment Secret Files

Real environment secret files are NOT committed during initial scaffolding (T0.4.4).

Once the founder generates dedicated `age` keypairs (one offline recovery key, one staging deploy key, and one production deploy key — keeping production keys strictly separate from agent credentials per section 14):

1. Add the real `age1...` public keys under `creation_rules` in `infra/secrets/.sops.yaml` for:
   - `^environments/staging\.sops\.yaml$`
   - `^environments/production\.sops\.yaml$`
2. Copy `infra/secrets/examples/staging.schema.example.yaml` to a temporary file outside the repository (or use `sops --config infra/secrets/.sops.yaml infra/secrets/environments/staging.sops.yaml`), populate real secret values, and encrypt with SOPS + `age`.
3. Verify the encrypted file with:
   ```sh
   python3 infra/secrets/scripts/audit-secrets.py
   ```

Only `*.sops.yaml`, `*.sops.yml`, or `*.sops.json` files encrypted with SOPS are permitted in this directory. Unencrypted files are ignored by `infra/secrets/.gitignore` and rejected by `audit-secrets.py`.
