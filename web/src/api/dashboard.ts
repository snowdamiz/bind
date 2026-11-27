import * as v from "valibot";
import { ApiFailure, readBody, readError, send, unexpectedStatus, type ApiPath } from "./client.ts";
import { DashboardRevisionSchema } from "./dashboard-history.ts";
import { QueryInspection } from "./query-inspection.ts";
import { decimal, I64_MAX, U64_MAX } from "./wire.ts";
import type { DashboardBuilderAdapter, DashboardDocument } from "../dashboard/builder/adapter.ts";
import { parseBuilderCatalog, validateDashboardSnapshot } from "../dashboard/builder/validation.ts";
import { isFieldId, type QueryIr } from "../dashboard/controls/query-ir.ts";

const Snapshot = v.object({
  spec_version: v.literal(1),
  pages: v.array(v.looseObject({ id: v.string(), title: v.string() })),
  items: v.array(v.unknown()),
});

const Head = v.object({
  revision: v.nullable(DashboardRevisionSchema),
  can_edit: v.optional(v.boolean(), false),
  snapshot: Snapshot,
});

function dashboardPath(project: string): ApiPath {
  return `/v1/projects/${encodeURIComponent(project)}/dashboard`;
}

export async function fetchDashboard(project: string, signal?: AbortSignal) {
  const path = dashboardPath(project);
  const response = await send(path, { method: "GET", ...(signal ? { signal } : {}) });
  if (!response.ok) throw unexpectedStatus(path, response, await readError(response));
  const { revision, can_edit, snapshot } = await readBody(path, response, Head);
  // Early v1 saves may omit the page metadata supplied by the builder.
  const pages = snapshot.pages.map((page, index) => ({
    order: index,
    filter_bar: { controls: [] },
    ownership: { origin: "user", pinned: false, user_modified: [] },
    ...page,
  }));
  const result = validateDashboardSnapshot({ ...snapshot, pages });
  if (!result.ok) {
    const detail = result.issues[0]?.message ?? "The dashboard definition is invalid.";
    throw new ApiFailure(path, { kind: "contract", detail }, detail);
  }
  return { revision, canEdit: can_edit, snapshot: result.value };
}

async function fetchEditorCatalog(project: string, signal?: AbortSignal) {
  const path: ApiPath = `${dashboardPath(project)}/catalog`;
  const response = await send(path, { method: "GET", ...(signal ? { signal } : {}) });
  if (!response.ok) throw unexpectedStatus(path, response, await readError(response));
  const catalog = parseBuilderCatalog(await readBody(path, response, v.unknown()));
  if (!catalog.ok) {
    const detail = catalog.issues[0]?.message ?? "The dashboard catalog is invalid.";
    throw new ApiFailure(path, { kind: "contract", detail }, detail);
  }
  return catalog.value;
}

export function createDashboardEditorAdapter(session: {
  csrfToken: () => string | undefined;
  expired: () => void;
}): DashboardBuilderAdapter {
  let catalog: DashboardDocument["catalog"] | undefined;

  async function loadDocument(project: string, signal?: AbortSignal): Promise<DashboardDocument> {
    const [head, freshCatalog] = await Promise.all([
      fetchDashboard(project, signal),
      fetchEditorCatalog(project, signal),
    ]);
    catalog = freshCatalog;
    return { revision: head.revision, snapshot: head.snapshot, catalog, updatedAt: null };
  }

  function failure(error: unknown) {
    const status = error instanceof ApiFailure && error.reason.kind === "status" ? error.reason.status : null;
    if (status === 401) session.expired();
    return {
      kind: "error" as const,
      retryable: status === null || status >= 500,
      message: error instanceof Error ? error.message : "Could not reach the dashboard API.",
    };
  }

  return {
    async load(project, signal) {
      try {
        return { kind: "ok", document: await loadDocument(project, signal) };
      } catch (error) {
        return failure(error);
      }
    },
    async save(request, signal) {
      const csrfToken = session.csrfToken();
      if (!csrfToken || !catalog) return { kind: "error", message: "Reload the dashboard before saving.", retryable: false };
      const path = dashboardPath(request.projectId);
      try {
        const response = await send(path, {
          method: "POST",
          csrfToken,
          json: { expected_revision: request.expectedRevision, snapshot: request.snapshot },
          ...(signal ? { signal } : {}),
        });
        if (response.ok) {
          const saved = await readBody(path, response, v.object({ revision: DashboardRevisionSchema }));
          return { kind: "saved", document: {
            revision: saved.revision, snapshot: request.snapshot, catalog, updatedAt: null,
          } };
        }
        const problem = await readError(response);
        if (problem?.code === "dashboard_save_stale_head" || problem?.code === "dashboard_save_authority_changed") {
          const latest = await loadDocument(request.projectId, signal);
          if (latest.revision !== request.expectedRevision) {
            return { kind: "stale_revision", currentRevision: latest.revision, serverDocument: latest, message: problem.message };
          }
          return { kind: "error", code: problem.code, message: problem.message, retryable: true };
        }
        if (response.status === 422 && problem) {
          return {
            kind: "validation_error",
            message: problem.message,
            issues: problem.fix ? [{ path: "snapshot", message: problem.fix }] : [],
          };
        }
        const rejected = failure(unexpectedStatus(path, response, problem));
        return problem?.fix ? { ...rejected, message: `${rejected.message} ${problem.fix}` } : rejected;
      } catch (error) {
        if (signal?.aborted) return { kind: "error", message: "Save cancelled.", retryable: true };
        return failure(error);
      }
    },
  };
}

