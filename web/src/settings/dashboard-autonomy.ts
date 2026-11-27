import * as v from "valibot";
import { readBody, readError, send, unexpectedStatus, type ApiPath } from "../api/client.ts";
import { decimal, I64_MAX } from "../api/wire.ts";

const Mode = v.picklist(["automatic", "suggest_only", "off"]);
const State = v.object({
  mode: Mode,
  version: decimal(I64_MAX, "a policy version"),
  can_edit: v.boolean(),
});

export type DashboardAutonomyMode = v.InferOutput<typeof Mode>;
export type DashboardAutonomy = v.InferOutput<typeof State>;

function autonomyPath(projectId: string): ApiPath {
  return `/v1/projects/${encodeURIComponent(projectId)}/settings/dashboard-autonomy`;
}

export async function fetchDashboardAutonomy(projectId: string) {
  const path = autonomyPath(projectId);
  const response = await send(path);
  if (!response.ok) throw unexpectedStatus(path, response, await readError(response));
  return readBody(path, response, State);
}

export async function saveDashboardAutonomy(projectId: string, mode: DashboardAutonomyMode,
  expectedVersion: DashboardAutonomy["version"], csrfToken: string) {
  const path = autonomyPath(projectId);
  const response = await send(path, { method: "POST", csrfToken, json: { mode, expected_version: expectedVersion } });
  if (!response.ok) throw unexpectedStatus(path, response, await readError(response));
  return readBody(path, response, State);
}
