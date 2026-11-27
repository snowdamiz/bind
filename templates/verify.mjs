#!/usr/bin/env node
import assert from "node:assert/strict";
import fs from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";

const TEMPLATES_DIR = path.dirname(fileURLToPath(import.meta.url));
const SLOT_NAME_RE = /^[a-z][a-z0-9_]*$/;
const FIELD_NAME_RE = /^[a-z][a-z0-9_.-]*$/;
const ISO_UTC_RE = /^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z$/;
const SECRET_PREFIX_RE =
  /\b(?:bsk_|bpk_|bpat_|bprj_|ghp_|github_pat_|gho_|ghu_|ghs_|ghr_|sk_live_|sk_test_|whsec_|xoxb-|xoxp-|xoxa-|xoxr-)|hooks\.slack\.com\/services\//;
const CONTROL_CHAR_RE = /[\r\n\0]/;
const SLACK_MENTION_DIRECTIVE_RE =
  /<!(?:channel|here|everyone|subteam\^[^>]+)>|<@[A-Z0-9]+(?:\|[^>]*)?>|<#[A-Z0-9]+(?:\|[^>]*)?>/i;
const BROADCAST_AT_MENTION_RE = /(?:^|[^A-Za-z0-9_])@(?:channel|here|everyone)\b/i;
const EMAIL_ADDRESS_RE = /\b[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}\b/;

const FORBIDDEN_SLOT_NAMES = new Set([
  "body",
  "log",
  "logs",
  "sample",
  "samples",
  "record",
  "records",
  "payload",
  "excerpt",
  "snippet",
  "stack_trace",
  "commit_message",
  "author_email",
  "author_name",
]);

const FORBIDDEN_SLOT_PATTERN =
  /(?:^|_)(?:log_body|raw_body|message_body|log_line|log_lines|log_message|raw_log|raw_logs|log_excerpt|log_snippet|sample_row|sample_rows|sample_log|sample_logs|sample_event|sample_events|raw_record|raw_records|raw_event|raw_events|raw_payload|code_excerpt|source_excerpt|private_label|private_labels|raw_label|raw_labels|pii_value|pii_values|pii_label|pii_labels)(?:$|_)/;

const SLACK_HEADER_MAX_LENGTH = 150;
const SLACK_SECTION_MAX_LENGTH = 3000;
const SLACK_BUTTON_LABEL_MAX_LENGTH = 75;
const SLACK_BUTTON_URL_MAX_LENGTH = 3000;
const SLACK_MAX_ACTIONS = 5;
const SLACK_MAX_BLOCKS = 50;

/**
 * Reject malformed slot names as well as slot names that imply raw log bodies,
 * sample rows, raw code excerpts, or unsummarized private/PII labels.
 */
export function assertAllowedSlotName(slotName, label = "template") {
  if (!SLOT_NAME_RE.test(slotName)) {
    throw new Error(
      `${label}: invalid slot name "${slotName}" (expected ${SLOT_NAME_RE})`
    );
  }
  if (FORBIDDEN_SLOT_NAMES.has(slotName) || FORBIDDEN_SLOT_PATTERN.test(slotName)) {
    throw new Error(
      `${label}: forbidden slot name "${slotName}" (templates never accept log bodies, sample rows, or raw private labels)`
    );
  }
}

/**
 * Scan a template in a single pass and return its tokens (literal spans and slot names).
 * Rejects unclosed `{{`, stray `}}`, empty `{{}}`, invalid slot names, and forbidden slots.
 */
export function scanTemplate(source, label = "template") {
  const tokens = [];
  let cursor = 0;

  while (cursor < source.length) {
    const openIdx = source.indexOf("{{", cursor);
    const closeBeforeOpen = source.indexOf("}}", cursor);

    if (closeBeforeOpen !== -1 && (openIdx === -1 || closeBeforeOpen < openIdx)) {
      throw new Error(`${label}: stray closing "}}" at offset ${closeBeforeOpen}`);
    }

    if (openIdx === -1) {
      tokens.push({ kind: "literal", value: source.slice(cursor) });
      break;
    }

    if (openIdx > cursor) {
      tokens.push({ kind: "literal", value: source.slice(cursor, openIdx) });
    }

    const closeIdx = source.indexOf("}}", openIdx + 2);
    if (closeIdx === -1) {
      throw new Error(`${label}: unclosed "{{" at offset ${openIdx}`);
    }

    const slotName = source.slice(openIdx + 2, closeIdx);
    assertAllowedSlotName(slotName, `${label} (offset ${openIdx})`);

    tokens.push({ kind: "slot", name: slotName });
    cursor = closeIdx + 2;
  }

  return tokens;
}

/**
 * Return the unique slot names referenced by a template in order of first appearance.
 */
export function extractSlots(source, label = "template") {
  const seen = new Set();
  const ordered = [];
  for (const token of scanTemplate(source, label)) {
    if (token.kind === "slot" && !seen.has(token.name)) {
      seen.add(token.name);
      ordered.push(token.name);
    }
  }
  return ordered;
}

/**
 * Single-pass template rendering.
 * Fails closed on missing slots, unexpected extra slots, forbidden slot keys,
 * empty values, closed-enum mismatches, or CR/LF/NUL characters.
 * Never re-scans substituted values for `{{...}}`.
 */
