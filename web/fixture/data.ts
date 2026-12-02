export type FixtureUser = { id: string; name: string | null; email: string };

export const GITHUB_USER: FixtureUser = { id: "usr_fx_ada", name: "Ada Lovelace", email: "ada@example.com" };

const MEMBER_ACTIONS = ["dashboards.edit", "specs.review", "alerts.edit", "drift.dismiss", "tokens.personal"];
const ADMIN_ACTIONS = [...MEMBER_ACTIONS, "project.settings", "keys.manage", "members.manage", "audit.read"];

export const FIXTURE_ORGS = [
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

export function userForEmail(email: string): FixtureUser {
  return { id: `usr_fx_${email.replace(/[^a-z0-9]/gi, "_")}`, name: null, email };
}
