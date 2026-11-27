import * as v from "valibot";
import { ApiFailure, readBody, readError, send, unexpectedStatus, type ApiPath } from "./client.ts";
import { DashboardRevisionSchema } from "./dashboard-history.ts";
import { decimal, I64_MAX } from "./wire.ts";

export const DashboardRunId = v.pipe(
  v.string(),
  v.regex(/^[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}$/),
  v.check((id) => id !== "00000000-0000-0000-0000-000000000000"),
  v.brand("DashboardRunId"),
);

const Receipt = v.object({
  admission: v.picklist(["admitted", "replay"]),
  run_id: DashboardRunId,
  run_status: v.picklist(["active", "finished", "abandoned", "expired", "stale_revision", "deletion_changed", "policy_off"]),
  dispatch: v.picklist(["pending", "enqueued", "not_enqueued"]),
  arrange_job_id: v.nullable(v.pipe(v.string(), v.uuid())),
  cutoff_ns: decimal(I64_MAX, "a nanosecond timestamp"),
  base_revision: v.nullable(DashboardRevisionSchema),
  suggested: v.nullable(v.pipe(v.number(), v.safeInteger(), v.minValue(0))),
});

export type DashboardRunReceipt = v.InferOutput<typeof Receipt>;

export function newDashboardRunId() {
  return v.parse(DashboardRunId, crypto.randomUUID());
}

export async function requestDashboardRun(options: {
  projectId: string;
  id: v.InferOutput<typeof DashboardRunId>;
  csrfToken: string;
  signal: AbortSignal;
}): Promise<DashboardRunReceipt> {
  const path: ApiPath = `/v1/projects/${encodeURIComponent(options.projectId)}/dashboards/runs`;
  const response = await send(path, {
    method: "POST",
    csrfToken: options.csrfToken,
    signal: options.signal,
    json: { request_id: options.id },
  });
  if (response.status !== 200 && response.status !== 202) {
    throw unexpectedStatus(path, response, await readError(response));
  }
  const receipt = await readBody(path, response, Receipt);
  if (receipt.run_id !== options.id || receipt.admission !== (response.status === 202 ? "admitted" : "replay")) {
    const detail = "receipt does not match the request";
    throw new ApiFailure(path, { kind: "contract", detail }, `${path}: ${detail}.`);
  }
  return receipt;
}
