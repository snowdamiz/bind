import { useBeforeLeave, useParams } from "@solidjs/router";
import { createSignal, onCleanup, Show, useContext } from "solid-js";
import { createDashboardEditorAdapter } from "../../api/dashboard.ts";
import type { Project } from "../../api/session.ts";
import { projectPath } from "../../lib/paths.ts";
import { useDocumentTitle } from "../../lib/title.ts";
import { SessionContext, signedIn } from "../../session/session.tsx";
import { ProjectContext } from "../../shell/project-context.ts";
import { buttonClass } from "../../ui/button.tsx";
import { DashboardBuilder } from "../builder/dashboard-builder.tsx";
import styles from "./dashboard-page.module.css";

export function DashboardEditPage() {
  const project = useContext(ProjectContext);
  useDocumentTitle(() => `Edit dashboards · ${project().name}`);
  return (
    <Show when={project().id} keyed>
      {(_projectId) => <DashboardEditor project={project()} />}
    </Show>
  );
}

function DashboardEditor(props: { project: Project }) {
  const params = useParams();
  const { state, reload } = useContext(SessionContext);
  const adapter = createDashboardEditorAdapter({
    csrfToken: () => signedIn(state())?.csrfToken,
    expired: () => { void reload().catch(() => undefined); },
  });
  const [dirty, setDirty] = createSignal(false);
  const [publishedPage, setPublishedPage] = createSignal<string | undefined>(params.page);
  const dashboardHref = () => {
    const page = publishedPage();
    const base = projectPath(props.project);
    return page ? `${base}/${encodeURIComponent(page)}` : base;
  };

  useBeforeLeave((event) => {
    if (dirty() && !event.defaultPrevented && !window.confirm("Leave without saving your dashboard changes?")) {
      event.preventDefault();
    }
  });
  function guardReload(event: BeforeUnloadEvent) {
    if (dirty()) event.preventDefault();
  }
  window.addEventListener("beforeunload", guardReload);
  onCleanup(() => window.removeEventListener("beforeunload", guardReload));

  return (
    <section class={styles.page} aria-label="Dashboard editor">
      <div class={styles.actions}>
        <a class={buttonClass({ size: "sm" })} href={dashboardHref()}>View dashboard</a>
      </div>
      <DashboardBuilder
        projectId={props.project.id}
        projectLabel="Edit dashboards"
        project={{ org: props.project.org.slug, slug: props.project.slug }}
        adapter={adapter}
        initialMode="edit"
        initialPageId={params.page}
        onSnapshotChange={({ dirty: changed, snapshot }) => {
          setDirty(changed);
          if (!changed) {
            const selected = publishedPage();
            if (!snapshot.pages.some((page) => page.id === selected)) setPublishedPage(snapshot.pages[0]?.id);
          }
        }}
      />
    </section>
  );
}
