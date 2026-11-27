import * as v from "valibot";
import { ApiFailure, readBody, readError, send, unexpectedStatus, type ApiPath } from "./client.ts";
import { DashboardRevisionSchema } from "./dashboard-history.ts";
import { validateDashboardSnapshot } from "../dashboard/builder/validation.ts";
import type { QueryIr } from "../dashboard/controls/query-ir.ts";

const Snapshot = v.object({
  spec_version: v.literal(1),
  pages: v.array(v.looseObject({ id: v.string(), title: v.string() })),
  items: v.array(v.unknown()),
});

const Head = v.object({
  revision: v.nullable(DashboardRevisionSchema),
  snapshot: Snapshot,
});

function dashboardPath(project: string): ApiPath {
  return `/v1/projects/${encodeURIComponent(project)}/dashboard`;
}

export async function fetchDashboard(project: string) {
  const path = dashboardPath(project);
  const response = await send(path);
  if (!response.ok) throw unexpectedStatus(path, response, await readError(response));
  const { revision, snapshot } = await readBody(path, response, Head);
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
  return { revision, snapshot: result.value };
}

export type LiveQuery = Extract<QueryIr, { kind: "scalar" | "series" | "breakdown" }>;

export function isLiveQuery(query: QueryIr): query is LiveQuery {
  return query.kind === "scalar" || query.kind === "series" || query.kind === "breakdown";
}

const Freshness = {
  queried_at_ms: v.pipe(v.number(), v.safeInteger(), v.minValue(0), v.maxValue(8_640_000_000_000_000)),
};

const ScalarValues = v.record(v.string(), v.nullable(v.string()));
const Scalar = v.object({
  current: ScalarValues,
  previous: v.nullable(ScalarValues),
  ...Freshness,
});

const Cell = v.nullable(v.union([v.string(), v.number(), v.boolean()]));
const Row = v.record(v.string(), Cell);
const Grouped = v.pipe(
  v.object({
    rows: v.array(Row),
    row_count: v.pipe(v.number(), v.safeInteger(), v.minValue(0), v.maxValue(10_000)),
    measures: v.array(v.string()),
    group_by: v.array(v.string()),
    ...Freshness,
  }),
  v.check((value) => value.rows.length === value.row_count, "The row count does not match the results."),
);

export type QueryCell = v.InferOutput<typeof Cell>;
export type QueryRow = v.InferOutput<typeof Row>;
export type ScalarResult = { kind: "scalar" } & v.InferOutput<typeof Scalar>;
export type GroupedResult = { kind: "series" | "breakdown" } & v.InferOutput<typeof Grouped>;

export async function fetchDashboardQuery(options: {
  project: string;
  query: LiveQuery;
  csrfToken: string;
  signal: AbortSignal;
}): Promise<ScalarResult | GroupedResult> {
  const path: ApiPath = `${dashboardPath(options.project)}/query`;
  const response = await send(path, {
    method: "POST",
    csrfToken: options.csrfToken,
    json: options.query,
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
  return { kind: options.query.kind, ...await readBody(path, response, Grouped) };
}
