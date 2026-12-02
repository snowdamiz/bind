import { describe, expect, it } from "vitest";
import { safeReturnTo } from "./return-to.ts";

describe("safeReturnTo", () => {
  it("keeps a path inside the app, with its query and hash", () => {
    expect(safeReturnTo("/acme/storefront/logs?q=error#top")).toBe("/acme/storefront/logs?q=error#top");
  });

  it.each([
    ["missing", null],
    ["empty", ""],
    ["absolute URL", "https://evil.example/acme"],
    ["protocol-relative", "//evil.example/acme"],
    ["backslash host", "/\\evil.example"],
    ["tab-smuggled host", "/\t/evil.example"],
    ["relative path", "acme/storefront"],
    ["javascript URL", "javascript:alert(1)"],
  ])("sends a %s value to the home page", (_, raw) => {
    expect(safeReturnTo(raw)).toBe("/");
  });

  it("never returns to the sign-in pages, which would loop", () => {
    expect(safeReturnTo("/login")).toBe("/");
    expect(safeReturnTo("/login/confirm?token=abc")).toBe("/");
  });
});
