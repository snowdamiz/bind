# Message templates

Plain-text message templates with named slots filled by Mesh services (`services/api` and `services/worker`), together with fixture inputs and golden rendered snapshots.

## Layout

- `templates/email/*.txt` — Plain-text email templates.
- `templates/slack/*.txt` — Plain-text Slack templates parsed deterministically into mention-safe Incoming Webhook `{ text, blocks }` JSON payloads.
- `templates/fixtures/<channel>/<name>.json` — Flat `string -> string` JSON fixtures with safe synthetic values (`.example` domains, non-secret placeholder tokens, summarized private labels).
- `templates/snapshots/<channel>/<name>.txt` — Expected rendered UTF-8 output for each fixture.
- `templates/snapshots/slack/<name>.payload.json` — Expected deterministic Slack Incoming Webhook JSON payload (`{ text, blocks }`) built from each rendered Slack `.txt` snapshot.
- `templates/manifest.json` — Machine-readable inventory of templates, paths, declared slot names, and closed `slot_enums`.
- `templates/verify.mjs` — Zero-dependency reference renderer, Slack payload builder, private-label summarizer, and snapshot verification check (`node templates/verify.mjs`).

## File format

All template, fixture, and snapshot files use UTF-8 with Unix LF (`\n`) line endings and a single trailing newline.

### Email templates (`channel: "email"`)

Each `.txt` file is a single plain-text email with a one-line `Subject:` header, one blank line, and a plain-text body:

```text
Subject: <subject template>

<plain-text body template>
```

Mesh callers parse the rendered output (or parse the template first and render both parts with the same slot map):

1. First line starts with `Subject: `; the remainder is the single-line email subject.
2. Second line is empty (`""`).
3. Remaining lines form the `text/plain` body.

### Slack templates (`channel: "slack"`)

Each `.txt` file is a structured plain-text template that parses deterministically (with simple prefix checks and no regex) into a Slack Incoming Webhook JSON payload `{ "text": ..., "blocks": [...] }` per §12:

```text
Text: <single-line notification fallback text>
Header: <single-line Block Kit header text (<= 150 chars)>
Action: <button label (<= 75 chars)> | <https URL>
Action: <button label (<= 75 chars)> | <https URL>

<plain-text section paragraph 1>

<plain-text section paragraph 2>
```

Deterministic payload construction (`buildSlackPayload` in `templates/verify.mjs`):

1. **Closed top-level payload**: ONLY `text` and `blocks` are emitted (no `channel`, `username`, `link_names`, or `parse` overrides, matching §12).
2. **Mention-safe top-level `text`**: `&`, `<`, and `>` are escaped (`&amp;`, `&lt;`, `&gt;`) per Slack's incoming-webhook escaping rules, neutralizing `<!channel>`, `<!here>`, `<!everyone>`, `<!subteam^...>`, `<@U...>`, `<#C...>`, and `<url|label>` link spoofing even in user-controlled strings such as `rule_name`.
3. **Mention-safe `blocks`**: Every text object in `header`, `section`, and `actions` button elements uses `{ "type": "plain_text", "text": "...", "emoji": false }` — never `mrkdwn`. Because Slack does not unescape HTML entities inside `plain_text` objects and never parses mentions or links inside `plain_text`, values such as `p95 > 800 ms` render literally and safely.
4. **Action links**: Each `Action:` line maps to a `button` element inside a trailing `actions` block with a validated `https://` URL. Callers (`services/worker`) should bound `Header` to Slack's 150-character `plain_text` limit.

## Named slots and rendering contract

- **Slot syntax**: `{{slot_name}}` where `slot_name` matches `^[a-z][a-z0-9_]*$` (lowercase ASCII `snake_case`, no whitespace inside braces).
- **No logic in templates**: Templates contain no conditionals, loops, or expressions.
- **Single-pass scanning**: Renderers walk the template once from left to right and substitute each `{{slot_name}}` from a `Map<String, String>` without re-scanning substituted values. This avoids regex (respecting Mesh M7) and prevents slot injection when a user-controlled value such as `organization_name` or `rule_name` contains `{{...}}`.
- **Closed inputs (fail closed)**:
  - Reject unclosed `{{`, stray `}}`, empty `{{}}`, or malformed slot names.
  - Reject missing required slots, unexpected extra slots, or empty slot values.
  - Reject control characters (`\r`, `\n`, `\0`) in slot values to prevent header or formatting injection.
  - Enforce closed enum sets (`slot_enums` in `manifest.json`) for structured fields such as `severity`, `highest_level`, `quota_name`, and `threshold_label`.
  - Paired email + Slack notification templates (`alert_firing`, `alert_resolved`, `drift_finding`, `quota_threshold`, `ingestion_stopped`) share the exact same closed slot set and `slot_enums`, so `services/worker` builds one canonical slot map per notification event.
