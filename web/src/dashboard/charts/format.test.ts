import { describe, expect, it } from "vitest";
import { formatNumber } from "./format";

describe("chart number formats", () => {
  it("formats counts and currency with grouping", () => {
    expect(formatNumber(1234.567)).toBe("1,234.57");
    expect(formatNumber(1234.5, "currency_usd")).toBe("$1,234.50");
    expect(formatNumber(1234.567, "integer")).toBe("1,235");
    expect(formatNumber(1234.5, "currency_eur")).toBe("€1,234.50");
  });
  it("formats fractional percentages and signed milliseconds", () => {
    expect(formatNumber(0.125, "percent")).toBe("12.5%");
    expect(formatNumber(250, "duration_ms")).toBe("250 ms");
    expect(formatNumber(-1500, "duration_ms")).toBe("-1.5 s");
  });
  it("formats binary bytes and missing numeric values", () => {
    expect(formatNumber(1023, "bytes")).toBe("1,023 B");
    expect(formatNumber(1536, "bytes")).toBe("1.5 KiB");
    expect(formatNumber(Infinity)).toBe("—");
    expect(formatNumber(NaN)).toBe("—");
  });
});
