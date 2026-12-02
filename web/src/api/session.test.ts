import * as v from "valibot";
import { describe, expect, it } from "vitest";
import { findProject, SessionSchema } from "./session.ts";

const wire = {
  user: { id: "usr_1", name: null, email: "ada@example.com" },
  orgs: [
    {
      id: "org_1",
      slug: "acme",
      name: "Acme",
      role: "owner",
      projects: [{ id: "prj_1", slug: "storefront", name: "Storefront", actions: ["dashboards.edit"] }],
    },
  ],
  flags: {},
};

describe("SessionSchema", () => {
  it("turns the wire session into the app's model", () => {
    const session = v.parse(SessionSchema, wire);
    expect(session.user.displayName).toBe("ada@example.com");
    expect(findProject(session, "acme", "storefront")).toEqual({
      id: "prj_1",
      slug: "storefront",
      name: "Storefront",
      org: { slug: "acme", name: "Acme" },
    });
    expect(findProject(session, "acme", "payments")).toBeUndefined();
  });

  it("rejects a session whose project has no slug", () => {
    const broken = structuredClone(wire);
    broken.orgs[0]!.projects[0]!.slug = "";
    const result = v.safeParse(SessionSchema, broken);
    expect(result.success).toBe(false);
  });
});
