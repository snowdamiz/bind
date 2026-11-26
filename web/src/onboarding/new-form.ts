import type { OnboardingInput } from "../api/onboarding.ts";
import { labelProblem, slugProblem } from "../lib/slug.ts";

export type Fields = {
  orgName: string;
  orgSlug: string;
  projectName: string;
  projectSlug: string;
  service: string;
  env: string;
};

export type FieldName = keyof Fields;
export type FieldErrors = Partial<Record<FieldName, string>>;

export const DETAIL_FIELDS: readonly FieldName[] = ["orgSlug", "projectSlug", "service", "env"];

const CHECKS: Record<FieldName, (value: string) => string | null> = {
  orgName: (value) => (value === "" ? "Name your organization." : null),
  orgSlug: (value) => slugProblem("org", value),
  projectName: (value) => (value === "" ? "Name your project." : null),
  projectSlug: (value) => slugProblem("project", value),
  service: labelProblem,
  env: labelProblem,
};

export function trimFields(fields: Fields): Fields {
  return {
    orgName: fields.orgName.trim(),
    orgSlug: fields.orgSlug.trim(),
    projectName: fields.projectName.trim(),
    projectSlug: fields.projectSlug.trim(),
    service: fields.service.trim(),
    env: fields.env.trim(),
  };
}

const DERIVED_FROM: Partial<Record<FieldName, FieldName>> = {
  orgSlug: "orgName",
  projectSlug: "projectName",
  service: "projectSlug",
};

export function fieldErrors(fields: Fields, following: ReadonlySet<FieldName> = new Set()): FieldErrors {
  const raw: FieldErrors = {};
  for (const name of Object.keys(CHECKS) as FieldName[]) {
    const problem = CHECKS[name](fields[name]);
    if (problem) raw[name] = problem;
  }
  const errors: FieldErrors = {};
  for (const [name, problem] of Object.entries(raw) as [FieldName, string][]) {
    const source = DERIVED_FROM[name];
    if (!(source && following.has(name) && raw[source])) errors[name] = problem;
  }
  return errors;
}

export function onboardingInput(fields: Fields): OnboardingInput {
  return {
    org: { name: fields.orgName, slug: fields.orgSlug },
    project: { name: fields.projectName, slug: fields.projectSlug },
    service: fields.service,
    env: fields.env,
  };
}
