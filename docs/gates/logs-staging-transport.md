# Historical logs staging ClickHouse transport gate

The staging loopback-to-ClickHouse TLS transport required by the T1.8.4 historical logs reader passed rendered config validation, real Envoy 1.39.6 validation, disposable TLS verification tests, and end-to-end ClickHouse 26.3.72.6 HTTPS read-role tests. [Rendered config validator](../../infra/config/scripts/validate.py) [End-to-end proxy verifier](../../infra/config/scripts/verify_clickhouse_logs_proxy.py)

## Architecture and scope

The pinned Mesh HTTP client trusts Web PKI roots only, while staging ClickHouse serves HTTPS on the private vRack (`10.20.0.12:8443`) using the internal CA at `/etc/bind/tls/internal-ca.crt`.

- **Dedicated loopback listener:** Envoy exposes `clickhouse_logs_loopback` strictly on `127.0.0.1:18123` (`bind_clickhouse_logs_loopback_port`) and forwards `/` to `clickhouse_logs_upstream` (`10.20.0.12:8443`) over HTTP/1.1 + TLS 1.2+.
- **CA and SAN verification:** `clickhouse_logs_upstream` verifies the upstream certificate chain against `tls_ca_cert` (`/etc/bind/tls/internal-ca.crt`) and enforces `match_typed_subject_alt_names` (`san_type: IP_ADDRESS`, `exact: "10.20.0.12"`). No IP literal is sent in TLS SNI (RFC 6066).
- **Request and credential preservation:** `clickhouse_logs_loopback` preserves HTTP method, path, query string (`readonly=1`, `SQL_bind_project`, `quota_key`, `param_*`), body, and `X-ClickHouse-User` / `X-ClickHouse-Key` headers without path rewriting or credential injection.
- **Narrow API wiring:** Only `bind-api@.service` (slots `a` and `b`) sets `BIND_LOGS_CLICKHOUSE_URL=http://127.0.0.1:18123`. `BIND_CLICKHOUSE_URL` remains `https://10.20.0.12:8443` on `bind-api@`, `bind-loader@`, and `bind-worker`; `bind-gateway@`, `bind-worker-sandbox`, and all existing Envoy listeners (`public_https`, `vrack_prometheus`, `postgres_leader_loopback`) keep their existing paths.
- **Shared internal CA requirement in staging:** `inventories/staging/group_vars/all.yml` sets `tls_generate_staging_placeholders: false`. Both the `tls` and `envoy` roles assert that `/etc/bind/tls/internal-ca.crt` is a provisioned shared CA (`CA:TRUE`, distinct from `host.crt`) and that `host.crt` is signed by `internal-ca.crt` with the host's configured `vrack_ip` SAN.

## Verification commands

Run from `infra/config/` for static inventory, syntax, lint, and template invariants:

```sh
uvx --from ansible-core ansible-inventory -i inventories/staging/hosts.yml --list > /dev/null
uvx --from ansible-core ansible-playbook --syntax-check \
  playbooks/site.yml playbooks/wireguard.yml playbooks/storage.yml playbooks/databases.yml playbooks/edge.yml
uvx yamllint .
uvx ansible-lint
uvx --from ansible-core python3 scripts/validate.py
```

Run from the repository root for real Envoy 1.39.6 (`envoyproxy/envoy@sha256:1fde8efee875e4e4f6a39a90fe49d9338e1caacce5762034ef9fb4bbb9ad6aed`) and ClickHouse 26.3.72.6 (`clickhouse/clickhouse-server:26.3.72.6`) runtime verification:

```sh
uvx --from ansible-core python3 infra/config/scripts/verify_clickhouse_logs_proxy.py
```

## Observed results

- **Ansible and template validation:** `ansible-inventory`, `ansible-playbook --syntax-check`, `yamllint`, `ansible-lint` (`production` profile: 0 failures, 0 warnings across 84 files), and `scripts/validate.py` (42 rendered templates) all passed.
- **Real Envoy config validation:** The unmodified staging render of `envoy.yaml.j2` passed `envoy --mode validate -c /etc/envoy/envoy.yaml` (`OK`).
- **Valid TLS acceptance and preservation:** With a shared internal CA and CA-signed upstream leaf carrying the configured IP SAN, Envoy completed TLS (`ssl.handshake >= 1`, `ssl.fail_verify_error == 0`, `ssl.fail_verify_san == 0`) and preserved `POST` / `GET` methods, `/ping` and `/?readonly=1&SQL_bind_project=42&quota_key=42&param_from_ns=...` query strings, SQL body, and `X-ClickHouse-User` / `X-ClickHouse-Key` headers verbatim.
- **Isolation:** TCP connections to Envoy's non-loopback address on port `18123` were refused, and HTTPS requests to `public_https` (port `443` with Cloudflare AOP client cert) on `api`, `ingest`, and `admin` virtual hosts returned `404` with zero upstream ClickHouse requests.
- **Wrong issuer rejection:** Both a rogue CA-signed cert and a self-signed placeholder cert with the matching IP SAN were rejected with HTTP `503`, `ssl.fail_verify_error >= 1`, `ssl.handshake == 0`, and zero HTTP requests reaching the upstream server.
- **Wrong SAN rejection:** Both a wrong IP SAN and a DNS-only SAN signed by the trusted internal CA were rejected with HTTP `503`, `ssl.fail_verify_san >= 1`, `ssl.handshake == 0`, and zero HTTP requests reaching the upstream server.
- **ClickHouse read-role enforcement:** Against ClickHouse 26.3.72.6 over TLS (`10-network-tls.xml.j2` + `40-metrics.xml.j2`) through rendered Envoy, an authorized `bind_dash` query with `readonly=1&SQL_bind_project=1` returned only project 1 rows; unauthenticated requests, `INSERT` writes, `SETTINGS SQL_bind_project = 2` overrides under `readonly=1`, and queries omitting `SQL_bind_project` were all rejected.
