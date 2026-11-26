import { afterEach, describe, expect, it, vi } from "vitest";
import { ApiFailure } from "./client.ts";
import { createOnboarding, type OnboardingInput } from "./onboarding.ts";

const input: OnboardingInput = {
  org: { name: "Acme", slug: "acme" },
  project: { name: "Storefront", slug: "storefront" },
  service: "storefront",
  env: "production",
};

const SERVER = { id: "Srv12345", key: "bsk_Srv12345_9fK2mQ7xLp" };
const PUBLIC = { id: "Pub12345", key: "bpk_Pub12345_3hT8vN1cWz" };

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
