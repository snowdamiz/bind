import * as v from "valibot";
import { readBody, readError, send, unexpectedStatus, type ApiPath } from "./client.ts";
import { DashboardRevisionSchema } from "./dashboard-history.ts";
import { Instant } from "./wire.ts";

const SuggestionId = v.pipe(v.string(), v.uuid(), v.brand("DashboardSuggestionId"));
const Suggestion = v.object({
  id: SuggestionId,
  reason: v.pipe(v.string(), v.nonEmpty(), v.maxLength(500)),
  score: v.pipe(v.number(), v.minValue(0.35), v.maxValue(1)),
  expected_revision: v.nullable(DashboardRevisionSchema),
  expires_at: Instant,
  operation_count: v.pipe(v.number(), v.integer(), v.minValue(1), v.maxValue(128)),
  can_accept: v.boolean(),
  preview: v.pipe(v.array(v.object({ summary: v.string(), title: v.optional(v.string()) })), v.maxLength(128)),
});
const Inbox = v.object({ suggestions: v.pipe(v.array(Suggestion), v.maxLength(10)) });

export type DashboardSuggestion = v.InferOutput<typeof Suggestion>;

function suggestionsPath(projectId: string): ApiPath {
  return `/v1/projects/${encodeURIComponent(projectId)}/dashboard/suggestions`;
}

export async function fetchDashboardSuggestions(projectId: string) {
  const path = suggestionsPath(projectId);
  const response = await send(path);
  if (!response.ok) throw unexpectedStatus(path, response, await readError(response));
  return readBody(path, response, Inbox);
}

export async function dismissDashboardSuggestion(projectId: string, id: DashboardSuggestion["id"], csrfToken: string) {
  const path: ApiPath = `${suggestionsPath(projectId)}/${id}/dismiss`;
  const response = await send(path, { method: "POST", csrfToken, json: {} });
  if (!response.ok) throw unexpectedStatus(path, response, await readError(response));
  return readBody(path, response, v.object({ status: v.literal("dismissed") }));
}

export async function acceptDashboardSuggestion(projectId: string, suggestion: DashboardSuggestion, csrfToken: string) {
  const path: ApiPath = `${suggestionsPath(projectId)}/${suggestion.id}/accept`;
  const response = await send(path, { method: "POST", csrfToken, json: { expected_revision: suggestion.expected_revision } });
  if (!response.ok) throw unexpectedStatus(path, response, await readError(response));
  return readBody(path, response, v.object({ revision: DashboardRevisionSchema }));
}