export type LiveQuery = Extract<QueryIr, {
  kind: "scalar" | "series" | "breakdown" | "distribution" | "rows" | "entity_timeline" | "retention" | "funnel" | "entities";
}>;

export function isLiveQuery(query: QueryIr): query is LiveQuery {
  return query.kind === "scalar" || query.kind === "series" || query.kind === "breakdown"
    || query.kind === "distribution" || query.kind === "rows" || query.kind === "entity_timeline"
    || query.kind === "retention" || query.kind === "funnel" || query.kind === "entities";
}

const Freshness = {
  queried_at_ms: v.pipe(v.number(), v.safeInteger(), v.minValue(0), v.maxValue(8_640_000_000_000_000)),
  inspection: v.optional(QueryInspection),
};

const ScalarValues = v.record(v.string(), v.nullable(v.string()));
const Scalar = v.object({
  current: ScalarValues,
  previous: v.nullable(ScalarValues),
  ...Freshness,
});

const Cell = v.nullable(v.union([v.string(), v.number(), v.boolean()]));
const Row = v.record(v.string(), Cell);
function exactSignedInteger(text: string): bigint | null {
  if (!/^(0|-?[1-9]\d{0,18})$/.test(text)) return null;
  const number = BigInt(text);
  return number >= -I64_MAX - 1n && number <= I64_MAX ? number : null;
}
const ExactTimelineInteger = v.pipe(v.string(), v.check((text) => exactSignedInteger(text) !== null,
  "Use an exact signed 64-bit decimal."));
const ReadWindow = v.pipe(v.object({ from_ns: ExactTimelineInteger, until_ns: ExactTimelineInteger }),
  v.check(({ from_ns, until_ns }) => {
    const from = exactSignedInteger(from_ns);
    const until = exactSignedInteger(until_ns);
    return from !== null && until !== null && from < until;
  }, "Use a nonempty query window."));
export type ReadWindow = v.InferOutput<typeof ReadWindow>;

const Grouped = v.pipe(
  v.object({
    rows: v.array(Row),
    row_count: v.pipe(v.number(), v.safeInteger(), v.minValue(0), v.maxValue(10_000)),
    measures: v.array(v.string()),
    group_by: v.array(v.string()),
    window: v.optional(ReadWindow),
    interval_seconds: v.optional(v.nullable(v.pipe(v.number(), v.safeInteger(), v.minValue(1)))),
    ...Freshness,
  }),
  v.check((value) => value.rows.length === value.row_count, "The row count does not match the results."),
);

const builtinRowColumns: ReadonlySet<string> = new Set(["ts", "event", "env", "service", "release", "severity", "actor", "account"]);
const RowColumn = v.pipe(v.string(), v.check((column) => builtinRowColumns.has(column) || isFieldId(column), "Unexpected row column."));
const EventRows = v.pipe(v.object({
  rows: v.pipe(v.array(Row), v.maxLength(10_000)),
  window: v.optional(ReadWindow),
  columns: v.pipe(v.array(RowColumn), v.minLength(1), v.maxLength(32)),
  sort: v.object({ field: RowColumn, direction: v.picklist(["asc", "desc"]) }),
  row_count: v.pipe(v.number(), v.safeInteger(), v.minValue(0), v.maxValue(10_000)),
  ...Freshness,
}), v.check(({ rows, columns, row_count }) => {
  const expected = new Set(columns);
  return rows.length === row_count && expected.size === columns.length && rows.every((row) => {
    const keys = Object.keys(row);
    return keys.length === expected.size && keys.every((key) => expected.has(key));
  });
}, "Event rows do not match their declared columns and count."));

