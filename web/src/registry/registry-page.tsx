import { createMemo, createSignal, Errored, For, Loading, Show, useContext } from "solid-js";
import registryIcon from "lucide-static/icons/list-tree.svg?raw";
import { fetchTemplates, type Template } from "../api/registry.ts";
import type { Project } from "../api/session.ts";
import { installPath, templatePath } from "../lib/paths.ts";
import { useDocumentTitle } from "../lib/title.ts";
import { LoadFailure } from "../pages/failure.tsx";
import { ProjectContext } from "../shell/project-context.ts";
import { buttonClass } from "../ui/button.tsx";
import { Icon } from "../ui/icon.tsx";
import { Spinner } from "../ui/spinner.tsx";
import { SeenAt, Skeleton, StatusBadge } from "./parts.tsx";
import { sortTemplates, sourceLabel, totalRecords } from "./templates.ts";
import styles from "./registry-page.module.css";

const count = new Intl.NumberFormat();

export function RegistryPage() {
  const project = useContext(ProjectContext);
  const [attempt, setAttempt] = createSignal(1);
  useDocumentTitle(() => `Registry · ${project().name}`);

  return (
    <section class={styles.page} aria-labelledby="registry-title">
      <header class={styles.header}>
        <p class={styles.eyebrow}>
          {project().org.name} / {project().name}
        </p>
        <h1 id="registry-title">Registry</h1>
        <p class={styles.lead}>Each template is one logging statement: its shape, how many records matched it, and sample lines.</p>
      </header>
      <Show when={`${project().id}:${attempt()}`} keyed>
        {(_key) => (
          <Errored fallback={(error) => <LoadFailure error={error()} onRetry={() => setAttempt((value) => value + 1)} />}>
            <Loading fallback={<div class={styles.center}><Spinner label="Loading templates" /></div>}>
              <TemplateList project={project()} />
            </Loading>
          </Errored>
        )}
      </Show>
    </section>
  );
}

function TemplateList(props: { project: Project }) {
  const loaded = createMemo(async () => ({ templates: sortTemplates(await fetchTemplates(props.project.id)), now: new Date() }));
  const templates = () => loaded().templates;

  return (
    <Show when={templates().length > 0} fallback={<Empty installHref={installPath(props.project)} />}>
      <section class={styles.templates} aria-labelledby="templates-title">
        <div class={styles.listHead}>
          <h2 id="templates-title">Templates</h2>
          <p class={styles.summary}>
            {count.format(templates().length)} {templates().length === 1 ? "template" : "templates"}, {count.format(totalRecords(templates()))} records
          </p>
        </div>
        <ul class={styles.list} aria-labelledby="templates-title">
          <For each={templates()}>{(template) => <Row template={template} href={templatePath(props.project, template.id)} now={loaded().now} />}</For>
        </ul>
      </section>
    </Show>
  );
}

function Row(props: { template: Template; href: string; now: Date }) {
  const seen = () => (props.template.activity.kind === "seen" ? props.template.activity : null);
  return (
    <li class={styles.row}>
      <div class={styles.identity}>
        <a class={styles.link} href={props.href}>
          <Skeleton parts={props.template.skeleton} />
        </a>
        <p class={styles.meta}>
          <span class={props.template.eventType ? styles.eventType : undefined}>{props.template.eventType?.name ?? "No event type yet"}</span>
          <span>{sourceLabel(props.template.source)}</span>
        </p>
      </div>
      <dl class={styles.facts}>
        <div>
          <dt>Status</dt>
          <dd>
            <StatusBadge status={props.template.status} />
          </dd>
        </div>
        <div>
          <dt>Records</dt>
          <dd>{count.format(seen()?.records ?? 0n)}</dd>
        </div>
        <div>
          <dt>Last seen</dt>
          <dd>
            <Show when={seen()} fallback="Never">
              {(a) => <SeenAt at={a().lastSeen} now={props.now} />}
            </Show>
          </dd>
        </div>
        <div>
          <dt>First seen</dt>
          <dd>
            <Show when={seen()} fallback="Never">
              {(a) => <SeenAt at={a().firstSeen} now={props.now} />}
            </Show>
          </dd>
        </div>
      </dl>
    </li>
  );
}

function Empty(props: { installHref: string }) {
  return (
    <div class={styles.empty}>
      <Icon svg={registryIcon} class={styles.emptyIcon} />
      <p class={styles.emptyTitle}>No templates yet</p>
      <p class={styles.emptyText}>Templates appear here as Bind finds logging statements in your code and new shapes in your logs.</p>
      <div class={styles.emptyActions}>
        <a class={buttonClass({ size: "sm" })} href={props.installHref}>
          Install the SDK
        </a>
      </div>
    </div>
  );
}
