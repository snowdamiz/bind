export type Tone = "ink" | "ember" | "amber";

export type Field<N extends string = string> = { readonly name: N; readonly type: "string" | "int"; readonly expr: string; readonly tone: Tone; readonly unit?: string };

export type Segment<N extends string = string> = string | Field<N>;

// A logging statement as the repo's index finds it, before any spec names its event.
export type CallSite<N extends string = string> = { readonly file: string; readonly line: number; readonly segments: readonly Segment<N>[] };

export type Statement<N extends string = string> = CallSite<N> & { readonly event: string };

export type Values<N extends string> = Readonly<Record<N, string | number>>;

type ValuesOf<S> = S extends CallSite<infer N> ? Values<N> : never;

type NameOf<S> = S extends Field<infer N> ? N : never;

export const isField = <N extends string>(segment: Segment<N>): segment is Field<N> => typeof segment !== "string";

export const fieldsOf = <N extends string>(statement: CallSite<N>): Field<N>[] => statement.segments.filter(isField);

export const render = <N extends string>(statement: CallSite<N>, values: NoInfer<Values<N>>): string =>
  statement.segments.map((s) => (isField(s) ? String(values[s.name]) : s)).join("");

const field = <const N extends string>(name: N, expr: string, tone: Tone, type: Field["type"] = "string"): Field<N> => ({ name, type, expr, tone });

const callSite = <const S extends readonly Segment[]>(file: string, line: number, segments: S): CallSite<NameOf<S[number]>> =>
  ({ file, line, segments }) as CallSite<NameOf<S[number]>>;

const statement = <const S extends readonly Segment[]>(event: string, file: string, line: number, segments: S): Statement<NameOf<S[number]>> => ({
  event,
  ...callSite(file, line, segments),
});

export type LogLine = { at: string; statement: Statement; values: Values<string> };

const logLine = <N extends string>(at: string, statement: Statement<N>, values: NoInfer<Values<N>>): LogLine => ({ at, statement, values });

export const PROJECT = { org: "Acme", name: "Storefront", slug: "acme/storefront" };

export const USER = { name: "Jordan Lee", email: "jordan@acme.dev" };

export const REPO = { statements: 214, sending: 61, base: "main" };

export const PERMISSIONS = ["Contents", "Pull requests", "Metadata", "Deployments"];

export const ORDER_ID = field("order_id", "order.id", "ink");
export const CENTS = field("cents", "cents", "ember", "int");
export const MS = { ...field("ms", "ms", "amber", "int"), unit: "ms" };

export const ORDER_PAID = statement("order.paid", "src/orders/checkout.ts", 45, ["order ", ORDER_ID, " paid ", CENTS, " in ", MS, "ms"]);

export const CHECKOUT = {
  indent: "  ",
  before: [
    "export async function pay(order: Order) {",
    "  const started = performance.now();",
    "  const cents = await charge(order);",
    "  const ms = Math.round(performance.now() - started);",
  ],
  after: ["}"],
};

export const PARSER = { version: 1, tests: 6 };

const CART_ID = field("cart_id", "cart.id", "ink");
const ITEMS = field("items_length", "items.length", "ember", "int");
const USER_ID = field("user_id", "user.id", "ink");
const PROVIDER = field("provider", "provider", "amber");
const ERR_CODE = field("err_code", "err.code", "amber");

const CART_UPDATED = statement("cart.updated", "src/cart/cart.ts", 88, ["cart ", CART_ID, " now has ", ITEMS, " items"]);
const SIGNED_IN = statement("user.signed_in", "src/auth/session.ts", 31, ["user ", USER_ID, " signed in via ", PROVIDER]);

export const RENAMED = [ORDER_ID, ITEMS, ERR_CODE];

export const ORDERS = [
  { order_id: "ord_8f2a91", cents: 1299, ms: 318 },
  { order_id: "ord_3c07de", cents: 4500, ms: 402 },
  { order_id: "ord_b91f40", cents: 899, ms: 287 },
  { order_id: "ord_77ac13", cents: 12000, ms: 596 },
  { order_id: "ord_e4d902", cents: 2350, ms: 344 },
] as const satisfies readonly ValuesOf<typeof ORDER_PAID>[];

export const FIRST_ORDER: ValuesOf<typeof ORDER_PAID> = { order_id: "ord_0a6b5f", cents: 2400, ms: 341 };

export const TAIL = [
  logLine("15:02:07.412", ORDER_PAID, ORDERS[0]),
  logLine("15:02:07.398", CART_UPDATED, { cart_id: "crt_19ad", items_length: 3 }),
  logLine("15:02:07.371", ORDER_PAID, ORDERS[1]),
  logLine("15:02:07.355", SIGNED_IN, { user_id: "usr_7c21", provider: "github" }),
  logLine("15:02:07.340", ORDER_PAID, ORDERS[2]),
  logLine("15:02:07.322", CART_UPDATED, { cart_id: "crt_88e0", items_length: 1 }),
  logLine("15:02:07.301", ORDER_PAID, ORDERS[3]),
] as const;

export const LINES_PER_MINUTE = 4812;

// One shape, however many lines it has: the lines one statement wrote, and the stored lines code parsed again.
export const SHAPE_LINES = 1_204_311;
export const REPARSE = { days: 30, linesPerDay: [41, 44, 38, 46, 43, 31, 29, 45, 47, 42, 44, 33, 30, 48, 46, 43, 49, 45, 34, 32, 47, 50, 46, 48, 51, 36, 33, 49, 52, 50] };

const ORDERS_THIS_HOUR = 1094;
const P95_BEFORE = 384;
// The p95 of ms now: the hero tile, the chat's chart and headline and the Slack alert all show it.
const P95_NOW = 612;

