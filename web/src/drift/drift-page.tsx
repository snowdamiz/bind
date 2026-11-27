import { useLocation, useParams } from "@solidjs/router";
import { createEffect, createMemo, createSignal, For, Show, useContext } from "solid-js";
import { ApiFailure } from "../api/client.ts";
import {
  driftHistoryPath, fetchDriftList, fetchDriftReport, parseDriftLocation, type DriftList, type DriftRead, type DriftReport,
} from "../api/drift.ts";
import { projectPath } from "../lib/paths.ts";
import { useDocumentTitle } from "../lib/title.ts";
import { LoadFailure } from "../pages/failure.tsx";
import { SessionContext, signedIn } from "../session/session.tsx";
import { ProjectContext } from "../shell/project-context.ts";
import { Button, buttonClass } from "../ui/button.tsx";
import { Notice } from "../ui/notice.tsx";
import { Spinner } from "../ui/spinner.tsx";
import { ReportDetail, ReportPublication, ReportStatus } from "./drift-report.tsx";
import styles from "./drift.module.css";

export function DriftPage() {
  const project = useContext(ProjectContext);
  const { state } = useContext(SessionContext);
  const params = useParams();
  const location = useLocation();
  const inbox = () => projectPath(project(), "drift");
  const read = createMemo(() => signedIn(state()) && parseDriftLocation({ projectId: project().id, params, search: location.search }));
  const title = () => {
    const selected = read();
    if (selected?.kind === "history") return "Drift report history";
    if (selected?.kind === "report") return `Drift report ${selected.reportId}`;
    return "Drift inbox";
  };
  useDocumentTitle(() => `${title()} · ${project().name}`);

  let heading: HTMLHeadingElement | undefined;
  const focusHeading = () => heading?.focus({ preventScroll: true });
  createEffect(() => location.pathname + location.search, focusHeading);

  return (
    <section class={styles.page} aria-labelledby="drift-title">
      <header class={styles.section}>
        <h1 id="drift-title" ref={heading} tabindex="-1">{title()}</h1>
        <Show when={read()} fallback={<a href={inbox()}>Back to drift inbox</a>}>
          {(selected) => {
            const pull = () => {
              const value = selected();
              return value.kind === "inbox" ? null : value;
            };
            return (
              <Show when={pull()}>
                {(scope) => (
                  <>
                    <p class={styles.muted}>Repository <code>{scope().repoId}</code> · Pull request <code>#{scope().pullNumber}</code></p>
                    <nav class={styles.actions} aria-label="Drift navigation">
                      <a href={inbox()}>Back to drift inbox</a>
                      <Show when={scope().kind === "report"}><a href={driftHistoryPath(inbox(), scope())}>Report history</a></Show>
                    </nav>
                  </>
                )}
              </Show>
            );
          }}
        </Show>
        <p class={styles.muted}>Repository names, GitHub links, acknowledgement, deployment status, and notifications are unavailable here.</p>
      </header>
      <Show when={read()} keyed fallback={<Notice tone="danger" title="Invalid drift link">Open a report or page from the drift inbox.</Notice>}>
        {(selected) => <DriftResults read={selected} inbox={inbox()} onRetry={focusHeading} />}
      </Show>
    </section>
  );
}

type Result =
  | { kind: "loading" }
  | { kind: "failed"; error: unknown }
  | { kind: "list"; data: DriftList; read: Exclude<DriftRead, { kind: "report" }> }
  | { kind: "report"; data: DriftReport; read: Extract<DriftRead, { kind: "report" }> };

