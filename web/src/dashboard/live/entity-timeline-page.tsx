import { useLocation, useParams } from "@solidjs/router";
import { createMemo, createSignal, Errored, Loading, onCleanup, Show, useContext } from "solid-js";
import { fetchDashboardQuery } from "../../api/dashboard.ts";
import { projectPath } from "../../lib/paths.ts";
import { useDocumentTitle } from "../../lib/title.ts";
import { LoadFailure } from "../../pages/failure.tsx";
import { SessionContext, signedIn } from "../../session/session.tsx";
import { ProjectContext } from "../../shell/project-context.ts";
import { Notice } from "../../ui/notice.tsx";
import { Spinner } from "../../ui/spinner.tsx";
import type { EntityTimelineQuery } from "../controls/query-ir.ts";
import { DashboardTimelineTile } from "./timeline-tile.tsx";
import { parseTimelineLocation } from "./timeline-location.ts";
import styles from "./dashboard-page.module.css";

export function EntityTimelinePage() {
  const project = useContext(ProjectContext);
  const params = useParams();
  const location = useLocation();
  const query = createMemo(() => parseTimelineLocation(params.entity ?? "", params.identity ?? "", location.search));
  const [attempt, setAttempt] = createSignal(0);
  const retry = () => setAttempt((value) => value + 1);
  useDocumentTitle(() => "Entity timeline · " + project().name);
  return (
    <section class={styles.page} aria-labelledby="timeline-title">
      <header class={styles.header}>
        <h1 id="timeline-title">Entity timeline</h1>
        <a href={projectPath(project())}>Back to dashboards</a>
      </header>
      <Show when={query()} keyed fallback={<Notice tone="info" title="Invalid timeline link">Open a timeline from its ranked entity row.</Notice>}>
        {(selected) => <Show when={project().id + ":" + attempt()} keyed>
          {(_key) => <Errored fallback={(failure) => <LoadFailure error={failure()} onRetry={retry} />}>
            <Loading fallback={<div class={styles.loading}><Spinner label="Loading timeline" /></div>}>
              <TimelineContents project={project().id} query={selected} />
            </Loading>
          </Errored>}
        </Show>}
      </Show>
    </section>
  );
}

function TimelineContents(props: { project: string; query: EntityTimelineQuery }) {
  const { state, reload } = useContext(SessionContext);
  const token = () => signedIn(state())?.csrfToken;
  const controller = new AbortController();
  onCleanup(() => controller.abort());
  const result = createMemo(async () => {
    const csrfToken = token();
    if (!csrfToken) throw new Error("Sign in to load the timeline.");
    const page = await fetchDashboardQuery({ project: props.project, query: props.query, csrfToken, signal: controller.signal });
    if (page.kind !== "entity_timeline") throw new Error("Unexpected timeline response.");
    return page;
  });
  return <Show when={result()} keyed>
    {(initial) => <DashboardTimelineTile title="Events" project={props.project} query={props.query} initial={initial}
      filter="the selected filters and time" token={token} onExpired={() => { void reload().catch(() => undefined); }} />}
  </Show>;
}