export function renderTemplate(source, values, label = "template", options = {}) {
  if (values === null || typeof values !== "object" || Array.isArray(values)) {
    throw new Error(`${label}: slot values must be a plain object`);
  }

  const slotEnums = options?.slotEnums ?? null;
  const tokens = scanTemplate(source, label);
  const referenced = new Set();
  for (const token of tokens) {
    if (token.kind === "slot") {
      referenced.add(token.name);
    }
  }

  for (const key of Object.keys(values)) {
    if (!referenced.has(key)) {
      throw new Error(`${label}: unexpected extra slot "${key}"`);
    }
  }

  for (const slotName of referenced) {
    if (!Object.prototype.hasOwnProperty.call(values, slotName)) {
      throw new Error(`${label}: missing required slot "${slotName}"`);
    }
    const rawValue = values[slotName];
    if (typeof rawValue !== "string") {
      throw new Error(`${label}: slot "${slotName}" value must be a string`);
    }
    if (rawValue.length === 0) {
      throw new Error(`${label}: slot "${slotName}" value must not be empty`);
    }
    if (CONTROL_CHAR_RE.test(rawValue)) {
      throw new Error(`${label}: slot "${slotName}" must not contain CR, LF, or NUL`);
    }
    if (slotEnums && Object.prototype.hasOwnProperty.call(slotEnums, slotName)) {
      const allowed = slotEnums[slotName];
      if (!Array.isArray(allowed) || !allowed.includes(rawValue)) {
        throw new Error(
          `${label}: slot "${slotName}" value "${rawValue}" is not in closed enum [${allowed.join(", ")}]`
        );
      }
    }
  }

  const parts = [];
  for (const token of tokens) {
    if (token.kind === "literal") {
      parts.push(token.value);
    } else {
      parts.push(values[token.name]);
    }
  }

  return parts.join("");
}

/**
 * Parse an email template or rendered email message into `{ subject, body }`.
 * Format: `Subject: <single line>\n\n<non-empty body>\n`
 */
export function parseEmailMessage(text, label = "email") {
  const firstNewline = text.indexOf("\n");
  if (firstNewline === -1) {
    throw new Error(`${label}: missing newline after Subject header`);
  }

  const headerLine = text.slice(0, firstNewline);
  if (!headerLine.startsWith("Subject: ")) {
    throw new Error(`${label}: first line must start with "Subject: "`);
  }

  const subject = headerLine.slice("Subject: ".length);
  if (subject.trim().length === 0) {
    throw new Error(`${label}: Subject header must not be empty`);
  }

  const separator = text.slice(firstNewline, firstNewline + 2);
  if (separator !== "\n\n") {
    throw new Error(`${label}: Subject header must be followed by a single blank line`);
  }

  const body = text.slice(firstNewline + 2);
  if (body.trim().length === 0) {
    throw new Error(`${label}: email body must not be empty`);
  }

  return { subject, body };
}

/**
 * Escape Slack incoming-webhook top-level `text` control characters (`&`, `<`, `>`)
 * so user-controlled strings cannot trigger `<!channel>`, `<!here>`, `<!everyone>`,
 * `<@U...>`, `<#C...>`, or `<url|label>` link spoofing.
 */
export function escapeSlackFallbackText(text) {
  return text.replace(/&/g, "&amp;").replace(/</g, "&lt;").replace(/>/g, "&gt;");
}

/**
 * Parse a Slack template or rendered Slack message into structured components.
 * Format:
 *   Text: <single-line fallback text>
 *   Header: <single-line Block Kit header text>
 *   Action: <button label> | <https url>
 *   [Action: ...]
 *
 *   <plain-text section paragraph 1>
 *
 *   <plain-text section paragraph 2>
 */
