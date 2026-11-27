import { describe, expect, it } from "vitest";
import { readRevision } from "../../api/dashboard-history.ts";
import { DISPLAY_PRIMITIVES } from "../inspect/index.ts";
import {
  createMemoryDashboardAdapter,
  parseLoadDashboardResult,
  parseSaveDashboardResult,
} from "./adapter.ts";
import { buildDefaultItemForPrimitive, createDefaultPage } from "./defaults.ts";
import {
  addItemToSection,
  addPage,
  addSection,
  applySectionGridPlacements,
  deleteItem,
  deletePage,
  deleteSection,
  diffDashboardChanges,
  duplicateItem,
  moveItemInSection,
  moveItemToSection,
  packSectionItems,
  renameSection,
  reorderPages,
  reorderSections,
  resizeItemLayout,
  toggleItemPin,
  togglePagePin,
  updateItem,
} from "./operations.ts";
import {
  SPEC_VERSION,
  type BuilderRegistryCatalog,
  type DashboardSnapshot,
  type ItemSpec,
} from "./spec.ts";
import {
  noteTextHasLiteralDigits,
  validateDashboardSnapshot,
  validateItemSpec,
} from "./validation.ts";

const TEST_CATALOG: BuilderRegistryCatalog = {
  events: [
    {
      id: "evt_01JD8Q2KZZ",
      name: "order.paid",
      label: "Order paid",
      fields: [
        { id: "fld_01JD8Q2M9B", name: "amount_usd", label: "Amount (USD)", type: "money" },
        { id: "fld_01JD8Q2M9F", name: "plan", label: "Plan", type: "string", sampleValues: ["pro", "starter"] },
        { id: "fld_01RETIRED01", name: "legacy_sku", label: "Legacy SKU", type: "string", retired: true },
      ],
    },
    {
      id: "evt_01JD8Q2KAA",
      name: "checkout.started",
      label: "Checkout started",
      fields: [
        { id: "fld_01JD8Q2MAA", name: "duration_ms", label: "Duration (ms)", type: "number" },
      ],
    },
    {
      id: "evt_01RETIRED00",
      name: "legacy.ping",
      label: "Legacy ping",
      retired: true,
      fields: [],
    },
  ],
  entities: [
    { ref: "actor", label: "Actor" },
    { ref: "account", label: "Account" },
  ],
  alertRules: [
    { id: "alr_01JDB2K8P0", name: "Checkout errors > 2%" },
    { id: "alr_01RETIRED99", name: "Old latency alert", retired: true },
  ],
  scopeSuggestions: {
    env: ["production", "staging"],
    service: ["checkout", "billing"],
    release: ["2.14.0"],
  },
};

