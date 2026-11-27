import * as v from "valibot";
import { formatInstant, parseSignedInstant } from "../logs/time.ts";
import { isEventTypeId, type EventTypeId } from "../dashboard/controls/query-ir.ts";
import type { ReadWindow } from "./dashboard.ts";
import { readBody, readError, send, unexpectedStatus, type ApiPath } from "./client.ts";

const ParserChanges = v.object({
  annotations: v.pipe(v.array(v.object({
    id: v.pipe(v.string(), v.nonEmpty()),
    kind: v.literal("parser_changes"),
    timestamp: v.pipe(v.string(), v.check((text) => parseSignedInstant(text) !== null, "Use an RFC 3339 publication time.")),
    specVersion: v.pipe(v.number(), v.integer(), v.minValue(1), v.maxValue(4_294_967_295)),
    templateId: v.pipe(v.string(), v.regex(/^tpl_[0-9A-Za-z]{1,64}$/)),
    eventTypes: v.tuple([v.pipe(v.string(), v.check(isEventTypeId, "Use a registry event ID."))]),
    summary: v.pipe(v.string(), v.nonEmpty()),
  })), v.maxLength(250)),
  truncated: v.boolean(),
});

export async function fetchParserChanges(project: string, window: ReadWindow, eventTypes: readonly EventTypeId[], signal: AbortSignal) {
  const params = new URLSearchParams({
    from: formatInstant(BigInt(window.from_ns)), until: formatInstant(BigInt(window.until_ns)),
  });
  if (eventTypes.length) params.set("event_types", eventTypes.join(","));
  const path: ApiPath = `/v1/projects/${encodeURIComponent(project)}/annotations?${params.toString()}`;
  const response = await send(path, { method: "GET", signal });
  if (!response.ok) throw unexpectedStatus(path, response, await readError(response));
  return readBody(path, response, ParserChanges);
}