export function parseSlackMessage(text, label = "slack", options = {}) {
  const { validateUrls = true } = options;
  const splitIdx = text.indexOf("\n\n");
  if (splitIdx === -1) {
    throw new Error(`${label}: missing blank line separating Slack headers from body`);
  }

  const headerLines = text.slice(0, splitIdx).split("\n");
  if (headerLines.length < 3) {
    throw new Error(
      `${label}: Slack header block must contain Text, Header, and at least one Action line`
    );
  }

  if (!headerLines[0].startsWith("Text: ")) {
    throw new Error(`${label}: first line must start with "Text: "`);
  }
  const fallbackText = headerLines[0].slice("Text: ".length);
  if (fallbackText.trim().length === 0) {
    throw new Error(`${label}: Text header must not be empty`);
  }

  if (!headerLines[1].startsWith("Header: ")) {
    throw new Error(`${label}: second line must start with "Header: "`);
  }
  const header = headerLines[1].slice("Header: ".length);
  if (header.trim().length === 0) {
    throw new Error(`${label}: Header must not be empty`);
  }
  if (validateUrls && header.length > SLACK_HEADER_MAX_LENGTH) {
    throw new Error(
      `${label}: Header exceeds Slack plain_text limit of ${SLACK_HEADER_MAX_LENGTH} chars (got ${header.length})`
    );
  }

  const actions = [];
  for (let i = 2; i < headerLines.length; i += 1) {
    const line = headerLines[i];
    if (!line.startsWith("Action: ")) {
      throw new Error(`${label}: unexpected header line ${i + 1}; expected "Action: "`);
    }
    const spec = line.slice("Action: ".length);
    const parts = spec.split(" | ");
    if (parts.length !== 2) {
      throw new Error(`${label}: Action line ${i + 1} must use "<label> | <url>" format`);
    }
    const [actionLabel, actionUrl] = parts;
    if (actionLabel.trim().length === 0 || actionLabel.includes("|")) {
      throw new Error(`${label}: invalid Action button label on line ${i + 1}`);
    }
    if (actionLabel.length > SLACK_BUTTON_LABEL_MAX_LENGTH) {
      throw new Error(
        `${label}: Action button label exceeds Slack limit of ${SLACK_BUTTON_LABEL_MAX_LENGTH} chars`
      );
    }
    if (actionUrl.trim().length === 0 || /\s/.test(actionUrl)) {
      throw new Error(`${label}: Action URL on line ${i + 1} must be non-empty without whitespace`);
    }
    if (validateUrls) {
      const parsedUrl = new URL(actionUrl);
      if (parsedUrl.protocol !== "https:") {
        throw new Error(`${label}: Action URL on line ${i + 1} must use https`);
      }
      if (actionUrl.length > SLACK_BUTTON_URL_MAX_LENGTH) {
        throw new Error(
          `${label}: Action URL exceeds Slack limit of ${SLACK_BUTTON_URL_MAX_LENGTH} chars`
        );
      }
    }
    actions.push({ label: actionLabel, url: actionUrl });
  }

  if (actions.length === 0 || actions.length > SLACK_MAX_ACTIONS) {
    throw new Error(`${label}: Slack message must define 1..${SLACK_MAX_ACTIONS} Action lines`);
  }

  const rawBody = text.slice(splitIdx + 2).replace(/\n$/, "");
  if (rawBody.trim().length === 0) {
    throw new Error(`${label}: Slack body must not be empty`);
  }

  const sections = rawBody.split("\n\n");
  for (let i = 0; i < sections.length; i += 1) {
    if (sections[i].trim().length === 0) {
      throw new Error(`${label}: Slack body contains an empty section at index ${i}`);
    }
    if (validateUrls && sections[i].length > SLACK_SECTION_MAX_LENGTH) {
      throw new Error(
        `${label}: Slack section ${i} exceeds ${SLACK_SECTION_MAX_LENGTH} chars (got ${sections[i].length})`
      );
    }
  }

  return { text: fallbackText, header, actions, sections };
}

/**
 * Verify that a Slack incoming webhook JSON payload uses closed top-level keys,
 * escaped top-level `text`, and exclusively `plain_text` (`emoji: false`) Block Kit text objects.
 */
export function assertSlackPayloadMentionSafe(payload, label = "slack") {
  assert.ok(payload && typeof payload === "object" && !Array.isArray(payload), `${label}: payload must be an object`);
  assert.deepEqual(
    Object.keys(payload).sort(),
    ["blocks", "text"],
    `${label}: Slack payload must only contain closed keys "text" and "blocks"`
  );

  assert.equal(typeof payload.text, "string", `${label}: payload.text must be a string`);
  assert.ok(payload.text.length > 0, `${label}: payload.text must not be empty`);
  assert.equal(
    payload.text.includes("<") || payload.text.includes(">"),
    false,
    `${label}: payload.text must escape "<" and ">" to prevent Slack mention/link injection`
  );

  assert.ok(
    Array.isArray(payload.blocks) && payload.blocks.length > 0 && payload.blocks.length <= SLACK_MAX_BLOCKS,
    `${label}: payload.blocks must contain 1..${SLACK_MAX_BLOCKS} blocks`
  );

  for (const [idx, block] of payload.blocks.entries()) {
    const blockLabel = `${label}.blocks[${idx}]`;
    if (block.type === "header") {
      assert.deepEqual(Object.keys(block).sort(), ["text", "type"], `${blockLabel}: unexpected header keys`);
      assertPlainTextObject(block.text, `${blockLabel}.text`, SLACK_HEADER_MAX_LENGTH);
    } else if (block.type === "section") {
      assert.deepEqual(Object.keys(block).sort(), ["text", "type"], `${blockLabel}: unexpected section keys`);
      assertPlainTextObject(block.text, `${blockLabel}.text`, SLACK_SECTION_MAX_LENGTH);
    } else if (block.type === "actions") {
      assert.deepEqual(Object.keys(block).sort(), ["elements", "type"], `${blockLabel}: unexpected actions keys`);
      assert.ok(
        Array.isArray(block.elements) &&
          block.elements.length > 0 &&
          block.elements.length <= SLACK_MAX_ACTIONS,
        `${blockLabel}: actions must contain 1..${SLACK_MAX_ACTIONS} buttons`
      );
      for (const [elIdx, element] of block.elements.entries()) {
        const elLabel = `${blockLabel}.elements[${elIdx}]`;
        assert.deepEqual(
          Object.keys(element).sort(),
          ["text", "type", "url"],
          `${elLabel}: unexpected button keys`
        );
        assert.equal(element.type, "button", `${elLabel}: only button elements are allowed`);
        assertPlainTextObject(element.text, `${elLabel}.text`, SLACK_BUTTON_LABEL_MAX_LENGTH);
        const parsedUrl = new URL(element.url);
        assert.equal(parsedUrl.protocol, "https:", `${elLabel}.url: must use https`);
        assert.ok(
          element.url.length <= SLACK_BUTTON_URL_MAX_LENGTH,
          `${elLabel}.url: exceeds Slack URL limit`
        );
      }
    } else {
      throw new Error(`${blockLabel}: unsupported Slack block type "${block.type}"`);
    }
  }
}

