import { createMemo, For, Show, useContext } from "solid-js";
import { fetchAlertRules } from "../api/alerts.ts";
import type { Project } from "../api/session.ts";
import { useDocumentTitle } from "../lib/title.ts";
import { ProjectContext } from "../shell/project-context.ts";
import { buttonClass } from "../ui/button.tsx";
import { AlertLoad, alertsPath, EditorOnly, EmptyState, RULE_TYPES, SeverityBadge } from "./shared.tsx";
import styles from "./alerts.module.css";

export function AlertsNav(props: { project: Project; active: "rules" | "history" }) {
  const base = () => alertsPath(props.project);
  return (
    <>
      <header class={styles.header}>
        <p class={styles.muted}>{props.project.org.name} / {props.project.name}</p>
        <h1>Alerts</h1>
      </header>
      <nav class={styles.tabs} aria-label="Alerts">
        <a href={base()} aria-current={props.active === "rules" ? "page" : undefined}>Rules</a>
        <a href={`${base()}/incidents`} aria-current={props.active === "history" ? "page" : undefined}>Incident history</a>
      </nav>
    </>
  );
}

export function AlertsPage() {
  const project = useContext(ProjectContext);
  useDocumentTitle(() => `Alerts · ${project().name}`);
  return (
    <section class={styles.page} aria-label="Alerts">
      <AlertsNav project={project()} active="rules" />
      <Show when={project().id} keyed>
        {(_key) => (
          <>
            <div class={styles.sectionHead}>
              <h2>Alert rules</h2>
              <EditorOnly project={project()}>
                <a class={buttonClass({ variant: "primary" })} href={`${alertsPath(project())}/rules/new`}>Create rule</a>
              </EditorOnly>
            </div>
            <AlertLoad label="Loading alert rules">{() => <Rules project={project()} />}</AlertLoad>
          </>
        )}
      </Show>
    </section>
  );
}

function Rules(props: { project: Project }) {
  const result = createMemo(() => fetchAlertRules(props.project.id));
  const base = () => alertsPath(props.project);
  return (
    <Show when={result().rules.length > 0} fallback={<EmptyState title="No alert rules yet">Saved rules appear here.</EmptyState>}>
      <ul class={styles.list} aria-label="Alert rules">
        <For each={result().rules}>
          {({ spec: { summary }, version }) => (
            <li class={styles.row}>
              <div class={styles.identity}>
                <h3><a href={`${base()}/rules/${summary.id}`}>{summary.name}</a></h3>
                <p class={styles.muted}>{RULE_TYPES[summary.type]} · Version {version}</p>
              </div>
              <div class={styles.badges}>
                <SeverityBadge severity={summary.severity} />
                <span class={styles.badge}>{summary.enabled ? "Enabled" : "Disabled"}</span>
              </div>
            </li>
          )}
        </For>
      </ul>
    </Show>
  );
}