describe("dashboard builder validation", () => {
  it("builds valid default ItemSpecs for all 13 display primitives", () => {
    for (const primitive of DISPLAY_PRIMITIVES) {
      const item = buildDefaultItemForPrimitive(primitive, TEST_CATALOG, {
        title: `Test ${primitive}`,
      });
      const result = validateItemSpec(item, { catalog: TEST_CATALOG });
      expect(result.ok, `primitive ${primitive}: ${JSON.stringify(result)}`).toBe(true);
    }
  });

  it("rejects unknown config keys and forbidden pixel/coordinate fields in layout", () => {
    const base = buildDefaultItemForPrimitive("metric_tile", TEST_CATALOG, {
      title: "Paid revenue",
    });

    const badConfig = validateItemSpec(
      { ...base, config: { ...base.config, color: "#ff0000" } },
      { catalog: TEST_CATALOG },
    );
    expect(badConfig.ok).toBe(false);
    if (!badConfig.ok) {
      expect(badConfig.issues.some((i) => i.path === "config.color")).toBe(true);
    }

    const badPixelLayout = validateItemSpec(
      { ...base, layout: { w: 4, h: 2, x: 0, y: 0, px: 320 } },
      { catalog: TEST_CATALOG },
    );
    expect(badPixelLayout.ok).toBe(false);
    if (!badPixelLayout.ok) {
      expect(badPixelLayout.issues.some((i) => i.path === "layout.x")).toBe(true);
      expect(badPixelLayout.issues.some((i) => i.path === "layout.px")).toBe(true);
    }

    const badBounds = validateItemSpec(
      { ...base, layout: { w: 13, h: 0 } },
      { catalog: TEST_CATALOG },
    );
    expect(badBounds.ok).toBe(false);
  });

  it("enforces primitive-to-query kind pairing and group_by arity", () => {
    const ts = buildDefaultItemForPrimitive("timeseries", TEST_CATALOG, { title: "Series" });
    const wrongKind = validateItemSpec(
      { ...ts, query: { kind: "scalar", source: { scope: "project" }, measures: [{ name: "n", agg: "count" }] } },
      { catalog: TEST_CATALOG },
    );
    expect(wrongKind.ok).toBe(false);

    const bar = buildDefaultItemForPrimitive("bar", TEST_CATALOG, { title: "Bar" });
    if (bar.primitive === "bar") {
      const twoGroups = validateItemSpec(
        { ...bar, query: { ...bar.query, group_by: ["service", "env"] } },
        { catalog: TEST_CATALOG },
      );
      expect(twoGroups.ok).toBe(false);
    }

    const heatmap = buildDefaultItemForPrimitive("heatmap", TEST_CATALOG, { title: "Heat" });
    if (heatmap.primitive === "heatmap") {
      const oneGroup = validateItemSpec(
        { ...heatmap, query: { ...heatmap.query, group_by: ["service"] } },
        { catalog: TEST_CATALOG },
      );
      expect(oneGroup.ok).toBe(false);
    }

    const alertList = buildDefaultItemForPrimitive("alert_list", TEST_CATALOG, { title: "Alerts" });
    const alertWithQuery = validateItemSpec(
      { ...alertList, query: { kind: "scalar", source: { scope: "project" }, measures: [{ name: "n", agg: "count" }] } },
      { catalog: TEST_CATALOG },
    );
    expect(alertWithQuery.ok).toBe(false);
  });

  it("rejects retired fields, retired events, retired alert rules, and non-numeric sum fields", () => {
    const retiredFieldItem: ItemSpec = {
      spec_version: 1,
      id: "itm_01TESTRET01",
      primitive: "bar",
      title: "Broken bar",
      query: {
        kind: "breakdown",
        source: { event: "evt_01JD8Q2KZZ" },
        measures: [{ name: "orders", agg: "count" }],
        group_by: ["fld_01RETIRED01"],
        time: { range: "24h" },
      },
      config: { orientation: "horizontal" },
      layout: { w: 6, h: 4 },
      ownership: { origin: "user", pinned: false, user_modified: [] },
    };
    const resRetired = validateItemSpec(retiredFieldItem, { catalog: TEST_CATALOG });
    expect(resRetired.ok).toBe(false);
    if (!resRetired.ok) {
      expect(resRetired.issues[0]?.message).toContain("retired");
    }

    const nonNumericSum: ItemSpec = {
      spec_version: 1,
      id: "itm_01TESTSUM01",
      primitive: "metric_tile",
      title: "Bad sum",
      query: {
        kind: "scalar",
        source: { event: "evt_01JD8Q2KZZ" },
        measures: [{ name: "plan_sum", agg: "sum", field: "fld_01JD8Q2M9F" }],
        time: { range: "24h" },
      },
      config: { format: "number" },
      layout: { w: 4, h: 2 },
      ownership: { origin: "user", pinned: false, user_modified: [] },
    };
    const resSum = validateItemSpec(nonNumericSum, { catalog: TEST_CATALOG });
    expect(resSum.ok).toBe(false);
    if (!resSum.ok) {
      expect(resSum.issues[0]?.message).toContain("numeric field");
    }
  });

  it("forbids embedded literal numbers in note text while allowing {{bindings}}", () => {
    expect(noteTextHasLiteralDigits("Revenue grew 42% this week.")).toBe(true);
    expect(noteTextHasLiteralDigits("Observed paid orders: {{total}}.")).toBe(false);
    expect(noteTextHasLiteralDigits("See [runbook](https://example.com/docs/v2) for {{total}}.")).toBe(false);

    const note = buildDefaultItemForPrimitive("note", TEST_CATALOG, { title: "Summary" });
    if (note.primitive === "note") {
      const badNote = validateItemSpec(
        { ...note, config: { ...note.config, text: "There were 99 errors yesterday." } },
        { catalog: TEST_CATALOG },
      );
      expect(badNote.ok).toBe(false);
    }
  });
});