function assertPlainTextObject(obj, label, maxLength) {
  assert.ok(obj && typeof obj === "object" && !Array.isArray(obj), `${label}: must be an object`);
  assert.deepEqual(
    Object.keys(obj).sort(),
    ["emoji", "text", "type"],
    `${label}: Slack text object must only contain type, text, emoji`
  );
  assert.equal(obj.type, "plain_text", `${label}: must use mention-safe "plain_text" (never "mrkdwn")`);
  assert.equal(obj.emoji, false, `${label}: emoji must be false for deterministic rendering`);
  assert.equal(typeof obj.text, "string", `${label}: text must be a string`);
  assert.ok(obj.text.length > 0 && obj.text.length <= maxLength, `${label}: text length out of range (1..${maxLength})`);
}

/**
 * Deterministically build a mention-safe Slack Incoming Webhook JSON payload
 * (`{ text, blocks }`) from a rendered Slack `.txt` message.
 */
export function buildSlackPayload(renderedText, label = "slack") {
  const parsed = parseSlackMessage(renderedText, label, { validateUrls: true });
  const blocks = [
    {
      type: "header",
      text: {
        type: "plain_text",
        text: parsed.header,
        emoji: false,
      },
    },
    ...parsed.sections.map((section) => ({
      type: "section",
      text: {
        type: "plain_text",
        text: section,
        emoji: false,
      },
    })),
    {
      type: "actions",
      elements: parsed.actions.map((action) => ({
        type: "button",
        text: {
          type: "plain_text",
          text: action.label,
          emoji: false,
        },
        url: action.url,
      })),
    },
  ];

  const payload = {
    text: escapeSlackFallbackText(parsed.text),
    blocks,
  };
  assertSlackPayloadMentionSafe(payload, label);
  return payload;
}

/**
 * Deterministic instance-label summarizer (section 12).
 * Only fields with `pii_class === "none"` emit literal label values (bounded by `maxVisible`).
 * Any field with a non-"none" or missing `pii_class` fails closed and is summarized by count only.
 */
export function summarizeInstanceLabels(groups, options = {}) {
  if (!Array.isArray(groups)) {
    throw new Error("summarizeInstanceLabels: groups must be an array");
  }
  const maxVisible = options?.maxVisible ?? 5;
  if (!Number.isInteger(maxVisible) || maxVisible < 1) {
    throw new Error("summarizeInstanceLabels: maxVisible must be a positive integer");
  }
  if (groups.length === 0) {
    return "all instances (rule scope)";
  }

  const allowedKeys = new Set(["field", "pii_class", "values", "count"]);
  const parts = [];

  for (const [idx, group] of groups.entries()) {
    const label = `groups[${idx}]`;
    if (group === null || typeof group !== "object" || Array.isArray(group)) {
      throw new Error(`${label}: must be a plain object`);
    }
    for (const key of Object.keys(group)) {
      if (!allowedKeys.has(key)) {
        throw new Error(`${label}: unexpected extra key "${key}"`);
      }
    }
    if (typeof group.field !== "string" || !FIELD_NAME_RE.test(group.field)) {
      throw new Error(`${label}.field: must match ${FIELD_NAME_RE}`);
    }

    if (group.pii_class !== "none") {
      let count;
      if (typeof group.count === "number") {
        if (!Number.isInteger(group.count) || group.count < 0) {
          throw new Error(`${label}.count: must be a non-negative integer`);
        }
        count = group.count;
      } else if (Array.isArray(group.values)) {
        count = group.values.length;
      } else {
        throw new Error(`${label}: private label group must provide integer count or values array`);
      }
      const suffix =
        count === 1 ? "group (private label omitted)" : "groups (private labels omitted)";
      parts.push(`${group.field}: ${count} ${suffix}`);
      continue;
    }

    if (!Array.isArray(group.values) || group.values.length === 0) {
      throw new Error(`${label}.values: non-private group must provide a non-empty values array`);
    }
    const seen = new Set();
    const deduped = [];
    for (const val of group.values) {
      if (typeof val !== "string" || val.length === 0 || CONTROL_CHAR_RE.test(val)) {
        throw new Error(`${label}.values: values must be non-empty single-line strings`);
      }
      if (SECRET_PREFIX_RE.test(val)) {
        throw new Error(`${label}.values: looks like a credential prefix`);
      }
      if (!seen.has(val)) {
        seen.add(val);
        deduped.push(val);
      }
    }
    if (deduped.length <= maxVisible) {
      parts.push(`${group.field}=${deduped.join(", ")}`);
    } else {
      const visible = deduped.slice(0, maxVisible).join(", ");
      parts.push(`${group.field}=${visible} (+${deduped.length - maxVisible} more)`);
    }
  }

  return parts.join("; ");
}

function assertLfAndTrailingNewline(content, label) {
  assert.equal(content.includes("\r"), false, `${label}: must use LF line endings only`);
  assert.equal(content.endsWith("\n"), true, `${label}: must end with a single trailing newline`);
  assert.equal(content.endsWith("\n\n"), false, `${label}: must not end with multiple blank lines`);
}

function assertNoTemplateMentions(content, label) {
  assert.equal(
    SLACK_MENTION_DIRECTIVE_RE.test(content),
    false,
    `${label}: must not contain raw Slack mention directives`
  );
  assert.equal(
    BROADCAST_AT_MENTION_RE.test(content),
    false,
    `${label}: must not contain @channel, @here, or @everyone mentions`
  );
}

