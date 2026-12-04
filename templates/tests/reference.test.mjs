import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import test from "node:test";
import { buildSlackPayload, extractSlots, parseEmailMessage, renderTemplate, scanTemplate } from "../verify.mjs";

test("reference renders adjacent, repeated and terminal slots without rescanning UTF-8 values", () => {
  const source = "始{{a}}{{b}}{{a}}";
  const slots = { a: "é🙂{{b}}", b: "東京}}" };
  assert.deepEqual(extractSlots(source), ["a", "b"]);
  assert.equal(renderTemplate(source, slots), "始é🙂{{b}}東京}}é🙂{{b}}");
  assert.equal(renderTemplate("{{a}}", { a: "é🙂" }), "é🙂");
  assert.equal(renderTemplate("{{a}}}", { a: "value" }), "value}");
  assert.equal(renderTemplate("literal { and }", {}), "literal { and }");
  assert.equal(renderTemplate("", {}), "");
  assert.equal(renderTemplate("{{a}}", { a: " " }), " ");
});

test("reference accepts exactly the ASCII lowercase head and alphanumeric underscore tail", () => {
  for (const name of ["a", "z", "aa", "az", "a0", "a9", "a_", "z_09"]) {
    assert.equal(renderTemplate(`{{${name}}}`, { [name]: "ok" }), "ok");
  }
  for (const name of ["", "`", "{", "A", "Z", "0", "9", "_", "é", "aA", "a/", "a:",
    "a^", "a`", "a{", "aé", "a ", "a\t", "a\r", "a\n", "a\0"]) {
    assert.throws(() => scanTemplate(`{{${name}}}`), Error, JSON.stringify(name));
  }
});

test("reference rejects empty values and each forbidden CR LF NUL byte", () => {
  assert.throws(() => renderTemplate("{{name}}", { name: "" }), /must not be empty/);
  for (const value of ["header\r", "line\n", "zero\0", "a\r\nb"]) {
    assert.throws(
      () => renderTemplate("Subject: {{name}}\n\nBody\n", { name: value }),
      /must not contain CR, LF, or NUL/
    );
  }
  assert.throws(() => renderTemplate("{{name}}", { name: 1 }), /must be a string/);
});

test("reference fails closed on missing, extra and malformed slots", () => {
  assert.throws(() => renderTemplate("{{name}}", {}), /missing required slot/);
  assert.throws(() => renderTemplate("{{name}}{{name}}", { name: "ok", other: "unused" }), /extra slot/);
  assert.throws(() => renderTemplate("{{name}}{{missing}}", { name: "ok", other: "unused" }), /extra slot/);
  assert.throws(() => renderTemplate("literal", { name: "unused" }), /extra slot/);
  for (const source of [
    "{{name", "{{name}}}}", "}}{{name}}", "{{ name}}", "{{na{{me}}",
    "{{name}} trailing {{", "{{name}} stray }}", "{{}}",
  ]) {
    assert.throws(() => scanTemplate(source), Error, source);
  }
});

test("reference email parser rejects malformed or trim-empty subject and body", () => {
  for (const text of [
    "", "Subject: ", "No subject\n\nBody\n", "Subject: One\nBody\n",
    "Subject: One\nnot blank\n\nBody\n", "Subject: \n\nBody\n",
    "Subject:  \t \n\nBody\n", "Subject: \u00a0\u3000\n\nBody\n",
    "Subject: One\n\n", "Subject: One\n\n \t\n\n", "Subject: One\n\n\u00a0\u3000\n",
  ]) {
    assert.throws(() => parseEmailMessage(text), Error, JSON.stringify(text));
  }
  assert.throws(
    () => parseEmailMessage(renderTemplate("Subject: {{name}}\n\nBody\n", { name: " \t " })),
    /Subject header must not be empty/
  );
  assert.throws(
    () => parseEmailMessage(renderTemplate("Subject: One\n\n{{name}}\n", { name: " \t " })),
    /body must not be empty/
  );
});

test("reference email parser preserves exact nonblank UTF-8 subject and body", () => {
  const text = "Subject:   café 東京 🙂  \n\nFirst line\n\nSecond {{literal}}\n";
  const parsed = parseEmailMessage(text);
  assert.equal(parsed.subject, "  café 東京 🙂  ");
  assert.equal(parsed.body, "First line\n\nSecond {{literal}}\n");
  assert.equal(`Subject: ${parsed.subject}\n\n${parsed.body}`, text);
});

const root = new URL("../", import.meta.url);
const manifest = JSON.parse(readFileSync(new URL("manifest.json", root), "utf8"));
test("operational fixtures use the project and organization routes in plan §13", () => {
  const org = "https://app.bind.example/acme-corp";
  const project = `${org}/acme-storefront`;
  // The plan defines /alerts, /drift and /settings/*; detail suffixes
  // below are illustrative resource links, not currently implemented routes.
  const extraLinks = {
    alert_firing: { rule_url: `${project}/alerts/rules/alr_01JDB2K8P0` },
    alert_resolved: { rule_url: `${project}/alerts/rules/alr_01JDB2K8P0` },
    drift_finding: { drift_report_url: `${project}/drift/drf_01JDB3A9Q2` },
    ingestion_stopped: { ingest_settings_url: `${project}/settings/ingest` },
    quota_threshold: { usage_url: `${org}/settings/usage` },
  };
  for (const [name, links] of Object.entries(extraLinks)) {
    for (const channel of ["email", "slack"]) {
      const entry = manifest.templates.find(({ id }) => id === `${channel}/${name}`);
      const fixture = JSON.parse(readFileSync(new URL(entry.fixture, root), "utf8"));
      const actual = Object.fromEntries(Object.entries(fixture).filter(([key]) => key.endsWith("_url")));
      assert.deepEqual(actual, {
        incident_url: `${project}/alerts/incidents/${fixture.incident_id}`,
        ...links,
      }, entry.id);
    }
  }
});

for (const entry of manifest.templates) {
  test(`reference matches ${entry.id} snapshot bytes and rejects mutated real fixture keys`, () => {
    const template = readFileSync(new URL(entry.template, root), "utf8");
    const fixture = JSON.parse(readFileSync(new URL(entry.fixture, root), "utf8"));
    const snapshot = readFileSync(new URL(entry.snapshot, root));

    // Pass the entire fixture rather than selecting declared slots.
    assert.deepEqual(Object.keys(fixture).sort(), [...entry.slots].sort());
    const rendered = renderTemplate(template, fixture, entry.id);
    assert.deepEqual(Buffer.from(rendered, "utf8"), snapshot);
    if (entry.channel === "email") {
      const { subject, body } = parseEmailMessage(rendered);
      assert.deepEqual(Buffer.from(`Subject: ${subject}\n\n${body}`, "utf8"), snapshot);
    } else {
      const payload = buildSlackPayload(rendered, entry.id);
      assert.deepEqual(Buffer.from(JSON.stringify(payload, null, 2) + "\n", "utf8"),
        readFileSync(new URL(entry.payload_snapshot, root)));
    }

    assert.throws(
      () => renderTemplate(template, { ...fixture, unused_slot: "synthetic" }, entry.id),
      /unexpected extra slot "unused_slot"/
    );
    for (const key of entry.slots) {
      const missing = { ...fixture };
      delete missing[key];
      assert.throws(() => renderTemplate(template, missing, entry.id), /missing required slot/);
    }
  });
}
