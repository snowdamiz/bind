# Message templates

Plain-text message templates with named slots filled by Mesh services (`services/api` and `services/worker`), together with fixture inputs and golden rendered snapshots.

## Layout

- `templates/email/*.txt` — Plain-text email templates.
- `templates/slack/*.txt` — Structured plain-text Slack notification templates (T8.7).
- `templates/fixtures/<channel>/<name>.json` — Flat `string -> string` JSON fixtures with safe synthetic values (`.example` domains, non-secret placeholder tokens).
- `templates/snapshots/<channel>/<name>.txt` — Expected rendered UTF-8 output for each fixture.
- `templates/snapshots/slack/<name>.payload.json` — Reference JSON payload snapshots for the rendered Slack fixtures.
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

### Slack templates (`channel: "slack"`)

The format is a fallback line, a header, one or more action links, a blank
line, and plain-text sections separated by blank lines:

```text
Text: <fallback text>
Header: <header text>
Action: View incident | <first-party HTTPS URL>

<plain-text section>
```

The fixture reference check projects this format into the §12 `{ text,
blocks }` payload. It escapes `&`, `<`, and `>` in fallback text, uses
`plain_text` in header, section, and button objects, and emits only the
two top-level keys. Action labels are literal template text and action URLs
come from the named first-party URL slots. This is an output format check,
not a Mesh Slack sender or a delivery implementation.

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

### Notification input boundary (§12, §14)

The operational templates accept only the named fields below. The caller
must construct these slots from authoritative incident, rule, registry,
drift-report and usage metadata. Values must already be safe for an external
recipient. The renderer validates slot syntax and single-line values; it is
not a redactor or a trust boundary for arbitrary strings.

- Display names and configured scope labels may be used only when safe
  under §14. Use a safe identifier or count instead of an unsafe name.
  For group labels, emit literal values only for fields classified
  `none` and cleared by the applicable redaction policy. Non-`none`
  and unknown classifications produce counts only, not even pseudonyms.
- Summaries are deterministic counts, known finding kinds, the rule's
  evaluated metrics and thresholds, regularity, or known reject reasons.
  Do not pass raw log data, sample rows, field values with PII, code excerpts,
  PR titles or descriptions, author information, secrets, or free-form
  messages. Never copy untrusted source text into a summary slot.
- Build links from the configured first-party HTTPS app origin and the
  authoritative resource identifier. Do not take them from source text,
  log data, PR bodies, or request headers; operational links carry no
  credentials or embedded data.

### Alert and operational notifications (T8.7, §11, §12)

Each notification has paired `email/<name>` and `slack/<name>` templates with identical closed slot schemas and `slot_enums`. The enums describe fixture and caller contracts; the generic Mesh renderer is unchanged.

#### `email/alert_firing` & `slack/alert_firing` (§12)

Sent when a metric rule transitions `pending -> firing` or an event rule moves directly to `firing`, opening or updating an incident.

| Slot | Constraint | Description |
| --- | --- | --- |
| `project_name` | single-line string | Redaction-safe project display name |
| `rule_name` | single-line string | Redaction-safe alert rule display name |
| `severity` | enum: `info`, `warning`, `critical` | Rule severity |
| `current_value` | single-line string | Evaluated measure value at firing |
| `threshold` | single-line string | Firing condition and `for` duration |
| `evaluation_window` | single-line string | Evaluation window span (e.g. `5m`) |
| `instance_summary` | summarized labels | Scope/group summary; non-`none` PII fields summarized by count only |
| `started_at` | ISO-8601 UTC | Incident opening timestamp |
| `evaluated_at` | ISO-8601 UTC | Evaluation horizon timestamp |
| `incident_id` | single-line string | Incident identifier |
| `incident_url` | `https://` (`app.<domain>`) | Link to the incident page |
| `rule_url` | `https://` (`app.<domain>`) | Link to the alert rule page |

#### `email/alert_resolved` & `slack/alert_resolved` (§12)

Sent when all firing instances recover for `resolve_after` (respecting hysteresis `resolve_value`) and the incident transitions `firing -> resolved`.

| Slot | Constraint | Description |
| --- | --- | --- |
| `project_name` | single-line string | Redaction-safe project display name |
| `rule_name` | single-line string | Redaction-safe alert rule display name |
| `severity` | enum: `info`, `warning`, `critical` | Rule severity |
| `current_value` | single-line string | Evaluated recovery value |
| `resolve_threshold` | single-line string | Recovery condition and `resolve_after` duration |
| `peak_value` | single-line string | Peak measure value observed while firing |
| `instance_summary` | summarized labels | Scope/group summary; non-`none` PII fields summarized by count only |
| `started_at` | ISO-8601 UTC | Incident opening timestamp |
| `resolved_at` | ISO-8601 UTC | Incident resolution timestamp |
| `duration` | single-line string | Total firing duration |
| `incident_id` | single-line string | Incident identifier |
| `incident_url` | `https://` (`app.<domain>`) | Link to the incident page |
| `rule_url` | `https://` (`app.<domain>`) | Link to the alert rule page |

