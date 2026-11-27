# T4.1 transport gate

`LlmTransport.complete_model` takes a trusted route, a typed prompt, and a budget for one turn. Supply a server-generated UUID v4 as `session_id` and a nanoUSD upper bound that covers every allowed endpoint. Retries use a new turn and run through the guard and reservation again.

The sending actor reads `$CREDENTIALS_DIRECTORY/openrouter_api_key` after the guard succeeds. The pinned Mesh HTTP client takes a string for the authorization header. The transport sends the guard's exact body after committing a Postgres reservation.

When `usage.cost` is absent or invalid, the ledger retains the reservation as a provider error. A usable reply still returns to the caller. The ledger persists routing halts for 403 and 404, background credit halts for 402, and lane halts for cost overruns. The 401 configuration-breaker disposition goes to the caller.

## Replay the gate

Set `MESHC_BIN` to the compiler from the Bind Mesh pin and `PG_BINDIR` to the PostgreSQL binaries. Run from the repository root. [Mesh development pin](../mesh-pin.md)

```sh
python3 lib/llm/transport/tests/verify.py
```

The gate creates a disposable Postgres database and a synthetic loopback provider. Its temporary build sets the HTTP target to loopback and captures the guard seal for byte comparison. The driver refuses to run with a production endpoint.

The gate passed on Apple Silicon with the Bind Mesh pin and PostgreSQL 17.11.

- An allowed request sends the exact sealed bytes. The provider receives 208 masked seeds, and the final scan blocks three nested authorization and cookie seeds before a connection opens.
- An empty allowlist, policy blocks, forced detector failure, a missing credential, and a metering denial open zero HTTP connections. A detector panic also opens zero connections.
- Two separate attempts wait on the meter lock with budget for one. Postgres admits one and the provider receives one request. Replaying an admitted key sends zero requests.
- The provider fixtures cover typed decoding, `Retry-After`, and an unexpected tool request. Postgres retains ambiguous charges, records exact decimal cost rounded up to nanoUSD, and denies new dispatches after a persisted halt.