const TimelineKey = {
  ts_ms: v.pipe(ExactTimelineInteger, v.check((text) =>
    /^-?\d{1,13}$/.test(text) && Math.abs(Number(text)) <= 9_223_372_036_854, "Use a valid event timestamp.")),
  rec_seq: decimal(U64_MAX, "UInt64"),
};
const TimelineCursor = v.object(TimelineKey);
const Timeline = v.pipe(v.object({
  events: v.pipe(v.array(v.object({
    ...TimelineKey,
    event: v.string(),
    name: v.string(),
    env: v.string(),
    service_name: v.string(),
    release: v.string(),
    severity: v.pipe(v.number(), v.integer(), v.minValue(0), v.maxValue(255)),
  })), v.maxLength(1000)),
  next_cursor: v.nullable(TimelineCursor),
  window: ReadWindow,
  ...Freshness,
}), v.check(({ events, next_cursor }) => !next_cursor
  || (events.at(-1)?.ts_ms === next_cursor.ts_ms && events.at(-1)?.rec_seq === next_cursor.rec_seq),
"The timeline cursor must identify its last event."));

const RankedEntities = v.pipe(v.object({
  rows: v.pipe(v.array(Row), v.maxLength(500)),
  measures: v.pipe(v.array(v.pipe(v.string(), v.regex(/^[a-z][a-z0-9_]{0,63}$/))), v.minLength(1), v.maxLength(16)),
  compared: v.boolean(),
  window: ReadWindow,
  ...Freshness,
}), v.check(({ rows, measures, compared }) => {
  const keys = measures.flatMap((_, index) => compared ? ["m" + index, "pm" + index] : ["m" + index]);
  return new Set(measures).size === measures.length && new Set(rows.map((row) => row.entity_value)).size === rows.length
    && rows.every((row) => typeof row.entity_value === "string" && row.entity_value.length > 0
      && typeof row.first_seen === "string" && typeof row.last_seen === "string" && keys.every((key) => {
        const value = row[key];
        return value === null || typeof value === "string" && /^-?\d+(\.\d+)?(e[+-]?\d+)?$/i.test(value);
      }));
}, "Entity rankings must have distinct identities and the declared measures."));

const Count = v.pipe(
  v.union([v.number(), v.pipe(v.string(), v.regex(/^(0|[1-9][0-9]*)$/), v.transform(Number))]),
  v.safeInteger(),
  v.minValue(0),
);
const RetentionCell = v.pipe(v.object({
  cohort_start: v.pipe(v.string(), v.regex(/^\d{4}-\d{2}-\d{2}(?: \d{2}:00:00(?:\.0{1,9})?)?$/)),
  period_index: v.pipe(Count, v.maxValue(51)),
  cohort_size: v.pipe(Count, v.minValue(1)),
  returning_entities: Count,
}), v.check(({ returning_entities, cohort_size }) => returning_entities <= cohort_size,
  "Retention cannot exceed the cohort size."));
const Retention = v.object({
  current: v.pipe(v.array(RetentionCell), v.maxLength(10_000)),
  previous: v.nullable(v.pipe(v.array(RetentionCell), v.maxLength(10_000))),
  ...Freshness,
});
const FunnelRow = v.object({
  step: v.pipe(Count, v.minValue(1), v.maxValue(10)),
  entities: Count,
  d0: v.optional(Cell),
});

function validFunnelRows(rows: readonly v.InferOutput<typeof FunnelRow>[], steps: number, grouped: boolean) {
  if (!grouped && rows.length !== steps) return false;
  const groups = new Map<QueryCell, { lastStep: number; count: number }>();
  for (const row of rows) {
    if ((row.d0 !== undefined) !== grouped) return false;
    const key = row.d0 ?? null;
    const last = groups.get(key);
    if (row.step !== (last?.lastStep ?? 0) + 1 || (last && row.entities > last.count)) return false;
    groups.set(key, { lastStep: row.step, count: row.entities });
  }
  return [...groups.values()].every((group) => group.lastStep === steps);
}