#### `email/drift_finding` & `slack/drift_finding` (§11, §12)

Sent when static pull-request drift analysis publishes a finding at or above the project's notify level. Carries no commit messages, author PII, code excerpts, log bodies, or sample rows.

| Slot | Constraint | Description |
| --- | --- | --- |
| `project_name` | single-line string | Redaction-safe project display name |
| `repository_name` | single-line string | Redaction-safe repository name from registered metadata, not pull-request text |
| `pull_request_number` | single-line string | Pull request identifier (e.g. `#418`) |
| `head_sha` | single-line string | Short head commit SHA analyzed |
| `service_summary` | summarized labels | Safe mapped service labels, or counts |
| `highest_level` | enum: `info`, `warning`, `breaking` | Highest drift finding level in the report |
| `finding_count` | single-line string | Total count of findings in the report |
| `finding_summary` | single-line string | Deterministic count/kind summary of findings |
| `impact_summary` | single-line string | Counts of affected event types, dashboard items, and alert rules |
| `staged_specs_summary` | single-line string | Count/status of staged parser specs |
| `detected_at` | ISO-8601 UTC | Drift report publication timestamp |
| `incident_id` | single-line string | Drift incident identifier |
| `drift_report_url` | `https://` (`app.<domain>`) | Link to the drift inbox report |
| `incident_url` | `https://` (`app.<domain>`) | Link to the incident page |

#### `email/quota_threshold` & `slack/quota_threshold` (§12, §13)

Sent when Postgres usage counters cross a configured threshold of the daily ingest quota, monthly spend cap, or AI fair-use cap.

| Slot | Constraint | Description |
| --- | --- | --- |
| `organization_name` | single-line string | Redaction-safe organization display name |
| `scope_name` | single-line string | Redaction-safe project or organization scope name |
| `severity` | enum: `info`, `warning`, `critical` | Alert severity |
| `quota_name` | enum: `Daily ingest quota`, `Monthly spend cap`, `AI fair-use cap` | Quota category |
| `threshold_label` | enum: `50%`, `80%`, `100%`, `Projected 100%` | Crossed threshold |
| `current_usage` | single-line string | Current metered usage |
| `quota_limit` | single-line string | Configured quota/cap limit |
| `usage_percent` | single-line string | Current usage percentage |
| `billing_period` | single-line string | UTC day or month period label |
| `reset_at` | ISO-8601 UTC | Timestamp when the quota resets |
| `enforcement_summary` | single-line string | Current and hard-cap enforcement behavior |
| `evaluated_at` | ISO-8601 UTC | Evaluation timestamp |
| `incident_id` | single-line string | Quota incident identifier |
| `usage_url` | `https://` (`app.<domain>`) | Link to usage and billing settings |
| `incident_url` | `https://` (`app.<domain>`) | Link to the incident page |

#### `email/ingestion_stopped` & `slack/ingestion_stopped` (§6, §12)

Sent when a regularly active production service accepts no records for 15 minutes (after sending records in at least 20 of the last 24 hours). Includes per-project gateway reject counts by reason (`unknown_key`, `rate_limit`, `quota`, `oversize`) for the same window.

| Slot | Constraint | Description |
| --- | --- | --- |
| `project_name` | single-line string | Redaction-safe project display name |
| `severity` | enum: `info`, `warning`, `critical` | Alert severity |
| `environment` | single-line string | Safe configured environment label (e.g. `production`) |
| `service_summary` | summarized labels | Safe configured service labels, or counts |
| `silent_duration` | single-line string | Duration with zero accepted records (e.g. `15m`) |
| `baseline_activity` | single-line string | Regularity baseline summary (e.g. `24 of last 24 hours active`) |
| `last_accepted_at` | ISO-8601 UTC | Timestamp of the last accepted record |
| `evaluated_at` | ISO-8601 UTC | Evaluation horizon timestamp |
| `gateway_rejects_summary` | single-line string | Per-project gateway reject counts by reason for the same window |
| `incident_id` | single-line string | Incident identifier |
| `incident_url` | `https://` (`app.<domain>`) | Link to the incident page |
| `ingest_settings_url` | `https://` (`app.<domain>`) | Link to project ingest keys and limits |

## Verification

```sh
node templates/verify.mjs
node --test templates/tests/reference.test.mjs
meshc test templates/tests/email_template.test.mpl
```

The compiled Mesh suite reads all twelve checked-in templates and fixtures,
compares the actual output to the stored text snapshots, and parses all seven
email outputs with `email_content`. The reference verifies the same text bytes
and the five Slack payload snapshots. No notification is sent.
