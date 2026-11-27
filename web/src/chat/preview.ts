import * as v from "valibot";
import { ApiFailure, readBody, readError, send, unexpectedStatus, type ApiPath } from "../api/client.ts";
import { DashboardQueryRow, DistributionPeriod, FunnelRow, RetentionCell, validFunnelRows } from "../api/dashboard.ts";
import { LogRows } from "../api/logs.ts";
import type { ItemSpec } from "../dashboard/builder/spec.ts";
import { validateItemSpec } from "../dashboard/builder/validation.ts";
import { isDecimalText, type DecimalText } from "../dashboard/charts/format.ts";
import { isItemId, type QueryIr, type ScalarQuery } from "../dashboard/controls/query-ir.ts";
import { MAX_SAMPLE_ROWS, type InspectItem, type InspectQuerySource } from "../dashboard/inspect/index.ts";
import { seriesBucketStart } from "../dashboard/live/chart-drill-down.ts";
import { resolveItemResult, resolveNote, type ItemRenderResult } from "../dashboard/live/results.ts";
import type { ChatResult, PreviewRequest } from "./protocol.ts";

const RawRow = v.record(v.string(), v.unknown());
const PreviewRead = v.strictObject({
  binding: v.string(),
  rows: v.pipe(v.array(RawRow), v.maxLength(5000)),
  compiled_sql: v.optional(v.string()),
  duration_ms: v.optional(v.pipe(v.number(), v.safeInteger(), v.minValue(0))),
});
const PreviewEnvelope = v.strictObject({
  kind: v.literal("preview"),
  result_id: v.string(),
  preview_id: v.string(),
  item: RawRow,
  data: v.strictObject({
    results: v.pipe(v.array(PreviewRead), v.maxLength(6)),
    fits_dashboard_limits: v.boolean(),
  }),
});
type PreviewRead = v.InferOutput<typeof PreviewRead>;
type ScalarRows = Extract<ItemRenderResult, { kind: "scalar" }>;

const Decimal = v.custom<DecimalText>(isDecimalText);
const MeasureCell = v.nullable(v.union([Decimal, v.pipe(v.number(), v.finite(), v.transform(String))]));
const QueryRows = v.array(DashboardQueryRow);

function scalarRows(query: ScalarQuery, rows: PreviewRead["rows"]): ScalarRows | null {
  const [row] = rows;
  if (!row || rows.length !== 1) return null;
  const current: [string, string | null][] = [];
  const previous: [string, string | null][] = [];
  const compared = query.time?.compare === "previous_period";
  for (const [index, { name }] of query.measures.entries()) {
    const value = v.safeParse(MeasureCell, row[`m${index}`]);
    if (!value.success) return null;
    current.push([name, value.output]);
    if (compared) {
      const prior = v.safeParse(MeasureCell, row[`pm${index}`]);
      if (!prior.success) return null;
      previous.push([name, prior.output]);
    }
  }
  return { kind: "scalar", current: Object.fromEntries(current), previous: compared ? Object.fromEntries(previous) : null };
}

function periodRows<S extends v.GenericSchema>(schema: S, rows: PreviewRead["rows"], compared: boolean) {
  const current = [];
  const previous = [];
  for (const row of rows) {
    const cell = v.safeParse(schema, row);
    if (!cell.success) return null;
    if (row.period === 0) current.push(cell.output);
    else if (row.period === 1 && compared) previous.push(cell.output);
    else return null;
  }
  return { current, previous: compared ? previous : null };
}

const percentileValues = { p25: 25, p50: 50, p75: 75, p90: 90, p95: 95, p99: 99 } as const;

function queryRenderResult(
  query: Exclude<QueryIr, { kind: "logs" | "entity_timeline" }>,
  rows: PreviewRead["rows"],
): ItemRenderResult | null {
  const compare = query.time && "compare" in query.time && query.time.compare === "previous_period";
  switch (query.kind) {
    case "scalar":
      return scalarRows(query, rows);
    case "series":
    case "breakdown": {
      const cells = v.safeParse(QueryRows, rows);
      const groups = [...(query.group_by ?? [])];
      const measures = query.measures.map(({ name }) => name);
      const grouped = query.kind === "series" ? "g" : "d";
      if (!cells.success || cells.output.some((row) => groups.some((_, index) => !Object.hasOwn(row, grouped + index))
        || measures.some((_, index) => !v.is(MeasureCell, row["m" + index]))
        || (query.kind === "series" && seriesBucketStart(row.bucket) === null))) return null;
      return { kind: query.kind, group_by: groups, measures, rows: cells.output };
    }
    case "rows": {
      const cells = v.safeParse(QueryRows, rows);
      if (!cells.success || cells.output.some((row) => query.fields.some((key) => !Object.hasOwn(row, key)))) return null;
      return { kind: "rows", rows: cells.output, sort: query.sort ?? { field: "ts", direction: "desc" } };
    }
    case "distribution": {
      const data = periodRows(DistributionPeriod, rows, compare === true);
      const percentiles = (query.percentiles ?? []).map((name) => percentileValues[name]);
      const current = data?.current[0];
      const previous = data?.previous?.[0] ?? null;
      if (!data || !current || data.current.length !== 1 || (data.previous?.length ?? 0) > 1
        || [current, previous].some((slice) => slice?.sample_count && slice.quantiles.length !== percentiles.length)) return null;
      return { kind: "distribution", current, previous, percentiles };
    }
    case "retention": {
      const data = periodRows(RetentionCell, rows, compare === true);
      return data && { kind: "retention", ...data };
    }
    case "funnel": {
      const data = periodRows(FunnelRow, rows, compare === true);
      const steps = query.steps.map((step) => step.label ?? step.event);
      const groups = [...(query.group_by ?? [])];
      if (!data || !validFunnelRows(data.current, steps.length, groups.length > 0)
        || (data.previous?.length && !validFunnelRows(data.previous, steps.length, groups.length > 0))) return null;
      return { kind: "funnel", steps, group_by: groups, current: data.current, previous: data.previous?.length ? data.previous : null };
    }
    case "entities": {
      const cells = v.safeParse(QueryRows, rows);
      const measures = query.measures.map(({ name }) => name);
      if (!cells.success || cells.output.some((row) => typeof row.entity_value !== "string"
        || measures.some((_, index) => !v.is(MeasureCell, row["m" + index])
          || (compare && !v.is(MeasureCell, row["pm" + index]))))) return null;
      return { kind: "entities", measures, compared: compare === true, rows: cells.output };
    }
  }
}

