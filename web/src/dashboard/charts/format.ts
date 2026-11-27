export type NumberFormat = "number" | "currency_usd" | "percent" | "duration_ms" | "bytes";

const decimal = new Intl.NumberFormat("en-US", { maximumFractionDigits: 2 });
const usd = new Intl.NumberFormat("en-US", { style: "currency", currency: "USD" });
const percent = new Intl.NumberFormat("en-US", { style: "percent", maximumFractionDigits: 2 });

export function formatNumber(value: number, format: NumberFormat = "number"): string {
  if (!Number.isFinite(value)) return "—";
  switch (format) {
    case "number": return decimal.format(value);
    case "currency_usd": return usd.format(value);
    case "percent": return percent.format(value);
    case "duration_ms": return Math.abs(value) >= 1000
      ? decimal.format(value / 1000) + " s"
      : decimal.format(value) + " ms";
    case "bytes": {
      const units = ["B", "KiB", "MiB", "GiB", "TiB"];
      let scaled = value;
      for (const unit of units) {
        if (Math.abs(scaled) < 1024 || unit === "TiB") return decimal.format(scaled) + " " + unit;
        scaled /= 1024;
      }
      return decimal.format(value) + " B";
    }
  }
}
