import { describe, expect, it } from "vitest";
import type { LogLine } from "../api/logs.ts";
import { loaded, newestNs, olderFailed, olderLoaded, olderStarted, release, takeLive, type Stream } from "./stream.ts";

const BASE_TS = 1_795_000_000_000_000_000n;
const BASE_SEQ = 18_446_744_073_709_551_000n;

function line(n: number, tsOffset = n): LogLine {
  return {
    tsNs: BASE_TS + BigInt(tsOffset),
    recSeq: BASE_SEQ + BigInt(n),
    env: "production",
    service: "api",
    release: "1.0.0",
    severity: 9,
    templateId: "1",
    eventId: "0",
    body: `line ${n}`,
  };
}

const lines = (from: number, to: number) => Array.from({ length: to - from + 1 }, (_, i) => line(to - i));
const bodies = (rows: readonly LogLine[]) => rows.map((row) => Number(row.body.slice(5)));
const cursor = (n: number) => ({ tsNs: line(n).tsNs, recSeq: line(n).recSeq });

function historyOf(from: number, to: number, more: boolean): Stream {
  return loaded({ rows: lines(from, to), next: more ? cursor(from) : null });
}

describe("the log stream", () => {
  it("starts from the first page and pages older lines on its end", () => {
    let stream = historyOf(91, 100, true);
    expect(stream.older).toEqual({ kind: "more", cursor: cursor(91) });

    stream = olderStarted(stream);
    stream = olderLoaded(stream, cursor(91), { rows: lines(81, 90), next: null });
    expect(bodies(stream.rows)).toEqual(bodies(lines(81, 100)));
    expect(stream.older).toEqual({ kind: "end" });
  });

  it("drops a page for a cursor the stream has moved past", () => {
    const stream = olderStarted(historyOf(91, 100, true));
    expect(olderLoaded(stream, cursor(50), { rows: lines(40, 49), next: null })).toBe(stream);
    expect(olderFailed(stream, cursor(50), new Error("late"))).toBe(stream);
    expect(olderFailed(stream, cursor(91), new Error("down")).older.kind).toBe("failed");
  });

  it("stops paging at the cap", () => {
    let stream = loaded({ rows: lines(15, 20), next: cursor(15) }, 8);
    stream = olderLoaded(olderStarted(stream), cursor(15), { rows: lines(9, 14), next: cursor(9) }, 8);
    expect(stream.rows).toHaveLength(8);
    expect(stream.older).toEqual({ kind: "capped" });
  });

  it("puts live lines on top while following, newest first, each once", () => {
    let stream = historyOf(1, 5, false);
    stream = takeLive(stream, [line(7), line(6), line(7)], true);
    stream = takeLive(stream, [line(8), line(6)], true);
    expect(bodies(stream.rows)).toEqual([8, 7, 6, 5, 4, 3, 2, 1]);
    expect(stream.received).toBe(3);
    expect(stream.older).toEqual({ kind: "end" });
  });

  it("orders a late live line by its timestamp and sequence, not by arrival", () => {
    let stream = takeLive(historyOf(1, 2, false), [line(10), line(12)], true);
    stream = takeLive(stream, [line(11)], true);
    expect(bodies(stream.rows)).toEqual([12, 11, 10, 2, 1]);
  });

  it("drops the oldest lines past the cap and lets paging reach them again", () => {
    let stream = historyOf(1, 5, false);
    stream = takeLive(stream, lines(6, 9), true, 6);
    expect(bodies(stream.rows)).toEqual([9, 8, 7, 6, 5, 4]);
    expect(stream.older).toEqual({ kind: "more", cursor: cursor(4) });
    expect(stream.received).toBe(4);
  });

  it("holds live lines while paused and shows them on release", () => {
    let stream = historyOf(1, 3, false);
    stream = takeLive(stream, [line(4), line(5)], false);
    expect(bodies(stream.rows)).toEqual([3, 2, 1]);
    expect(bodies(stream.pending)).toEqual([5, 4]);
    expect(newestNs(stream)).toBe(line(5).tsNs);

    stream = release(stream);
    expect(bodies(stream.rows)).toEqual([5, 4, 3, 2, 1]);
    expect(stream.pending).toEqual([]);
  });

  it("caps the list when held lines join it, and pages on from the last kept line", () => {
    let stream = takeLive(historyOf(1, 4, false), lines(5, 7), false, 6);
    stream = release(stream, 6);
    expect(bodies(stream.rows)).toEqual([7, 6, 5, 4, 3, 2]);
    expect(stream.older).toEqual({ kind: "more", cursor: cursor(2) });
  });

  it("skips a held line that is already shown, as a reconnect replays it", () => {
    let stream = takeLive(historyOf(1, 2, false), [line(3)], true);
    stream = takeLive(stream, [line(3), line(4)], false);
    expect(bodies(stream.pending)).toEqual([4]);
    expect(stream.received).toBe(2);
  });

  it("replaces the list with the newest lines when the held lines overflow, and pages into the gap", () => {
    let stream = historyOf(1, 3, false);
    stream = takeLive(stream, lines(10, 20), false, 5);
    expect(stream.gap).toBe(true);
    expect(stream.received).toBe(11);

    stream = release(stream, 5);
    expect(bodies(stream.rows)).toEqual([20, 19, 18, 17, 16]);
    expect(stream.older).toEqual({ kind: "more", cursor: cursor(16) });
  });

  it("keeps rec_seq values past 2^53 apart", () => {
    const a = { ...line(1, 0), recSeq: 18_446_744_073_709_551_615n };
    const b = { ...line(2, 0), recSeq: 18_446_744_073_709_551_614n };
    const stream = takeLive(historyOf(0, 0, false), [b, a], true);
    expect(stream.rows.map((row) => row.recSeq)).toEqual([a.recSeq, b.recSeq, line(0).recSeq]);
  });
});
