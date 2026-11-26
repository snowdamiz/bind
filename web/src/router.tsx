import { createRouter } from "@solidjs/router";
import { AREA_SLUGS } from "./lib/areas.ts";
import { ConfirmLink } from "./pages/confirm.tsx";
import { GitHubConfirm } from "./pages/github-confirm.tsx";
import { Home } from "./pages/home.tsx";
import { Login } from "./pages/login.tsx";
import { NotFound } from "./pages/not-found.tsx";
import { AreaPage } from "./shell/area-page.tsx";
import { ProjectLayout } from "./shell/project-layout.tsx";
import { OrgIndex, ProjectIndex } from "./shell/redirects.tsx";

export const Router = createRouter({
  routes: [
    { path: "/", component: Home },
    { path: "/login", component: Login },
    { path: "/login/github/confirm", component: GitHubConfirm },
    { path: "/login/confirm", component: ConfirmLink },
    { path: "/:org", component: OrgIndex },
    {
      path: "/:org/:project",
      component: ProjectLayout,
      children: [
        { path: "/", component: ProjectIndex },
        { path: "/:area/*rest", component: AreaPage, matchFilters: { area: AREA_SLUGS } },
      ],
    },
    { path: "*404", component: NotFound },
  ],
});
