import { describe, expect, it } from "vitest";
import { fieldErrors, onboardingInput, trimFields, type Fields } from "./new-form.ts";

const filled: Fields = {
  orgName: " Acme ",
  orgSlug: "acme",
  projectName: "Storefront",
  projectSlug: "storefront",
  service: "storefront",
  env: "production",
};

describe("the /new form", () => {
  it("sends the trimmed names in the POST /v1/onboarding shape", () => {
    const fields = trimFields(filled);
    expect(fieldErrors(fields)).toEqual({});
    expect(onboardingInput(fields)).toEqual({
      org: { name: "Acme", slug: "acme" },
      project: { name: "Storefront", slug: "storefront" },
      service: "storefront",
      env: "production",
    });
  });

  it("names every field that cannot be sent", () => {
    const errors = fieldErrors(trimFields({ orgName: " ", orgSlug: "new", projectName: "", projectSlug: "settings", service: "", env: "prod env" }));
    expect(Object.keys(errors).sort()).toEqual(["env", "orgName", "orgSlug", "projectName", "projectSlug", "service"]);
  });

  it("reports a field that still follows another only when its source is fine", () => {
    const fields = trimFields({ ...filled, orgName: "", orgSlug: "", projectName: "", projectSlug: "", service: "" });
    const following = new Set(["orgSlug", "projectSlug", "service"] as const);
    expect(Object.keys(fieldErrors(fields, following)).sort()).toEqual(["orgName", "projectName"]);
    expect(Object.keys(fieldErrors({ ...fields, orgName: "!!!" }, following)).sort()).toEqual(["orgSlug", "projectName"]);
  });
});