function assertSafeSyntheticFixture(fixture, label) {
  assert.ok(
    fixture !== null && typeof fixture === "object" && !Array.isArray(fixture),
    `${label}: fixture must be a plain JSON object`
  );
  for (const [key, value] of Object.entries(fixture)) {
    assert.equal(typeof value, "string", `${label}.${key}: must be a string`);
    assert.equal(
      SECRET_PREFIX_RE.test(value),
      false,
      `${label}.${key}: looks like a real credential prefix`
    );
    assertNoTemplateMentions(value, `${label}.${key}`);

    if (key.endsWith("_url")) {
      const parsed = new URL(value);
      assert.equal(parsed.protocol, "https:", `${label}.${key}: fixture URL must use https`);
      assert.equal(
        parsed.hostname.endsWith(".example"),
        true,
        `${label}.${key}: fixture URL must use a synthetic .example domain`
      );
    }

    if (key.endsWith("_email")) {
      const atIdx = value.indexOf("@");
      assert.ok(atIdx > 0, `${label}.${key}: fixture email must contain "@"`);
      const domain = value.slice(atIdx + 1);
      assert.equal(
        domain.endsWith(".example"),
        true,
        `${label}.${key}: fixture email must use a synthetic .example domain`
      );
    } else {
      assert.equal(
        EMAIL_ADDRESS_RE.test(value),
        false,
        `${label}.${key}: non-email slot must not contain a raw email address`
      );
    }

    if (key.endsWith("_at")) {
      assert.equal(
        ISO_UTC_RE.test(value),
        true,
        `${label}.${key}: timestamp slot must use ISO-8601 UTC (YYYY-MM-DDTHH:MM:SSZ)`
      );
    }
  }
}

function listFilesInSubdir(relDir, predicate) {
  const dir = path.join(TEMPLATES_DIR, relDir);
  if (!fs.existsSync(dir)) {
    return [];
  }
  return fs
    .readdirSync(dir, { withFileTypes: true })
    .filter((entry) => entry.isFile() && predicate(entry.name))
    .map((entry) => `${relDir}/${entry.name}`)
    .sort();
}

