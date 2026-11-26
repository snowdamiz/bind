import { describe, expect, it } from "vitest";
import { isAuthorizationUrl } from "./auth.ts";

const APP = "https://app.bind.example";

describe("isAuthorizationUrl", () => {
  it("accepts GitHub's authorize page with its query", () => {
    expect(isAuthorizationUrl("https://github.com/login/oauth/authorize?client_id=abc&state=xyz", APP)).toBe(true);
  });

  it("accepts a page on the app's own origin", () => {
    expect(isAuthorizationUrl(`${APP}/mock/authorize?state=xyz`, APP)).toBe(true);
  });

  it.each([
    ["another host", "https://evil.example/login/oauth/authorize"],
    ["a lookalike host", "https://github.com.evil.example/login/oauth/authorize"],
    ["plain HTTP to GitHub", "http://github.com/login/oauth/authorize"],
    ["another GitHub page", "https://github.com/settings/applications"],
    ["credentials in the URL", "https://evil.example@github.com/login/oauth/authorize"],
    ["a relative path", "/login/oauth/authorize"],
    ["a javascript URL", "javascript:alert(1)"],
    ["an empty string", ""],
  ])("refuses %s", (_, raw) => {
    expect(isAuthorizationUrl(raw, APP)).toBe(false);
  });
});
