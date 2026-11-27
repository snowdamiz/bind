import * as v from "valibot";
import { formatInstant, parseSignedInstant } from "../logs/time.ts";
import { isEventTypeId, type EventTypeId } from "../dashboard/controls/query-ir.ts";
import type { ReadWindow } from "./dashboard.ts";
import { readBody, readError, send, unexpectedStatus, type ApiPath } from "./client.ts";

const timestamp = v.pipe(v.string(), v.check((text) => parseSignedInstant(text) !== null, "Use an RFC 3339 annotation time."));
const id = v.pipe(v.string(), v.nonEmpty());
const ParserChange = v.object({
  id,
  kind: v.literal("parser_changes"),
  timestamp,
  specVersion: v.pipe(v.number(), v.integer(), v.minValue(1), v.maxValue(4_294_967_295)),
  templateId: v.pipe(v.string(), v.regex(/^tpl_[0-9A-Za-z]{1,64}$/)),
  eventTypes: v.tuple([v.pipe(v.string(), v.check(isEventTypeId, "Use a registry event ID."))]),
  summary: v.pipe(v.string(), v.nonEmpty()),
});
const Deploy = v.object({
  id,
  kind: v.literal("deploys"),
  timestamp,
  service: v.pipe(v.string(), v.nonEmpty()),
  release: v.pipe(v.string(), v.nonEmpty()),
  commitSha: v.optional(v.pipe(v.string(), v.regex(/^[0-9a-f]{40}$/))),
  commitUrl: v.optional(v.string()),
  origin: v.picklist(["first_release_record", "deployment_status", "push"]),
});
const Annotations = v.object({
  annotations: v.pipe(v.array(v.variant("kind", [ParserChange, Deploy])), v.maxLength(250)),
  truncated: v.boolean(),
});

export type SupportedAnnotationSource = "deploys" | "parser_changes";

export async function fetchAnnotations(
  project: string,
  window: ReadWindow,
  sources: readonly SupportedAnnotationSource[],
  eventTypes: readonly EventTypeId[],
  signal: AbortSignal,
) {
  const params = new URLSearchParams({
    from: formatInstant(BigInt(window.from_ns)), until: formatInstant(BigInt(window.until_ns)),
    sources: sources.join(","),
  });
  if (eventTypes.length) params.set("event_types", eventTypes.join(","));
  const path: ApiPath = `/v1/projects/${encodeURIComponent(project)}/annotations?${params.toString()}`;
  const response = await send(path, { method: "GET", signal });
  if (!response.ok) throw unexpectedStatus(path, response, await readError(response));
  return readBody(path, response, Annotations);
}