- **Never accept log bodies, sample rows, or raw private labels (§11, §12, §14)**:
  - Slot names implying log bodies, sample rows, raw records, code excerpts, commit messages, author PII, or raw private/PII labels (e.g., `log_body`, `sample_rows`, `raw_record`, `private_labels`, `code_excerpt`, `commit_message`, `author_email`) are rejected by `scanTemplate` and `verify.mjs`.
  - Instance/group labels from any field whose `pii_class` is not `"none"` (including missing or unknown `pii_class`) MUST fail closed to a count-only summary via `summarizeInstanceLabels` (e.g., `customer_email: 3 groups (private labels omitted)`), never emitting raw label values.
- **URL safety**: Callers (`services/api` and `services/worker`) build every `*_url` slot from the configured `app.<domain>` HTTPS origin, never from untrusted request headers.
- **No secrets**: Checked-in fixtures use synthetic `.example` domains and non-secret placeholder tokens, and `verify.mjs` rejects known credential prefixes (`bsk_`, `bpk_`, `ghp_`, `whsec_`, `xoxb-`, etc.).

## Templates

### Account emails (§13, §14)

#### `email/magic_link` (§13, §14)

Sent by `services/api` when a user requests an email sign-in link on `/login`. Reflects the 15-minute single-use token and browser nonce-cookie binding rules in §13 and §14 without leaking whether an account already exists.

| Slot | Description | Example fixture value |
| --- | --- | --- |
| `recipient_email` | Email address the sign-in link was requested for | `alex@acme.example` |
| `magic_link_url` | One-time sign-in URL on `app.<domain>` | `https://app.bind.example/login/magic?token=example-magic-link-token-0001` |
| `expires_in_minutes` | Link TTL in minutes (default `15` per §13/§14) | `15` |
| `support_email` | Support email address (`support@<domain>` per §19) | `support@bind.example` |

#### `email/member_invitation` (§13)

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

### Alert and operational notifications (T8.7, §11, §12)

Each notification has paired `email/<name>` and `slack/<name>` templates with identical closed slot schemas and `slot_enums`.

#### `email/alert_firing` & `slack/alert_firing` (§12)

Sent when a metric or event alert rule transitions `pending -> firing` and opens or updates an incident.

| Slot | Constraint | Description |
| --- | --- | --- |
| `project_name` | single-line string | Project display name |
| `rule_name` | single-line string | Alert rule display name |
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
| `project_name` | single-line string | Project display name |
| `rule_name` | single-line string | Alert rule display name |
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
| `project_name` | single-line string | Project display name |
| `repository_name` | single-line string | Current `owner/repo` display name |
| `pull_request_number` | single-line string | Pull request identifier (e.g. `#418`) |
| `head_sha` | single-line string | Short head commit SHA analyzed |
| `service_summary` | summarized labels | Mapped service(s) affected |
| `highest_level` | enum: `info`, `warning`, `breaking` | Highest drift finding level in the report |
| `finding_count` | single-line string | Total count of findings in the report |
| `finding_summary` | single-line string | Deterministic count/kind summary of findings |
| `impact_summary` | single-line string | Affected event types, dashboard items, and alert rules |
| `staged_specs_summary` | single-line string | Count/status of staged parser specs |
| `detected_at` | ISO-8601 UTC | Drift report publication timestamp |
| `incident_id` | single-line string | Drift incident identifier |
| `drift_report_url` | `https://` (`app.<domain>`) | Link to the drift inbox report |
| `incident_url` | `https://` (`app.<domain>`) | Link to the incident page |

#### `email/quota_threshold` & `slack/quota_threshold` (§12, §13)

Sent when Postgres usage counters cross a configured threshold of the daily ingest quota, monthly spend cap, or AI fair-use cap.

| Slot | Constraint | Description |
| --- | --- | --- |
| `organization_name` | single-line string | Organization display name |
| `scope_name` | single-line string | Project or organization scope name |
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
| `project_name` | single-line string | Project display name |
| `severity` | enum: `info`, `warning`, `critical` | Alert severity |
| `environment` | single-line string | Environment name (e.g. `production`) |
| `service_summary` | summarized labels | Affected service(s) |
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
```
