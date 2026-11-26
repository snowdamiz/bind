import type { Project, Session } from "../api/session.ts";
import { findProject } from "../api/session.ts";

const KEY = "bind.last-project";

export function rememberProject(project: Project): void {
  try {
    localStorage.setItem(KEY, `${project.org.slug}/${project.slug}`);
  } catch {
    // Storage can be disabled or full. Forgetting the last project only costs one click.
  }
}

export function recallProject(session: Session): Project | undefined {
  let stored: string | null;
  try {
    stored = localStorage.getItem(KEY);
  } catch {
    return undefined;
  }
  const [org, project, ...rest] = stored?.split("/") ?? [];
  if (!org || !project || rest.length > 0) return undefined;
  return findProject(session, org, project);
}
