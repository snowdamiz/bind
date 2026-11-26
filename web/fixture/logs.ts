import type { Duplex } from "node:stream";
import { closeFrame, textFrame } from "./socket.ts";

// The fixture's stand-in for bind.logs and the logs query kind. Its checks mirror lib/query/logs.mpl.

const I64_MAX = 9_223_372_036_854_775_807n;
const U64_MAX = 18_446_744_073_709_551_615n;
const NS_PER_MS = 1_000_000n;
const HOUR_NS = 3_600_000_000_000n;
const MAX_LIMIT = 200;
const MAX_FILTERS = 16;
const MAX_IN = 16;
const MAX_TEXT_BYTES = 256;
const BACKFILL_CHUNK = 500;
const TEXT_FIELDS = new Set(["env", "service", "release"]);
const COMPARISONS = new Set(["eq", "ne", "gt", "gte", "lt", "lte"]);
const BODY_KEYS = new Set(["kind", "from_ns", "until_ns", "text", "filters", "limit", "page_after"]);

// Above 2^53, so a client that reads them as numbers loses digits and collides keys.
const FIRST_SEQ = 18_446_744_073_700_000_000n;

export type StoredLine = {
  ts: bigint;
  seq: bigint;
  env: string;
  service: string;
  release: string;
  severity: number;
  template: bigint;
  event: bigint;
  body: string;
};

type Filter = { field: string; op: string; value: unknown };

export type LogsQuery = {
  fromNs: bigint;
  untilNs: bigint;
  text: string[] | null;
  filters: Filter[];
  limit: number;
  after: { ts: bigint; seq: bigint } | null;
};

export type QueryProblem = { message: string; fix: string };

type Subscriber = { socket: Duplex; query: LogsQuery; sent: number };

const nowNs = () => BigInt(Date.now()) * NS_PER_MS;

function decimal(raw: unknown, max: bigint): bigint | null {
  return typeof raw === "string" && /^(0|[1-9]\d{0,19})$/.test(raw) && BigInt(raw) <= max ? BigInt(raw) : null;
}

const bytes = (text: string) => Buffer.byteLength(text, "utf8");

function tokens(text: string): string[] {
  return text.toLowerCase().split(/[^a-z0-9\u0080-￿]+/).filter(Boolean);
}

function checkFilter(raw: unknown): Filter | string {
  if (typeof raw !== "object" || raw === null) return "a filter is not an object";
  const { field, op, value } = raw as Record<string, unknown>;
  if (typeof field !== "string" || typeof op !== "string") return "a filter needs a field and an op";
  if (TEXT_FIELDS.has(field)) {
    const text = (item: unknown) => typeof item === "string" && bytes(item) <= MAX_TEXT_BYTES;
    if (op === "in") return Array.isArray(value) && value.length > 0 && value.length <= MAX_IN && value.every(text) ? { field, op, value } : `${field} in needs 1 to 16 strings`;
    if (op === "contains" || COMPARISONS.has(op)) return text(value) ? { field, op, value } : `${field} ${op} needs a string of up to 256 bytes`;
    return `${field} has no op ${op}`;
  }
  if (field === "severity") {
    const level = (item: unknown) => Number.isInteger(item) && (item as number) >= 0 && (item as number) <= 255;
    if (op === "in") return Array.isArray(value) && value.length > 0 && value.length <= MAX_IN && value.every(level) ? { field, op, value } : "severity in needs 1 to 16 integers";
    if (COMPARISONS.has(op)) return level(value) ? { field, op, value } : `severity ${op} needs an integer from 0 to 255`;
    return `severity has no op ${op}`;
  }
  return `the logs kind cannot filter on ${field}`;
}

