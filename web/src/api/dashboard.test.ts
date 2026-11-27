import { afterEach, expect, it, vi } from "vitest";
import { fetchDashboardQuery } from "./dashboard.ts";

afterEach(() => vi.unstubAllGlobals());

it("reports an invalid response when drill-down bounds are malformed", async () => {
  vi.stubGlobal("fetch", vi.fn(async () => new Response(JSON.stringify({
    rows: [], row_count: 0, measures: ["count"], group_by: ["env"], queried_at_ms: 0,
    window: { from_ns: "invalid", until_ns: "1795737600000000000" },
  }))));
  await expect(fetchDashboardQuery({
    project: "42", csrfToken: "fixture", signal: new AbortController().signal,
    query: { kind: "breakdown", source: { event: "evt_Checkout" }, group_by: ["env"],
      time: { range: "24h" }, measures: [{ name: "count", agg: "count" }] },
  })).rejects.toMatchObject({ name: "ApiFailure", reason: { kind: "contract" } });
});
