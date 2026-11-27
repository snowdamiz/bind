const FORMATS = [
  "number", "integer", "percent", "ratio", "duration_ns", "duration_us", "duration_ms", "duration_s",
  "bytes", "rate_per_sec", "rate_per_min", "timestamp", "string", "boolean",
] as const;
export type NumberFormat = (typeof FORMATS)[number] | `currency_${Lowercase<string>}`;

const known: ReadonlySet<string> = new Set(FORMATS);
export function isNumberFormat(value: unknown): value is NumberFormat {
  return typeof value === "string" && (known.has(value) || /^currency_[a-z]{3}$/.test(value));
}

const decimal = new Intl.NumberFormat("en-US", { maximumFractionDigits: 2 });
const integer = new Intl.NumberFormat("en-US", { maximumFractionDigits: 0 });
const percent = new Intl.NumberFormat("en-US", { style: "percent", maximumFractionDigits: 2 });
const currencies = new Map<string, Intl.NumberFormat>();

export function formatNumber(value: number | bigint, format: NumberFormat = "number"): string {
  if (typeof value === "number" && !Number.isFinite(value)) return "—";
  switch (format) {
    case "number":
    case "ratio": return decimal.format(value);
    case "integer": return integer.format(value);
    case "percent": return percent.format(value);
    case "duration_ns": return decimal.format(value) + " ns";
    case "duration_us": return decimal.format(value) + " µs";
    case "duration_s": return decimal.format(value) + " s";
    case "duration_ms": return Math.abs(Number(value)) >= 1000
      ? decimal.format(Number(value) / 1000) + " s"
      : decimal.format(value) + " ms";
    case "bytes": {
      const units = ["B", "KiB", "MiB", "GiB", "TiB"];
      let scaled = Number(value);
      for (const unit of units) {
        if (Math.abs(scaled) < 1024 || unit === "TiB") return decimal.format(scaled) + " " + unit;
        scaled /= 1024;
      }
      return decimal.format(value) + " B";
    }
    case "rate_per_sec": return decimal.format(value) + "/s";
    case "rate_per_min": return decimal.format(value) + "/min";
    case "timestamp": return Math.abs(Number(value)) <= 8_640_000_000_000_000 ? new Date(Number(value)).toISOString() : "—";
    case "string": return String(value);
    case "boolean": return value === 0 || value === 0n ? "False" : "True";
    default: {
      if (!isNumberFormat(format)) return decimal.format(value);
      const code = format.slice("currency_".length).toUpperCase();
      let formatter = currencies.get(code);
      if (!formatter) {
        formatter = new Intl.NumberFormat("en-US", { style: "currency", currency: code });
        currencies.set(code, formatter);
      }
      return formatter.format(value);
    }
  }
}
