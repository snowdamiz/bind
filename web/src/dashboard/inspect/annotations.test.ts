import { describe, expect, it } from "vitest";
import {
  MAX_CHART_ANNOTATIONS,
  adaptTimeSeriesData,
  buildAnnotationChartMarks,
  prepareAnnotations,
  safeAnnotationHref,
  toTimeSeriesAnnotations,
  type DashboardAnnotation,
} from "./annotations.ts";

describe("prepareAnnotations and timeseries adapter", () => {
  const baseFixtures: DashboardAnnotation[] = [
    {
      id: "dep_1",
      kind: "deploys",
      timestamp: "2026-11-26T10:00:00Z",
      release: "v2.14.0",
      service: "checkout",
      commitSha: "a1b2c3d4",
      commitUrl: "https://github.com/acme/storefront/commit/a1b2c3d4",
      origin: "deployment_status",
    },
    {
      // Duplicate deploy for the same service + commit within 10 minutes (loader first-record).
      id: "dep_1_dup",
      kind: "deploys",
      timestamp: "2026-11-26T10:04:30Z",
      release: "v2.14.0",
      service: "checkout",
      commitSha: "A1B2C3D4",
      commitUrl: "https://github.com/acme/storefront/commit/a1b2c3d4",
      origin: "first_release_record",
    },
    {
      // Same service + commit after > 10 minutes stays distinct.
      id: "dep_2",
      kind: "deploys",
      timestamp: "2026-11-26T10:20:00Z",
      release: "v2.14.0-redeploy",
      service: "checkout",
      commitSha: "a1b2c3d4",
      origin: "push",
    },
    {
      id: "inc_matching",
      kind: "alerts",
      openedAt: "2026-11-26T11:00:00Z",
      resolvedAt: "2026-11-26T11:25:00Z",
      ruleId: "alr_01JDB2K8P0",
      ruleName: "Checkout error rate high",
      severity: "critical",
      eventTypes: ["evt_order_paid"],
      incidentUrl: "/acme/storefront/alerts/incidents/inc_01",
    },
    {
      id: "inc_project_wide",
      kind: "alerts",
      openedAt: "2026-11-26T12:00:00Z",
      resolvedAt: null,
      ruleId: "alr_01JDB2K8P1",
      ruleName: "Ingestion lag elevated",
      severity: "warning",
      projectWide: true,
      incidentUrl: "/acme/storefront/alerts/incidents/inc_02",
    },
    {
      // Unrelated event type — should be filtered out when itemEventTypes is ["evt_order_paid"].
      id: "inc_other_event",
      kind: "alerts",
      openedAt: "2026-11-26T12:10:00Z",
      resolvedAt: "2026-11-26T12:20:00Z",
      ruleId: "alr_01JDB2K8P2",
      ruleName: "Search timeout spike",
      severity: "warning",
      eventTypes: ["evt_search_query"],
    },
    {
      // Test incident — must NEVER appear.
      id: "inc_test",
      kind: "alerts",
      openedAt: "2026-11-26T12:30:00Z",
      resolvedAt: "2026-11-26T12:35:00Z",
      ruleId: "alr_01JDB2K8P0",
      ruleName: "Test firing",
      severity: "critical",
      eventTypes: ["evt_order_paid"],
      isTest: true,
    },
    {
      id: "prs_1",
      kind: "parser_changes",
      timestamp: "2026-11-26T13:00:00Z",
      specVersion: 4,
      templateId: "tpl_01JD8Q2M4K",
      eventTypes: ["evt_order_paid"],
      summary: "Extract currency field",
      diffUrl: "/acme/storefront/registry/templates/tpl_01JD8Q2M4K?diff=3..4",
    },
    {
      id: "prs_unrelated",
      kind: "parser_changes",
      timestamp: "2026-11-26T13:05:00Z",
      specVersion: 2,
      eventTypes: ["evt_search_query"],
      summary: "Add facet count",
    },
  ];

  it("filters test incidents, filters by item event types, and deduplicates deploys within 10 minutes", () => {
    const prepared = prepareAnnotations(baseFixtures, {
      enabledSources: ["deploys", "alerts", "parser_changes"],
      itemEventTypes: ["evt_order_paid"],
    });

    expect(prepared.excludedTestIncidents).toBe(1);
    expect(prepared.deduplicatedDeploys).toBe(1);
    expect(prepared.collapsedCount).toBe(0);
    expect(prepared.visible.map((a) => a.id)).toEqual([
      "dep_1",
      "dep_2",
      "inc_matching",
      "inc_project_wide",
      "prs_1",
    ]);

    const matchingAlert = prepared.visible.find((a) => a.id === "inc_matching");
    expect(matchingAlert?.kind).toBe("alerts");
    if (matchingAlert?.kind === "alerts") {
      expect(matchingAlert.ongoing).toBe(false);
      expect(matchingAlert.resolvedAtMs).toBe(Date.parse("2026-11-26T11:25:00Z"));
    }

    const ongoingAlert = prepared.visible.find((a) => a.id === "inc_project_wide");
    expect(ongoingAlert?.kind).toBe("alerts");
    if (ongoingAlert?.kind === "alerts") {
      expect(ongoingAlert.ongoing).toBe(true);
      expect(ongoingAlert.resolvedAtMs).toBeNull();
    }
  });

  it("caps visible annotations at 50 and collapses overflow into per-kind counts", () => {
    const startMs = Date.parse("2026-11-26T00:00:00Z");
    const dense: DashboardAnnotation[] = [];
    for (let i = 0; i < 64; i += 1) {
      const ts = startMs + i * 15 * 60_000;
      if (i % 3 === 0) {
        dense.push({
          id: `dep_${String(i).padStart(2, "0")}`,
          kind: "deploys",
          timestamp: ts,
          release: `v2.15.${i}`,
          service: "checkout",
          commitSha: `sha_${i}`,
        });
      } else if (i % 3 === 1) {
        dense.push({
          id: `inc_${String(i).padStart(2, "0")}`,
          kind: "alerts",
          openedAt: ts,
          resolvedAt: ts + 5 * 60_000,
          ruleId: "alr_01JDB2K8P0",
          ruleName: `Alert ${i}`,
          severity: "warning",
          projectWide: true,
        });
      } else {
        dense.push({
          id: `prs_${String(i).padStart(2, "0")}`,
          kind: "parser_changes",
          timestamp: ts,
          specVersion: i,
          summary: `Spec change ${i}`,
        });
      }
    }

    const prepared = prepareAnnotations(dense);
    expect(prepared.totalMatched).toBe(64);
    expect(prepared.visible).toHaveLength(MAX_CHART_ANNOTATIONS);
    expect(prepared.collapsedCount).toBe(14);
    expect(
      prepared.collapsedByKind.deploys +
        prepared.collapsedByKind.alerts +
        prepared.collapsedByKind.parser_changes,
    ).toBe(14);
  });

  it("adapts prepared annotations to the in-flight TimeSeriesData contract without mutation", () => {
    const baseData = {
      series: [
        {
          id: "revenue",
          name: "Revenue",
          points: [
            { timestamp: "2026-11-26T10:00:00Z", value: 1200 },
            { timestamp: "2026-11-26T14:00:00Z", value: 1850 },
          ],
        },
      ],
    };

    const { data, prepared } = adaptTimeSeriesData(baseData, baseFixtures, {
      enabledSources: ["deploys", "alerts", "parser_changes"],
      itemEventTypes: ["evt_order_paid"],
    });

    expect("annotations" in baseData).toBe(false);
    expect(data.annotations).toEqual(toTimeSeriesAnnotations(prepared));
    expect(data.annotations).toHaveLength(5);
    expect(data.annotations[0]).toEqual({
      id: "dep_1",
      kind: "deploys",
      timestamp: Date.parse("2026-11-26T10:00:00Z"),
      label: "v2.14.0 (checkout)",
      href: "https://github.com/acme/storefront/commit/a1b2c3d4",
    });

    const marks = buildAnnotationChartMarks(prepared, Date.parse("2026-11-26T14:00:00Z"));
    expect(marks.markLine?.data).toHaveLength(3); // 2 deploys + 1 parser change
    expect(marks.markArea?.data).toHaveLength(2); // 1 resolved alert span + 1 ongoing span to domainMaxMs
  });

  it("rejects unsafe annotation URLs and keeps safe relative or http(s) links", () => {
    expect(safeAnnotationHref("javascript:alert(1)")).toBeUndefined();
    expect(safeAnnotationHref("//evil.example/path")).toBeUndefined();
    expect(safeAnnotationHref("https://user:pass@github.com/acme/repo")).toBeUndefined();
    expect(safeAnnotationHref("https://github.com/acme/repo/commit/abc123")).toBe(
      "https://github.com/acme/repo/commit/abc123",
    );
    expect(safeAnnotationHref("/acme/storefront/alerts/incidents/inc_1")).toBe(
      "/acme/storefront/alerts/incidents/inc_1",
    );
  });
});
