import type { SearchParams, SetSearchParams } from "@solidjs/router";
import { wireCursor, type LogCursor, type LogsQueryBody } from "../api/logs.ts";
import { decodeFilters, encodeFilters, textProblem, type LogFilter } from "./filters.ts";
import { DEFAULT_PRESET, findPreset, formatInstant, INT64_MAX, parseInstant, type Bounds, type TimeRange } from "./time.ts";

// Every part of the view lives in the URL, so any view is a link a teammate can open (section 13).
export type LogView = { range: TimeRange; text: string; filters: LogFilter[]; live: boolean };

export const PAGE_SIZE = 200;

const first = (value: string | string[] | undefined) => (Array.isArray(value) ? value[0] : value);
const all = (value: string | string[] | undefined) => (value === undefined ? [] : Array.isArray(value) ? value : [value]);

export function parseView(search: Partial<SearchParams>): { view: LogView; ignored: string[] } {
  const ignored: string[] = [];

  let text = first(search.q) ?? "";
  if (textProblem(text)) {
    ignored.push("a search longer than 256 bytes");
    text = "";
  }

  let range: TimeRange = { kind: "relative", preset: DEFAULT_PRESET };
  const from = first(search.from);
  const until = first(search.until);
  if (from !== undefined || until !== undefined) {
    const fromNs = from === undefined ? null : parseInstant(from);
    const untilNs = until === undefined ? null : parseInstant(until);
    if (fromNs !== null && untilNs !== null && fromNs < untilNs) range = { kind: "absolute", fromNs, untilNs };
    else ignored.push("a time range that is not two RFC 3339 times in order");
  } else if (search.range !== undefined) {
    const preset = findPreset(first(search.range));
    if (preset) range = { kind: "relative", preset: preset.id };
    else ignored.push(`the time range ${first(search.range)}`);
  }

  const decoded = decodeFilters(all(search.f));
  ignored.push(...decoded.ignored.map((entry) => `the filter ${entry}`));

  let live = first(search.live) === "1";
  if (live && range.kind === "absolute") {
    ignored.push("live tail, which follows a relative time range");
    live = false;
  }

  return { view: { range, text, filters: decoded.filters, live }, ignored };
}

export function viewSearch(view: LogView): SetSearchParams {
  const relative = view.range.kind === "relative" ? view.range : null;
  const absolute = view.range.kind === "absolute" ? view.range : null;
  const filters = encodeFilters(view.filters);
  return {
    q: view.text || undefined,
    range: relative && relative.preset !== DEFAULT_PRESET ? relative.preset : undefined,
    from: absolute ? formatInstant(absolute.fromNs) : undefined,
    until: absolute ? formatInstant(absolute.untilNs) : undefined,
    f: filters.length > 0 ? filters : undefined,
    live: view.live ? "1" : undefined,
  };
}

export function viewKey(view: LogView): string {
  return JSON.stringify(viewSearch(view));
}

function baseBody(view: LogView, bounds: Bounds): LogsQueryBody {
  const text = view.text.trim();
  return {
    kind: "logs",
    from_ns: bounds.fromNs.toString(),
    until_ns: bounds.untilNs.toString(),
    ...(text ? { text } : {}),
    ...(view.filters.length > 0 ? { filters: view.filters } : {}),
  };
}

export function pageBody(view: LogView, bounds: Bounds, after: LogCursor | null): LogsQueryBody {
  if (!after) return { ...baseBody(view, bounds), limit: PAGE_SIZE };
  // The cursor must fall inside the range. A cursor taken from a live line lies past the history range, so
  // the page then ends just after it, which selects the same older lines.
  const untilNs = after.tsNs < bounds.untilNs ? bounds.untilNs : after.tsNs + 1n;
  return { ...baseBody(view, { fromNs: bounds.fromNs, untilNs }), limit: PAGE_SIZE, page_after: wireCursor(after) };
}

// Live tail asks for every matching line from the end of the history range on, so history and live never overlap.
export function liveBody(view: LogView, fromNs: bigint): LogsQueryBody {
  return baseBody(view, { fromNs, untilNs: INT64_MAX });
}
