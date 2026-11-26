import { afterEach, describe, expect, it, vi } from "vitest";
import { queryLogs, type LogsQueryBody } from "./logs.ts";

const body: LogsQueryBody = { kind: "logs", from_ns: "1795701600000000000", until_ns: "1795705200000000000", limit: 200 };

const row = (ts: string, seq: string) => ({
  ts_ns: ts,
  rec_seq: seq,
  env: "production",
  service: "checkout",
  release: "2026.11.26-1",
  severity: 17,
  template_id: "18446744073709551615",
  event_id: "9007199254740993",
  body: "payment failed",
});

function answer(status: number, json: unknown) {
  vi.stubGlobal("fetch", vi.fn(async () => new Response(JSON.stringify(json), { status })));
}

afterEach(() => vi.unstubAllGlobals());

describe("queryLogs", () => {
  it("posts the query with the session's CSRF token and keeps IDs exact", async () => {
    answer(200, { rows: [row("1795705199999999999", "18446744073709551615")], next_cursor: { ts_ns: "1795705199999999999", rec_seq: "18446744073709551615" } });
    const result = await queryLogs("4294967295", body, "csrf_1");
    const [url, init] = vi.mocked(fetch).mock.calls[0]!;
    expect(url).toBe("/v1/projects/4294967295/logs/query");
    expect(init?.method).toBe("POST");
    expect(init?.credentials).toBe("include");
    expect(new Headers(init?.headers).get("X-CSRF-Token")).toBe("csrf_1");
    expect(JSON.parse(String(init?.body))).toEqual(body);
    expect(result).toEqual({
      kind: "page",
      page: {
        rows: [
          {
            tsNs: 1_795_705_199_999_999_999n,
            recSeq: 18_446_744_073_709_551_615n,
            env: "production",
            service: "checkout",
            release: "2026.11.26-1",
            severity: 17,
            templateId: "18446744073709551615",
            eventId: "9007199254740993",
            body: "payment failed",
          },
        ],
        next: { tsNs: 1_795_705_199_999_999_999n, recSeq: 18_446_744_073_709_551_615n },
      },
    });
  });

  it("refuses IDs sent as JSON numbers, which lose digits", async () => {
    answer(200, { rows: [{ ...row("1795705100000000000", "1"), event_id: 9007199254740993 }], next_cursor: null });
    await expect(queryLogs("1", body, "csrf_1")).rejects.toMatchObject({ reason: { kind: "contract" } });
  });

  it("refuses rows out of order or outside the range", async () => {
    answer(200, { rows: [row("1795705100000000000", "1"), row("1795705100000000000", "2")], next_cursor: null });
    await expect(queryLogs("1", body, "csrf_1")).rejects.toMatchObject({ reason: { kind: "contract" } });
    answer(200, { rows: [row("1795705200000000000", "1")], next_cursor: null });
    await expect(queryLogs("1", body, "csrf_1")).rejects.toMatchObject({ reason: { kind: "contract", detail: expect.stringContaining("outside") } });
  });

  it("returns a refusal with the API's message and fix", async () => {
    const error = { code: "logs_query_invalid", message: "Too many filters.", fix: "Use 16 or fewer." };
    answer(422, { error });
    expect(await queryLogs("1", body, "csrf_1")).toEqual({ kind: "refused", status: 422, error });
  });

  it("treats a route the API does not have as a failure, not an empty page", async () => {
    vi.stubGlobal("fetch", vi.fn(async () => new Response("Not Found", { status: 404 })));
    await expect(queryLogs("1", body, "csrf_1")).rejects.toMatchObject({ reason: { kind: "status", status: 404 } });
  });

  it("reports a signed-out session", async () => {
    answer(401, { error: { code: "unauthenticated", message: "Sign in.", fix: "" } });
    expect(await queryLogs("1", body, "csrf_1")).toEqual({ kind: "signed_out" });
  });
});