export const HOURLY = {
  from: "02:00",
  to: "15:00",
  orders: [612, 688, 655, 742, 718, 806, 779, 868, 841, 932, 905, 1012, 984, ORDERS_THIS_HOUR],
  cents: [
    1909440, 2122480, 2069800, 2298716, 2255956, 2475226, 2440607, 2698612, 2655037, 2881744, 2829030, 3185776, 3031704, 3409998,
  ],
  p95: [388, 379, 392, 384, 381, 395, 386, 379, 390, 383, 388, 594, 604, P95_NOW],
};

const sum = (values: readonly number[]) => values.reduce((a, b) => a + b, 0);

export const DASHBOARD = {
  name: "Checkout",
  pages: ["Checkout", "Refunds", "Search"],
  range: `Last ${HOURLY.orders.length} hours`,
  items: { orders: "Orders", revenue: "Revenue", p95: "p95 duration", revenueByHour: "Revenue by hour", latest: "Latest orders" },
  count: sum(HOURLY.orders),
  dollars: Math.round(sum(HOURLY.cents) / 100),
  p95: P95_NOW,
  // The same measures over the period before, for each tile's change.
  previous: { count: 10_652, dollars: 320_418, p95: P95_BEFORE },
};

// A template in the registry, as plans 05 and 10 have it. The index makes each call site a dormant template,
// with no spec and no event type. At onboarding an eager run stages a spec, under a proposed event name, for
// each call site whose fields look worth charting. A template's first lines publish its spec.
export type RegistryEntry =
  | { readonly spec: "none"; readonly statement: CallSite }
  | { readonly spec: "staged"; readonly statement: Statement }
  | { readonly spec: "published"; readonly statement: Statement; readonly perHour: number };

export const REGISTRY: readonly RegistryEntry[] = [
  { spec: "published", statement: ORDER_PAID, perHour: ORDERS_THIS_HOUR },
  { spec: "published", statement: statement("refund.issued", "src/orders/refund.ts", 22, ["refund ", field("refund_id", "refund.id", "ink"), " for ", ORDER_ID, ": ", field("reason", "reason", "amber")]), perHour: 41 },
  { spec: "published", statement: CART_UPDATED, perHour: 9640 },
  { spec: "published", statement: SIGNED_IN, perHour: 2110 },
  // An id field puts a call site in the eager set; hits and ms do not.
  { spec: "staged", statement: statement("charge.failed", "src/payments/charge.ts", 57, ["charge ", field("charge_id", "charge.id", "ink"), " failed: ", ERR_CODE]) },
  { spec: "none", statement: callSite("src/search/query.ts", 19, ["search returned ", field("hits", "hits", "ember", "int"), " hits in ", MS, "ms"]) },
];

export const FIRST_DASHBOARD = { need: { types: 3, events: 200 }, had: { types: 3, events: 236 } };

export const CHANGELOG = {
  built: "Thu 09:12",
  added: { at: "Thu 11:40", event: "refund.issued", field: "reason" },
  repaired: { at: "Fri 13:20", release: "2.3.0", from: "duration_ms", minutes: 3 },
  reviewed: { at: "Mon 08:00", days: 7 },
};

const clock = (minutes: number) => `${String(Math.floor(minutes / 60)).padStart(2, "0")}:${String(minutes % 60).padStart(2, "0")}`;

const SLOW_P95 = [386, 379, 391, 384, 388, P95_BEFORE, P95_NOW, 598, 607, 601, 596, 609, P95_NOW];
const SLOW_FROM = 12 * 60;
const SLOW_STEP = 15;
const RELEASED = SLOW_P95.indexOf(P95_NOW);

export const SLOWDOWN = {
  release: "2.4.0",
  from: clock(SLOW_FROM),
  to: clock(SLOW_FROM + SLOW_STEP * (SLOW_P95.length - 1)),
  at: clock(SLOW_FROM + SLOW_STEP * RELEASED),
  released: RELEASED,
  p95: SLOW_P95,
  before: P95_BEFORE,
  now: P95_NOW,
};

export const CHAT = {
  question: "Why did checkout get slower this afternoon?",
  queries: [`p95(${MS.name}) of ${ORDER_PAID.event} every ${SLOW_STEP}m since ${SLOWDOWN.from}`, `releases since ${SLOWDOWN.from}`],
};

export const SLOW_ALERT = { name: "Slow checkout", channel: "#checkout-alerts", above: 500, minutes: 5 };

export const DRIFT_PR = {
  number: 412,
  title: "Drop latency from the paid log",
  branch: "checkout-log",
  commits: 1,
  files: [ORDER_PAID.file],
  removed: MS,
  after: { ...ORDER_PAID, segments: ORDER_PAID.segments.slice(0, 4) } satisfies Statement,
  // The team's own CI workflow. Its drift job runs the dipper CLI, which reports the finding.
  workflow: "ci",
  command: "dipper drift",
  finding: "field_removed",
  checks: [
    { job: "drift", passed: false },
    { job: "build", passed: true },
    { job: "test", passed: true },
  ],
};

// The CLI's export: every published spec as YAML, plus generated types, written into the repo. A template's
// first lines publish its spec, so each template sending lines has one.
export const PULL = { command: "dipper pull", specs: REPO.sending, dir: "log-schemas", ts: "events.d.ts", swift: "Events.swift" };

export const USAGE = { label: "Storefront, this month", gbPerDay: [1.4, 1.6, 1.5, 1.7, 1.2, 1.1, 1.8, 1.9, 1.7, 1.8, 1.6, 1.3, 1.2, 2.0, 2.1, 1.9, 2.2, 2.0, 1.5, 1.4, 2.3, 2.4, 2.2] };
