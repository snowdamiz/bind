import { createRouter } from "@solidjs/router";
import { lazy } from "solid-js";
import { AREA_SLUGS } from "./lib/areas.ts";
import { ConfirmLink } from "./pages/confirm.tsx";
import { GitHubConfirm } from "./pages/github-confirm.tsx";
import { Home } from "./pages/home.tsx";
import { Login } from "./pages/login.tsx";
import { NewProject } from "./pages/new.tsx";
import { NotFound } from "./pages/not-found.tsx";
import { ChangelogPage } from "./dashboard/changelog/changelog-page.tsx";
import { LogsPage } from "./logs/logs-page.tsx";
import { InstallPage } from "./onboarding/install-page.tsx";
import { RegistryPage } from "./registry/registry-page.tsx";
import { TemplatePage } from "./registry/template-page.tsx";
import { AreaPage } from "./shell/area-page.tsx";
import { ProjectLayout } from "./shell/project-layout.tsx";
import { OrgIndex, ProjectIndex } from "./shell/redirects.tsx";

const DashboardPage = lazy(() => import("./dashboard/live/dashboard-page.tsx").then((page) => ({ default: page.DashboardPage })));
const DashboardEditPage = lazy(() => import("./dashboard/live/dashboard-edit-page.tsx").then((page) => ({ default: page.DashboardEditPage })));
const EntityTimelinePage = lazy(() => import("./dashboard/live/entity-timeline-page.tsx").then((page) => ({ default: page.EntityTimelinePage })));

export const Router = createRouter({
  routes: [
    { path: "/", component: Home },
    { path: "/login", component: Login },
    { path: "/login/github/confirm", component: GitHubConfirm },
    { path: "/login/confirm", component: ConfirmLink },
    { path: "/new", component: NewProject },
    { path: "/:org", component: OrgIndex },
    {
      path: "/:org/:project",
      component: ProjectLayout,
      children: [
        { path: "/", component: ProjectIndex },
        { path: "/dashboards", component: DashboardPage },
        { path: "/dashboards/edit", component: DashboardEditPage },
        { path: "/dashboards/:page/edit", component: DashboardEditPage },
        { path: "/dashboards/:page", component: DashboardPage },
        { path: "/onboarding/install", component: InstallPage },
        { path: "/logs", component: LogsPage },
        { path: "/changelog", component: ChangelogPage },
        { path: "/registry", component: RegistryPage },
        { path: "/registry/templates/:template", component: TemplatePage },
        { path: "/events/entities/:entity/:identity", component: EntityTimelinePage },
        { path: "/:area/*rest", component: AreaPage, matchFilters: { area: AREA_SLUGS } },
      ],
    },
    { path: "*404", component: NotFound },
  ],
});
