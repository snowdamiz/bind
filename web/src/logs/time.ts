const NS_PER_MS = 1_000_000n;
const NS_PER_S = 1_000_000_000n;
const MINUTE = 60n * NS_PER_S;
const HOUR = 60n * MINUTE;

export const INT64_MAX = 9_223_372_036_854_775_807n;

export const RANGE_PRESETS = [
  { id: "15m", label: "Last 15 minutes", span: 15n * MINUTE },
  { id: "1h", label: "Last hour", span: HOUR },
  { id: "6h", label: "Last 6 hours", span: 6n * HOUR },
  { id: "24h", label: "Last 24 hours", span: 24n * HOUR },
  { id: "7d", label: "Last 7 days", span: 7n * 24n * HOUR },
] as const;

export type RangePreset = (typeof RANGE_PRESETS)[number]["id"];
export const DEFAULT_PRESET: RangePreset = "1h";

export type TimeRange = { kind: "relative"; preset: RangePreset } | { kind: "absolute"; fromNs: bigint; untilNs: bigint };

export type Bounds = { fromNs: bigint; untilNs: bigint };

export function findPreset(id: string | undefined) {
  return RANGE_PRESETS.find((preset) => preset.id === id);
}

export function nowNs(): bigint {
  return BigInt(Date.now()) * NS_PER_MS;
}

export function resolveRange(range: TimeRange, now: bigint): Bounds {
  if (range.kind === "absolute") return { fromNs: range.fromNs, untilNs: range.untilNs };
  const preset = findPreset(range.preset) ?? RANGE_PRESETS[1];
  return { fromNs: now - preset.span, untilNs: now };
}

const RFC3339 = /^(\d{4}-\d{2}-\d{2})T(\d{2}:\d{2}:\d{2})(?:\.(\d{1,9}))?(Z|[+-]\d{2}:\d{2})$/;

export function parseInstant(text: string): bigint | null {
  const instant = parseSignedInstant(text);
  return instant !== null && instant >= 0n ? instant : null;
}

export function parseSignedInstant(text: string): bigint | null {
  const match = RFC3339.exec(text);
  if (!match) return null;
  const [, date, time, fraction = "", zone] = match;
  const ms = Date.parse(`${date}T${time}${zone}`);
  if (Number.isNaN(ms)) return null;
  const local = new Date(`${date}T${time}Z`);
  if (local.toISOString().slice(0, 19) !== `${date}T${time}`) return null;
  const ns = BigInt(ms) * NS_PER_MS + BigInt(fraction.padEnd(9, "0"));
  return ns >= -INT64_MAX - 1n && ns <= INT64_MAX ? ns : null;
}

export function formatInstant(ns: bigint): string {
  const remainder = (ns % NS_PER_S + NS_PER_S) % NS_PER_S;
  const seconds = (ns - remainder) / NS_PER_S;
  const fraction = remainder.toString().padStart(9, "0").replace(/0+$/, "");
  const base = new Date(Number(seconds) * 1000).toISOString().slice(0, 19);
  return `${base}${fraction ? `.${fraction}` : ""}Z`;
}

export function toDate(ns: bigint): Date {
  return new Date(Number(ns / NS_PER_MS));
}

export function nanosOfSecond(ns: bigint): string {
  return (ns % NS_PER_S).toString().padStart(9, "0");
}

const pad = (value: number) => String(value).padStart(2, "0");

export function toLocalInput(ns: bigint): string {
  const d = toDate(ns);
  return `${d.getFullYear()}-${pad(d.getMonth() + 1)}-${pad(d.getDate())}T${pad(d.getHours())}:${pad(d.getMinutes())}:${pad(d.getSeconds())}`;
}

export function fromLocalInput(text: string): bigint | null {
  if (!/^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}(:\d{2})?$/.test(text)) return null;
  const ms = new Date(text).getTime();
  return Number.isNaN(ms) || ms < 0 ? null : BigInt(ms) * NS_PER_MS;
}