function runContractSelfTests() {
  // 1. Single-pass injection immunity: user-supplied `{{other_slot}}` is not re-expanded.
  const injected = renderTemplate(
    "Org: {{organization_name}}\nLink: {{invite_url}}\n",
    {
      organization_name: "{{invite_url}}",
      invite_url: "https://app.bind.example/invitations/accept?token=example-token",
    },
    "self-test/single-pass"
  );
  assert.equal(
    injected,
    "Org: {{invite_url}}\nLink: https://app.bind.example/invitations/accept?token=example-token\n"
  );

  // 2. Missing slot fails closed.
  assert.throws(
    () => renderTemplate("Hello {{recipient_email}}\n", {}, "self-test/missing"),
    /missing required slot "recipient_email"/
  );

  // 3. Unexpected extra slot (including log_body / sample_rows) fails closed.
  assert.throws(
    () =>
      renderTemplate(
        "Hello {{recipient_email}}\n",
        { recipient_email: "a@acme.example", extra_slot: "x" },
        "self-test/extra"
      ),
    /unexpected extra slot "extra_slot"/
  );
  assert.throws(
    () =>
      renderTemplate(
        "Hello {{recipient_email}}\n",
        { recipient_email: "a@acme.example", log_body: "ERROR payment declined" },
        "self-test/extra-log-body"
      ),
    /unexpected extra slot "log_body"/
  );
  assert.throws(
    () =>
      renderTemplate(
        "Hello {{recipient_email}}\n",
        { recipient_email: "a@acme.example", sample_rows: "[{}]" },
        "self-test/extra-sample-rows"
      ),
    /unexpected extra slot "sample_rows"/
  );

  // 4. Empty slot value fails closed.
  assert.throws(
    () =>
      renderTemplate(
        "Hello {{recipient_email}}\n",
        { recipient_email: "" },
        "self-test/empty"
      ),
    /must not be empty/
  );

  // 5. CR/LF/NUL injection in slot value fails closed.
  assert.throws(
    () =>
      renderTemplate(
        "Subject: Join {{organization_name}}\n\nBody\n",
        { organization_name: "Acme\r\nBcc: attacker@evil.example" },
        "self-test/crlf"
      ),
    /must not contain CR, LF, or NUL/
  );
  assert.throws(
    () =>
      renderTemplate(
        "Subject: Join {{organization_name}}\n\nBody\n",
        { organization_name: "Acme\nInjected" },
        "self-test/lf"
      ),
    /must not contain CR, LF, or NUL/
  );
  assert.throws(
    () =>
      renderTemplate(
        "Subject: Join {{organization_name}}\n\nBody\n",
        { organization_name: "Acme\0Injected" },
        "self-test/nul"
      ),
    /must not contain CR, LF, or NUL/
  );

  // 6. Malformed template syntax fails closed.
  assert.throws(() => scanTemplate("Hello {{unclosed", "self-test/unclosed"), /unclosed/);
  assert.throws(() => scanTemplate("Hello stray}}", "self-test/stray"), /stray closing/);
  assert.throws(() => scanTemplate("Hello {{ bad_name }}", "self-test/invalid"), /invalid slot name/);

  // 7. Malformed email format fails closed.
  assert.throws(() => parseEmailMessage("No subject header\n\nBody\n", "self-test/no-subject"), /Subject: /);
  assert.throws(
    () => parseEmailMessage("Subject: Missing blank line\nBody\n", "self-test/no-blank"),
    /single blank line/
  );

  // 8. Forbidden slot names (log bodies, sample rows, raw private labels, commit/author PII) fail closed.
  for (const forbidden of [
    "log_body",
    "raw_body",
    "body",
    "sample_row",
    "sample_rows",
    "raw_record",
    "private_labels",
    "pii_value",
    "code_excerpt",
    "commit_message",
    "author_email",
  ]) {
    assert.throws(
      () => scanTemplate(`Value: {{${forbidden}}}\n`, `self-test/forbidden-${forbidden}`),
      /forbidden slot name/
    );
  }

  // 9. Closed enum enforcement fails closed on out-of-set values.
  assert.throws(
    () =>
      renderTemplate(
        "Severity: {{severity}}\n",
        { severity: "urgent" },
        "self-test/enum",
        { slotEnums: { severity: ["info", "warning", "critical"] } }
      ),
    /not in closed enum/
  );

  // 10. Malformed Slack message and payload safety checks fail closed.
  assert.throws(
    () =>
      parseSlackMessage(
        "Header: missing text\nAction: Open | https://app.bind.example\n\nBody\n",
        "self-test/slack-short-headers"
      ),
    /Text, Header, and at least one Action/
  );
  assert.throws(
    () =>
      parseSlackMessage(
        "Wrong: first\nHeader: ok\nAction: Open | https://app.bind.example\n\nBody\n",
        "self-test/slack-no-text"
      ),
    /first line must start with "Text: "/
  );
  assert.throws(
    () =>
      parseSlackMessage(
        "Text: ok\nHeader: ok\nAction: Open | http://app.bind.example/x\n\nBody\n",
        "self-test/slack-http-url"
      ),
    /must use https/
  );
  assert.throws(
    () =>
      parseSlackMessage(
        `Text: ok\nHeader: ${"A".repeat(151)}\nAction: Open | https://app.bind.example/x\n\nBody\n`,
        "self-test/slack-long-header"
      ),
    /exceeds Slack plain_text limit/
  );
  assert.throws(
    () =>
      assertSlackPayloadMentionSafe(
        {
          text: "safe",
          blocks: [{ type: "section", text: { type: "mrkdwn", text: "<!channel> hi" } }],
        },
        "self-test/slack-mrkdwn"
      ),
    /plain_text|only contain/
  );
  assert.throws(
    () =>
      assertSlackPayloadMentionSafe(
        {
          text: "<!channel> override",
          blocks: [{ type: "section", text: { type: "plain_text", text: "hi", emoji: false } }],
        },
        "self-test/slack-raw-mention"
      ),
    /escape "<" and ">"/
  );
  assert.throws(
    () =>
      assertSlackPayloadMentionSafe(
        {
          text: "ok",
          channel: "#other",
          blocks: [{ type: "section", text: { type: "plain_text", text: "hi", emoji: false } }],
        },
        "self-test/slack-channel-override"
      ),
    /closed keys/
  );

  // 11. Mention-safe Slack rendering against hostile user-controlled inputs on a real template.
  const slackFiringTemplate = fs.readFileSync(path.join(TEMPLATES_DIR, "slack/alert_firing.txt"), "utf8");
  const slackFiringFixture = JSON.parse(
    fs.readFileSync(path.join(TEMPLATES_DIR, "fixtures/slack/alert_firing.json"), "utf8")
  );
  const hostileRuleName = "P95 > 800 & <!channel> <!here> <@U99999> <#C99999|ops> {{incident_url}}";
  const hostileRendered = renderTemplate(
    slackFiringTemplate,
    { ...slackFiringFixture, rule_name: hostileRuleName },
    "self-test/slack-hostile",
    { slotEnums: { severity: ["info", "warning", "critical"] } }
  );
  assert.equal(hostileRendered.includes("{{incident_url}}"), true);
  const hostilePayload = buildSlackPayload(hostileRendered, "self-test/slack-hostile");
  assert.equal(hostilePayload.text.includes("<"), false);
  assert.equal(hostilePayload.text.includes(">"), false);
  assert.equal(hostilePayload.text.includes("&lt;!channel&gt;"), true);
  assert.equal(hostilePayload.text.includes("&lt;@U99999&gt;"), true);
  assert.equal(hostilePayload.text.includes("&amp;"), true);
  assert.equal(hostilePayload.blocks[0].text.type, "plain_text");
  assert.equal(hostilePayload.blocks[0].text.emoji, false);
  assert.equal(hostilePayload.blocks[0].text.text, `[critical] Alert firing: ${hostileRuleName}`);

  // 12. Private-label summarization (section 12): non-"none" or missing pii_class never leaks raw values.
  const privateRawValues = [
    "alice.private@customer.example",
    "bob.private@customer.example",
    "carol.private@customer.example",
  ];
  const summarized = summarizeInstanceLabels([
    { field: "env", pii_class: "none", values: ["production"] },
    {
      field: "service",
      pii_class: "none",
      values: ["svc-1", "svc-2", "svc-3", "svc-4", "svc-5", "svc-6", "svc-7"],
    },
    { field: "customer_email", pii_class: "email", values: privateRawValues },
    { field: "client_ip", pii_class: "ip", count: 1 },
    { field: "api_secret", pii_class: "secret", values: ["raw-secret-label-value"] },
    { field: "unknown_attr", values: ["secret-value-must-not-appear"] },
  ]);
  assert.equal(
    summarized,
    "env=production; service=svc-1, svc-2, svc-3, svc-4, svc-5 (+2 more); customer_email: 3 groups (private labels omitted); client_ip: 1 group (private label omitted); api_secret: 1 group (private label omitted); unknown_attr: 1 group (private label omitted)"
  );
  for (const leaked of [...privateRawValues, "raw-secret-label-value", "secret-value-must-not-appear"]) {
    assert.equal(summarized.includes(leaked), false);
  }
  assert.equal(summarizeInstanceLabels([]), "all instances (rule scope)");
  assert.throws(
    () => summarizeInstanceLabels([{ field: "env", pii_class: "none", values: ["prod"], extra: 1 }]),
    /unexpected extra key/
  );

  // Verify summarized private labels render cleanly through real email and Slack templates without leaking raw values.
  const emailFiringTemplate = fs.readFileSync(path.join(TEMPLATES_DIR, "email/alert_firing.txt"), "utf8");
  const emailFiringFixture = JSON.parse(
    fs.readFileSync(path.join(TEMPLATES_DIR, "fixtures/email/alert_firing.json"), "utf8")
  );
  const privateEmailRendered = renderTemplate(
    emailFiringTemplate,
    { ...emailFiringFixture, instance_summary: summarized },
    "self-test/private-label-email",
    { slotEnums: { severity: ["info", "warning", "critical"] } }
  );
  const privateSlackRendered = renderTemplate(
    slackFiringTemplate,
    { ...slackFiringFixture, instance_summary: summarized },
    "self-test/private-label-slack",
    { slotEnums: { severity: ["info", "warning", "critical"] } }
  );
  const privateSlackPayload = buildSlackPayload(privateSlackRendered, "self-test/private-label-slack");
  for (const leaked of [...privateRawValues, "raw-secret-label-value", "secret-value-must-not-appear"]) {
    assert.equal(privateEmailRendered.includes(leaked), false);
    assert.equal(privateSlackRendered.includes(leaked), false);
    assert.equal(JSON.stringify(privateSlackPayload).includes(leaked), false);
  }
}

