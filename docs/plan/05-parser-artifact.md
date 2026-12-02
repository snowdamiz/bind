# 5. The parser artifact

A parser is a declarative spec, not generated code (decision A8). This section defines the spec format, the schema it feeds, how versions work, how specs are tested, and how they run.

## Why a spec and not code

The brief asked for "a real, reviewable parser as code". Three later decisions rule out generated code.

- The GitHub App is read-only (D6), so generated code cannot reach a customer's build.
- Parsers must run in the hosted ingest, in Node, and in Swift on devices (D3, D1a). App Store rules forbid downloading executable code, so a parser that an SDK fetches at run time must be data.
- A parser that a customer can edit must not execute in a multi-tenant ingest.

A spec keeps what the brief wanted from code. A developer can read it, diff it, test it, export it, and commit it. A spec also does one thing code cannot do. It compiles to a ClickHouse expression, so history is re-parsed inside the database.

## Objects in the registry

| Object | Identity | Mutable | Notes |
| --- | --- | --- | --- |
| `EventType` | `evt_` ID, unique name per project such as `order.paid` | Name and description | Owns the field list and the slot assignment. |
| `Field` | `fld_` ID, unique name per event type | Name, description, semantic, PII class | Type changes create a new field. A field keeps its ID when it is renamed. |
| `Entity` | `ent_` ID, name such as `user` or `order` | Name | Fields on different event types link to the same entity. |
| `Template` | `tpl_` ID | Status only | One concrete shape. Immutable match pattern. Status is `dormant` (known from a call-site skeleton, no spec and no event type yet), `provisional`, `active` or `retired`. From `provisional` on it belongs to one event type. |
| `ParserSpec` | Template ID plus `version` | Never | Each change is a new version. |

## Spec format

The registry stores specs as canonical JSON. The web app and the CLI show them as YAML. This example is a text log emitted by `logger.info(`order ${order.id} paid ${cents} in ${ms}ms`)`.

```yaml
spec_version: 1
template: tpl_01JD8Q2M4K
event: order.paid
version: 3
status: active            # provisional | active | retired
origin: agent             # agent | user
source:
  kind: callsite          # callsite | sdk_template | mined
  repo: github.com/acme/shop
  path: src/orders/checkout.ts
  line: 142
  symbol: completeCheckout
  logger: pino.info
  valid_from_commit: 9f3c2ab
match:
  kind: text              # text | object | args
  segments:
    - lit: "order "
    - hole: order_id
      class: word
    - lit: " paid "
    - hole: amount
      class: int
    - lit: " in "
    - hole: elapsed
      class: int
    - lit: "ms"
fields:
  - id: fld_01JD8Q2M9A
    name: order_id
    from: { hole: order_id }
    type: string
    semantic: id.order
    entity: order
    pii: none
    confidence: 0.97
    evidence: { expr: "order.id", path: src/orders/checkout.ts, line: 142 }
  - id: fld_01JD8Q2M9B
    name: amount_usd
    from: { hole: amount }
    type: float
    semantic: money
    unit: USD
    transforms: [{ op: scale, div: 100 }]
    confidence: 0.88
    evidence: { expr: "cents", path: src/orders/checkout.ts, line: 139 }
  - id: fld_01JD8Q2M9C
    name: duration_ms
    from: { hole: elapsed }
    type: int
    semantic: duration
    unit: ms
    confidence: 0.99
    evidence: { expr: "ms", path: src/orders/checkout.ts, line: 142 }
tests:
  - line: "order ord_8f2a paid 1999 in 212ms"
    expect: { order_id: "ord_8f2a", amount_usd: 19.99, duration_ms: 212 }
```

### Match kinds

| Kind | Used when | How fields are found |
| --- | --- | --- |
| `text` | The body is a string. | An ordered list of literal segments and holes. |
| `object` | The body is a JSON object, as pino and structured loggers send. | `shape` lists the required key paths. Fields read from paths. An optional `message` sub-pattern applies a `text` match to one key. |
| `args` | An SDK captured the template and the arguments separately. | `strings` lists the literal parts. Fields read from argument positions. No scan runs. |

### Hole classes

A hole has a class from a closed list. Each class is a small lexer that runs in linear time. No spec contains a free-form regular expression, so no spec can cause catastrophic backtracking.

| Class | Accepts |
| --- | --- |
| `word` | A run of non-space characters. The default. |
| `int`, `float` | A signed number. |
| `uuid`, `hex`, `ip` | The standard forms. |
| `time` | ISO 8601 and the common syslog and Apache forms. |
| `quoted` | A single-quoted or double-quoted string with escapes. |
| `json` | A balanced JSON object or array. |
| `until` | Any text up to the next literal segment. |
| `rest` | Any text to the end of the line. |

