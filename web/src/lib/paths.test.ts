import { describe, expect, it } from "vitest";
import { loginPath, projectPath, switchProjectPath } from "./paths.ts";

const payments = { slug: "payments", org: { slug: "acme" } };

describe("switchProjectPath", () => {
  it("keeps the area the user is in", () => {
    expect(switchProjectPath("/acme/storefront/alerts", payments)).toBe("/acme/payments/alerts");
  });

  it("drops what belongs to the old project, such as a dashboard page", () => {
    expect(switchProjectPath("/acme/storefront/dashboards/checkout-funnel", payments)).toBe("/acme/payments/dashboards");
  });

  it("falls back to dashboards outside a known area", () => {
    expect(switchProjectPath("/acme/storefront", payments)).toBe("/acme/payments/dashboards");
    expect(switchProjectPath("/acme/storefront/nope", payments)).toBe("/acme/payments/dashboards");
  });
});

describe("projectPath", () => {
  it("encodes slugs so a URL never breaks", () => {
    expect(projectPath({ slug: "a b", org: { slug: "x/y" } }, "logs")).toBe("/x%2Fy/a%20b/logs");
  });
});

describe("loginPath", () => {
  it("carries the page to come back to", () => {
    expect(loginPath("/acme/payments/logs?q=1")).toBe("/login?return_to=%2Facme%2Fpayments%2Flogs%3Fq%3D1");
  });

  it("stays short for the home page", () => {
    expect(loginPath("/")).toBe("/login");
  });
});
