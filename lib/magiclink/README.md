# Email magic-link sign-in

The native API sends a plain-text transactional email using the canonical
`templates/email/magic_link.txt` and Postmark's US HTTP API. The provider module
accepts rendered email content and is independent of the sign-in flow.

## Routes

| Method | Path | Result |
| --- | --- | --- |
| POST | `/v1/auth/email` | Accepts JSON `email` and `return_to`; replies with the inbox response and a browser nonce cookie. |
| POST | `/v1/auth/email/confirm` | Accepts JSON `token`; with the original browser cookie, confirms a current link and returns the local `return_to` and session cookie. |

Both requests use the existing browser mutation policy and credentialed
app-origin CORS. The email contains the existing web app's
`/login/confirm?token=…` route. Link and browser credentials are independently
generated and stored by SHA-256 hash. The database owns the 15-minute lifetime
and the single-use transition. A confirmation commits the token consumption,
verified email resolution, real session issuance, and platform audit entries
together. First-time email sign-in creates the user only after confirmation.
Existing verified addresses are matched under the same address lock as GitHub
sign-in. The same confirmation rate counter is shared with GitHub; request
admission also records separate rolling address and client limits.

The new migration is appended after the landed GitHub OAuth migration.
It retains consumed and expired rows until cleanup. The package exports
pruning operations; recurring cleanup scheduling is not part of this task.

## API runtime contract

Email registration is enabled by a nonempty `BIND_AUTH_EMAIL_SENDER`.
GitHub registration remains separately controlled by
`BIND_GITHUB_OAUTH_CLIENT_ID`. With neither configured the API keeps its
existing health-only startup. With either configured it uses the native TLS
listener and the existing trusted ingress address contract.

| Configuration | Purpose |
| --- | --- |
| `BIND_APP_ORIGIN` | Configured HTTPS app origin for the link and API browser requests. |
| `BIND_AUTH_EMAIL_SENDER` | Transactional sender mailbox. |
| `BIND_AUTH_SUPPORT_EMAIL` | Support mailbox used by the template. |
| `BIND_AUTH_EMAIL_TEMPLATE` | Path to the canonical magic-link template. |
| `BIND_AUTH_POSTMARK_TOKEN_FILE` | Provider credential file, defaulting to `email_api_key` in `CREDENTIALS_DIRECTORY`. |
| `BIND_AUTH_POSTMARK_ENDPOINT` | Defaults to Postmark's email endpoint; the normal fixture explicitly selects a literal IPv4 loopback mock. |
| `BIND_AUTH_CLIENT_IP_HEADER` | Trusted ingress client-address header. |
| `CREDENTIALS_DIRECTORY` | Existing auth database and TLS credential directory. |
| `HTTP_BIND_ADDRESS`, `HTTP_PORT` | Native listener address and port. |

Provider account activation, sender verification, live ingress qualification,
runtime credential provisioning, and public delivery are not qualified by the
local check.

## Ordinary local lifecycle

Build the native API using the exact recorded Mesh compiler and runtime
archives. Supply its executable, a local PostgreSQL binary directory, and an
owned receipt directory to:

```sh
python3 services/api/tests/auth_email_normal.py \
  --api /path/to/api \
  --pg-bindir /path/to/postgres/bin \
  --receipt /path/to/receipt \
  --openssl /path/to/openssl
```

The fixture discards inherited configuration and uses only synthetic values.
It starts an owned loopback PostgreSQL instance, applies the canonical
PostgreSQL migration phase and reverses/reapplies the new migration, then
exercises the compiled API and an HTTP email mock. It retains actual listener,
startup, shutdown and cleanup diagnostics. It does not contact an external
mail, GitHub, or infrastructure service.