function DriftResults(props: { read: DriftRead; inbox: string; onRetry: () => void }) {
  const [attempt, setAttempt] = createSignal(0);
  const [result, setResult] = createSignal<Result>({ kind: "loading" });
  function retry() {
    props.onRetry();
    setResult({ kind: "loading" });
    setAttempt((value) => value + 1);
  }
  createEffect(attempt, () => {
    const controller = new AbortController();
    const { read } = props;
    async function load(): Promise<Result> {
      if (read.kind === "report") return { kind: "report", read, data: await fetchDriftReport(read, controller.signal) };
      return { kind: "list", read, data: await fetchDriftList(read, controller.signal) };
    }
    void load().then((value) => {
      if (!controller.signal.aborted) setResult(value);
    }, (error: unknown) => {
      if (!controller.signal.aborted) setResult({ kind: "failed", error });
    });
    return () => controller.abort();
  });

  const contents = () => {
    const value = result();
    switch (value.kind) {
      case "loading": return <Spinner label="Loading drift reports" />;
      case "failed": return <DriftFailure error={value.error} onRetry={retry} />;
      case "list": return <ReportList data={value.data} read={value.read} inbox={props.inbox} />;
      case "report": return <ReportDetail data={value.data} read={value.read} path={`${driftHistoryPath(props.inbox, value.read)}/${value.read.reportId}`} />;
    }
  };
  return <>{contents()}</>;
}

function DriftFailure(props: { error: unknown; onRetry: () => void }) {
  const status = () => props.error instanceof ApiFailure && props.error.reason.kind === "status" ? props.error.reason.status : null;
  return (
    <Show when={status() !== 401} fallback={<LoadFailure error={props.error} onRetry={props.onRetry} />}>
      <div class={styles.section}>
        <Notice tone="danger" title={status() === 404 ? "Drift data unavailable" : "Couldn’t load drift data"}>
          {status() === 404 ? "This project or report may no longer be available to you." : "Try again to reload this page."}
        </Notice>
        <div><Button onClick={props.onRetry}>Try again</Button></div>
      </div>
    </Show>
  );
}

function ReportList(props: { data: DriftList; read: Exclude<DriftRead, { kind: "report" }>; inbox: string }) {
  const path = () => props.read.kind === "history" ? driftHistoryPath(props.inbox, props.read) : props.inbox;
  return (
    <>
      <Show when={props.data.reports.length > 0} fallback={
        <div class={styles.card}>
          <h2>{props.read.before ? "No earlier reports" : "No drift reports yet"}</h2>
          <p class={styles.muted}>{props.read.before ? "Return to the latest reports to refresh this list." : "Published pull request analyses appear here."}</p>
        </div>
      }>
        <ol class={styles.list} aria-label={props.read.kind === "history" ? "Historical reports" : "Current reports"}>
          <For each={props.data.reports}>
            {(report) => {
              const history = driftHistoryPath(props.inbox, { repoId: report.repo_id, pullNumber: report.pull_number });
              return (
                <li class={styles.card}>
                  <div class={styles.row}>
                    <div class={styles.identity}>
                      <h2><a href={`${history}/${report.report_id}`}>Report {report.report_id}</a></h2>
                      <Show when={props.read.kind === "inbox"}>
                        <p class={styles.muted}>Repository <code>{report.repo_id}</code> · Pull request <code>#{report.pull_number}</code></p>
                      </Show>
                      <ReportPublication report={report} />
                    </div>
                    <div class={styles.actions}>
                      <ReportStatus current={report.is_current} />
                      <Show when={props.read.kind === "inbox"}>
                        <a href={history} aria-label={`Report history for repository ${report.repo_id}, pull request ${report.pull_number}`}>Report history</a>
                      </Show>
                    </div>
                  </div>
                </li>
              );
            }}
          </For>
        </ol>
      </Show>
      <Show when={props.read.before || props.data.next_before}>
        <nav class={styles.actions} aria-label="Report pages">
          <Show when={props.read.before}><a class={buttonClass({ size: "sm" })} href={path()}>Latest reports</a></Show>
          <Show when={props.data.next_before}>
            {(cursor) => <a class={buttonClass({ size: "sm" })} href={`${path()}?before=${cursor()}`}>Older reports</a>}
          </Show>
        </nav>
      </Show>
    </>
  );
}
