import { afterEach, describe, expect, it, vi } from "vitest";
import { ApiFailure } from "./client.ts";
import { createOnboarding, fetchInstallInfo, watchInstall, type OnboardingInput } from "./onboarding.ts";

const input: OnboardingInput = {
  org: { name: "Acme", slug: "acme" },
  project: { name: "Storefront", slug: "storefront" },
  service: "storefront",
  env: "production",
};

const SERVER = { id: "Srv12345", key: ["bsk", "Srv12345", "9fK2mQ7xLp"].join("_") };
const PUBLIC = { id: "Pub12345", key: ["bpk", "Pub12345", "3hT8vN1cWz"].join("_") };

function answer(status: number, body: unknown) {
  vi.stubGlobal("fetch", vi.fn(async () => new Response(JSON.stringify(body), { status })));
}

const created = (keys: unknown) => ({
  org: { id: "org_1", slug: "acme", name: "Acme" },
  project: { id: "4294967295", slug: "storefront", name: "Storefront" },
  env: "production",
  keys,
});

afterEach(() => vi.unstubAllGlobals());

describe("createOnboarding", () => {
  it("sends the CSRF token and returns both keys", async () => {
    answer(201, created({ server: SERVER, public: PUBLIC }));
    const result = await createOnboarding(input, "csrf_1");
    expect(result).toMatchObject({ kind: "created", project: { id: "4294967295" }, keys: { server: SERVER, public: PUBLIC } });
    const [, init] = vi.mocked(fetch).mock.calls[0]!;
    expect(new Headers(init?.headers).get("X-CSRF-Token")).toBe("csrf_1");
    expect(JSON.parse(String(init?.body))).toEqual(input);
  });

  it("refuses an answer that puts a server key where the device key goes", async () => {
    answer(201, created({ server: PUBLIC, public: SERVER }));
    await expect(createOnboarding(input, "csrf_1")).rejects.toMatchObject({ reason: { kind: "contract" } });
  });

  it("refuses a key whose id is not the key ID inside it", async () => {
    answer(201, created({ server: { ...SERVER, id: "Other123" }, public: PUBLIC }));
    await expect(createOnboarding(input, "csrf_1")).rejects.toBeInstanceOf(ApiFailure);
  });

  it("reports a taken slug with the API's message and fix", async () => {
    answer(409, { error: { code: "org_slug_taken", message: "acme is taken.", fix: "Choose another." } });
    expect(await createOnboarding(input, "csrf_1")).toEqual({
      kind: "slug_taken",
      error: { code: "org_slug_taken", message: "acme is taken.", fix: "Choose another." },
    });
  });

  it("tells the form the session ended on 401", async () => {
    answer(401, { error: { code: "unauthenticated", message: "Sign in.", fix: "Sign in." } });
    expect(await createOnboarding(input, "csrf_1")).toEqual({ kind: "signed_out" });
  });
});

const record = (received_at: string) => ({
  ingest_origin: "https://ingest.example.com",
  first_record: { received_at, service: "web", env: "production", release: null, severity: 9, body: "hi", shape: { kind: "no_repo" } },
});

describe("fetchInstallInfo", () => {
  it.each([
    ["2026-11-20T09:14:03Z", "2026-11-20T09:14:03.000Z"],
    ["2026-11-20T09:14:03.123456789Z", "2026-11-20T09:14:03.123Z"],
    ["2026-11-20T14:44:03.5+05:30", "2026-11-20T09:14:03.500Z"],
  ])("reads %s as a real instant", async (wire, iso) => {
    answer(200, record(wire));
    const info = await fetchInstallInfo("1");
    expect(info.firstRecord?.received_at.toISOString()).toBe(iso);
  });

  it.each(["2026-11-20T09:14:03+00", "2026-11-20 09:14:03.123456+00", "2026-11-20T09:14:03", "yesterday"])(
    "refuses %j, which a browser may not parse, as a contract failure",
    async (wire) => {
      answer(200, record(wire));
      await expect(fetchInstallInfo("1")).rejects.toMatchObject({ reason: { kind: "contract" } });
    },
  );
});

describe("fetchInstallInfo ingest_origin", () => {
  it.each(["https://ingest.example.com/", "https://ingest.example.com/v1", "ftp://ingest.example.com", "ingest.example.com"])(
    "refuses %j, which would break the OpenTelemetry endpoint",
    async (origin) => {
      answer(200, { ...record("2026-11-20T09:14:03Z"), ingest_origin: origin });
      await expect(fetchInstallInfo("1")).rejects.toMatchObject({ reason: { kind: "contract" } });
    },
  );
});

class FakeSocket {
  static made: FakeSocket[] = [];
  onopen: (() => void) | null = null;
  onmessage: ((event: { data: string }) => void) | null = null;
  onclose: (() => void) | null = null;
  constructor(readonly url: string) {
    FakeSocket.made.push(this);
  }
  close() {}
  deliver(data: unknown) {
    this.onmessage?.({ data: JSON.stringify(data) });
  }
}

describe("watchInstall", () => {
  it("ignores a frame that arrives after it stopped, so another project's record never shows", () => {
    FakeSocket.made = [];
    vi.stubGlobal("WebSocket", FakeSocket);
    vi.stubGlobal("window", { location: { href: "https://app.example.com/acme/storefront/onboarding/install" } });
    const seen: unknown[] = [];
    const stop = watchInstall("7", { onStatus: () => {}, onFirstRecord: (r) => seen.push(r) });
    const socket = FakeSocket.made[0]!;
    expect(socket.url).toBe("wss://app.example.com/v1/projects/7/onboarding/install/live");

    socket.deliver({ type: "install", first_record: null });
    stop();
    socket.deliver({ type: "install", first_record: record("2026-11-20T09:14:03Z").first_record });
    expect(seen).toEqual([null]);
  });
});
