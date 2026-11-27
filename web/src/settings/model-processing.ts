import * as v from "valibot";
import { readBody, readError, send, unexpectedStatus, type ApiPath } from "../api/client.ts";
import { decimal, I64_MAX } from "../api/wire.ts";

const State = v.object({
  enabled: v.boolean(),
  revision: v.pipe(decimal(I64_MAX, "a model-processing revision"), v.brand("ModelProcessingRevision")),
  can_edit: v.boolean(),
});

export type ModelProcessing = v.InferOutput<typeof State>;

function modelProcessingPath(projectId: string): ApiPath {
  return `/v1/projects/${encodeURIComponent(projectId)}/settings/model-processing`;
}

export async function fetchModelProcessing(projectId: string) {
  const path = modelProcessingPath(projectId);
  const response = await send(path);
  if (!response.ok) throw unexpectedStatus(path, response, await readError(response));
  return readBody(path, response, State);
}

export async function saveModelProcessing(input: {
  projectId: string;
  enabled: boolean;
  expectedRevision: ModelProcessing["revision"];
  csrfToken: string;
}) {
  const path = modelProcessingPath(input.projectId);
  const response = await send(path, {
    method: "POST",
    csrfToken: input.csrfToken,
    json: { enabled: input.enabled, expected_revision: input.expectedRevision },
  });
  if (!response.ok) throw unexpectedStatus(path, response, await readError(response));
  return readBody(path, response, State);
}