export function parseQuery(body: Record<string, unknown> | null, live: boolean): LogsQuery | QueryProblem {
  const problem = (message: string, fix = "Send the request the web app's logs client builds.") => ({ message, fix });
  if (!body || body.kind !== "logs") return problem('The body must be a logs query with kind "logs".');
  const extra = Object.keys(body).find((key) => !BODY_KEYS.has(key));
  if (extra) return problem(`The logs query has no field ${extra}.`);
  const fromNs = decimal(body.from_ns, I64_MAX);
  const untilNs = decimal(body.until_ns, I64_MAX);
  if (fromNs === null || untilNs === null) return problem("from_ns and until_ns must be decimal strings.");
  if (fromNs >= untilNs) return problem("The time range is empty.", "Send from_ns before until_ns.");
  let text: string[] | null = null;
  if (body.text !== undefined) {
    if (typeof body.text !== "string" || bytes(body.text) > MAX_TEXT_BYTES) return problem("The search must be a string of up to 256 bytes.");
    text = tokens(body.text);
  }
  const filters: Filter[] = [];
  if (body.filters !== undefined) {
    if (!Array.isArray(body.filters) || body.filters.length > MAX_FILTERS) return problem("A logs query takes up to 16 filters.", "Remove a filter.");
    for (const raw of body.filters) {
      const filter = checkFilter(raw);
      if (typeof filter === "string") return problem(`The filter is invalid: ${filter}.`);
      filters.push(filter);
    }
  }
  if (live && (body.limit !== undefined || body.page_after !== undefined)) return problem("A live subscription takes no limit or page_after.");
  const limit = body.limit === undefined ? 100 : body.limit;
  if (!Number.isInteger(limit) || (limit as number) < 1 || (limit as number) > MAX_LIMIT) return problem("limit must be an integer from 1 to 200.");
  let after: LogsQuery["after"] = null;
  if (body.page_after !== undefined) {
    const cursor = body.page_after as Record<string, unknown> | null;
    const ts = decimal(cursor?.ts_ns, I64_MAX);
    const seq = decimal(cursor?.rec_seq, U64_MAX);
    if (ts === null || seq === null) return problem("page_after must be { ts_ns, rec_seq } decimal strings.");
    if (ts < fromNs || ts >= untilNs) return problem("The cursor is outside the time range.", "Reuse the range the cursor came from.");
    after = { ts, seq };
  }
  return { fromNs, untilNs, text, filters, limit: limit as number, after };
}

function compare(value: string | number, op: string, target: unknown): boolean {
  switch (op) {
    case "eq":
      return value === target;
    case "ne":
      return value !== target;
    case "gt":
      return value > (target as string | number);
    case "gte":
      return value >= (target as string | number);
    case "lt":
      return value < (target as string | number);
    case "lte":
      return value <= (target as string | number);
    case "contains":
      return String(value).includes(String(target));
    case "in":
      return (target as unknown[]).includes(value);
    default:
      return false;
  }
}

function matches(line: StoredLine, query: LogsQuery): boolean {
  if (line.ts < query.fromNs || line.ts >= query.untilNs) return false;
  for (const filter of query.filters) {
    const value = filter.field === "severity" ? line.severity : line[filter.field as "env" | "service" | "release"];
    if (!compare(value, filter.op, filter.value)) return false;
  }
  if (query.text) {
    if (query.text.length === 0) return false;
    const have = new Set(tokens(line.body));
    if (!query.text.every((token) => have.has(token))) return false;
  }
  return true;
}

const older = (a: StoredLine, b: { ts: bigint; seq: bigint }) => a.ts < b.ts || (a.ts === b.ts && a.seq < b.seq);

function wire(line: StoredLine) {
  return {
    ts_ns: line.ts.toString(),
    rec_seq: line.seq.toString(),
    env: line.env,
    service: line.service,
    release: line.release,
    severity: line.severity,
    template_id: line.template.toString(),
    event_id: line.event.toString(),
    body: line.body,
  };
}

export type StreamPlan = { rate: number; seconds: number; tickMs: number; run: string };

