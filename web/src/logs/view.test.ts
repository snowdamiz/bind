import { describe, expect, it } from "vitest";
import { addFilter, decodeFilters, describeFilter, encodeFilters, minSeverity, withMinSeverity, type LogFilter } from "./filters.ts";
import { formatInstant, fromLocalInput, parseInstant, resolveRange, toLocalInput } from "./time.ts";
import { liveBody, pageBody, parseView, viewSearch, type LogView } from "./view.ts";

describe("time", () => {
  it("reads RFC 3339 times to the nanosecond and writes them back", () => {
    const ns = parseInstant("2026-11-26T15:20:01.123456789Z");
    expect(ns).toBe(1_795_706_401_123_456_789n);
    expect(formatInstant(ns!)).toBe("2026-11-26T15:20:01.123456789Z");
    expect(parseInstant("2026-11-26T16:20:01.5+01:00")).toBe(1_795_706_401_500_000_000n);
    expect(formatInstant(1_795_706_401_000_000_000n)).toBe("2026-11-26T15:20:01Z");
  });

  it("refuses times that are not RFC 3339 or not real dates", () => {
    expect(parseInstant("2026-11-26 15:20:01+00")).toBeNull();
    expect(parseInstant("2026-02-31T00:00:00Z")).toBeNull();
    expect(parseInstant("1969-12-31T23:59:59Z")).toBeNull();
  });

  it("resolves a relative range to a half-open window ending now", () => {
    const now = 1_795_706_401_000_000_000n;
    expect(resolveRange({ kind: "relative", preset: "15m" }, now)).toEqual({ fromNs: now - 900_000_000_000n, untilNs: now });
  });

  it("round-trips the local datetime input form", () => {
    const ns = 1_795_706_401_000_000_000n;
    expect(fromLocalInput(toLocalInput(ns))).toBe(ns);
    expect(fromLocalInput("not a time")).toBeNull();
  });
});

describe("filters", () => {
  it("joins two values for one field into an either-or filter", () => {
    let filters: LogFilter[] = [];
    filters = addFilter(filters, { field: "service", op: "eq", value: "checkout" });
    filters = addFilter(filters, { field: "service", op: "eq", value: "search" });
    filters = addFilter(filters, { field: "service", op: "eq", value: "search" });
    expect(filters).toEqual([{ field: "service", op: "in", value: ["checkout", "search"] }]);
    expect(describeFilter(filters[0]!)).toBe("Service is checkout or search");
  });

  it("round-trips through the URL, values with colons included", () => {
    const filters: LogFilter[] = [
      { field: "service", op: "in", value: ["a", "b:c"] },
      { field: "release", op: "contains", value: "2026:11" },
      { field: "severity", op: "gte", value: 13 },
    ];
    const encoded = encodeFilters(filters);
    expect(encoded).toEqual(["service:in:a", "service:in:b:c", "release:contains:2026:11", "severity:gte:13"]);
    expect(decodeFilters(encoded)).toEqual({ filters, ignored: [] });
  });

  it("reports entries it cannot read instead of applying them", () => {
    const decoded = decodeFilters(["template:eq:1", "service:exists:", "severity:gte:300", "env:eq:production"]);
    expect(decoded.filters).toEqual([{ field: "env", op: "eq", value: "production" }]);
    expect(decoded.ignored).toEqual(["template:eq:1", "service:exists:", "severity:gte:300"]);
  });

  it("keeps one minimum severity", () => {
    let filters = withMinSeverity([{ field: "env", op: "eq", value: "production" }], 13);
    filters = withMinSeverity(filters, 17);
    expect(minSeverity(filters)).toBe(17);
    expect(describeFilter(filters[1]!)).toBe("Severity is at least Error (17)");
    expect(withMinSeverity(filters, null)).toEqual([{ field: "env", op: "eq", value: "production" }]);
  });
});

describe("the log view", () => {
  const view: LogView = {
    range: { kind: "relative", preset: "6h" },
    text: "payment failed",
    filters: [{ field: "env", op: "eq", value: "production" }],
    live: true,
  };

  it("round-trips through the search params", () => {
    expect(viewSearch(view)).toEqual({ q: "payment failed", range: "6h", f: ["env:eq:production"], live: "1" });
    const search = { q: "payment failed", range: "6h", f: "env:eq:production", live: "1" };
    expect(parseView(search)).toEqual({ view, ignored: [] });
  });

  it("reads an absolute range and refuses live tail on it", () => {
    const parsed = parseView({ from: "2026-11-26T14:00:00Z", until: "2026-11-26T15:00:00Z", live: "1" });
    expect(parsed.view.range).toEqual({ kind: "absolute", fromNs: 1_795_701_600_000_000_000n, untilNs: 1_795_705_200_000_000_000n });
    expect(parsed.view.live).toBe(false);
    expect(parsed.ignored).toEqual(["live tail, which follows a relative time range"]);
  });

  it("writes decimal strings and omits empty parts", () => {
    const bounds = { fromNs: 1_795_701_600_000_000_000n, untilNs: 1_795_705_200_000_000_000n };
    expect(pageBody({ ...view, text: "  ", filters: [] }, bounds, null)).toEqual({
      kind: "logs",
      from_ns: "1795701600000000000",
      until_ns: "1795705200000000000",
      limit: 200,
    });
  });

  it("pages with the same bounds, and past them only for a cursor from a live line", () => {
    const bounds = { fromNs: 100n, untilNs: 200n };
    const inside = pageBody(view, bounds, { tsNs: 150n, recSeq: 18_446_744_073_709_551_615n });
    expect(inside).toMatchObject({ from_ns: "100", until_ns: "200", page_after: { ts_ns: "150", rec_seq: "18446744073709551615" } });
    expect(pageBody(view, bounds, { tsNs: 250n, recSeq: 1n })).toMatchObject({ from_ns: "100", until_ns: "251" });
  });

  it("subscribes live from the end of history with no end of its own", () => {
    expect(liveBody(view, 200n)).toEqual({
      kind: "logs",
      from_ns: "200",
      until_ns: "9223372036854775807",
      text: "payment failed",
      filters: [{ field: "env", op: "eq", value: "production" }],
    });
  });
});