function verifyAll() {
  const manifestPath = path.join(TEMPLATES_DIR, "manifest.json");
  const manifestRaw = fs.readFileSync(manifestPath, "utf8");
  assertLfAndTrailingNewline(manifestRaw, "manifest.json");

  const manifest = JSON.parse(manifestRaw);
  assert.equal(manifest.format_version, 1, "manifest.json: unsupported format_version");
  assert.equal(manifest.slot_syntax, "{{slot_name}}", "manifest.json: unexpected slot_syntax");
  assert.ok(Array.isArray(manifest.templates) && manifest.templates.length > 0);

  const seenIds = new Set();
  const registeredTemplates = new Set();
  const registeredFixtures = new Set();
  const registeredSnapshots = new Set();
  const entriesByName = new Map();

  for (const entry of manifest.templates) {
    assert.ok(entry.id && !seenIds.has(entry.id), `duplicate or missing template id: ${entry.id}`);
    assert.ok(
      entry.channel === "email" || entry.channel === "slack",
      `${entry.id}: unsupported channel "${entry.channel}"`
    );
    seenIds.add(entry.id);
    registeredTemplates.add(entry.template);
    registeredFixtures.add(entry.fixture);
    registeredSnapshots.add(entry.snapshot);
    if (entry.payload_snapshot) {
      registeredSnapshots.add(entry.payload_snapshot);
    }

    const baseName = entry.id.slice(entry.channel.length + 1);
    if (!entriesByName.has(baseName)) {
      entriesByName.set(baseName, {});
    }
    entriesByName.get(baseName)[entry.channel] = entry;

    const templatePath = path.join(TEMPLATES_DIR, entry.template);
    const fixturePath = path.join(TEMPLATES_DIR, entry.fixture);
    const snapshotPath = path.join(TEMPLATES_DIR, entry.snapshot);

    const templateSource = fs.readFileSync(templatePath, "utf8");
    const fixtureRaw = fs.readFileSync(fixturePath, "utf8");
    const expectedSnapshot = fs.readFileSync(snapshotPath, "utf8");

    assertLfAndTrailingNewline(templateSource, entry.template);
    assertLfAndTrailingNewline(fixtureRaw, entry.fixture);
    assertLfAndTrailingNewline(expectedSnapshot, entry.snapshot);

    assert.equal(
      SECRET_PREFIX_RE.test(templateSource),
      false,
      `${entry.template}: must not contain credential prefixes`
    );
    assert.equal(
      SECRET_PREFIX_RE.test(expectedSnapshot),
      false,
      `${entry.snapshot}: must not contain credential prefixes`
    );
    assertNoTemplateMentions(templateSource, entry.template);
    assertNoTemplateMentions(expectedSnapshot, entry.snapshot);

    const extractedSlots = extractSlots(templateSource, entry.template);
    const declaredSlots = entry.slots;
    assert.ok(Array.isArray(declaredSlots) && declaredSlots.length > 0, `${entry.id}: slots must be non-empty`);
    for (const slotName of declaredSlots) {
      assertAllowedSlotName(slotName, `${entry.id} (manifest)`);
    }
    assert.deepEqual(
      [...new Set(declaredSlots)],
      declaredSlots,
      `${entry.id}: manifest slots contain duplicates`
    );
    assert.deepEqual(
      [...declaredSlots].sort(),
      [...extractedSlots].sort(),
      `${entry.id}: manifest slots must match template slots exactly`
    );

    if (entry.slot_enums !== undefined) {
      assert.ok(
        entry.slot_enums && typeof entry.slot_enums === "object" && !Array.isArray(entry.slot_enums),
        `${entry.id}: slot_enums must be a plain object`
      );
      for (const [slotName, allowedValues] of Object.entries(entry.slot_enums)) {
        assert.ok(
          declaredSlots.includes(slotName),
          `${entry.id}: slot_enums references undeclared slot "${slotName}"`
        );
        assert.ok(
          Array.isArray(allowedValues) && allowedValues.length > 0,
          `${entry.id}: slot_enums.${slotName} must be a non-empty array`
        );
        assert.deepEqual(
          [...new Set(allowedValues)],
          allowedValues,
          `${entry.id}: slot_enums.${slotName} contains duplicates`
        );
      }
    }

    const fixture = JSON.parse(fixtureRaw);
    assertSafeSyntheticFixture(fixture, entry.fixture);

    if (entry.channel === "email") {
      parseEmailMessage(templateSource, entry.template);
    } else if (entry.channel === "slack") {
      parseSlackMessage(templateSource, entry.template, { validateUrls: false });
    }

    const renderOpts = entry.slot_enums ? { slotEnums: entry.slot_enums } : {};
    const rendered = renderTemplate(templateSource, fixture, entry.id, renderOpts);
    const renderedAgain = renderTemplate(templateSource, fixture, entry.id, renderOpts);
    assert.equal(rendered, renderedAgain, `${entry.id}: rendering must be deterministic`);

    assert.equal(rendered.includes("{{"), false, `${entry.id}: rendered output has unresolved "{{"`);
    assert.equal(rendered.includes("}}"), false, `${entry.id}: rendered output has unresolved "}}"`);

    if (entry.channel === "email") {
      const parsed = parseEmailMessage(rendered, `${entry.id} (rendered)`);
      assert.equal(parsed.subject.includes("\n"), false, `${entry.id}: rendered subject must be single-line`);
    }

    assert.equal(
      rendered,
      expectedSnapshot,
      `${entry.id}: rendered output does not match snapshot ${entry.snapshot}`
    );

    if (entry.channel === "slack") {
      assert.ok(
        typeof entry.payload_snapshot === "string" && entry.payload_snapshot.length > 0,
        `${entry.id}: Slack templates must declare payload_snapshot`
      );
      const payloadSnapshotPath = path.join(TEMPLATES_DIR, entry.payload_snapshot);
      const expectedPayloadRaw = fs.readFileSync(payloadSnapshotPath, "utf8");
      assertLfAndTrailingNewline(expectedPayloadRaw, entry.payload_snapshot);
      assert.equal(
        SECRET_PREFIX_RE.test(expectedPayloadRaw),
        false,
        `${entry.payload_snapshot}: must not contain credential prefixes`
      );

      const payload = buildSlackPayload(rendered, `${entry.id} (rendered)`);
      const serializedPayload = `${JSON.stringify(payload, null, 2)}\n`;
      assert.equal(
        serializedPayload,
        expectedPayloadRaw,
        `${entry.id}: built Slack payload does not match ${entry.payload_snapshot}`
      );
      console.log(
        `PASS ${entry.id} (${declaredSlots.length} slots) -> ${entry.snapshot} + ${entry.payload_snapshot}`
      );
    } else {
      console.log(`PASS ${entry.id} (${declaredSlots.length} slots) -> ${entry.snapshot}`);
    }
  }

  // Enforce identical closed slot sets and enums across paired email + Slack notification templates.
  for (const [name, pair] of entriesByName.entries()) {
    if (pair.email && pair.slack) {
      assert.deepEqual(
        [...pair.email.slots].sort(),
        [...pair.slack.slots].sort(),
        `${name}: email and slack templates must accept the exact same closed slot set`
      );
      assert.deepEqual(
        pair.email.slot_enums ?? {},
        pair.slack.slot_enums ?? {},
        `${name}: email and slack templates must enforce identical closed slot_enums`
      );
    }
  }

  for (const channel of ["email", "slack"]) {
    for (const file of listFilesInSubdir(channel, (name) => name.endsWith(".txt"))) {
      assert.ok(
        registeredTemplates.has(file),
        `unregistered template file "${file}" missing from manifest.json`
      );
    }
    for (const file of listFilesInSubdir(`fixtures/${channel}`, (name) => name.endsWith(".json"))) {
      assert.ok(
        registeredFixtures.has(file),
        `unregistered fixture file "${file}" missing from manifest.json`
      );
    }
    for (const file of listFilesInSubdir(
      `snapshots/${channel}`,
      (name) => name.endsWith(".txt") || name.endsWith(".payload.json")
    )) {
      assert.ok(
        registeredSnapshots.has(file),
        `unregistered snapshot file "${file}" missing from manifest.json`
      );
    }
  }

  runContractSelfTests();
  console.log("PASS contract self-tests (12 groups)");
  console.log(`Verified ${manifest.templates.length} templates against snapshots.`);
}

if (process.argv[1] && path.resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
  verifyAll();
}
