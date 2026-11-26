import {
  createEffect,
  createMemo,
  createSignal,
  createUniqueId,
  Errored,
  For,
  Loading,
  Match,
  onCleanup,
  onSettled,
  Show,
  Switch,
  useContext,
} from "solid-js";
import { useSearchParams } from "@solidjs/router";
import circleCheckIcon from "lucide-static/icons/circle-check.svg?raw";
import { fetchInstallInfo, watchInstall, type FirstRecord, type LiveStatus, type RecordShape } from "../api/onboarding.ts";
import type { Project } from "../api/session.ts";
import { projectPath } from "../lib/paths.ts";
import { severityLabel } from "../lib/severity.ts";
import { useDocumentTitle } from "../lib/title.ts";
import { ApiFailure } from "../api/client.ts";
import { explainFailure } from "../pages/failure.tsx";
import { SessionContext } from "../session/session.tsx";
import { ProjectContext } from "../shell/project-context.ts";
import { Button, buttonClass } from "../ui/button.tsx";
import { CodeBlock } from "../ui/code-block.tsx";
import { Icon } from "../ui/icon.tsx";
import { Notice } from "../ui/notice.tsx";
import { Spinner } from "../ui/spinner.tsx";
import { forgetFreshInstall, freshInstall } from "./fresh-install.ts";
import { findStack, STACKS, stackSteps, type StackId, type Step } from "./stacks.ts";
import styles from "./install-page.module.css";

const DOCTOR_AFTER_MS = 3 * 60 * 1000;
const DEFAULT_ENV = "production";

export function InstallPage() {
  const project = useContext(ProjectContext);
  const [search, setSearch] = useSearchParams();
  const stack = createMemo(() => findStack(search.stack));
  useDocumentTitle(() => `Install the SDK · ${project().name}`);

  const [live, setLive] = createSignal<FirstRecord | null>(null);
  const [status, setStatus] = createSignal<LiveStatus>("connecting");
  createEffect(
    () => project().id,
    (id) => {
      setLive(null);
      const stop = watchInstall(id, { onStatus: setStatus, onFirstRecord: setLive });
      return () => {
        stop();
        forgetFreshInstall(id);
      };
    },
  );

  return (
    <section class={styles.page} aria-labelledby="install-title">
      <header class={styles.header}>
        <p class={styles.eyebrow}>
          {project().org.name} / {project().name}
        </p>
        <h1 id="install-title">Install the SDK</h1>
        <p class={styles.lead}>Pick your stack, add the snippet, and run your app. A run on your laptop counts.</p>
      </header>
      <Errored fallback={(error, reset) => <InstallFailure error={error()} onRetry={reset} />}>
        <Loading fallback={<Spinner label="Loading the install steps" />}>
          <InstallBody
            project={project()}
            stackId={stack().id}
            onPick={(id) => setSearch({ stack: id }, { replace: true })}
            live={live()}
            status={status()}
          />
        </Loading>
      </Errored>
    </section>
  );
}

function InstallBody(props: {
  project: Project;
  stackId: StackId;
  onPick: (id: StackId) => void;
  live: FirstRecord | null;
  status: LiveStatus;
}) {
  const info = createMemo(() => fetchInstallInfo(props.project.id));
  const fresh = createMemo(() => freshInstall(props.project.id));
  const record = () => props.live ?? info().firstRecord;
  const steps = createMemo(() => {
    const f = fresh();
    return stackSteps(findStack(props.stackId), {
      ingestOrigin: info().ingestOrigin,
      service: f?.service ?? props.project.slug,
      env: f?.env ?? DEFAULT_ENV,
      keys: f?.keys ?? null,
    });
  });

  return (
    <div class={styles.layout}>
      <div class={styles.setup}>
        <StackPicker current={props.stackId} onPick={props.onPick} />
        <Show
          when={fresh()}
          fallback={
            <Notice tone="info" title="Your keys were shown once">
              Bind showed this project's keys when you created it, so the snippets hold a placeholder. Use the key you
              saved then.
            </Notice>
          }
        >
          <Notice tone="info" title="Copy your key now">
            Bind shows a key once. The snippets below hold this project's keys until you leave or reload this page.
          </Notice>
        </Show>
        <StepList steps={steps()} />
      </div>
      <FirstLogPanel record={record()} status={props.status} logsHref={projectPath(props.project, "logs")} />
    </div>
  );
}

function StackPicker(props: { current: StackId; onPick: (id: StackId) => void }) {
  const name = createUniqueId();
  return (
    <fieldset class={styles.stacks}>
      <legend class={styles.legend}>Your stack</legend>
      <div class={styles.stackOptions}>
        <For each={STACKS}>
          {(stack) => {
            const id = `${name}-${stack.id}`;
            return (
              <div class={styles.stack}>
                <input
                  id={id}
                  class={styles.stackInput}
                  type="radio"
                  name={name}
                  value={stack.id}
                  checked={props.current === stack.id}
                  onChange={() => props.onPick(stack.id)}
                  aria-describedby={`${id}-hint`}
                />
                <label class={styles.stackLabel} for={id}>
                  {stack.label}
                </label>
                <span id={`${id}-hint`} class={styles.stackHint}>
                  {stack.hint}
                </span>
              </div>
            );
          }}
        </For>
      </div>
    </fieldset>
  );
}

