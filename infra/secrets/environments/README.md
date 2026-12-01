# Encrypted environment documents

There are **no real credential files** here. Founder approval, distinct staging
and production age recipients, and the actual provider/role credentials are
required before deployment. See [the operator contract](../README.md).

Only `staging.sops.json` and `production.sops.json` may be added here, and
both must pass the structural audit and actual SOPS MAC verification on their
authorized controller. The strict JSON format (rather than permissive YAML)
makes duplicate keys, types, metadata, and exact required fields auditable with
Python's standard library. Never write decrypted input here.
