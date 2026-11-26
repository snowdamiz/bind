import { describe, expect, it } from "vitest";
import { labelProblem, slugify, slugProblem, suggestNames } from "./slug.ts";

describe("slugify", () => {
  it("turns a display name into a URL name", () => {
    expect(slugify("Acme Corp.")).toBe("acme-corp");
    expect(slugify("  Café   Ünïcode  ")).toBe("cafe-unicode");
    expect(slugify("iOS app (beta)")).toBe("ios-app-beta");
  });

  it("gives an empty slug for a name with no letters or digits", () => {
    expect(slugify("!!!")).toBe("");
  });
});

describe("slugProblem", () => {
  it("accepts the slugs the database accepts", () => {
    expect(slugProblem("org", "acme")).toBeNull();
    expect(slugProblem("project", "ios-app-2")).toBeNull();
  });

  it.each(["", "Acme", "acme--corp", "-acme", "acme-", "acme corp", "acme_corp"])("rejects %j", (slug) => {
    expect(slugProblem("org", slug)).not.toBeNull();
  });

  it("refuses slugs that the app's own routes use", () => {
    for (const slug of ["login", "new", "account"]) expect(slugProblem("org", slug)).toContain("taken by a page");
    expect(slugProblem("project", "settings")).toContain("taken by a page");
    expect(slugProblem("project", "new")).toBeNull();
  });
});

describe("suggestNames", () => {
  it("names the organization after a company email domain", () => {
    expect(suggestNames({ email: "ada@acme.io", displayName: "Ada Lovelace" })).toEqual({ org: "Acme", project: "Acme app" });
    expect(suggestNames({ email: "ada@eu.night-shift.co.uk", displayName: "Ada" }).org).toBe("Night Shift");
  });

  it("names it after the person for a personal mailbox", () => {
    expect(suggestNames({ email: "ada@gmail.com", displayName: "Ada Lovelace" })).toEqual({ org: "Ada Lovelace", project: "My app" });
    expect(suggestNames({ email: "ada.l@icloud.com", displayName: "ada.l@icloud.com" }).org).toBe("ada.l");
  });
});

describe("labelProblem", () => {
  it("accepts service and environment names that drop into a snippet as is", () => {
    for (const value of ["checkout", "checkout-api", "web.v2", "prod_eu", "Production"]) expect(labelProblem(value)).toBeNull();
  });

  it.each(["", "check out", `say"hi`, "-api", "a/b"])("rejects %j", (value) => {
    expect(labelProblem(value)).not.toBeNull();
  });
});
