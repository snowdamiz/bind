import type { IncomingMessage, ServerResponse } from "node:http";

export const projectId = "4294967295";
export const repoId = "9223372036854775806";
export const otherRepoId = "9223372036854775805";
export const pullNumber = "9007199254740993";
export const reportId = "9223372036854775807";
export const otherReportId = "9223372036854775806";
export const priorReportId = "9223372036854775707";
export const inboxCursor = "9223372036854775585";
export const historyCursor = "9223372036854775684";
export const cookie = { name: "__Host-bind_session", value: "synthetic-drift" };

export const apiInbox = `/v1/projects/${projectId}/drift`;
export const apiHistory = `${apiInbox}/repos/${repoId}/pulls/${pullNumber}/reports`;
export const apiReport = `${apiHistory}/${reportId}`;

const session = {
  user: { id: "00000000-0000-4000-8000-000000000001", name: "Alana Drift", email: "alana@example.test" },
  orgs: [{
    id: "00000000-0000-4000-8000-000000000002", slug: "acme", name: "Acme",
    projects: [{ id: projectId, slug: "checkout", name: "Checkout" }, { id: "203", slug: "search", name: "Search" }],
  }],
  csrf_token: "synthetic-csrf",
};

function summary(report: string, repo: string, pull: string, count: number, isCurrent: boolean) {
  return {
    report_id: report, repo_id: repo, pull_number: pull, finding_count: count, is_current: isCurrent,
    head_sha: "a".repeat(40), base_sha: "b".repeat(40), published_at: "2026-11-27T14:40:37.456789Z",
  };
}

const current = summary(reportId, repoId, pullNumber, 46, true);
const other = summary(otherReportId, otherRepoId, pullNumber, 0, true);
const additional = Array.from({ length: 24 }, (_, index) =>
  summary(String(BigInt(reportId) - 200n - BigInt(index)), repoId, String(index + 1), 0, true));
const history = Array.from({ length: 26 }, (_, index) =>
  summary(String(BigInt(priorReportId) - BigInt(index)), repoId, pullNumber, 0, false));

const itemIds = Array.from({ length: 25 }, (_, index) => `itm_Checkout${index + 1}`);
const alertIds = Array.from({ length: 25 }, (_, index) => `alr_Checkout${index + 1}`);
const known = {
  kind: "field_removed", level: "breaking",
  base_site_id: "18446744073709551615", head_site_id: "18446744073709551614",
  base_hole: "9223372036854775807", head_hole: null, template_id: "18446744073709551615",
  event_type_id: "evt_Checkout", field_id: "fld_Total", registry_ids_omitted: false, pii_class: null,
  item_ids: itemIds, item_count: 31, alert_rule_ids: alertIds, alert_rule_count: 26,
};
const zero = {
  ...known, kind: "severity_changed", level: "warning", base_hole: null, field_id: null,
  item_ids: [], item_count: 0, alert_rule_ids: [], alert_rule_count: 0,
};
const unresolved = {
  ...zero, kind: "callsite_added", level: "info", base_site_id: null, template_id: null, event_type_id: null,
  item_ids: null, item_count: null, alert_rule_ids: null, alert_rule_count: null,
};
const pii = {
  ...zero, kind: "pii_added", head_hole: "0", event_type_id: null, field_id: "fld_Contact",
  registry_ids_omitted: true, pii_class: "email",
};
const findings = [
  known, zero, unresolved, pii,
  ...["reworded", "field_added", "field_changed", "callsite_removed", "became_dynamic"].map((kind) => ({ ...zero, kind })),
  ...Array.from({ length: 37 }, () => zero),
].map((finding, index) => ({ ordinal: String(index + 1), ...finding }));

function json(response: ServerResponse, body: unknown, status = 200) {
  if (response.destroyed) return;
  response.writeHead(status, { "Content-Type": "application/json", "Cache-Control": "no-store", Vary: "Origin" });
  response.end(JSON.stringify(body));
}

function error(response: ServerResponse, status: number, code: string, message: string, fix: string) {
  json(response, { error: { code, message, fix } }, status);
}

function list(response: ServerResponse, rows: typeof history, cursor: string | null) {
  const matching = cursor === null ? rows : rows.filter((row) => BigInt(row.report_id) < BigInt(cursor));
  const reports = matching.slice(0, 25);
  json(response, { reports, next_before: matching.length > 25 ? reports.at(-1)?.report_id : null });
}

type Reply = (send: (body: unknown, status?: number) => void, reply: () => void) => void;

export function createDriftFixture() {
  const requests: { method: string | undefined; path: string }[] = [];
  const fixture = {
    signedIn: true,
    superseded: false,
    revoked: false,
    requests,
    replies: new Map<string, Reply>(),
    middleware,
  };

  function middleware(request: IncomingMessage, response: ServerResponse, next: () => void) {
    const url = new URL(request.url ?? "/", "https://127.0.0.1");
    const { pathname, search, searchParams } = url;
    if (!pathname.startsWith("/v1/")) return next();
    const path = pathname + search;
    fixture.requests.push({ method: request.method, path });
    if (request.method !== "GET") return error(response, 405, "read_only", "Use GET.", "Open the inbox.");
    if (!fixture.signedIn || !(request.headers.cookie ?? "").split("; ").includes(`${cookie.name}=${cookie.value}`)) {
      return error(response, 401, "unauthenticated", "Sign in to view drift reports.", "Sign in and try again.");
    }

    function reply() {
      if (pathname === "/v1/session") return json(response, session);
      if (pathname === "/v1/projects/203/drift") return list(response, [], null);
      const selected = { ...current, is_current: !fixture.superseded };
      const before = searchParams.get("before");
      if (pathname === apiInbox) return list(response, [...(selected.is_current ? [selected] : []), other, ...additional], before);
      if (fixture.revoked) return missing();

      const pullPath = (row: typeof current) => `${apiInbox}/repos/${row.repo_id}/pulls/${row.pull_number}/reports`;
      const reportRows = [selected, ...history, other, ...additional];
      const pullHistory = reportRows.filter((row) => pathname === pullPath(row));
      if (pullHistory.length) return list(response, pullHistory, before);
      const report = reportRows.find((row) => pathname === `${pullPath(row)}/${row.report_id}`);
      if (!report) return missing();
      const after = Number(searchParams.get("after_finding") ?? 0);
      json(response, {
        report: { ...report, merge_base_sha: report.finding_count === 0 ? null : "c".repeat(40) },
        findings: report.finding_count === 0 ? [] : findings.slice(after, after + 20),
        next_after_finding: after + 20 < report.finding_count ? String(after + 20) : null,
      });
    }

    function missing() {
      return error(response, 404, "drift_report_not_found", "The drift report was not found.", "Reload the drift inbox.");
    }

    const override = fixture.replies.get(path);
    if (override) override((body, status) => json(response, body, status), reply);
    else reply();
  }
  return fixture;
}
