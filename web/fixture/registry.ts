// Synthetic registry templates for the fixture API. Every value here is made up. Nothing comes from a customer.

type Part = { lit: string } | { hole: string; class: string };

export type FixtureTemplate = {
  id: string;
  status: "dormant" | "provisional" | "active" | "retired";
  event_type: { id: string; name: string } | null;
  source: { kind: "callsite"; path: string; line: number } | { kind: "sdk_template" } | { kind: "mined" };
  match_kind: "text" | "object" | "args";
  skeleton: Part[];
  record_count: string;
  first_seen_at: string | null;
  last_seen_at: string | null;
  samples: string[];
};

// The registry fixture's clock. Browser tests pin the page's clock here, so "2 minutes ago" is the same on every run.
export const REGISTRY_NOW = "2026-11-26T12:00:00.000Z";

const lit = (text: string): Part => ({ lit: text });
const hole = (name: string, cls: string): Part => ({ hole: name, class: cls });
const lines = (count: number, line: (i: number) => string) => Array.from({ length: count }, (_, i) => line(i));

const PATHS = ["/cart", "/products/lamp-42", "/checkout", "/search", "/account/orders"];
const QUERIES = ["desk lamp", "walnut shelf", "linen throw", "brass hook", "oak stool"];

export const ORDER_PAID_SAMPLE = "order ord_8812 paid 4599 in 212ms";

const STOREFRONT: FixtureTemplate[] = [
  {
    id: "tpl_fxOrderPaid",
    status: "active",
    event_type: { id: "evt_fxOrderPaid", name: "order.paid" },
    source: { kind: "callsite", path: "src/checkout/pay.ts", line: 88 },
    match_kind: "text",
    skeleton: [lit("order "), hole("order_id", "word"), lit(" paid "), hole("amount", "int"), lit(" in "), hole("elapsed", "int"), lit("ms")],
    record_count: "48210",
    first_seen_at: "2026-11-20T09:14:03.120Z",
    last_seen_at: "2026-11-26T11:58:12.004Z",
    samples: lines(20, (i) => `order ord_${8812 + i * 7} paid ${4599 + i * 130} in ${212 + ((i * 37) % 180)}ms`),
  },
  {
    id: "tpl_fxHttpRequest",
    status: "active",
    event_type: { id: "evt_fxHttpRequest", name: "http.request" },
    source: { kind: "callsite", path: "src/server/http.ts", line: 41 },
    match_kind: "text",
    skeleton: [hole("method", "word"), lit(" "), hole("path", "word"), lit(" "), hole("status", "int"), lit(" in "), hole("elapsed", "int"), lit("ms")],
    record_count: "1204553",
    first_seen_at: "2026-11-19T08:00:00.000Z",
    last_seen_at: "2026-11-26T11:59:30.000Z",
    samples: lines(20, (i) => `${i % 4 === 3 ? "POST" : "GET"} ${PATHS[i % PATHS.length]} ${i % 9 === 8 ? 502 : 200} in ${18 + ((i * 29) % 240)}ms`),
  },
  {
    id: "tpl_fxHeartbeat",
    status: "active",
    event_type: { id: "evt_fxHeartbeat", name: "worker.heartbeat" },
    source: { kind: "sdk_template" },
    match_kind: "args",
    skeleton: [lit("worker "), hole("worker_id", "word"), lit(" heartbeat")],
    record_count: "9007199254740993",
    first_seen_at: "2026-10-01T00:00:00.000Z",
    last_seen_at: "2026-11-26T11:59:59.000Z",
    samples: ["worker wk_a1 heartbeat", "worker wk_b7 heartbeat", "worker wk_c3 heartbeat"],
  },
  {
    id: "tpl_fxInventoryReserved",
    status: "active",
    event_type: { id: "evt_fxInventoryReserved", name: "inventory.reserved" },
    source: { kind: "callsite", path: "src/inventory/reserve.ts", line: 64 },
    match_kind: "object",
    skeleton: [lit('{ "msg": "inventory reserved", "sku": '), hole("sku", "quoted"), lit(', "qty": '), hole("qty", "int"), lit(" }")],
    record_count: "7314",
    first_seen_at: "2026-11-22T14:30:00.000Z",
    last_seen_at: "2026-11-26T11:40:00.000Z",
    samples: lines(8, (i) => JSON.stringify({ msg: "inventory reserved", sku: `SKU-${1042 + i * 3}`, qty: 1 + (i % 4) })),
  },
  {
    id: "tpl_fxSearchQuery",
    status: "active",
    event_type: { id: "evt_fxSearchQuery", name: "search.performed" },
    source: { kind: "callsite", path: "src/search/index.ts", line: 23 },
    match_kind: "text",
    skeleton: [lit("search "), hole("query", "quoted"), lit(" returned "), hole("hits", "int"), lit(" hits")],
    record_count: "3120",
    first_seen_at: "2026-11-23T07:12:45.500Z",
    last_seen_at: "2026-11-26T11:15:00.000Z",
    samples: [
      `search "${"very long query about walnut shelves and brass hooks for a small hallway ".repeat(5).trim()}" returned 0 hits`,
      ...lines(5, (i) => `search "${QUERIES[i]}" returned ${(i * 17) % 60} hits`),
    ],
  },
  {
    id: "tpl_fxCartAbandoned",
    status: "provisional",
    event_type: { id: "evt_fxCartAbandoned", name: "cart.abandoned" },
    source: { kind: "mined" },
    match_kind: "text",
    skeleton: [lit("cart "), hole("cart_id", "word"), lit(" abandoned after "), hole("minutes", "int"), lit(" minutes")],
    record_count: "312",
    first_seen_at: "2026-11-25T18:20:00.000Z",
    last_seen_at: "2026-11-26T10:05:00.000Z",
    samples: lines(6, (i) => `cart crt_${3300 + i * 11} abandoned after ${15 + i * 5} minutes`),
  },
  {
    id: "tpl_fxCheckoutLegacy",
    status: "retired",
    event_type: { id: "evt_fxCheckoutCompleted", name: "checkout.completed" },
    source: { kind: "callsite", path: "src/checkout/legacy.ts", line: 12 },
    match_kind: "text",
    skeleton: [lit("checkout v1 completed "), hole("order_id", "word")],
    record_count: "9921",
    first_seen_at: "2026-08-02T10:00:00.000Z",
    last_seen_at: "2026-10-28T16:45:00.000Z",
    samples: ["checkout v1 completed ord_1001", "checkout v1 completed ord_1002", "checkout v1 completed ord_1017"],
  },
  {
    id: "tpl_fxRefundIssued",
    status: "provisional",
    event_type: { id: "evt_fxRefundIssued", name: "refund.issued" },
    source: { kind: "callsite", path: "src/checkout/refund.ts", line: 31 },
    match_kind: "text",
    skeleton: [lit("refund issued for "), hole("order_id", "word")],
    record_count: "2",
    first_seen_at: "2026-11-26T08:00:00.000Z",
    last_seen_at: "2026-11-26T08:00:05.000Z",
    samples: [],
  },
  {
    id: "tpl_fxProviderTimeout",
    status: "dormant",
    event_type: null,
    source: { kind: "callsite", path: "src/checkout/provider.ts", line: 57 },
    match_kind: "text",
    skeleton: [lit("payment provider "), hole("provider", "word"), lit(" timed out after "), hole("elapsed", "int"), lit("ms")],
    record_count: "0",
    first_seen_at: null,
    last_seen_at: null,
    samples: [],
  },
];