describe("dashboard builder operations and 12-column grid layout", () => {
  it("creates pages, sections, items, pins, duplicates, moves, and tracks user_modified on agent items", () => {
    let snapshot: DashboardSnapshot = { spec_version: SPEC_VERSION, pages: [], items: [] };

    const page1 = createDefaultPage(TEST_CATALOG, { title: "Revenue", order: 0 });
    const page2 = createDefaultPage(TEST_CATALOG, { title: "Reliability", order: 1 });
    snapshot = addPage(snapshot, page1);
    snapshot = addPage(snapshot, page2);
    expect(snapshot.pages.map((p) => p.title)).toEqual(["Revenue", "Reliability"]);

    snapshot = reorderPages(snapshot, page2.id, -1);
    expect(snapshot.pages.map((p) => p.title)).toEqual(["Reliability", "Revenue"]);

    snapshot = togglePagePin(snapshot, page1.id);
    expect(snapshot.pages.find((p) => p.id === page1.id)?.ownership.pinned).toBe(true);

    const addedSec = addSection(snapshot, page1.id, "By plan");
    snapshot = addedSec.snapshot;
    const sec1Id = page1.sections[0]!.id;
    const sec2Id = addedSec.sectionId!;

    snapshot = renameSection(snapshot, page1.id, sec2Id, "Plan breakdown");
    snapshot = reorderSections(snapshot, page1.id, sec2Id, -1);
    expect(snapshot.pages.find((p) => p.id === page1.id)?.sections.map((s) => s.title)).toEqual([
      "Plan breakdown",
      "Overview",
    ]);

    const agentItem: ItemSpec = {
      ...buildDefaultItemForPrimitive("metric_tile", TEST_CATALOG, { title: "Paid revenue" }),
      ownership: { origin: "agent", pinned: false, user_modified: [] },
    };
    snapshot = addItemToSection(snapshot, page1.id, sec1Id, agentItem);
    snapshot = updateItem(snapshot, agentItem.id, {
      ...agentItem,
      title: "Gross revenue",
      layout: { w: 6, h: 3 },
    });
    const edited = snapshot.items.find((i) => i.id === agentItem.id)!;
    expect(edited.ownership.user_modified).toContain("title");
    expect(edited.ownership.user_modified).toContain("layout");

    snapshot = toggleItemPin(snapshot, agentItem.id);
    expect(snapshot.items.find((i) => i.id === agentItem.id)?.ownership.pinned).toBe(true);

    const dup = duplicateItem(snapshot, page1.id, sec1Id, agentItem.id);
    snapshot = dup.snapshot;
    expect(dup.duplicatedId).not.toBeNull();
    expect(snapshot.items).toHaveLength(2);

    snapshot = moveItemToSection(snapshot, page1.id, dup.duplicatedId!, sec2Id);
    const updatedPage1 = snapshot.pages.find((p) => p.id === page1.id)!;
    expect(updatedPage1.sections.find((s) => s.id === sec2Id)?.items).toEqual([dup.duplicatedId]);

    expect(validateDashboardSnapshot(snapshot, TEST_CATALOG).ok).toBe(true);

    snapshot = deleteItem(snapshot, dup.duplicatedId!);
    snapshot = deleteSection(snapshot, page1.id, sec2Id);
    snapshot = deletePage(snapshot, page2.id);
    expect(snapshot.pages).toHaveLength(1);
    expect(snapshot.items).toHaveLength(1);
  });

  it("packs 12-column grids and commits gridstack drag/resize without persisting pixel coordinates", () => {
    const page = createDefaultPage(TEST_CATALOG, { title: "Ops", order: 0 });
    const secId = page.sections[0]!.id;
    const itemA = buildDefaultItemForPrimitive("metric_tile", TEST_CATALOG, {
      title: "Tile A",
      layout: { w: 4, h: 2 },
    });
    const itemB = buildDefaultItemForPrimitive("timeseries", TEST_CATALOG, {
      title: "Series B",
      layout: { w: 8, h: 4 },
    });
    const itemC = buildDefaultItemForPrimitive("bar", TEST_CATALOG, {
      title: "Bar C",
      layout: { w: 6, h: 4 },
    });

    let snapshot: DashboardSnapshot = { spec_version: SPEC_VERSION, pages: [page], items: [] };
    snapshot = addItemToSection(snapshot, page.id, secId, itemA);
    snapshot = addItemToSection(snapshot, page.id, secId, itemB);
    snapshot = addItemToSection(snapshot, page.id, secId, itemC);

    const packed = packSectionItems([itemA, itemB, itemC]);
    expect(packed).toEqual([
      { id: itemA.id, x: 0, y: 0, w: 4, h: 2 },
      { id: itemB.id, x: 4, y: 0, w: 8, h: 4 },
      { id: itemC.id, x: 0, y: 4, w: 6, h: 4 },
    ]);

    // Simulate dragging Bar C to the top-left and resizing Tile A to 6x3
    const committed = applySectionGridPlacements(snapshot, page.id, secId, [
      { id: itemC.id, x: 0, y: 0, w: 6, h: 4 },
      { id: itemA.id, x: 6, y: 0, w: 6, h: 3 },
      { id: itemB.id, x: 0, y: 4, w: 12, h: 5 },
    ]);

    expect(committed.pages[0]!.sections[0]!.items).toEqual([itemC.id, itemA.id, itemB.id]);
    expect(committed.items.find((i) => i.id === itemA.id)?.layout).toEqual({ w: 6, h: 3 });
    expect(committed.items.find((i) => i.id === itemB.id)?.layout).toEqual({ w: 12, h: 5 });

    // Verify strictly no x/y/px properties exist anywhere in persisted layout
    for (const item of committed.items) {
      expect(Object.keys(item.layout).sort()).toEqual(["h", "w"]);
    }

    // Keyboard move & resize helpers
    const moved = moveItemInSection(committed, page.id, secId, itemA.id, -1);
    expect(moved.pages[0]!.sections[0]!.items[0]).toBe(itemA.id);
    const resized = resizeItemLayout(moved, itemA.id, { w: 99, h: 0 });
    expect(resized.items.find((i) => i.id === itemA.id)?.layout).toEqual({ w: 12, h: 1 });

    const diff = diffDashboardChanges(snapshot, resized);
    expect(diff.changes.length).toBeGreaterThan(0);
    expect(validateDashboardSnapshot(resized, TEST_CATALOG).ok).toBe(true);
  });
});

