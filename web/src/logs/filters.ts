import { SEVERITY_BANDS, severityBand } from "../lib/severity.ts";

export const TEXT_FIELDS = ["service", "env", "release"] as const;
export type TextField = (typeof TEXT_FIELDS)[number];
export type LogField = TextField | "severity";

const COMPARISONS = ["eq", "ne", "gt", "gte", "lt", "lte"] as const;
type Comparison = (typeof COMPARISONS)[number];
type TextOp = Comparison | "contains";

// Section 7 filters, limited to the fields and operators the logs kind compiles (lib/query/logs.mpl).
export type LogFilter =
  | { field: TextField; op: TextOp; value: string }
  | { field: TextField; op: "in"; value: string[] }
  | { field: "severity"; op: Comparison; value: number }
  | { field: "severity"; op: "in"; value: number[] };

export const MAX_FILTERS = 16;
export const MAX_IN_VALUES = 16;
export const MAX_TEXT_BYTES = 256;

export const FIELD_LABELS: Record<LogField, string> = {
  service: "Service",
  env: "Environment",
  release: "Release",
  severity: "Severity",
};

const OP_LABELS: Record<LogFilter["op"], string> = {
  eq: "is",
  ne: "is not",
  gt: "is above",
  gte: "is at least",
  lt: "is below",
  lte: "is at most",
  contains: "contains",
  in: "is",
};

export const PICKER_OPS = [
  { op: "eq", label: "is" },
  { op: "ne", label: "is not" },
  { op: "contains", label: "contains" },
] as const satisfies readonly { op: TextOp; label: string }[];

export type PickerOp = (typeof PICKER_OPS)[number]["op"];

const encoder = new TextEncoder();

export function textProblem(value: string): string | null {
  if (encoder.encode(value).length > MAX_TEXT_BYTES) return `Keep it to ${MAX_TEXT_BYTES} bytes or fewer.`;
  return null;
}

function isTextField(field: string): field is TextField {
  return (TEXT_FIELDS as readonly string[]).includes(field);
}

function isComparison(op: string): op is Comparison {
  return (COMPARISONS as readonly string[]).includes(op);
}

function parseSeverity(text: string): number | null {
  if (!/^\d{1,3}$/.test(text)) return null;
  const value = Number(text);
  return value <= 255 ? value : null;
}

type Decoded = { filters: LogFilter[]; ignored: string[] };

export function decodeFilters(entries: readonly string[]): Decoded {
  let filters: LogFilter[] = [];
  const ignored: string[] = [];
  for (const entry of entries) {
    const [field = "", op = "", ...rest] = entry.split(":");
    const filter = decodeOne(field, op, rest.join(":"));
    const next = filter ? appendDecoded(filters, filter) : null;
    if (next) filters = next;
    else ignored.push(entry);
  }
  return { filters, ignored };
}

function decodeOne(field: string, op: string, value: string): LogFilter | null {
  if (isTextField(field)) {
    if (textProblem(value)) return null;
    if (op === "in") return { field, op, value: [value] };
    if (op === "contains" || isComparison(op)) return { field, op, value };
    return null;
  }
  if (field === "severity") {
    const number = parseSeverity(value);
    if (number === null) return null;
    if (op === "in") return { field, op, value: [number] };
    if (isComparison(op)) return { field, op, value: number };
  }
  return null;
}

// A link carries an "in" filter as one f entry per value, so entries for the same field join one filter.
function appendDecoded(filters: LogFilter[], filter: LogFilter): LogFilter[] | null {
  const index = filter.op === "in" ? filters.findIndex((f) => f.field === filter.field && f.op === "in") : -1;
  const existing = filters[index];
  if (filter.op === "in" && existing?.op === "in") {
    const values: (string | number)[] = [...existing.value];
    const value = filter.value[0]!;
    if (values.includes(value)) return filters;
    if (values.length >= MAX_IN_VALUES) return null;
    const next = [...filters];
    next[index] = { ...existing, value: [...values, value] } as LogFilter;
    return next;
  }
  return filters.length < MAX_FILTERS ? [...filters, filter] : null;
}

export function encodeFilters(filters: readonly LogFilter[]): string[] {
  return filters.flatMap((f) => (f.op === "in" ? f.value.map((value) => `${f.field}:in:${value}`) : [`${f.field}:${f.op}:${f.value}`]));
}

function sameFilter(a: LogFilter, b: LogFilter): boolean {
  return a.field === b.field && a.op === b.op && JSON.stringify(a.value) === JSON.stringify(b.value);
}

// "service is a" then "service is b" means either one, so the two merge into one "in" filter.
export function addFilter(filters: readonly LogFilter[], filter: LogFilter): LogFilter[] {
  if (filters.some((f) => sameFilter(f, filter))) return [...filters];
  if (filter.op === "eq" && filter.field !== "severity") {
    const index = filters.findIndex((f) => f.field === filter.field && (f.op === "eq" || f.op === "in"));
    const existing = filters[index];
    if (existing && existing.field !== "severity" && (existing.op === "eq" || existing.op === "in")) {
      const values = existing.op === "eq" ? [existing.value] : existing.value;
      if (values.includes(filter.value)) return [...filters];
      if (values.length >= MAX_IN_VALUES) return [...filters];
      const next = [...filters];
      next[index] = { field: filter.field, op: "in", value: [...values, filter.value] };
      return next;
    }
  }
  return filters.length >= MAX_FILTERS ? [...filters] : [...filters, filter];
}

export function removeFilter(filters: readonly LogFilter[], index: number): LogFilter[] {
  return filters.filter((_, i) => i !== index);
}

export function minSeverity(filters: readonly LogFilter[]): number | null {
  const filter = filters.find((f) => f.field === "severity" && f.op === "gte");
  return filter && filter.field === "severity" && filter.op === "gte" ? filter.value : null;
}

export function withMinSeverity(filters: readonly LogFilter[], min: number | null): LogFilter[] {
  const rest = filters.filter((f) => !(f.field === "severity" && f.op === "gte"));
  return min === null ? rest : [...rest, { field: "severity", op: "gte", value: min }];
}

export const MIN_SEVERITY_CHOICES = SEVERITY_BANDS.filter((band) => band.from > 1).map((band) => ({
  value: band.from,
  label: band.slug === "fatal" ? "Fatal only" : `${band.label} and above`,
}));

function describeValue(field: LogField, value: string | number): string {
  if (field !== "severity") return value === "" ? "empty" : String(value);
  const band = severityBand(Number(value));
  return `${band.label} (${value})`;
}

export function describeFilter(filter: LogFilter): string {
  const field = FIELD_LABELS[filter.field];
  if (filter.op === "in") {
    const values = (filter.value as (string | number)[]).map((value) => describeValue(filter.field, value));
    return `${field} is ${values.join(" or ")}`;
  }
  return `${field} ${OP_LABELS[filter.op]} ${describeValue(filter.field, filter.value)}`;
}
