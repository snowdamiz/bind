import { compareLines, type LogCursor, type LogLine, type LogPage } from "../api/logs.ts";

// The page holds at most this many lines. Virtual scrolling bounds what is rendered, and this bounds memory.
export const ROW_CAP = 10_000;

export type Older =
  | { kind: "more"; cursor: LogCursor }
  | { kind: "loading"; cursor: LogCursor }
  | { kind: "failed"; cursor: LogCursor; error: unknown }
  | { kind: "end" }
  | { kind: "capped" };

// rows and pending stay sorted newest first and hold each line once.
export type Stream = {
  rows: readonly LogLine[];
  older: Older;
  pending: readonly LogLine[];
  gap: boolean;
  received: number;
};

const cursorOf = (line: LogLine): LogCursor => ({ tsNs: line.tsNs, recSeq: line.recSeq });

export function loaded(page: LogPage, cap = ROW_CAP): Stream {
  const rows = page.rows.slice(0, cap);
  const last = rows.at(-1);
  const older: Older =
    rows.length < page.rows.length && last ? { kind: "more", cursor: cursorOf(last) } : page.next ? { kind: "more", cursor: page.next } : { kind: "end" };
  return { rows, older, pending: [], gap: false, received: 0 };
}

function contains(rows: readonly LogLine[], line: LogLine): boolean {
  let low = 0;
  let high = rows.length - 1;
  while (low <= high) {
    const mid = (low + high) >> 1;
    const order = compareLines(rows[mid]!, line);
    if (order === 0) return true;
    if (order < 0) low = mid + 1;
    else high = mid - 1;
  }
  return false;
}

function sortedUnique(batch: readonly LogLine[]): LogLine[] {
  const sorted = [...batch].sort(compareLines);
  return sorted.filter((line, i) => i === 0 || compareLines(sorted[i - 1]!, line) !== 0);
}

// Merges two newest-first lists into one array of at most cap lines, keeping one copy of a line both hold.
// added counts the lines only b had. cut says whether lines fell past the cap.
function merge(a: readonly LogLine[], b: readonly LogLine[], cap: number): { lines: LogLine[]; added: number; cut: boolean } {
  const lines = new Array<LogLine>(Math.min(cap, a.length + b.length));
  let i = 0;
  let j = 0;
  let n = 0;
  let added = 0;
  while (n < lines.length && (i < a.length || j < b.length)) {
    const x = a[i];
    const y = b[j];
    if (!y || (x && compareLines(x, y) < 0)) {
      lines[n++] = x!;
      i += 1;
    } else if (!x || compareLines(x, y) > 0) {
      lines[n++] = y;
      j += 1;
      added += 1;
    } else {
      lines[n++] = x;
      i += 1;
      j += 1;
    }
  }
  lines.length = n;
  const cut = i < a.length || j < b.length;
  for (; j < b.length; j++) if (!contains(a, b[j]!)) added += 1;
  return { lines, added, cut };
}

const moreAfter = (lines: readonly LogLine[]): Older => ({ kind: "more", cursor: cursorOf(lines.at(-1)!) });

// While following, live lines join the list at once and the oldest fall off its end, where paging can
// reach them again. While paused, they wait in pending so the list does not move under the reader.
export function takeLive(stream: Stream, batch: readonly LogLine[], following: boolean, cap = ROW_CAP): Stream {
  const fresh = sortedUnique(batch).filter((line) => !contains(stream.rows, line));
  if (following) {
    const { lines, added, cut } = merge(stream.rows, fresh, cap);
    return { ...stream, rows: lines, older: cut ? moreAfter(lines) : stream.older, received: stream.received + added };
  }
  const { lines, added, cut } = merge(stream.pending, fresh, cap);
  return { ...stream, pending: lines, gap: stream.gap || cut, received: stream.received + added };
}

// A pending list that overflowed no longer meets the shown lines, so it replaces them and paging fills the gap.
export function release(stream: Stream, cap = ROW_CAP): Stream {
  if (stream.pending.length === 0) return stream;
  if (stream.gap) return { ...stream, rows: stream.pending, pending: [], gap: false, older: moreAfter(stream.pending) };
  const { lines, cut } = merge(stream.rows, stream.pending, cap);
  return { ...stream, rows: lines, pending: [], gap: false, older: cut ? moreAfter(lines) : stream.older };
}

export function olderStarted(stream: Stream): Stream {
  const older = stream.older;
  if (older.kind !== "more" && older.kind !== "failed") return stream;
  return { ...stream, older: { kind: "loading", cursor: older.cursor } };
}

const sameCursor = (a: LogCursor, b: LogCursor) => compareLines(a, b) === 0;

// A page for a cursor the stream has since moved past, after a trim or a release, is dropped.
export function olderLoaded(stream: Stream, cursor: LogCursor, page: LogPage, cap = ROW_CAP): Stream {
  if (stream.older.kind !== "loading" || !sameCursor(stream.older.cursor, cursor)) return stream;
  const rows = [...stream.rows, ...page.rows];
  if (rows.length >= cap && (page.next || rows.length > cap)) return { ...stream, rows: rows.slice(0, cap), older: { kind: "capped" } };
  return { ...stream, rows, older: page.next ? { kind: "more", cursor: page.next } : { kind: "end" } };
}

export function olderFailed(stream: Stream, cursor: LogCursor, error: unknown): Stream {
  if (stream.older.kind !== "loading" || !sameCursor(stream.older.cursor, cursor)) return stream;
  return { ...stream, older: { kind: "failed", cursor, error } };
}

export function newestNs(stream: Stream): bigint | null {
  return stream.pending[0]?.tsNs ?? stream.rows[0]?.tsNs ?? null;
}
