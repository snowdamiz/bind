import * as v from "valibot";
import { readBody, readError, send, unexpectedStatus, type ApiPath } from "./client.ts";
import { decimal, I64_MAX, Instant } from "./wire.ts";

export const DashboardRevisionSchema = v.pipe(decimal(I64_MAX, "a revision"), v.check((text) => text !== "0"), v.brand("DashboardRevision"));

export type DashboardRevision = v.InferOutput<typeof DashboardRevisionSchema>;

export function readRevision(input: unknown): DashboardRevision | null {
  const parsed = v.safeParse(DashboardRevisionSchema, input);
  return parsed.success ? parsed.output : null;
}

const KnownChange = v.object({
  op: v.pipe(v.string(), v.nonEmpty()),
  reason: v.optional(v.string()),
  item: v.optional(v.string()),
  page: v.optional(v.string()),
  items: v.optional(v.array(v.string())),
  pages: v.optional(v.array(v.string())),
});

const Change = v.pipe(v.unknown(), v.transform((value) => {
  const parsed = v.safeParse(KnownChange, value);
  return parsed.success ? parsed.output : null;
}));

const Entry = v.object({
  revision: DashboardRevisionSchema,
  reverts_revision: v.nullable(DashboardRevisionSchema),
  actor: v.object({ kind: v.picklist(["user", "agent", "chat"]), id: v.string() }),
  summary: v.string(),
  changes: v.array(Change),
  suggested: v.pipe(v.number(), v.integer(), v.minValue(0)),
  created_at: Instant,
});

const History = v.object({
  head_revision: v.nullable(DashboardRevisionSchema),
  can_revert: v.boolean(),
  entries: v.array(Entry),
  next_before: v.nullable(DashboardRevisionSchema),
});

export type DashboardEntry = v.InferOutput<typeof Entry>;
export type DashboardChange = v.InferOutput<typeof KnownChange>;

function historyPath(projectId: string): ApiPath {
  return `/v1/projects/${encodeURIComponent(projectId)}/dashboard/changelog`;
}

export async function fetchDashboardHistory(projectId: string, before: DashboardRevision | null) {
  const path: ApiPath = before === null ? historyPath(projectId) : `${historyPath(projectId)}?before=${before}`;
  const response = await send(path);
  if (!response.ok) throw unexpectedStatus(path, response, await readError(response));
  return readBody(path, response, History);
}

type RevertRequest = {
  projectId: string;
  target: DashboardRevision;
  expectedHead: DashboardRevision;
  csrfToken: string;
};

export async function revertDashboardEntry(request: RevertRequest) {
  const path: ApiPath = `${historyPath(request.projectId)}/${request.target}/revert`;
  const response = await send(path, {
    method: "POST",
    csrfToken: request.csrfToken,
    json: { expected_revision: request.expectedHead },
  });
  if (!response.ok) {
    return { kind: "rejected" as const, status: response.status, error: await readError(response) };
  }
  const { revision } = await readBody(path, response, v.object({ revision: DashboardRevisionSchema }));
  return { kind: "reverted" as const, revision };
}
