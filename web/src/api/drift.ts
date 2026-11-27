import * as v from "valibot";
import { readBody, readError, send, unexpectedStatus, type ApiPath } from "./client.ts";
import { decimal, I64_MAX, Instant, U64_MAX } from "./wire.ts";

const ProjectId = v.pipe(decimal(4_294_967_295n, "a project ID"), v.check((id) => id !== "0"), v.brand("DriftProjectId"));
const PositiveBigint = v.pipe(decimal(I64_MAX, "a drift ID"), v.check((id) => id !== "0"));
const RepoId = v.pipe(PositiveBigint, v.brand("DriftRepoId"));
const PullNumber = v.pipe(PositiveBigint, v.brand("DriftPullNumber"));
const ReportId = v.pipe(PositiveBigint, v.brand("DriftReportId"));
const FindingOffset = decimal(2_147_483_647n, "a finding cursor");
const FindingOrdinal = v.pipe(FindingOffset, v.check((id) => id !== "0"), v.brand("DriftFindingOrdinal"));
const Count = v.pipe(v.number(), v.integer(), v.minValue(0), v.maxValue(2_147_483_647));
const SiteId = v.nullable(decimal(U64_MAX, "an unsigned bigint"));
const Hole = v.nullable(decimal(I64_MAX, "a hole index"));

const Summary = v.object({
  report_id: ReportId,
  repo_id: RepoId,
  pull_number: PullNumber,
  head_sha: v.string(),
  base_sha: v.string(),
  published_at: v.pipe(v.string(), v.check((value) => v.is(Instant, value), "expected an RFC 3339 timestamp")),
  finding_count: Count,
  is_current: v.boolean(),
});

const FindingShape = v.object({
  ordinal: FindingOrdinal,
  kind: v.picklist([
    "callsite_added", "reworded", "field_added", "field_changed", "field_removed",
    "callsite_removed", "severity_changed", "became_dynamic", "pii_added",
  ]),
  level: v.picklist(["info", "warning", "breaking"]),
  base_site_id: SiteId,
  head_site_id: SiteId,
  base_hole: Hole,
  head_hole: Hole,
  template_id: SiteId,
  event_type_id: v.nullable(v.string()),
  field_id: v.nullable(v.string()),
  registry_ids_omitted: v.boolean(),
  pii_class: v.nullable(v.string()),
  item_ids: v.nullable(v.pipe(v.array(v.string()), v.maxLength(25))),
  alert_rule_ids: v.nullable(v.pipe(v.array(v.string()), v.maxLength(25))),
  item_count: v.nullable(Count),
  alert_rule_count: v.nullable(Count),
});

function matchesSample(ids: string[] | null, count: number | null): boolean {
  return count === null ? ids === null : ids?.length === Math.min(25, count);
}

const Finding = v.pipe(
  FindingShape,
  v.check((finding) =>
    matchesSample(finding.item_ids, finding.item_count) && matchesSample(finding.alert_rule_ids, finding.alert_rule_count),
    "reference samples do not match their impact counts"),
);

const ReportList = v.object({
  reports: v.pipe(v.array(Summary), v.maxLength(25)),
  next_before: v.nullable(ReportId),
});
const ReportPage = v.object({
  report: v.object({ ...Summary.entries, merge_base_sha: v.nullable(v.string()) }),
  findings: v.pipe(v.array(Finding), v.maxLength(20)),
  next_after_finding: v.nullable(FindingOrdinal),
});

const ListQuery = v.object({ before: v.nullable(ReportId) });
const Pull = v.object({ repoId: RepoId, pullNumber: PullNumber });
const ReportQuery = v.object({ ...Pull.entries, reportId: ReportId, after: v.nullable(FindingOffset) });
type Scope = { projectId: v.InferOutput<typeof ProjectId> };
type InboxRead = Scope & { kind: "inbox" } & v.InferOutput<typeof ListQuery>;
type HistoryRead = Scope & { kind: "history" } & v.InferOutput<typeof Pull> & v.InferOutput<typeof ListQuery>;
type ReportRead = Scope & { kind: "report" } & v.InferOutput<typeof ReportQuery>;
export type DriftRead = InboxRead | HistoryRead | ReportRead;
export type DriftSummary = v.InferOutput<typeof Summary>;
export type DriftFinding = v.InferOutput<typeof Finding>;
export type DriftList = v.InferOutput<typeof ReportList>;
export type DriftReport = v.InferOutput<typeof ReportPage>;
export type DriftPull = v.InferOutput<typeof Pull>;

