import { afterEach, describe, expect, it, vi } from "vitest";
import { fetchTemplate, fetchTemplates, parseTemplateId, type TemplateId } from "./registry.ts";

const active = {
  id: "tpl_01JD8Q2M4K",
  status: "active",
  event_type: { id: "evt_01JD8Q2M0A", name: "order.paid" },
  source: { kind: "callsite", path: "src/orders/checkout.ts", line: 142 },
  match_kind: "text",
  skeleton: [{ lit: "order " }, { hole: "order_id", class: "word" }, { lit: " paid " }, { hole: "amount", class: "int" }],
  record_count: "18446744073709551615",
  first_seen_at: "2026-11-20T09:14:03.120Z",
  last_seen_at: "2026-11-26T15:20:01.123456789+01:00",
};

const dormant = {
  id: "tpl_01JD8Q2M4L",
  status: "dormant",
  event_type: null,
  source: { kind: "callsite", path: "src/orders/refund.ts", line: 9 },
  match_kind: "text",
  skeleton: [{ lit: "refund started" }],
  record_count: "0",
  first_seen_at: null,
  last_seen_at: null,
};

function answer(status: number, json: unknown) {
  vi.stubGlobal("fetch", vi.fn(async () => new Response(JSON.stringify(json), { status })));
}

const id = (raw: string) => parseTemplateId(raw) as TemplateId;

afterEach(() => vi.unstubAllGlobals());

describe("fetchTemplates", () => {
  it("reads the project's templates with exact counts and seen times", async () => {
    answer(200, { templates: [active, dormant] });
    const templates = await fetchTemplates("prj 1");
    const [url, init] = vi.mocked(fetch).mock.calls[0]!;
    expect(url).toBe("/v1/projects/prj%201/registry/templates");
    expect(init?.method).toBe("GET");
    expect(init?.credentials).toBe("include");
    expect(templates).toEqual([
      {
        id: "tpl_01JD8Q2M4K",
        status: "active",
        eventType: { id: "evt_01JD8Q2M0A", name: "order.paid" },
        source: { kind: "callsite", path: "src/orders/checkout.ts", line: 142 },
        matchKind: "text",
        skeleton: active.skeleton,
        activity: {
          kind: "seen",
          records: 18_446_744_073_709_551_615n,
          firstSeen: new Date("2026-11-20T09:14:03.120Z"),
          lastSeen: new Date("2026-11-26T14:20:01.123Z"),
        },
      },
      {
        id: "tpl_01JD8Q2M4L",
        status: "dormant",
        eventType: null,
        source: { kind: "callsite", path: "src/orders/refund.ts", line: 9 },
        matchKind: "text",
        skeleton: [{ lit: "refund started" }],
        activity: { kind: "never_seen" },
      },
    ]);
  });

  it.each([
    ["a dormant template with an event type", { ...dormant, event_type: active.event_type }],
    ["an active template with no event type", { ...active, event_type: null }],
    ["records with no seen times", { ...active, first_seen_at: null, last_seen_at: null }],
    ["seen times with no records", { ...dormant, first_seen_at: active.first_seen_at, last_seen_at: active.last_seen_at }],
    ["only one seen time", { ...active, last_seen_at: null }],
    ["a last seen time before the first", { ...active, first_seen_at: active.last_seen_at, last_seen_at: active.first_seen_at }],
    ["a count sent as a JSON number", { ...active, record_count: 9007199254740993 }],
    ["a count past UInt64", { ...active, record_count: "18446744073709551616" }],
    ["a Postgres text timestamp", { ...active, first_seen_at: "2026-11-20 09:14:03.12+00" }],
    ["a hole class outside the closed list", { ...active, skeleton: [{ hole: "x", class: "regex" }] }],
    ["a part that is both a literal and a hole", { ...active, skeleton: [{ lit: "a", hole: "b", class: "word" }] }],
    ["an empty skeleton", { ...active, skeleton: [] }],
    ["an ID without the tpl_ prefix", { ...active, id: "01JD8Q2M4K" }],
  ])("refuses %s as a contract failure", async (_, template) => {
    answer(200, { templates: [template] });
    await expect(fetchTemplates("1")).rejects.toMatchObject({ reason: { kind: "contract" } });
  });

  it("refuses a list that repeats a template", async () => {
    answer(200, { templates: [active, active] });
    await expect(fetchTemplates("1")).rejects.toMatchObject({ reason: { kind: "contract", detail: expect.stringContaining("once") } });
  });

  it("reports a refusal with its status and code", async () => {
    answer(401, { error: { code: "unauthenticated", message: "You are not signed in.", fix: "Sign in." } });
    await expect(fetchTemplates("1")).rejects.toMatchObject({ reason: { kind: "status", status: 401, code: "unauthenticated" } });
  });
});

describe("fetchTemplate", () => {
  it("reads one template with its samples", async () => {
    answer(200, { template: { ...active, samples: ["order ord_1 paid 1999", "order ord_2 paid 25"] } });
    const result = await fetchTemplate("1", id("tpl_01JD8Q2M4K"));
    expect(vi.mocked(fetch).mock.calls[0]![0]).toBe("/v1/projects/1/registry/templates/tpl_01JD8Q2M4K");
    expect(result).toMatchObject({ kind: "found", template: { id: "tpl_01JD8Q2M4K", status: "active", samples: ["order ord_1 paid 1999", "order ord_2 paid 25"] } });
  });

  it("answers not found only for the template_not_found envelope", async () => {
    answer(404, { error: { code: "template_not_found", message: "No such template.", fix: "Pick one from the list." } });
    await expect(fetchTemplate("1", id("tpl_X"))).resolves.toEqual({ kind: "not_found" });
    answer(404, "Not Found");
    await expect(fetchTemplate("1", id("tpl_X"))).rejects.toMatchObject({ reason: { kind: "status", status: 404, code: null } });
  });

  it("refuses more than 20 samples, samples on a never-seen template, a broken template, or another template's answer", async () => {
    answer(200, { template: { ...active, samples: Array.from({ length: 21 }, (_, i) => `line ${i}`) } });
    await expect(fetchTemplate("1", id("tpl_01JD8Q2M4K"))).rejects.toMatchObject({ reason: { kind: "contract" } });
    answer(200, { template: { ...dormant, samples: ["refund started"] } });
    await expect(fetchTemplate("1", id("tpl_01JD8Q2M4L"))).rejects.toMatchObject({
      reason: { kind: "contract", detail: expect.stringContaining("no samples") },
    });
    answer(200, { template: { ...active, event_type: null, samples: [] } });
    await expect(fetchTemplate("1", id("tpl_01JD8Q2M4K"))).rejects.toMatchObject({ reason: { kind: "contract" } });
    answer(200, { template: { ...dormant, samples: [] } });
    await expect(fetchTemplate("1", id("tpl_01JD8Q2M4K"))).rejects.toMatchObject({
      reason: { kind: "contract", detail: "the answer is template tpl_01JD8Q2M4L, not tpl_01JD8Q2M4K" },
    });
  });
});

describe("parseTemplateId", () => {
  it("accepts tpl_ IDs only", () => {
    expect(parseTemplateId("tpl_01JD8Q2M4K")).toBe("tpl_01JD8Q2M4K");
    for (const raw of [undefined, "", "tpl_", "evt_01JD", "tpl_01/../x", "tpl_01JD 8"]) expect(parseTemplateId(raw)).toBeNull();
  });
});