export function createLogStore() {
  const lines = new Map<string, StoredLine[]>();
  const subscribers = new Map<string, Set<Subscriber>>();
  let nextSeq = FIRST_SEQ;

  function insert(projectId: string, batch: Omit<StoredLine, "seq">[]): StoredLine[] {
    const list = lines.get(projectId) ?? [];
    lines.set(projectId, list);
    const added = batch.map((line) => ({ ...line, seq: nextSeq++ }));
    for (const line of added) {
      let index = list.length;
      while (index > 0 && older(line, list[index - 1]!)) index--;
      list.splice(index, 0, line);
    }
    for (const subscriber of subscribers.get(projectId) ?? []) {
      const rows = added.filter((line) => matches(line, subscriber.query));
      if (rows.length === 0) continue;
      subscriber.socket.write(textFrame(JSON.stringify({ type: "logs", rows: rows.map(wire) })));
      subscriber.sent += rows.length;
    }
    return added;
  }

  return {
    seed(projectId: string, batch: Omit<StoredLine, "seq">[]) {
      insert(projectId, batch);
    },

    append(projectId: string, line: Omit<StoredLine, "seq" | "ts" | "template" | "event">) {
      insert(projectId, [{ ...line, ts: nowNs(), template: 0n, event: 0n }]);
    },

    query(projectId: string, query: LogsQuery) {
      const list = lines.get(projectId) ?? [];
      const rows: StoredLine[] = [];
      for (let i = list.length - 1; i >= 0 && rows.length <= query.limit; i--) {
        const line = list[i]!;
        if (query.after && !older(line, query.after)) continue;
        if (matches(line, query)) rows.push(line);
      }
      const page = rows.slice(0, query.limit);
      const last = page.at(-1);
      const next = rows.length > query.limit && last ? { ts_ns: last.ts.toString(), rec_seq: last.seq.toString() } : null;
      return { rows: page.map(wire), next_cursor: next };
    },

    subscribe(projectId: string, socket: Duplex, query: LogsQuery) {
      const subscriber: Subscriber = { socket, query, sent: 0 };
      const backfill = (lines.get(projectId) ?? []).filter((line) => matches(line, query));
      for (let i = 0; i < backfill.length; i += BACKFILL_CHUNK) {
        socket.write(textFrame(JSON.stringify({ type: "logs", rows: backfill.slice(i, i + BACKFILL_CHUNK).map(wire) })));
      }
      subscriber.sent += backfill.length;
      const set = subscribers.get(projectId) ?? new Set<Subscriber>();
      subscribers.set(projectId, set.add(subscriber));
      const forget = () => set.delete(subscriber);
      socket.on("close", forget);
      socket.on("error", forget);
    },

    refuse(socket: Duplex, problem: QueryProblem) {
      socket.end(closeFrame(1008, problem.message));
    },

    dropLive(projectId: string): number {
      const set = subscribers.get(projectId) ?? new Set<Subscriber>();
      const count = set.size;
      for (const subscriber of set) subscriber.socket.destroy();
      set.clear();
      return count;
    },

    // One socket message per tick carries every line due by then.
    stream(projectId: string, plan: StreamPlan): Promise<{ sent: number; delivered: number[] }> {
      const total = Math.round(plan.rate * plan.seconds);
      const started = performance.now();
      let sent = 0;
      return new Promise((resolve) => {
        const timer = setInterval(() => {
          const due = Math.min(total, Math.floor(((performance.now() - started) * plan.rate) / 1000));
          const batch: Omit<StoredLine, "seq">[] = [];
          const ts = nowNs();
          for (; sent < due; sent++) {
            batch.push({
              ts,
              env: "production",
              service: STREAM_SERVICES[sent % STREAM_SERVICES.length]!,
              release: "2026.11.26-1",
              severity: [9, 9, 9, 13, 17][sent % 5]!,
              template: 18_446_744_073_709_551_600n,
              event: 0n,
              body: `tail ${plan.run} line ${String(sent + 1).padStart(6, "0")} of ${total}`,
            });
          }
          if (batch.length > 0) insert(projectId, batch);
          if (sent >= total) {
            clearInterval(timer);
            resolve({ sent, delivered: [...(subscribers.get(projectId) ?? [])].map((s) => s.sent) });
          }
        }, plan.tickMs);
      });
    },
  };
}

export type LogStore = ReturnType<typeof createLogStore>;

export const STREAM_SERVICES = ["checkout", "search", "inventory"] as const;

