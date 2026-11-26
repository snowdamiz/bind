import { createMemo, createSignal, Errored, For, Loading, onSettled, Show, useContext } from "solid-js";
import { useParams } from "@solidjs/router";
import arrowLeftIcon from "lucide-static/icons/arrow-left.svg?raw";
import { fetchTemplate, MAX_SAMPLES, parseTemplateId, type Activity, type TemplateDetail, type TemplateId } from "../api/registry.ts";
import type { Project } from "../api/session.ts";
import { projectPath } from "../lib/paths.ts";
import { useDocumentTitle } from "../lib/title.ts";
import { ago, dateTime } from "../lib/when.ts";
import { LoadFailure } from "../pages/failure.tsx";
import { ProjectContext } from "../shell/project-context.ts";
import { buttonClass } from "../ui/button.tsx";
import { Icon } from "../ui/icon.tsx";
import { Spinner } from "../ui/spinner.tsx";
import { Skeleton, StatusBadge } from "./parts.tsx";
import { MATCH_KIND, sourceLabel, STATUS } from "./templates.ts";
import styles from "./template-page.module.css";

const count = new Intl.NumberFormat();

export function TemplatePage() {
  const project = useContext(ProjectContext);
  const params = useParams();
  const [attempt, setAttempt] = createSignal(1);
  const id = createMemo(() => parseTemplateId(params.template));
  const listHref = () => projectPath(project(), "registry");
  useDocumentTitle(() => `${params.template ?? "Template"} · Registry · ${project().name}`);

  return (
    <div class={styles.page}>
      <nav class={styles.crumbs} aria-label="Breadcrumb">
        <a class={styles.back} href={listHref()}>
          <Icon svg={arrowLeftIcon} />
          Templates
        </a>
        <span class={styles.eyebrow}>
          {project().org.name} / {project().name} / Registry
        </span>
      </nav>
      <Show when={id()} keyed fallback={<NotFound raw={params.template ?? ""} project={project()} listHref={listHref()} />}>
        {(templateId) => (
          <Show when={`${project().id}:${templateId}:${attempt()}`} keyed>
            {(_key) => (
              <Errored fallback={(error) => <LoadFailure error={error()} onRetry={() => setAttempt((value) => value + 1)} />}>
                <Loading fallback={<div class={styles.center}><Spinner label="Loading the template" /></div>}>
                  <TemplateBody project={project()} id={templateId} listHref={listHref()} />
                </Loading>
              </Errored>
            )}
          </Show>
        )}
      </Show>
    </div>
  );
}

function TemplateBody(props: { project: Project; id: TemplateId; listHref: string }) {
  const loaded = createMemo(async () => ({ lookup: await fetchTemplate(props.project.id, props.id), now: new Date() }));
  const found = () => {
    const { lookup } = loaded();
    return lookup.kind === "found" ? lookup.template : null;
  };

  return (
    <Show when={found()} fallback={<NotFound raw={props.id} project={props.project} listHref={props.listHref} />}>
      {(template) => <TemplateView template={template()} now={loaded().now} />}
    </Show>
  );
}

function TemplateView(props: { template: TemplateDetail; now: Date }) {
  let heading!: HTMLHeadingElement;
  onSettled(() => heading.focus());
  const seen = () => (props.template.activity.kind === "seen" ? props.template.activity : null);

  return (
    <article class={styles.article} aria-labelledby="template-title">
      <header class={styles.header}>
        <h1 id="template-title" class={styles.title} ref={heading} tabindex="-1">
          <Skeleton parts={props.template.skeleton} />
        </h1>
        <p class={styles.tags}>
          <StatusBadge status={props.template.status} />
          <span class={props.template.eventType ? styles.eventType : styles.muted}>{props.template.eventType?.name ?? "No event type yet"}</span>
          <span class={styles.id}>{props.template.id}</span>
        </p>
        <p class={styles.muted}>{STATUS[props.template.status].summary}</p>
      </header>
      <dl class={styles.facts}>
        <div>
          <dt>Records</dt>
          <dd class={styles.count}>{count.format(seen()?.records ?? 0n)}</dd>
        </div>
        <div>
          <dt>First seen</dt>
          <dd>
            <Show when={seen()} fallback="Never">
              {(a) => <Instant at={a().firstSeen} now={props.now} />}
            </Show>
          </dd>
        </div>
        <div>
          <dt>Last seen</dt>
          <dd>
            <Show when={seen()} fallback="Never">
              {(a) => <Instant at={a().lastSeen} now={props.now} />}
            </Show>
          </dd>
        </div>
        <div>
          <dt>Source</dt>
          <dd>
            <span class={props.template.source.kind === "callsite" ? styles.path : undefined}>{sourceLabel(props.template.source)}</span>
            <span class={styles.sub}>{MATCH_KIND[props.template.matchKind]}</span>
          </dd>
        </div>
      </dl>
      <Samples samples={props.template.samples} activity={props.template.activity} />
    </article>
  );
}

function Instant(props: { at: Date; now: Date }) {
  return (
    <>
      <time datetime={props.at.toISOString()}>{dateTime(props.at)}</time>
      <span class={styles.sub}>{ago(props.at, props.now)}</span>
    </>
  );
}

function Samples(props: { samples: string[]; activity: Activity }) {
  return (
    <section class={styles.samples} aria-labelledby="samples-title">
      <div class={styles.samplesHead}>
        <h2 id="samples-title">Samples</h2>
        <p class={styles.muted}>Up to {MAX_SAMPLES} lines that Bind kept from this template.</p>
      </div>
      <Show
        when={props.samples.length > 0}
        fallback={
          <p class={styles.noSamples}>
            {props.activity.kind === "never_seen"
              ? "No line has matched this template yet. Samples appear here once one does."
              : "Bind counted records for this template but kept no sample lines."}
          </p>
        }
      >
        <ol class={styles.sampleList} aria-labelledby="samples-title">
          <For each={props.samples}>
            {(sample) => (
              <li>
                <pre class={styles.sample}>
                  <code>{sample}</code>
                </pre>
              </li>
            )}
          </For>
        </ol>
      </Show>
    </section>
  );
}

function NotFound(props: { raw: string; project: Project; listHref: string }) {
  return (
    <div class={styles.notFound}>
      <h1>Template not found</h1>
      <p>
        {props.project.name} has no template <code>{props.raw}</code> that you can open. It may belong to another project. Pick one from the list.
      </p>
      <div>
        <a class={buttonClass({ size: "sm" })} href={props.listHref}>
          Back to templates
        </a>
      </div>
    </div>
  );
}