export function parseDriftLocation(input: {
  projectId: string;
  params: { repo?: string; pull?: string; report?: string };
  search: string;
}): DriftRead | null {
  const project = v.safeParse(ProjectId, input.projectId);
  if (!project.success) return null;
  const projectId = project.output;
  const { repo, pull, report } = input.params;
  const query = new URLSearchParams(input.search);
  if (report !== undefined) {
    if (query.has("before") || query.getAll("after_finding").length > 1) return null;
    const result = v.safeParse(ReportQuery, { repoId: repo, pullNumber: pull, reportId: report, after: query.get("after_finding") });
    return result.success ? { kind: "report", projectId, ...result.output } : null;
  }
  if (query.has("after_finding") || query.getAll("before").length > 1) return null;
  const cursor = v.safeParse(ListQuery, { before: query.get("before") });
  if (!cursor.success) return null;
  if (repo === undefined && pull === undefined) return { kind: "inbox", projectId, ...cursor.output };
  const scope = v.safeParse(Pull, { repoId: repo, pullNumber: pull });
  return scope.success ? { kind: "history", projectId, ...scope.output, ...cursor.output } : null;
}

export function driftHistoryPath<Base extends string>(inbox: Base, pull: DriftPull): `${Base}/repos/${string}/pulls/${string}/reports` {
  return `${inbox}/repos/${pull.repoId}/pulls/${pull.pullNumber}/reports`;
}

function samePull(report: DriftSummary, pull: DriftPull): boolean {
  return report.repo_id === pull.repoId && report.pull_number === pull.pullNumber;
}

async function driftGet<S extends v.GenericSchema>(path: ApiPath, schema: S, signal: AbortSignal) {
  const response = await send(path, { method: "GET", signal });
  if (!response.ok) throw unexpectedStatus(path, response, await readError(response));
  return readBody(path, response, schema);
}

export async function fetchDriftList(read: InboxRead | HistoryRead, signal: AbortSignal): Promise<DriftList> {
  const inbox: ApiPath = `/v1/projects/${read.projectId}/drift`;
  const list = read.kind === "inbox" ? inbox : driftHistoryPath(inbox, read);
  const path: ApiPath = read.before === null ? list : `${list}?before=${read.before}`;
  const schema = v.pipe(ReportList, v.check(({ reports, next_before }) => {
    let previous = read.before;
    for (const report of reports) {
      if (read.kind === "inbox" ? !report.is_current : !samePull(report, read)) return false;
      if (previous !== null && BigInt(report.report_id) >= BigInt(previous)) return false;
      previous = report.report_id;
    }
    return next_before === null || (reports.length === 25 && next_before === previous);
  }, "reports do not match the requested scope or cursor"));
  return driftGet(path, schema, signal);
}

export async function fetchDriftReport(read: ReportRead, signal: AbortSignal): Promise<DriftReport> {
  const inbox: ApiPath = `/v1/projects/${read.projectId}/drift`;
  const reportPath: ApiPath = `${driftHistoryPath(inbox, read)}/${read.reportId}`;
  const path: ApiPath = read.after === null ? reportPath : `${reportPath}?after_finding=${read.after}`;
  const offset = Number(read.after ?? "0");
  const schema = v.pipe(ReportPage, v.check(({ report, findings, next_after_finding }) => {
    if (!samePull(report, read) || report.report_id !== read.reportId) return false;
    const expected = Math.max(0, Math.min(20, report.finding_count - offset));
    const next = offset + expected < report.finding_count ? String(offset + expected) : null;
    return findings.length === expected && next_after_finding === next
      && findings.every((finding, index) => finding.ordinal === String(offset + index + 1));
  }, "report or findings do not match the requested scope or cursor"));
  return driftGet(path, schema, signal);
}
