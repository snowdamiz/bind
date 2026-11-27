# T3.1.4 GitHub webhook ingress gate

The staging API virtual host and the local proxy route `POST /v1/webhooks/github` to `bind_api` before the general `/v1/` route. The match uses the HTTP path component and forwards any query string. The route bypasses the gRPC bridge, has no Origin requirement, and uses the listener's 1 MiB request buffer. An 8-second stream deadline covers buffering and the API response after Envoy parses the request headers. [Envoy timeout behavior](https://www.envoyproxy.io/docs/envoy/latest/faq/configuration/timeouts)

## Local verification

The cached Envoy 1.39.6 image passed `envoy --mode validate` on the full staging render from Ansible inventory and on the local configuration. Removing the new route from each parsed configuration produced the same configuration as at `23ac71e`.

The live checks used loopback HTTP fixtures in place of Mesh. The staging fixture kept the rendered public listener and used ephemeral TLS certificates and an authenticated origin-pull client. The local fixture ran the Compose Envoy entrypoint with an ephemeral API port.

- HTTP/1.1 and HTTP/2 forwarded byte-identical signed bodies and the GitHub signature, delivery ID, event, and hook metadata. Requests worked without `Origin`, and a foreign `Origin` also passed over HTTP/1.1.
- Envoy forwarded exactly 1,048,576 bytes and returned 413 at 1,048,577 bytes for both fixed-length and chunked HTTP/1.1 requests. The oversized requests never reached the upstream fixture.
- A stalled upstream returned 504 in 8.005 seconds through the staging fixture and 8.006 seconds through the local proxy. An incomplete upload returned 408 in 8.004 and 8.005 seconds, respectively, without reaching the fixture.
- A query string kept the webhook deadline. GET on the same path, POST with a trailing slash or extra path segment, and an ordinary `/v1/` request retained the general API route. The staging ingest and admin hosts returned 404 for the webhook path.
- All 10 checks passed in each existing [OTLP/gRPC bridge suite](../../infra/local/envoy/test_otlp_grpc_bridge.mjs) and [install-live WebSocket suite](../../infra/local/envoy/test_install_live_ws.mjs).

## Limits

The pinned Mesh `Crypto.hmac_sha256_tag` limits signed webhook bodies to 65,536 bytes. The separate handler gate reports HTTP 413 at 65,537 bytes. Raising the effective acceptance limit to 1 MiB requires a Mesh pin with support for larger HMAC inputs. [GitHub webhook handler gate](github-webhook.md)

The ingress timings cover the loopback fixture. External network time, Cloudflare transit, and the live GitHub-to-Mesh path are outside this gate.
