# Message templates

Plain-text message templates with named slots filled by Mesh services (`services/api` and `services/worker`), together with fixture inputs and golden rendered snapshots.

## Layout

- `templates/email/*.txt` — Plain-text email templates.
- `templates/slack/*.txt` — Reserved for future Slack message templates (T8.7).
- `templates/fixtures/<channel>/<name>.json` — Flat `string -> string` JSON fixtures with safe synthetic values (`.example` domains, non-secret placeholder tokens).
- `templates/snapshots/<channel>/<name>.txt` — Expected rendered UTF-8 output for each fixture.
- `templates/manifest.json` — Machine-readable inventory of templates, paths, and declared slot names.
- `templates/verify.mjs` — Zero-dependency reference renderer and snapshot verification check (`node templates/verify.mjs`).

## File format

All template, fixture, and snapshot files use UTF-8 with Unix LF (`\n`) line endings and a single trailing newline.

### Email templates (`channel: "email"`)

Each `.txt` file is a single email with a one-line `Subject:` header, one blank line, and a plain-text body:

```text
Subject: <subject template>

<plain-text body template>
```

Mesh callers parse the rendered output (or parse the template first and render both parts with the same slot map):

1. First line starts with `Subject: `; the remainder is the email subject.
2. Second line is empty (`""`).
3. Remaining lines form the plain-text body.

## Named slots and rendering contract

- **Slot syntax**: `{{slot_name}}` where `slot_name` matches `^[a-z][a-z0-9_]*$` (lowercase ASCII `snake_case`, no whitespace inside braces).
- **No logic in templates**: Templates contain no conditionals, loops, or expressions.
- **Single-pass scanning**: Renderers walk the template once from left to right and substitute each `{{slot_name}}` from a `Map<String, String>` without re-scanning substituted values. This avoids regex (respecting Mesh M7) and prevents slot injection when a user-controlled value such as `organization_name` contains `{{...}}`.
- **Fail closed**:
  - Reject unclosed `{{`, stray `}}`, empty `{{}}`, or malformed slot names.
  - Reject missing required slots, unexpected extra slots, or empty slot values.
  - Reject control characters (`\r`, `\n`, `\0`) in single-line slot values to prevent header or formatting injection.
- **URL safety**: Callers (`services/api`) build `magic_link_url` and `invite_url` from the configured `app.<domain>` HTTPS origin, never from untrusted request headers.
- **No log bodies or secrets**: Templates never include raw log bodies, and checked-in fixtures use synthetic `.example` addresses and placeholder tokens.

## Templates

### `email/magic_link` (§13, §14)

Sent by `services/api` when a user requests an email sign-in link on `/login`. Reflects the 15-minute single-use token and browser nonce-cookie binding rules in §13 and §14 without leaking whether an account already exists.

| Slot | Description | Example fixture value |
| --- | --- | --- |
| `recipient_email` | Email address the sign-in link was requested for | `alex@acme.example` |
| `magic_link_url` | One-time sign-in URL on `app.<domain>` | `https://app.bind.example/login/magic?token=example-magic-link-token-0001` |
| `expires_in_minutes` | Link TTL in minutes (default `15` per §13/§14) | `15` |
| `support_email` | Support email address (`support@<domain>` per §19) | `support@bind.example` |

### `email/member_invitation` (§13)

Sent by `services/api` when an organization owner or admin invites a member. Covers the 7-day expiry and the four organization roles (`owner`, `admin`, `member`, `viewer`) without article agreement issues.

| Slot | Description | Example fixture value |
| --- | --- | --- |
| `organization_name` | Organization display name | `Acme Corp` |
| `inviter_name` | Display name of the inviting member (fallback to handle or email if unset) | `Alex Rivera` |
| `role` | Organization role granted on acceptance (`admin`, `member`, `viewer`, or `owner`) | `member` |
| `invite_url` | Invitation acceptance URL on `app.<domain>` | `https://app.bind.example/invitations/accept?token=example-invite-token-0001` |
| `recipient_email` | Invited email address | `sam@acme.example` |
| `expires_in_days` | Invitation TTL in days (default `7` per §13) | `7` |
| `support_email` | Support email address (`support@<domain>` per §19) | `support@bind.example` |

## Verification

```sh
node templates/verify.mjs
```