const Funnel = v.pipe(v.object({
  steps: v.pipe(v.array(v.pipe(v.string(), v.nonEmpty())), v.minLength(2), v.maxLength(10)),
  group_by: v.pipe(v.array(v.string()), v.maxLength(1)),
  current: v.pipe(v.array(FunnelRow), v.maxLength(10_000)),
  previous: v.nullable(v.pipe(v.array(FunnelRow), v.maxLength(10_000))),
  ...Freshness,
}), v.check(({ steps, group_by, current, previous }) =>
  validFunnelRows(current, steps.length, group_by.length > 0)
  && (previous === null || validFunnelRows(previous, steps.length, group_by.length > 0)),
"Funnel rows do not match their steps or breakdown."));
const Finite = v.pipe(v.number(), v.finite());
const HistogramBin = v.pipe(
  v.tuple([Finite, Finite, v.pipe(Finite, v.minValue(0))]),
  v.check(([lower, upper]) => lower <= upper, "Invalid histogram bounds."),
);
const DistributionPeriod = v.pipe(v.object({
  row_count: Count,
  sample_count: Count,
  missing_count: Count,
  histogram: v.pipe(v.array(HistogramBin), v.maxLength(200)),
  quantiles: v.pipe(v.array(Finite), v.maxLength(6)),
}), v.check((period) => period.row_count === period.sample_count + period.missing_count
  && (period.sample_count > 0 ? period.histogram.length > 0 : !period.histogram.length && !period.quantiles.length),
  "The distribution counts do not match its data."));
const Distribution = v.pipe(v.object({
  current: DistributionPeriod,
  previous: v.nullable(DistributionPeriod),
  percentiles: v.pipe(v.array(v.picklist([25, 50, 75, 90, 95, 99])), v.maxLength(6)),
  ...Freshness,
}), v.check(({ current, previous, percentiles }) => [current, previous].every((period) =>
  !period || !period.sample_count || period.quantiles.length === percentiles.length
), "The quantiles do not match the requested percentiles."));

export type QueryCell = v.InferOutput<typeof Cell>;
export { DistributionPeriod, FunnelRow, RetentionCell, Row as DashboardQueryRow, validFunnelRows };
export type QueryRow = v.InferOutput<typeof Row>;
export type ScalarResult = { kind: "scalar" } & v.InferOutput<typeof Scalar>;
export type GroupedResult = { kind: "series" | "breakdown" } & v.InferOutput<typeof Grouped>;
export type DistributionResult = { kind: "distribution" } & v.InferOutput<typeof Distribution>;
export type EventRowsResult = { kind: "rows" } & v.InferOutput<typeof EventRows>;
export type TimelineResult = { kind: "entity_timeline" } & v.InferOutput<typeof Timeline>;
export type RetentionResult = { kind: "retention" } & v.InferOutput<typeof Retention>;
export type FunnelResult = { kind: "funnel" } & v.InferOutput<typeof Funnel>;
export type EntitiesResult = { kind: "entities" } & v.InferOutput<typeof RankedEntities>;
type TimelineCursor = v.InferOutput<typeof TimelineCursor>;

type DashboardFetchOptions = {
  project: string;
  csrfToken: string;
  signal: AbortSignal;
} & ({ query: LiveQuery; cursor?: never }
  | { query: Extract<LiveQuery, { kind: "entity_timeline" }>; cursor: TimelineCursor });

export async function fetchDashboardQuery(options: DashboardFetchOptions): Promise<
  ScalarResult | GroupedResult | DistributionResult | EventRowsResult | TimelineResult | RetentionResult | FunnelResult | EntitiesResult
> {
  const path: ApiPath = `${dashboardPath(options.project)}/query`;
  const response = await send(path, {
    method: "POST",
    csrfToken: options.csrfToken,
    json: options.cursor ? { query: options.query, page_after: options.cursor } : options.query,
    signal: options.signal,
  });
  if (!response.ok) {
    const problem = await readError(response);
    const failure = unexpectedStatus(path, response, problem);
    throw problem?.fix ? new ApiFailure(path, failure.reason, `${failure.message} ${problem.fix}`) : failure;
  }
  if (options.query.kind === "scalar") {
    return { kind: "scalar", ...await readBody(path, response, Scalar) };
  }
  if (options.query.kind === "distribution") {
    return { kind: "distribution", ...await readBody(path, response, Distribution) };
  }
  if (options.query.kind === "rows") {
    return { kind: "rows", ...await readBody(path, response, EventRows) };
  }
  if (options.query.kind === "entity_timeline") {
    return { kind: "entity_timeline", ...await readBody(path, response, Timeline) };
  }
  if (options.query.kind === "retention") {
    return { kind: "retention", ...await readBody(path, response, Retention) };
  }
  if (options.query.kind === "funnel") {
    return { kind: "funnel", ...await readBody(path, response, Funnel) };
  }
  if (options.query.kind === "entities") {
    return { kind: "entities", ...await readBody(path, response, RankedEntities) };
  }
  return { kind: options.query.kind, ...await readBody(path, response, Grouped) };
}
