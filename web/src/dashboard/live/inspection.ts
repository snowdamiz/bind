import type { ItemSpec } from "../builder/spec.ts";
import { MAX_SAMPLE_ROWS, type InspectItem, type InspectQuerySource } from "../inspect/index.ts";
import type { ItemEntry, ItemResult } from "./results.ts";

type Read = Exclude<ItemResult, { kind: "sparkline" }>;
type NamedRead = { label: string; result: Read };

function sampleRows(read: Read): readonly Readonly<Record<string, unknown>>[] {
  if (inspection(read)?.row_count === 0) return [];
  switch (read.kind) {
    case "logs": return read.page.rows.slice(0, MAX_SAMPLE_ROWS).map((row) => ({
      ts_ns: row.tsNs.toString(), rec_seq: row.recSeq.toString(), severity: row.severity,
      env: row.env, service: row.service, release: row.release, event_id: row.eventId, body: row.body,
    }));
    case "entity_timeline": return read.events.slice(0, MAX_SAMPLE_ROWS);
    case "scalar": return read.previous
      ? [{ current: read.current, previous: read.previous }]
      : [read.current];
    case "distribution": return read.previous
      ? [{ period: "current", ...read.current }, { period: "previous", ...read.previous }]
      : [read.current];
    case "funnel":
    case "retention": return [
      ...read.current.slice(0, MAX_SAMPLE_ROWS).map((row) => ({ ...row, period: "current" })),
      ...(read.previous ?? []).slice(0, MAX_SAMPLE_ROWS).map((row) => ({ ...row, period: "previous" })),
    ].slice(0, MAX_SAMPLE_ROWS);
    default: return read.rows.slice(0, MAX_SAMPLE_ROWS);
  }
}

function inspection(read: Read) {
  return read.kind === "logs" ? read.page.inspection : read.inspection;
}

export function inspectDashboardItem(item: ItemSpec, entryFor: (id: string) => ItemEntry | undefined): InspectItem {
  const reads: NamedRead[] = [];
  const errors: string[] = [];
  let query: InspectQuerySource;
  if (item.primitive === "note") {
    const bindings = Object.entries(item.config.bindings ?? {}).map(([name, spec]) => {
      const entry = entryFor(`${item.id}:${name}`);
      if (entry?.status === "ready" && entry.data.kind === "scalar") reads.push({ label: name, result: entry.data });
      if (entry?.status === "error") errors.push(entry.message);
      return [name, { ...spec, query: entry?.request.query ?? spec.query }] as const;
    });
    query = { kind: "bindings", bindings: Object.fromEntries(bindings) };
  } else if (item.primitive === "alert_list") {
    query = { kind: "alert_rules", rules: item.config.rules ?? [], states: item.config.states ?? [] };
  } else {
    const entry = entryFor(item.id);
    query = { kind: "ir", ir: entry?.request.query ?? item.query };
    if (entry?.status === "ready") {
      if (entry.data.kind === "sparkline") {
        reads.push({ label: "Period aggregate", result: entry.data.value }, { label: "Time buckets", result: entry.data.buckets });
      } else {
        reads.push({ label: "", result: entry.data });
      }
    }
    if (entry?.status === "error") errors.push(entry.message);
  }
  const statements = reads.flatMap(({ label, result }) => {
    const sql = inspection(result)?.sql;
    return sql ? [label ? `-- ${label}\n${sql}` : sql] : [];
  });
  const samples = reads.flatMap(({ label, result }) =>
    sampleRows(result).map((row) => label ? { query: label, ...row } : row)).slice(0, MAX_SAMPLE_ROWS);
  const rowCounts = reads.map(({ result }) => inspection(result)?.row_count);
  const rowCount = reads.length && rowCounts.every((count) => count !== undefined)
    ? rowCounts.reduce((total, count) => total + count, 0) : undefined;
  const fetchedAt = reads.length ? new Date(Math.min(...reads.map(({ result }) => result.queried_at_ms))).toISOString() : undefined;
  return {
    id: item.id, title: item.title, primitive: item.primitive, description: item.description,
    ownership: item.ownership, provenance: item.provenance, query,
    compiledSql: statements.join("\n\n"), sampleRows: samples,
    freshness: {
      fetchedAt, rowCount, staleReason: errors[0],
      cacheState: reads.length && reads.every(({ result }) => inspection(result)?.cache_hit) ? "cached" : undefined,
    },
    link: item.link,
  };
}
