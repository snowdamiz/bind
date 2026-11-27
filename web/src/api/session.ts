import * as v from "valibot";
import { readBody, readError, send, unexpectedStatus } from "./client.ts";

const OrgSlug = v.pipe(v.string(), v.nonEmpty(), v.brand("OrgSlug"));
const ProjectSlug = v.pipe(v.string(), v.nonEmpty(), v.brand("ProjectSlug"));

const WireProject = v.object({
  id: v.string(),
  slug: ProjectSlug,
  name: v.string(),
});

const WireOrg = v.object({
  id: v.string(),
  slug: OrgSlug,
  name: v.string(),
  role: v.optional(v.string()),
  projects: v.array(WireProject),
});

const WireUser = v.object({
  id: v.string(),
  name: v.nullable(v.string()),
  email: v.string(),
});

export const SessionSchema = v.pipe(
  v.object({ user: WireUser, orgs: v.array(WireOrg), csrf_token: v.pipe(v.string(), v.nonEmpty()) }),
  v.transform(({ user, orgs, csrf_token }) => ({
    user: { id: user.id, email: user.email, displayName: user.name ?? user.email },
    csrfToken: csrf_token,
    orgs: orgs.map((org) => {
      const ref = { slug: org.slug, name: org.name, canManageProjects: org.role === "owner" || org.role === "admin" };
      return { ...ref, id: org.id, projects: org.projects.map((project) => ({ ...project, org: ref })) };
    }),
  })),
);

export type Session = v.InferOutput<typeof SessionSchema>;
type Org = Session["orgs"][number];
export type Project = Org["projects"][number];

export type SessionState = { kind: "signed_in"; session: Session } | { kind: "signed_out" };

export async function fetchSession(): Promise<SessionState> {
  const response = await send("/v1/session");
  if (response.status === 401) return { kind: "signed_out" };
  if (!response.ok) throw unexpectedStatus("/v1/session", response, await readError(response));
  return { kind: "signed_in", session: await readBody("/v1/session", response, SessionSchema) };
}

export function findProject(session: Session, org: string, project: string): Project | undefined {
  return session.orgs.find((o) => o.slug === org)?.projects.find((p) => p.slug === project);
}

export function firstProject(session: Session): Project | undefined {
  return session.orgs.flatMap((org) => org.projects)[0];
}
