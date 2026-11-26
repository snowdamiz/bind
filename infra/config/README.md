# Bind Host Configuration (`infra/config/`)

Ansible configuration management for the Bind bare-metal footprint (`docs/plan/15-reliability-operations.md`, task **T0.4.3**).

This directory is independent of OpenTofu (`infra/staging/`, owned by **T0.4.2**) and communicates only through the plan's host, network, certificate, and systemd-credential interfaces.

## Staging Fixture Topology

`inventories/staging/hosts.yml` models the two-server OVHcloud US staging footprint (Ubuntu 24.04) using strictly non-routable placeholder addresses (RFC 5737 `198.51.100.0/24` for public IPs, RFC 1918 `10.20.0.0/24` for vRack, and `10.99.0.0/24` for WireGuard):

| Host | Groups | Responsibilities |
| --- | --- | --- |
| `staging-app-01` | `app_hosts`, `envoy_hosts`, `tang_hosts` | WireGuard admin VPN, `nftables` (443 Cloudflare-only), LUKS2 data volume bound to `staging-data-01` Tang, Tang peer for `staging-data-01`, Envoy front proxy (TLS/HTTP2/ALPN, Cloudflare Authenticated Origin Pulls, OTLP/gRPC-to-HTTP/1.1 bridge, WebSocket Origin validation, loopback Postgres leader TCP proxy), systemd units for `gateway@a/b`, `api@a/b`, `loader@0`, `worker`, `worker-sandbox`, `node_exporter` on vRack. |
| `staging-data-01` | `clickhouse_hosts`, `postgres_hosts`, `tang_hosts` | WireGuard admin VPN, `nftables` (vRack-only DB ports), LUKS2 data volume bound to `staging-app-01` Tang, Tang peer for `staging-app-01`, ClickHouse 26.3 LTS (TLS on vRack, embedded staging Keeper, `hot_cold` storage policy, `SQL_` custom settings, tenant-isolated read profiles, Prometheus metrics), PostgreSQL 18 (TLS-only `hostssl`, `max_connections=200`, per-role `statement_timeout`, `NOBYPASSRLS` service roles, pgBackRest AES-256-CBC and Patroni HA templates), `node_exporter` on vRack. |

The same roles scale without changes to the 7-, 11-, and 15-server footprints in section 15 by assigning hosts to the `envoy_hosts`, `app_hosts`, `clickhouse_hosts`, `postgres_hosts`, and `tang_hosts` groups and toggling `clickhouse_keeper_embedded: false` and `postgres_ha_enabled: true`.

## Interfaces with Neighbor Tasks

- **T0.4.2 (`infra/staging/` OpenTofu):** supplies real host public IPs, vRack private IPs, and DNS records (`ingest.<domain>`, `api.<domain>`, `admin.<domain>`, `app.<domain>`) into an operator-provided inventory or override vars file.
- **T0.4.4 (Secrets & systemd credentials):** delivers encrypted secret material to `/etc/credstore.encrypted`, per-unit `/etc/systemd/system/<unit>.service.d/` drop-ins (`LoadCredentialEncrypted=`), internal CA / Cloudflare Origin certificates under `/etc/bind/tls/`, pgBackRest credentials under `/etc/pgbackrest/conf.d/`, and WireGuard host keys at `/etc/wireguard/wg0.key`. No plaintext secret is stored in this directory or passed via `Environment=`.
- **T0.4.5 (Deploy command):** uploads verified release binaries to `/opt/bind/releases/<sha>/`, updates `/opt/bind/current`, and performs blue/green slot switches across `bind-gateway@a`/`@b` and `bind-api@a`/`@b` using Envoy's active `/readyz` health check.

## Offline Validation Commands

Run from `infra/config/` (no real hosts or external accounts required):

```bash
# 1. Verify fixture inventory resolution
uvx --from ansible-core ansible-inventory -i inventories/staging/hosts.yml --list

# 2. Syntax-check all playbooks
uvx --from ansible-core ansible-playbook --syntax-check playbooks/site.yml playbooks/wireguard.yml playbooks/storage.yml playbooks/databases.yml playbooks/edge.yml

# 3. Lint YAML and Ansible roles/playbooks
uvx yamllint .
uvx ansible-lint

# 4. Render every Jinja2 template against the staging fixture and assert structural/security invariants
uvx --from ansible-core python3 scripts/validate.py
```

## Bootstrap Safety Notes

- `disk_encryption_format_allow` defaults to `false` so re-running playbooks cannot destructively format an NVMe device unless an operator explicitly opts in during initial host provisioning.
- `ansible_host` defaults to `wireguard_ip` and public SSH is closed by default (`base_ssh_allow_public_bootstrap: false`). During first-time provisioning before WireGuard is up, pass `-e ansible_host=<public_ip> -e base_ssh_allow_public_bootstrap=true` for the bootstrap pass, verify WireGuard connectivity, and then re-run with defaults to close public port 22.