A redaction token from section 14 matches a hole of any class. Without this rule, a scrubbed value in an `int` hole would send the record to the miner. What the field then holds depends on the token. A pseudonym token, such as `<email:9f2c41d07a3b55e1>`, is itself the value of a `string` field, so distinct counts and joins on that field keep working. A mask token, such as `<card>` or `<secret:jwt>`, leaves the field with no value and a redacted marker. A pseudonym token in a hole whose field is not a `string` is treated as a mask.

### Transforms

Transforms are a closed list too: `cast`, `scale`, `unit` (time and byte units), `parse_time`, `lower`, `enum_map`, `hash` (keyed HMAC for pseudonymous IDs), `mask`, and `drop`.

`scale` takes an integer `mul` or an integer `div`, never a fraction. Each runtime performs exactly one IEEE 754 double operation, so all four agree bit for bit. In doubles, `1999 / 100` is `19.99`, and `1999 * 0.01` is `19.990000000000002`.

### Field types, meanings and PII classes

- **Types.** `string`, `int`, `float`, `bool`, `timestamp`, `enum`, `json`.
- **Semantics.** A closed catalog that the dashboard agent keys on: `id.<entity>`, `money`, `duration`, `count`, `bytes`, `ratio`, `http.status`, `http.method`, `url.path`, `error.type`, `error.message`, `email`, `ip`, `user_agent`, `geo.country`, `version`, `flag`, `text`. A field with no clear meaning gets `unknown`, which the dashboard agent ignores.
- **PII classes.** `none`, `pseudonymous_id`, `email`, `phone`, `ip`, `name`, `address`, `secret`, `free_text`. The class selects a default redaction transform (section 14).

## Schema and storage mapping

The event type is the schema entry. It is typed, it names every field, and it assigns each field a storage slot in the ClickHouse `events` table (section 6).

```yaml
event: order.paid
id: evt_01JD8Q2KZZ
description: A customer completed payment for an order.
schema_version: 4
fields:
  - { id: fld_01JD8Q2M9A, name: order_id,    type: string, semantic: id.order, slot: s01 }
  - { id: fld_01JD8Q2M9B, name: amount_usd,  type: float,  semantic: money,    slot: f01, unit: USD }
  - { id: fld_01JD8Q2M9C, name: duration_ms, type: int,    semantic: duration, slot: i01, unit: ms }
  - { id: fld_01JD8Q2M9D, name: user_id,     type: string, semantic: id.user,  slot: actor }
templates: [tpl_01JD8Q2M4K, tpl_01JC7T1A0P]
```

Slot rules:

- A slot is assigned once per field and never reused for another field while any row that used it is inside retention.
- The first user-like entity field maps to the `actor` column. The first account-like entity field maps to the `account` column. These two columns make per-user and per-account queries fast across event types.
- A field that finds no free slot goes to the `extra` map column. The registry reports that case, because map reads are slower.

## Versioning

| Change | Result |
| --- | --- |
| The log statement text changes in a commit. | A new `Template` under the same event type. The old template stays active while old releases run. |
| A field is renamed. | Same field ID, new name. Dashboards keep working because they reference the ID. |
| A field's type or unit changes. | A new field, a new parser version with `valid_from_commit`, and a registry note that links the two fields. |
| A developer edits a spec in the web app or pushes one with the CLI. | A new version with `origin: user`. The agent cannot change a user-edited field. It can only suggest. |
| The agent improves a spec. | A new version with `origin: agent`. The previous version stays for revert. |
| A spec is reverted. | A new version whose content equals the older one. History is never rewritten. |

Each `events` row stores `template_id`, the `parser_version` that produced it, and a generation. Versions are numbered per template. Two versions of one template can both be live, each for its own releases, and an event type can have several templates. A query therefore never filters on one version number. It hides only the older rows named by the published replacement membership for that template and predecessor version. The requested time range bounds candidate selection; it does not itself authorize supersession. Older visible rows outside the frozen membership remain visible, subject to deletion, retention and privacy restrictions (section 6).

A record selects its spec version in this order: the version whose `valid_from_commit` is an ancestor of the record's release commit, then the newest active version when the release is unknown.

## Tests

Every spec carries its own tests. A test is a sample line and the fields it must produce.

