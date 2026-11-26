export type FixtureUser = { id: string; name: string | null; email: string };

export const GITHUB_USER: FixtureUser = { id: "usr_fx_ada", name: "Ada Lovelace", email: "ada@example.com" };

// An email address whose local part holds this marker signs in with no organization, so it lands on /new.
export const FRESH_ACCOUNT_MARKER = "+fresh";

export const FIXTURE_INGEST_ORIGIN = "https://ingest.example.com";

const MEMBER_ACTIONS = ["dashboards.edit", "specs.review", "alerts.edit", "drift.dismiss", "tokens.personal"];
const ADMIN_ACTIONS = [...MEMBER_ACTIONS, "project.settings", "keys.manage", "members.manage", "audit.read"];

type FixtureProject = { id: string; slug: string; name: string; actions: string[] };
export type FixtureOrg = { id: string; slug: string; name: string; role: string; projects: FixtureProject[] };

export const FIXTURE_ORGS: FixtureOrg[] = [
  {
    id: "org_fx_acme",
    slug: "acme",
    name: "Acme",
    role: "owner",
    projects: [
      { id: "prj_fx_storefront", slug: "storefront", name: "Storefront", actions: ADMIN_ACTIONS },
      { id: "prj_fx_payments", slug: "payments", name: "Payments API", actions: ADMIN_ACTIONS },
    ],
  },
  {
    id: "org_fx_nightshift",
    slug: "night-shift",
    name: "Night Shift Labs",
    role: "member",
    projects: [{ id: "prj_fx_ios", slug: "ios-app", name: "iOS app", actions: MEMBER_ACTIONS }],
  },
];

export const OWNER_ACTIONS = [...ADMIN_ACTIONS, "billing.manage", "project.delete"];

export type FixtureFirstRecord = {
  received_at: string;
  service: string;
  env: string;
  release: string | null;
  severity: number;
  body: unknown;
  shape: { kind: "matched"; file: string; line: number } | { kind: "unmatched" } | { kind: "no_repo" };
};

export const SEEDED_FIRST_RECORDS: Record<string, FixtureFirstRecord> = {
  prj_fx_storefront: {
    received_at: "2026-11-20T09:14:03.120Z",
    service: "storefront-web",
    env: "production",
    release: "2026.11.20-1",
    severity: 9,
    body: "order ord_8812 paid 4599 in 212ms",
    shape: { kind: "matched", file: "src/checkout/pay.ts", line: 88 },
  },
  prj_fx_ios: {
    received_at: "2026-11-21T17:40:55.004Z",
    service: "ios-app",
    env: "production",
    release: "4.2.0",
    severity: 13,
    body: { message: "image cache full", entries: 512 },
    shape: { kind: "unmatched" },
  },
};

export function userForEmail(email: string): FixtureUser {
  return { id: `usr_fx_${email.replace(/[^a-z0-9]/gi, "_")}`, name: null, email };
}