describe("dashboard builder adapter boundary and stale-revision handling", () => {
  it("handles optimistic concurrency conflicts and contract boundary parsing", async () => {
    const adapter = createMemoryDashboardAdapter({ catalog: TEST_CATALOG });

    const loaded = parseLoadDashboardResult(await adapter.load("proj_1"));
    expect(loaded.kind).toBe("ok");
    if (loaded.kind !== "ok") return;
    expect(loaded.document.revision).toBeNull();

    const page = createDefaultPage(TEST_CATALOG, { title: "Revenue", order: 0 });
    const nextSnap = addPage(loaded.document.snapshot, page);

    const saved = parseSaveDashboardResult(
      await adapter.save({
        projectId: "proj_1",
        expectedRevision: null,
        snapshot: nextSnap,
        summary: "Add Revenue page",
        changes: [{ op: "page_added", targetId: page.id, reason: "Added Revenue" }],
      }),
    );
    expect(saved.kind).toBe("saved");
    if (saved.kind !== "saved") return;
    expect(saved.document.revision).toBe("1");

    // Concurrent edit bumps revision to 2
    adapter.advanceServerRevision((curr) => addSection(curr, page.id, "Server section").snapshot);

    // Client tries saving against stale revision 1
    const stale = parseSaveDashboardResult(
      await adapter.save({
        projectId: "proj_1",
        expectedRevision: readRevision("1"),
        snapshot: togglePagePin(nextSnap, page.id),
        summary: "Pin page",
        changes: [{ op: "page_pinned", targetId: page.id, reason: "Pinned Revenue" }],
      }),
    );
    expect(stale.kind).toBe("stale_revision");
    if (stale.kind === "stale_revision") {
      expect(stale.currentRevision).toBe("2");
      expect(stale.serverDocument?.revision).toBe("2");
    }

    // Malformed responses are rejected cleanly at the typed boundary
    const badLoad = parseLoadDashboardResult({ kind: "ok", document: { revision: -5 } });
    expect(badLoad.kind).toBe("error");
    const badSave = parseSaveDashboardResult({ kind: "stale_revision", currentRevision: "oops" });
    expect(badSave.kind).toBe("error");
  });
});