- **Generated from samples.** The structuring agent turns the cluster's samples into tests. Tests come only from samples that the spec matches. The share of samples it matches is an input to confidence, not a test (section 10). Values that the redaction guard masked are replaced with synthetic values of the same class, so no customer PII is stored in a test.
- **Generated from the skeleton.** For a call-site template, the worker also synthesizes lines by filling each hole with boundary values for its class: empty, very long, negative, Unicode, and values that contain the next literal.
- **Publish gate.** The registry refuses to publish a version unless every test passes in the Mesh runtime. For a spec that the SQL compiler supports, the compiled ClickHouse expression must also return the same values for the same lines. A spec with a `json` hole has no SQL form, so only the Mesh runtime gates it.
- **Live check.** After publishing, the loader reports the match rate and the per-field parse failure rate for the first 10,000 records. A version that fails more than 1% of records returns to `provisional` and opens a review item.
- **Local check.** `bind test` runs the same tests in the TypeScript runtime, in the developer's terminal or CI.

## Runtimes

One spec, four executors.

| Runtime | Language | Where it runs | Notes |
| --- | --- | --- | --- |
| Loader runtime | Mesh | Hosted `loader` | Matching and extraction happen in one pass, because the prefix tree binds holes as it walks. |
| SQL compiler | Mesh, emitting ClickHouse SQL | `worker` backfills | Each hole class except `json` maps to a fixed RE2 fragment inside `extractGroups`. Transforms map to ClickHouse functions. A fixed regular expression cannot match balanced brackets, so a spec with a `json` hole is not compiled. The worker backfills it with the Mesh runtime instead (section 6). |
| TypeScript runtime | TypeScript | `@bind/node` edge mode and `@bind/cli` | Hand-written segment scanner. No dependence on JavaScript regex semantics. |
| Swift runtime | Swift | `Bind` Swift package edge mode, on devices and Linux | Hand-written segment scanner. Swift source only. |

A shared conformance suite keeps the four in agreement. It is a set of golden vectors, each a spec, an input and the expected output, that covers every hole class, every transform and their boundaries. Each runtime's CI runs the suite. A differential fuzzer generates random specs and lines and fails when two runtimes disagree. The generator, the vectors and the comparer live in the open-source `bind-oss` repo. The public `bind` service repo's CI checks `bind-oss` out at a pinned commit and runs the comparison across all four runtimes (section 17).

## How a spec runs at ingest

1. The loader holds one compiled bundle per project, stamped with a registry snapshot version. It polls for a newer version every few seconds and swaps bundles atomically.
2. For a record with an SDK template hash or call-site key, the loader looks the template up in a hash table.
3. For any other string body, the prefix tree returns the template and the hole bindings together.
4. For an object body, the loader computes the shape signature from the sorted key paths and looks it up.
5. The loader applies transforms and PII redaction, writes the typed values into slot columns, and counts the record as handled by code.

## How a spec runs on the customer's side

Edge mode is optional and set per project.

1. The SDK downloads a signed bundle from `GET /v1/config`, authenticated with its ingest key. The bundle holds only the templates of that key's own `service` (section 14). The bundle is signed with Ed25519 by an online key that lasts 90 days. The SDK pins two offline root keys, checks that a root signed the online key, checks the bundle's signature, and caches the bundle on disk. A leaked online key can therefore be replaced without shipping a new app (section 14).
2. The SDK matches each record locally, extracts fields, and applies redaction before anything leaves the process.
3. The SDK sends the record with `template`, `parser_version` and `fields`. In strict mode it drops the body and sends only fields.
4. The gateway scrubs the field values like any other customer-controlled value, and turns each inner token from the SDK into its final tag (section 14). The loader validates field types against the named spec version and applies the pinned PII transforms to any field that does not already hold a token, subject to the live privacy restrictions of section 14. A field that holds a token is stored as it is. The loader does not re-parse the record. It persists input provenance even when the SDK retained the body or no event row survives (section 6). A record that names a spec version older than the bundle's minimum is rejected and counted.
5. A record that matches nothing is handled by the project's policy: send it scrubbed, or send only its shape and a count.

## Review, edit and ownership

- **Review queue.** The web app lists new and provisional specs. Each entry shows the source link at the exact commit, every field with its evidence and confidence, the tests, the live match rate, and ten parsed rows.
- **Edits.** A developer can rename a field, change its type or meaning, mark it as PII, merge two event types, split one, lock a spec, or reject it with a reason that the agent receives as feedback. A new or tighter PII rule on an existing field invokes the fail-closed restriction and unresolved historical repair policy of section 14, not an ordinary parser backfill.
- **Export.** `bind pull` writes every spec to a `log-schemas/` directory as YAML, plus generated `events.d.ts` and `Events.swift` types. The developer commits them like any other file.
- **Repo as source of truth.** A team that wants specs reviewed in pull requests runs `bind push` in their own CI after merge. The CLI uses a project API token that the team controls, so the GitHub App still needs no write permission.
