import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";
import { resolve } from "node:path";
import { pathToFileURL } from "node:url";

const [root, input] = process.argv.slice(2);
const { createServer } = await import(pathToFileURL(resolve(root, "node_modules/vite/dist/node/index.js")).href);
const server = await createServer({
  root,
  configFile: false,
  cacheDir: resolve(root, ".vite"),
  logLevel: "error",
  server: { middlewareMode: true, ws: false },
});

try {
  const fixture = await server.ssrLoadModule("/fixture/registry.ts");
  const ids = ["tpl_fxOrderPaid", "tpl_fxProviderTimeout", "tpl_fxRefundIssued"];
  const expected = Object.fromEntries(ids.map((id) => [id, fixture.templateDetail("prj_fx_storefront", id)]));
  if (!input) {
    process.stdout.write(JSON.stringify(expected));
  } else {
    const registry = await server.ssrLoadModule("/src/api/registry.ts");
    const native = JSON.parse(await readFile(input, "utf8"));
    const respond = (body, status = 200) => {
      globalThis.fetch = async () => new Response(JSON.stringify(body), { status });
    };
    respond(native.list);
    const templates = await registry.fetchTemplates("4294967290");
    assert.equal(templates.length, native.list.templates.length);
    for (const [id, detail] of Object.entries(native.details)) {
      const templateId = registry.parseTemplateId(id);
      assert.ok(templateId);
      respond(detail);
      const answer = await registry.fetchTemplate("4294967290", templateId);
      assert.equal(answer.kind, "found");
      const { samples, ...listEntry } = answer.template;
      assert.deepEqual(listEntry, templates.find((entry) => entry.id === id));
      assert.deepEqual(samples, detail.template.samples);
      if (id in expected) {
        respond(expected[id]);
        assert.deepEqual(answer, await registry.fetchTemplate("4294967290", templateId));
      }
    }
    respond(native.missing, 404);
    assert.deepEqual(await registry.fetchTemplate("4294967290", registry.parseTemplateId("tpl_missing")),
      { kind: "not_found" });
    console.log("PASS real web parser accepts native list, details and missing response, with three fixture cases");
  }
} finally {
  await server.close();
}
