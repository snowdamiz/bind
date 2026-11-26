import { describe, expect, it } from "vitest";
import type { Template, TemplateId } from "../api/registry.ts";
import { skeletonText, sortTemplates, totalRecords } from "./templates.ts";

function template(id: string, activity: Template["activity"]): Template {
  return {
    id: id as TemplateId,
    status: "active",
    eventType: { id: "evt_1", name: "order.paid" },
    source: { kind: "mined" },
    matchKind: "text",
    skeleton: [{ lit: id }],
    activity,
  };
}

const seen = (records: bigint, lastSeen: string) => ({ kind: "seen" as const, records, firstSeen: new Date("2026-11-01T00:00:00Z"), lastSeen: new Date(lastSeen) });

describe("sortTemplates", () => {
  it("puts the most records first, then the latest seen, then templates never seen, with IDs breaking ties", () => {
    const list = [
      template("tpl_never_b", { kind: "never_seen" }),
      template("tpl_few", seen(3n, "2026-11-26T00:00:00Z")),
      template("tpl_never_a", { kind: "never_seen" }),
      template("tpl_tie_old", seen(9_007_199_254_740_993n, "2026-11-20T00:00:00Z")),
      template("tpl_tie_new", seen(9_007_199_254_740_993n, "2026-11-25T00:00:00Z")),
      template("tpl_tie_same_b", seen(5n, "2026-11-25T00:00:00Z")),
      template("tpl_tie_same_a", seen(5n, "2026-11-25T00:00:00Z")),
    ];
    expect(sortTemplates(list).map((t) => t.id)).toEqual([
      "tpl_tie_new",
      "tpl_tie_old",
      "tpl_tie_same_a",
      "tpl_tie_same_b",
      "tpl_few",
      "tpl_never_a",
      "tpl_never_b",
    ]);
  });
});

describe("totalRecords", () => {
  it("adds counts past 2^53 exactly and counts never-seen templates as zero", () => {
    const list = [template("tpl_a", seen(9_007_199_254_740_993n, "2026-11-25T00:00:00Z")), template("tpl_b", seen(2n, "2026-11-25T00:00:00Z")), template("tpl_c", { kind: "never_seen" })];
    expect(totalRecords(list)).toBe(9_007_199_254_740_995n);
  });
});

describe("skeletonText", () => {
  it("writes each hole as its name in braces", () => {
    expect(skeletonText([{ lit: "order " }, { hole: "order_id", class: "word" }, { lit: " paid in " }, { hole: "ms", class: "int" }, { lit: "ms" }])).toBe("order {order_id} paid in {ms}ms");
  });
});