const IOS: FixtureTemplate[] = [
  {
    id: "tpl_fxScreenViewed",
    status: "active",
    event_type: { id: "evt_fxScreenViewed", name: "screen.viewed" },
    source: { kind: "sdk_template" },
    match_kind: "args",
    skeleton: [lit("viewed "), hole("screen", "word"), lit(" in "), hole("elapsed", "int"), lit("ms")],
    record_count: "18220",
    first_seen_at: "2026-11-21T17:41:02.000Z",
    last_seen_at: "2026-11-26T11:52:00.000Z",
    samples: lines(10, (i) => `viewed ${["Home", "Cart", "Settings", "Search", "Product"][i % 5]} in ${120 + i * 9}ms`),
  },
  {
    id: "tpl_fxImageCacheFull",
    status: "provisional",
    event_type: { id: "evt_fxImageCacheFull", name: "image_cache.full" },
    source: { kind: "mined" },
    match_kind: "object",
    skeleton: [lit('{ "message": "image cache full", "entries": '), hole("entries", "int"), lit(" }")],
    record_count: "41",
    first_seen_at: "2026-11-21T17:40:55.004Z",
    last_seen_at: "2026-11-26T09:12:00.000Z",
    samples: lines(4, (i) => JSON.stringify({ message: "image cache full", entries: 512 - i * 64 })),
  },
];

const SEEDED_TEMPLATES: Record<string, FixtureTemplate[]> = {
  prj_fx_storefront: STOREFRONT,
  prj_fx_ios: IOS,
};

export function templateList(projectId: string): { templates: Omit<FixtureTemplate, "samples">[] } {
  return { templates: (SEEDED_TEMPLATES[projectId] ?? []).map(({ samples: _, ...template }) => template) };
}

export function templateDetail(projectId: string, templateId: string): { template: FixtureTemplate } | null {
  const template = SEEDED_TEMPLATES[projectId]?.find((t) => t.id === templateId);
  return template ? { template } : null;
}