function StepList(props: { steps: Step[] }) {
  return (
    <ol class={styles.steps}>
      <For each={props.steps}>
        {(step, index) => (
          <li class={styles.step}>
            <span class={styles.stepNumber} aria-hidden="true">
              {index() + 1}
            </span>
            <div class={styles.stepBody}>
              <h2 class={styles.stepTitle}>{step.title}</h2>
              <p class={styles.stepDetail}>{step.detail}</p>
              <Show when={step.code}>{(code) => <CodeBlock label={code().label} code={code().text} />}</Show>
            </div>
          </li>
        )}
      </For>
    </ol>
  );
}

function FirstLogPanel(props: { record: FirstRecord | null; status: LiveStatus; logsHref: string }) {
  return (
    <section class={styles.panel} aria-labelledby="first-log-title">
      <Show when={props.record} fallback={<Waiting status={props.status} />}>
        {(record) => <Received record={record()} logsHref={props.logsHref} />}
      </Show>
      <p class="sr-only" role="status">
        {props.record ? `First log received from ${props.record.service}.` : ""}
      </p>
    </section>
  );
}

function Waiting(props: { status: LiveStatus }) {
  const [stale, setStale] = createSignal(false);
  const timer = setTimeout(() => setStale(true), DOCTOR_AFTER_MS);
  onCleanup(() => clearTimeout(timer));
  return (
    <div class={styles.panelBody}>
      <div class={styles.panelHead}>
        <span class={styles.pulse} aria-hidden="true" />
        <h2 id="first-log-title">Waiting for the first log</h2>
      </div>
      <p class={styles.muted}>Run your app. This panel changes by itself within seconds of Bind accepting the first record.</p>
      <Spinner label={props.status === "reconnecting" ? "Reconnecting to Bind" : "Listening for your app"} />
      <Show when={stale()}>
        <div class={styles.doctor}>
          <p class={styles.doctorTitle}>Nothing after 3 minutes?</p>
          <p class={styles.muted}>
            Run bind doctor in your project. It checks your key, the network, your clock and a test record, and prints
            one fix for each check that fails.
          </p>
          <CodeBlock label="Doctor command" code="npx @bind/cli doctor" />
        </div>
      </Show>
    </div>
  );
}

const RECEIVED_AT = new Intl.DateTimeFormat(undefined, { dateStyle: "medium", timeStyle: "medium" });

function bodyText(body: unknown): string {
  return typeof body === "string" ? body : JSON.stringify(body, null, 2);
}

function Received(props: { record: FirstRecord; logsHref: string }) {
  return (
    <div class={styles.panelBody}>
      <div class={styles.panelHead}>
        <Icon svg={circleCheckIcon} class={styles.ok} />
        <h2 id="first-log-title">First log received</h2>
      </div>
      <dl class={styles.facts}>
        <div>
          <dt>Service</dt>
          <dd>{props.record.service}</dd>
        </div>
        <div>
          <dt>Environment</dt>
          <dd>{props.record.env}</dd>
        </div>
        <div>
          <dt>Release</dt>
          <dd>{props.record.release ?? "Not set"}</dd>
        </div>
        <div>
          <dt>Severity</dt>
          <dd>{severityLabel(props.record.severity)}</dd>
        </div>
        <div class={styles.wide}>
          <dt>Received</dt>
          <dd>
            <time datetime={props.record.received_at.toISOString()}>{RECEIVED_AT.format(props.record.received_at)}</time>
          </dd>
        </div>
      </dl>
      <figure class={styles.record}>
        <figcaption>Record</figcaption>
        <pre tabindex="0">{bodyText(props.record.body)}</pre>
      </figure>
      <ShapeNote shape={props.record.shape} />
      <a class={buttonClass({ variant: "primary", block: true })} href={props.logsHref}>
        Open logs
      </a>
    </div>
  );
}

function ShapeNote(props: { shape: RecordShape }) {
  const matched = () => (props.shape.kind === "matched" ? props.shape : null);
  return (
    <p class={styles.shape}>
      <Switch>
        <Match when={matched()}>
          {(m) => (
            <>
              Matched the logging call at{" "}
              <code>
                {m().file}:{m().line}
              </code>{" "}
              in your repo.
            </>
          )}
        </Match>
        <Match when={props.shape.kind === "unmatched"}>
          No logging call in your repo matches this record yet. Bind learns its shape from traffic.
        </Match>
        <Match when={props.shape.kind === "no_repo"}>
          Bind has no repo to match it against yet. Connect GitHub so each record links to the line that wrote it.
        </Match>
      </Switch>
    </p>
  );
}

function InstallFailure(props: { error: unknown; onRetry: () => void }) {
  const { reload } = useContext(SessionContext);
  const explanation = createMemo(() => explainFailure(props.error));
  onSettled(() => {
    if (props.error instanceof ApiFailure && props.error.reason.kind === "status" && props.error.reason.status === 401) {
      void reload().catch(() => undefined);
    }
  });
  return (
    <div class={styles.failure}>
      <Notice tone="danger" title={explanation().title}>
        {explanation().detail}
      </Notice>
      <div>
        <Button variant="primary" onClick={() => props.onRetry()}>
          Try again
        </Button>
      </div>
    </div>
  );
}
