import { describe, expect, it, vi } from "vitest";
import { parseView } from "../../logs/view.ts";
import {
  createEntityListHrefResolver,
  createTableRowDrillDown,
  describeLinkDestination,
  resolveDrillDown,
  type DrillDownProject,
  type ResolvedDrillDown,
} from "./drill-down.ts";

const project: DrillDownProject = {
  org: { slug: "acme" },
  slug: "storefront",
};

function searchParamsObject(href: string): Record<string, string | string[]> {
  const url = new URL(href, "https://bind.test");
  const out: Record<string, string | string[]> = {};
  for (const key of new Set(url.searchParams.keys())) {
    const values = url.searchParams.getAll(key);
    out[key] = values.length === 1 ? values[0]! : values;
  }
  return out;
}

describe("resolveDrillDown", () => {
  it("resolves a logs drill-down with preset time, scope, and group and round-trips through parseView", () => {
    const resolved = resolveDrillDown(
      { to: "logs", filters_from: ["time", "scope", "group"] },
      {
        project,
        time: { kind: "relative", range: "24h" },
        scope: { env: "production" },
        group: { field: "service", value: "checkout" },
      },
    );

    expect(resolved).not.toBeNull();
    expect(resolved?.kind).toBe("logs");
    if (!resolved || resolved.kind !== "logs") return;

    expect(resolved.href).toBe(
      "/acme/storefront/logs?range=24h&f=env%3Aeq%3Aproduction&f=service%3Aeq%3Acheckout",
    );
    expect(resolved.appliedSources).toEqual(["time", "scope", "group"]);
    expect(resolved.droppedFilters).toEqual([]);

    const parsed = parseView(searchParamsObject(resolved.href));
    expect(parsed.ignored).toEqual([]);
    expect(parsed.view.range).toEqual({ kind: "relative", preset: "24h" });
    expect(parsed.view.filters).toEqual([
      { field: "env", op: "eq", value: "production" },
      { field: "service", op: "eq", value: "checkout" },
    ]);
  });

  it("converts non-preset relative ranges like 30d to RFC 3339 bounds for /logs so parseView keeps them", () => {
    const nowMs = Date.parse("2026-11-26T20:00:00Z");
    const resolved = resolveDrillDown(
      { to: "logs", filters_from: ["time", "filters"] },
      {
        project,
        time: { kind: "relative", range: "30d" },
        filters: [
          { field: "severity", op: "gte", value: 17 },
          { field: "fld_01JD8Q2M9B", op: "gt", value: 100 },
        ],
        nowMs,
      },
    );

    expect(resolved?.kind).toBe("logs");
    if (!resolved || resolved.kind !== "logs") return;

    const parsed = parseView(searchParamsObject(resolved.href));
    expect(parsed.ignored).toEqual([]);
    expect(parsed.view.range.kind).toBe("absolute");
    expect(parsed.view.filters).toEqual([{ field: "severity", op: "gte", value: 17 }]);
    expect(resolved.droppedFilters).toEqual(["fld_01JD8Q2M9B gt 100"]);
  });

  it("supports clicked time bucket bounds on logs drill-downs", () => {
    const startMs = Date.parse("2026-11-26T14:00:00Z");
    const endMs = Date.parse("2026-11-26T15:00:00Z");
    const resolved = resolveDrillDown(
      { to: "logs", filters_from: ["time"] },
      {
        project,
        time: { kind: "bucket", startMs, endMs },
      },
    );

    expect(resolved?.kind).toBe("logs");
    if (!resolved || resolved.kind !== "logs") return;

    const parsed = parseView(searchParamsObject(resolved.href));
    expect(parsed.ignored).toEqual([]);
    expect(parsed.view.range.kind).toBe("absolute");
    expect(resolved.href).toContain("from=2026-11-26T14%3A00%3A00.000Z");
    expect(resolved.href).toContain("until=2026-11-26T15%3A00%3A00.000Z");
  });

  it("resolves an entity_timeline destination with entity kind override and time/scope filters", () => {
    const resolved = resolveDrillDown(
      { to: "entity_timeline", entity: "account", filters_from: ["time", "scope"] },
      {
        project,
        time: { kind: "relative", range: "7d" },
        scope: { env: "production", service: "billing" },
        entity: { kind: "account", id: "acct_acme" },
      },
    );

    expect(resolved).toEqual({
      kind: "entity_timeline",
      href: "/acme/storefront/events/entities/account/acct_acme?range=7d&f=service%3Aeq%3Abilling&f=env%3Aeq%3Aproduction",
      label: "Open account timeline for acct_acme",
      entityKind: "account",
      entityId: "acct_acme",
      filters: [
        { field: "service", op: "eq", value: "billing" },
        { field: "env", op: "eq", value: "production" },
      ],
      appliedSources: ["entity", "time", "scope"],
    });
  });

  it("returns null for entity_timeline when entity id is missing or contains unsafe path characters", () => {
    expect(
      resolveDrillDown({ to: "entity_timeline", entity: "actor" }, { project }),
    ).toBeNull();
    expect(
      resolveDrillDown(
        { to: "entity_timeline", entity: "actor" },
        { project, entity: { kind: "actor", id: "../secret" } },
      ),
    ).toBeNull();
  });

  it("resolves a dashboard page destination and rejects malformed page ids or project slugs", () => {
    const resolved = resolveDrillDown(
      { to: "page", page: "pg_01JDA0V002", filters_from: ["time", "scope", "group"] },
      {
        project,
        time: { kind: "relative", range: "30d" },
        scope: { env: "production" },
        group: { field: "fld_plan", value: "enterprise" },
      },
    );

    expect(resolved?.kind).toBe("page");
    if (!resolved || resolved.kind !== "page") return;
    expect(resolved.href).toBe(
      "/acme/storefront/dashboards/pg_01JDA0V002?range=30d&f=env%3Aeq%3Aproduction&f=fld_plan%3Aeq%3Aenterprise",
    );

    expect(
      resolveDrillDown({ to: "page", page: "../admin" }, { project }),
    ).toBeNull();
    expect(
      resolveDrillDown(
        { to: "logs" },
        { project: { org: { slug: ".." }, slug: "storefront" } },
      ),
    ).toBeNull();
  });

  it("fits TableProps.rowLink and EntityListProps.authorizedEntityHref via adapters", () => {
    const navigated = vi.fn<(resolved: ResolvedDrillDown, row: { service: string }) => void>();
    const rowLink = createTableRowDrillDown<{ service: string }>({
      link: { to: "logs", filters_from: ["time", "group"] },
      label: (row) => `Inspect ${row.service} logs`,
      contextForRow: (row) => ({
        project,
        time: { kind: "relative", range: "6h" },
        group: { field: "service", value: row.service },
      }),
      onNavigate: navigated,
    });

    expect(rowLink.label({ service: "checkout" })).toBe("Inspect checkout logs");
    rowLink.open({ service: "checkout" });
    expect(navigated).toHaveBeenCalledTimes(1);
    expect(navigated.mock.calls[0]?.[0].href).toBe(
      "/acme/storefront/logs?range=6h&f=service%3Aeq%3Acheckout",
    );

    const resolveHref = createEntityListHrefResolver({
      link: { to: "entity_timeline", entity: "account", filters_from: ["time"] },
      baseContext: { project, time: { kind: "relative", range: "7d" } },
      isAuthorized: (_kind, id) => id !== "acct_restricted",
    });

    expect(resolveHref("account", "acct_acme")).toBe(
      "/acme/storefront/events/entities/account/acct_acme?range=7d",
    );
    expect(resolveHref("account", "acct_restricted")).toBeNull();
  });

  it("describes link destinations cleanly", () => {
    expect(describeLinkDestination({ to: "logs" })).toBe("Filtered log stream");
    expect(describeLinkDestination({ to: "entity_timeline", entity: "account" })).toBe(
      "Entity timeline (account)",
    );
    expect(describeLinkDestination({ to: "page", page: "pg_01JDA0V002" })).toBe(
      "Dashboard page (pg_01JDA0V002)",
    );
  });
});
