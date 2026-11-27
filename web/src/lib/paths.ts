import { DEFAULT_AREA, findArea, type AreaSlug } from "./areas.ts";

type ProjectRef = { slug: string; org: { slug: string } };

export function projectPath(project: ProjectRef, area: AreaSlug = DEFAULT_AREA): string {
  return `/${encodeURIComponent(project.org.slug)}/${encodeURIComponent(project.slug)}/${area}`;
}

export function switchProjectPath(currentPathname: string, to: ProjectRef): string {
  const area = findArea(currentPathname.split("/")[3]);
  return projectPath(to, area?.slug);
}

export function loginPath(returnTo: string): string {
  return returnTo === "/" ? "/login" : `/login?return_to=${encodeURIComponent(returnTo)}`;
}

export function installPath(project: ProjectRef): string {
  return `/${encodeURIComponent(project.org.slug)}/${encodeURIComponent(project.slug)}/onboarding/install`;
}

export function repoOnboardingPath(project: ProjectRef): string {
  return `/${encodeURIComponent(project.org.slug)}/${encodeURIComponent(project.slug)}/onboarding/repo`;
}

export function templatePath(project: ProjectRef, templateId: string): string {
  return `${projectPath(project, "registry")}/templates/${encodeURIComponent(templateId)}`;
}