function prng(seed: number) {
  let state = seed;
  return () => {
    state = (state + 0x6d2b79f5) | 0;
    let t = Math.imul(state ^ (state >>> 15), 1 | state);
    t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t;
    return ((t ^ (t >>> 14)) >>> 0) / 4_294_967_296;
  };
}

type Template = { id: bigint; service: string; severity: number; body: (n: number, r: () => number) => string };

const STOREFRONT_TEMPLATES: Template[] = [
  { id: 18_446_744_073_709_551_501n, service: "storefront-web", severity: 9, body: (n, r) => `GET /api/products/${1000 + (n % 400)} 200 in ${Math.floor(r() * 180) + 4}ms` },
  { id: 18_446_744_073_709_551_502n, service: "checkout", severity: 9, body: (n, r) => `order ord_${8000 + n} paid ${Math.floor(r() * 9000) + 500} in ${Math.floor(r() * 300) + 40}ms` },
  { id: 18_446_744_073_709_551_503n, service: "checkout", severity: 13, body: (n) => `payment retry for ord_${8000 + n}: gateway answered 503` },
  { id: 18_446_744_073_709_551_504n, service: "inventory", severity: 17, body: (_, r) => `inventory sync failed: timeout after ${Math.floor(r() * 4000) + 1000}ms` },
  { id: 18_446_744_073_709_551_505n, service: "search", severity: 5, body: (n) => `cache miss for query "boots size ${36 + (n % 12)}"` },
  { id: 18_446_744_073_709_551_506n, service: "storefront-web", severity: 9, body: (n) => JSON.stringify({ message: "cart updated", cart: `crt_${n}`, items: (n % 7) + 1 }) },
];

export const SEEDED_LOG_COUNTS = { prj_fx_storefront: 3000, prj_fx_ios: 400 } as const;

// One line no other seeded line shares, for search checks.
export const NEEDLE = { projectId: "prj_fx_storefront", body: "refund issued for ord_4242 by support after a duplicate charge" };

export function seedLogs(store: LogStore, start: bigint): void {
  const random = prng(42);
  const storefront: Omit<StoredLine, "seq">[] = [];
  const count = SEEDED_LOG_COUNTS.prj_fx_storefront;
  const step = (6n * HOUR_NS) / BigInt(count);
  let ts = start - 6n * HOUR_NS;
  for (let n = 0; n < count; n++) {
    // Every 25th line shares the previous timestamp, so paging must break ties on rec_seq.
    if (n % 25 !== 0) ts += (step * 3n) / 4n + BigInt(Math.floor((random() * Number(step)) / 2));
    const template = n === Math.floor(count * 0.9) ? null : STOREFRONT_TEMPLATES[Math.floor(random() * STOREFRONT_TEMPLATES.length)]!;
    storefront.push({
      ts,
      env: random() < 0.8 ? "production" : "staging",
      release: n < count / 2 ? "2026.11.20-1" : "2026.11.26-1",
      service: template?.service ?? "checkout",
      severity: template?.severity ?? 13,
      template: template?.id ?? 18_446_744_073_709_551_507n,
      event: template?.id === 18_446_744_073_709_551_502n ? 9_007_199_254_740_993n : 0n,
      body: template ? template.body(n, random) : NEEDLE.body,
    });
  }
  if (ts >= start) throw new Error("The seeded storefront lines must end before the fixture starts.");
  store.seed("prj_fx_storefront", storefront);

  const ios: Omit<StoredLine, "seq">[] = [];
  for (let n = 0; n < SEEDED_LOG_COUNTS.prj_fx_ios; n++) {
    ios.push({
      ts: start - HOUR_NS + BigInt(n) * 9_000_000_000n,
      env: "production",
      release: "4.2.0",
      service: "ios-app",
      severity: n % 10 === 0 ? 13 : 9,
      template: 18_446_744_073_709_551_520n,
      event: 0n,
      body: n % 10 === 0 ? `image cache full with ${512 + n} entries` : `screen viewed: ${["home", "search", "cart", "profile"][n % 4]}`,
    });
  }
  store.seed("prj_fx_ios", ios);
}
