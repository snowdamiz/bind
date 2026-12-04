#!/usr/bin/env node
import assert from "node:assert/strict";
import fs from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";

const TEMPLATES_DIR = path.dirname(fileURLToPath(import.meta.url));
const SLOT_NAME_RE = /^[a-z][a-z0-9_]*$/;
const SECRET_PREFIX_RE = /\b(?:bsk_|bpk_|bpat_|bprj_|ghp_|github_pat_|gho_|ghu_|ghs_|ghr_|sk_live_|sk_test_)/;
const CONTROL_CHAR_RE = /[\r\n\0]/;

/**
 * Scan a template in a single pass and return its tokens (literal spans and slot names).
 * Rejects unclosed `{{`, stray `}}`, empty `{{}}`, and invalid slot names.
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
    if (!SLOT_NAME_RE.test(slotName)) {
      throw new Error(
        `${label}: invalid slot name "${slotName}" at offset ${openIdx} (expected ${SLOT_NAME_RE})`
      );
    }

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
 * Fails closed on missing slots, unexpected extra slots, empty values, or CR/LF/NUL characters.
 * Never re-scans substituted values for `{{...}}`.
 */
export function renderTemplate(source, values, label = "template") {
  if (values === null || typeof values !== "object" || Array.isArray(values)) {
    throw new Error(`${label}: slot values must be a plain object`);
  }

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

// Reference projection for stored Slack fixture outputs only. The sender and
// its production slot admission are outside this templates task.
export function buildSlackPayload(rendered, label = "slack") {
  assertLfAndTrailingNewline(rendered, label);
  const [header, ...sections] = rendered.slice(0, -1).split("\n\n");
  const [fallback, title, ...actions] = header.split("\n");
  function field(line, prefix, maxLength) {
    assert.ok(line?.startsWith(prefix), `${label}: expected ${prefix}`);
    const value = line.slice(prefix.length);
    assert.ok(value.trim() && value.length <= maxLength, `${label}: invalid ${prefix} length`);
    return value;
  }
  function plainText(text) {
    return { type: "plain_text", text, emoji: false };
  }
  const text = field(fallback, "Text: ", 4000)
    .replaceAll("&", "&amp;").replaceAll("<", "&lt;").replaceAll(">", "&gt;");
  const headerText = field(title, "Header: ", 150);
  assert.ok(sections.length > 0 && sections.length <= 48, `${label}: invalid section count`);
  assert.ok(actions.length > 0 && actions.length <= 5, `${label}: invalid action count`);
  const elements = actions.map(line => {
    const [name, url, ...extra] = field(line, "Action: ", 3078).split(" | ");
    assert.ok(name.trim() && name.length <= 75 && url && url.length <= 3000 && extra.length === 0,
      `${label}: invalid action`);
    assertFirstPartyFixtureUrl(url, label);
    return { type: "button", text: plainText(name), url };
  });
  return {
    text,
    blocks: [
      { type: "header", text: plainText(headerText) },
      ...sections.map(section => {
        assert.ok(section.trim() && section.length <= 3000, `${label}: invalid section`);
        return { type: "section", text: plainText(section) };
      }),
      { type: "actions", elements },
    ],
  };
}

function assertFirstPartyFixtureUrl(value, label) {
  const url = new URL(value);
  assert.equal(url.origin, "https://app.bind.example", `${label}: use the synthetic app origin`);
  assert.ok(!url.username && !url.password && !url.search && !url.hash,
    `${label}: use only a first-party page path`);
}

function assertLfAndTrailingNewline(content, label) {
  assert.equal(content.includes("\r"), false, `${label}: must use LF line endings only`);
  assert.equal(content.endsWith("\n"), true, `${label}: must end with a single trailing newline`);
  assert.equal(content.endsWith("\n\n"), false, `${label}: must not end with multiple blank lines`);
}

function assertSafeSyntheticFixture(fixture, label) {
  for (const [key, value] of Object.entries(fixture)) {
    assert.equal(typeof value, "string", `${label}.${key}: must be a string`);
    assert.equal(
      SECRET_PREFIX_RE.test(value),
      false,
      `${label}.${key}: looks like a real credential prefix`
    );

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
    }
  }
}

function listChannelFiles(channel) {
  const dir = path.join(TEMPLATES_DIR, channel);
  if (!fs.existsSync(dir)) {
    return [];
  }
  return fs
    .readdirSync(dir, { withFileTypes: true })
    .filter((entry) => entry.isFile() && entry.name.endsWith(".txt"))
    .map((entry) => `${channel}/${entry.name}`)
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

  // 3. Unexpected extra slot fails closed.
  assert.throws(
    () =>
      renderTemplate(
        "Hello {{recipient_email}}\n",
        { recipient_email: "a@acme.example", extra_slot: "x" },
        "self-test/extra"
      ),
    /unexpected extra slot "extra_slot"/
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
  const registeredPaths = new Set();

  for (const entry of manifest.templates) {
    assert.ok(entry.id && !seenIds.has(entry.id), `duplicate or missing template id: ${entry.id}`);
    seenIds.add(entry.id);
    registeredPaths.add(entry.template);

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

    const extractedSlots = extractSlots(templateSource, entry.template);
    const declaredSlots = entry.slots;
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

    const fixture = JSON.parse(fixtureRaw);
    assertSafeSyntheticFixture(fixture, entry.fixture);
    if (entry.slot_enums) {
      for (const [name, choices] of Object.entries(entry.slot_enums)) {
        assert.ok(entry.slots.includes(name) && choices.includes(fixture[name]),
          `${entry.id}: fixture ${name} must match its declared enum`);
      }
      for (const [name, value] of Object.entries(fixture)) {
        if (name.endsWith("_url")) assertFirstPartyFixtureUrl(value, `${entry.fixture}.${name}`);
      }
    }

    if (entry.channel === "email") {
      parseEmailMessage(templateSource, entry.template);
    }

    const rendered = renderTemplate(templateSource, fixture, entry.id);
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
      const payloadSnapshot = fs.readFileSync(path.join(TEMPLATES_DIR, entry.payload_snapshot), "utf8");
      assertLfAndTrailingNewline(payloadSnapshot, entry.payload_snapshot);
      assert.equal(JSON.stringify(buildSlackPayload(rendered, entry.id), null, 2) + "\n",
        payloadSnapshot, `${entry.id}: Slack payload snapshot mismatch`);
      const pair = manifest.templates.find(candidate => candidate.id === entry.id.replace("slack/", "email/"));
      assert.ok(pair, `${entry.id}: missing paired email`);
      assert.deepEqual(entry.slots, pair.slots);
      assert.deepEqual(entry.slot_enums, pair.slot_enums);
      assert.deepEqual(fixture, JSON.parse(fs.readFileSync(path.join(TEMPLATES_DIR, pair.fixture), "utf8")));
    }

    console.log(`PASS ${entry.id} (${declaredSlots.length} slots) -> ${entry.snapshot}`);
  }

  for (const channel of ["email", "slack"]) {
    for (const file of listChannelFiles(channel)) {
      assert.ok(
        registeredPaths.has(file),
        `unregistered template file "${file}" missing from manifest.json`
      );
    }
  }

  runContractSelfTests();
  console.log("PASS contract self-tests (7 groups)");
  console.log(`Verified ${manifest.templates.length} templates against snapshots.`);
}

if (process.argv[1] && path.resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
  verifyAll();
}