function inspectionFor(item: ItemSpec, results: readonly PreviewRead[]): InspectItem {
  let query: InspectQuerySource;
  if (item.primitive === "note") query = { kind: "bindings", bindings: item.config.bindings ?? {} };
  else if (item.primitive === "alert_list") query = { kind: "alert_rules", rules: item.config.rules ?? [], states: item.config.states ?? [] };
  else query = { kind: "ir", ir: item.query };
  const statements = [];
  const sampleRows = [];
  let rowCount = 0;
  let durationMs = 0;
  for (const { binding, rows, compiled_sql, duration_ms } of results) {
    rowCount += rows.length;
    durationMs += duration_ms ?? 0;
    if (compiled_sql) statements.push(binding ? `-- ${binding}\n${compiled_sql}` : compiled_sql);
    for (const row of rows.slice(0, MAX_SAMPLE_ROWS - sampleRows.length)) {
      sampleRows.push(binding ? { ...row, binding } : row);
    }
  }
  return {
    id: item.id, title: item.title, primitive: item.primitive, description: item.description,
    ownership: item.ownership, provenance: item.provenance, link: item.link,
    query, compiledSql: statements.join("\n\n"), sampleRows,
    freshness: {
      rowCount,
      durationMs: results.length > 0 && results.every((result) => result.duration_ms !== undefined) ? durationMs : undefined,
    },
  };
}

function adaptResult(item: ItemSpec, results: PreviewRead[]): ChatResult {
  const inspection = inspectionFor(item, results);
  if (item.primitive === "note") {
    const reads = new Map(results.map((read) => [read.binding, read.rows]));
    const bindings = new Map(Object.entries(item.config.bindings ?? {}).map(([name, binding]) =>
      [name, scalarRows(binding.query, reads.get(name) ?? [])] as const));
    if ([...bindings.values()].every((read) => read !== null)) {
      const data = resolveNote(item, (name) => bindings.get(name) ?? "failed");
      return { kind: "dashboard", item, inspection, data };
    }
  } else if (item.primitive !== "alert_list" && item.primitive !== "entity_timeline") {
    const rows = results[0]?.rows ?? [];
    if (item.primitive === "log_stream") {
      const lines = v.safeParse(LogRows, rows);
      if (lines.success) {
        return { kind: "dashboard", item, inspection, data: { log_stream: { kind: "ready", rows: lines.output, next: null } } };
      }
    } else if (item.primitive !== "metric_tile" || item.query.kind === "scalar") {
      // The series compiler produces buckets alone. Scalar tiles require an executed period aggregate.
      const result = queryRenderResult(item.query, rows);
      if (result) return { kind: "dashboard", item, inspection, data: resolveItemResult(item, result, "This preview") };
    }
  }
  return { kind: "rows", item, inspection };
}

export async function loadPreview({ projectId, threadId, resultId, itemId, signal }: PreviewRequest): Promise<ChatResult | null> {
  const path: ApiPath = `/v1/projects/${encodeURIComponent(projectId)}/chat/threads/${threadId}/results/${resultId}/previews/${itemId}`;
  const response = await send(path, { method: "GET", signal });
  if ([401, 403, 404, 410].includes(response.status)) return null;
  if (!response.ok) throw unexpectedStatus(path, response, await readError(response));
  const body = await readBody(path, response, v.pipe(PreviewEnvelope, v.check((preview) =>
    preview.result_id === resultId && preview.preview_id === itemId && !Object.hasOwn(preview.item, "id"))));
  signal.throwIfAborted();
  const id = `itm_${itemId.replaceAll("-", "")}`;
  const item = validateItemSpec({ ...body.item, id });
  if (!isItemId(id) || !item.ok) {
    throw new ApiFailure(path, { kind: "contract", detail: "invalid preview item" }, "Invalid preview item.");
  }
  const { results } = body.data;
  const expected = item.value.primitive === "note" ? Object.keys(item.value.config.bindings ?? {})
    : item.value.primitive === "alert_list" ? [] : [""];
  if (results.length !== expected.length || expected.some((name) => !results.some((result) => result.binding === name))) {
    throw new ApiFailure(path, { kind: "contract", detail: "invalid preview bindings" }, "Invalid preview bindings.");
  }
  return adaptResult(item.value, results);
}
