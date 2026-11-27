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
import { DashboardSuggestionsPage } from "./dashboard/suggestions/suggestions-page.tsx";
import { LogsPage } from "./logs/logs-page.tsx";
import { InstallPage } from "./onboarding/install-page.tsx";
import { RepoOnboardingPage } from "./onboarding/repo-onboarding-page.tsx";
import { RegistryPage } from "./registry/registry-page.tsx";
import { TemplatePage } from "./registry/template-page.tsx";
import { ProjectSettingsPage } from "./settings/project-settings-page.tsx";
import { AreaPage } from "./shell/area-page.tsx";
import { ProjectLayout } from "./shell/project-layout.tsx";
import { OrgIndex, ProjectIndex } from "./shell/redirects.tsx";

const AlertsPage = lazy(() => import("./alerts/alerts-page.tsx").then((page) => ({ default: page.AlertsPage })));
const AlertHistoryPage = lazy(() => import("./alerts/incidents-page.tsx").then((page) => ({ default: page.AlertHistoryPage })));
const AlertIncidentPage = lazy(() => import("./alerts/incidents-page.tsx").then((page) => ({ default: page.AlertIncidentPage })));
const NewAlertRulePage = lazy(() => import("./alerts/rule-page.tsx").then((page) => ({ default: page.NewAlertRulePage })));
const AlertRulePage = lazy(() => import("./alerts/rule-page.tsx").then((page) => ({ default: page.AlertRulePage })));
const DriftPage = lazy(() => import("./drift/drift-page.tsx").then((page) => ({ default: page.DriftPage })));

const ChatPage = lazy(() => import("./chat/chat-page.tsx").then((page) => ({ default: page.ChatPage })));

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
        { path: "/onboarding/repo", component: RepoOnboardingPage },
        { path: "/onboarding/install", component: InstallPage },
        { path: "/logs", component: LogsPage },
        { path: "/chat", component: ChatPage },
        { path: "/alerts", component: AlertsPage },
        { path: "/alerts/rules/new", component: NewAlertRulePage },
        { path: "/alerts/rules/:rule", component: AlertRulePage },
        { path: "/alerts/rules/:rule/edit", component: () => <AlertRulePage edit /> },
        { path: "/alerts/incidents", component: AlertHistoryPage },
        { path: "/alerts/incidents/:incident", component: AlertIncidentPage },
        { path: "/drift", component: DriftPage },
        { path: "/drift/repos/:repo/pulls/:pull/reports", component: DriftPage },
        { path: "/drift/repos/:repo/pulls/:pull/reports/:report", component: DriftPage },
        { path: "/suggestions", component: DashboardSuggestionsPage },
        { path: "/changelog", component: ChangelogPage },
        { path: "/settings", component: ProjectSettingsPage },
        { path: "/registry", component: RegistryPage },
        { path: "/registry/templates/:template", component: TemplatePage },
        { path: "/events/entities/:entity/:identity", component: EntityTimelinePage },
        { path: "/:area/*rest", component: AreaPage, matchFilters: { area: AREA_SLUGS } },
      ],
    },
    { path: "*404", component: NotFound },
  ],
});
