import { useLocation, useParams } from "@solidjs/router";
import { createMemo, createSignal, Errored, For, Loading, onCleanup, Show, useContext } from "solid-js";
import type { JSX } from "@solidjs/web";
import { readIncidentId } from "../../api/alerts.ts";
import { ApiFailure } from "../../api/client.ts";
import { fetchDashboard, isLiveQuery } from "../../api/dashboard.ts";
import type { Project } from "../../api/session.ts";
import { projectPath } from "../../lib/paths.ts";
import { useDocumentTitle } from "../../lib/title.ts";
import { LoadFailure } from "../../pages/failure.tsx";
import { SessionContext, signedIn } from "../../session/session.tsx";
import { ProjectContext } from "../../shell/project-context.ts";
import { Notice } from "../../ui/notice.tsx";
import { Button, buttonClass } from "../../ui/button.tsx";
import { Spinner } from "../../ui/spinner.tsx";
import { ItemRenderer } from "../builder/item-renderer.tsx";
import { sortPages } from "../builder/operations.ts";
import type { BuilderRegistryCatalog, DashboardSnapshot, ItemSpec, PageSpec } from "../builder/spec.ts";
import grid from "../builder/builder.module.css";
import { createInitialControlState, createPageControls, createPageQueryRunner, FilterBar, PageControlsProvider } from "../controls/index.ts";
import type { ItemId, PageItemBinding } from "../controls/index.ts";
import { canonicalJson, queryRequestKey } from "../controls/query-ir.ts";
import { InspectDrawer, toTimeSeriesAnnotations } from "../inspect/index.ts";
import { inspectDashboardItem } from "./inspection.ts";
import { executeItem, fetchedLabel, resolveLiveItem, type ItemEntry } from "./results.ts";
import { createDashboardLogSocket } from "./logs.ts";
import { DashboardTimelineTile } from "./timeline-tile.tsx";
import { DashboardLogTile } from "./log-tile.tsx";
import { rankedEntityHref } from "./timeline-location.ts";
import { liveDrillDown } from "./drill-down.ts";
import { applyPageDrillDown, linkedTimeSelection, parsePageDrillDown, type PageDrillDown } from "./page-drill-down.ts";
import { createAnnotations } from "./annotations.ts";
import { DashboardSuggestionRequest } from "./suggestion-request.tsx";
import styles from "./dashboard-page.module.css";

const EMPTY_CATALOG: BuilderRegistryCatalog = { events: [], entities: [], alertRules: [] };

export function DashboardPage() {
  const project = useContext(ProjectContext);
  const [attempt, setAttempt] = createSignal(0);
  const retry = () => setAttempt((value) => value + 1);
  useDocumentTitle(() => `Dashboards · ${project().name}`);

  return (
    <section class={styles.page} aria-labelledby="dashboards-title">
      <header class={styles.header}>
        <p>{project().org.name} / {project().name}</p>
        <h1 id="dashboards-title">Dashboards</h1>
      </header>
      <Show when={`${project().id}:${attempt()}`} keyed>
        {(_key) => (
          <Errored fallback={(failure) => <LoadFailure error={failure()} onRetry={retry} />}>
            <Loading fallback={<div class={styles.loading}><Spinner label="Loading dashboard" /></div>}>
              <DashboardContents project={project()} />
            </Loading>
          </Errored>
        )}
      </Show>
    </section>
  );
}

function DashboardContents(props: { project: Project }) {
  const params = useParams();
  const location = useLocation();
  const document = createMemo(() => fetchDashboard(props.project.id));
  const pages = createMemo(() => sortPages(document().snapshot.pages));
  const active = createMemo(() => params.page ? pages().find((page) => page.id === params.page) : pages()[0]);
  const drillDown = createMemo(() => parsePageDrillDown(location.search));
  const pageHref = (id: string) => `${projectPath(props.project)}/${encodeURIComponent(id)}`;
  const editHref = () => {
    const page = active();
    return `${page ? pageHref(page.id) : projectPath(props.project)}/edit`;
  };

  return (
    <>
      <Show when={document().canEdit}>
        <div class={styles.actions}>
          <a class={buttonClass({ size: "sm" })} href={editHref()}>Edit dashboard</a>
          <DashboardSuggestionRequest project={props.project} />
        </div>
      </Show>
      <Show when={pages().length > 0} fallback={
        <div class={styles.empty}>
          <h2>No dashboard pages yet</h2>
          <p>Published dashboard pages appear here.</p>
        </div>
      }>
        <nav class={styles.pages} aria-label="Dashboard pages">
          <For each={pages()}>
            {(page) => <a href={pageHref(page.id)} aria-current={active()?.id === page.id ? "page" : undefined}>{page.title}</a>}
          </For>
        </nav>
        <Show when={active()} keyed fallback={<Notice tone="info" title="Dashboard page not found">Choose a page above.</Notice>}>
          {(page) => <Show when={drillDown()} keyed>{(selection) => selection.kind === "invalid" ? (
            <Notice tone="info" title="Invalid drill-down link">
              <a href={pageHref(page.id)}>Open the saved page</a>
            </Notice>
          ) : (
            <PageCanvas project={props.project} page={page} snapshot={document().snapshot} selection={selection} />
          )}</Show>}
        </Show>
      </Show>
    </>
  );
}

function binding(item: ItemSpec): PageItemBinding {
  if (item.primitive === "alert_list") return { id: item.id, primitive: "alert_list" };
  if (item.primitive === "note") {
    return { id: item.id, primitive: "note", ...(item.config.bindings ? { bindings: item.config.bindings } : {}) };
  }
  return { id: item.id, primitive: item.primitive, query: item.query };
}

function supportsLiveData(item: ItemSpec): boolean {
  if (item.primitive === "note" || item.primitive === "log_stream") return true;
  if (item.primitive === "alert_list") return false;
  return isLiveQuery(item.query);
}

function PageCanvas(props: {
  project: Project; page: PageSpec; snapshot: DashboardSnapshot;
  selection: Exclude<PageDrillDown, { kind: "invalid" }>;
}) {
  const { state, reload } = useContext(SessionContext);
  const token = () => signedIn(state())?.csrfToken;
  const sessionExpired = () => { void reload().catch(() => undefined); };
  const items = createMemo(() => new Map(props.snapshot.items.map((item) => [item.id, item])));
  const selected = props.selection.kind === "linked" ? props.selection : undefined;
  const initialTime = selected?.time ? linkedTimeSelection(selected.time) : undefined;
  const defaults = createInitialControlState(props.page.filter_bar);
  const controls = createPageControls({ spec: () => props.page.filter_bar,
    ...(initialTime ? { initialState: { ...defaults, time: { ...defaults.time, selection: initialTime } } } : {}),
  });
  const useLinkedTime = () => initialTime !== undefined
    && canonicalJson(initialTime) === canonicalJson(controls.state().time.selection);
  const [seen, setSeen] = createSignal<ReadonlySet<ItemId>>(new Set());
  const itemIds = new Map<Element, ItemId>();
  const observer = typeof IntersectionObserver === "undefined" ? undefined : new IntersectionObserver((entries) => {
    const visible: ItemId[] = [];
    for (const entry of entries) {
      const id = itemIds.get(entry.target);
      if (entry.isIntersecting && id) {
        observer?.unobserve(entry.target);
        itemIds.delete(entry.target);
        visible.push(id);
      }
    }
    if (visible.length) setSeen((previous) => new Set([...previous, ...visible]));
  }, { rootMargin: "120px 0px" });

  onCleanup(() => observer?.disconnect());

  function watch(element: Element, item: ItemId) {
    if (!observer) {
      setSeen((previous) => new Set([...previous, item]));
      return;
    }
    itemIds.set(element, item);
    observer.observe(element);
  }

  const bindings = createMemo(() => props.page.sections.flatMap((section) =>
    section.items.flatMap((id) => {
      const item = items().get(id);
      return item && seen().has(id) && supportsLiveData(item) ? [binding(item)] : [];
    }),
  ));
  const savedRequests = controls.effectiveRequestsFor(bindings);
  const prepared = createMemo(() => {
    const errors = new Map<string, string>();
    const requests = savedRequests().map((request) => {
      if (!selected) return request;
      const result = applyPageDrillDown(request.query, selected, useLinkedTime());
      if ("error" in result) {
        errors.set(request.requestId, result.error);
        return { ...request, requestKey: canonicalJson([request.query, result.error]) };
      }
      return { ...request, query: result.query, requestKey: queryRequestKey(result.query) };
    });
    return { requests, errors };
  });
  const requests = () => prepared().requests;
  const runner = createPageQueryRunner({
    requests,
    trackHistory: false,
    execute: async (request, signal) => {
      const error = prepared().errors.get(request.requestId);
      if (error) throw new Error(error);
      const csrfToken = token();
      if (!csrfToken) throw new Error("Sign in to load dashboard data.");
      try {
        const item = items().get(request.itemId);
        const sparkline = item?.primitive === "metric_tile" ? item.config.sparkline : undefined;
        const followLogs = item?.primitive === "log_stream" ? item.config.live : undefined;
        return await executeItem({ project: props.project.id, request, csrfToken, signal, sparkline, followLogs });
      } catch (failure) {
        if (failure instanceof ApiFailure && failure.reason.kind === "status" && failure.reason.status === 401) {
          sessionExpired();
        }
        throw failure;
      }
    },
  });
  const subscribe = createDashboardLogSocket(props.project.id, () => requests().every((request) => {
    if (request.query.kind !== "logs" || !("range" in request.query.time)) return true;
    const item = items().get(request.itemId);
    if (item?.primitive !== "log_stream" || !item.config.live) return true;
    const entry = runner.entryFor(request.itemId);
    return entry?.request.requestKey === request.requestKey && entry.status !== "loading";
  }));
  const target = { org: props.project.org.slug, slug: props.project.slug };
  const [inspect, setInspect] = createSignal<{ id: ItemId; trigger: HTMLElement } | null>(null);
  const inspected = createMemo(() => {
    const active = inspect();
    const item = active ? items().get(active.id) : undefined;
    return item ? inspectDashboardItem(item, runner.entryFor) : null;
  });

  return (
    <PageControlsProvider store={controls}>
      <div class={styles.canvas}>
        <h2>{props.page.title}</h2>
        <Show when={selected}>
          <Notice tone="info" title="Linked drill-down">
            <a href={`${projectPath(props.project)}/${encodeURIComponent(props.page.id)}`}>Clear drill-down</a>
          </Notice>
        </Show>
        <Show when={props.page.filter_bar.controls.length > 0}><FilterBar /></Show>
        <For each={props.page.sections}>
          {(section) => (
            <section class={styles.section} aria-label={section.title}>
              <h3>{section.title}</h3>
              <div class={grid.viewGrid}>
                <For each={section.items}>
                  {(id) => (
                    <Show when={items().get(id)}>
                      {(item) => (
                        <div class={grid.viewCard}
                          data-col-span={item().layout.w} data-row-span={item().layout.h}
                          ref={(element) => watch(element, id)}>
                          <div class={styles.tileActions}>
                            <Button size="sm" variant="ghost" aria-label={`Inspect ${item().title}`}
                              onClick={(event) => setInspect({ id, trigger: event.currentTarget })}>Inspect</Button>
                          </div>
                          <Tile item={item()} entryFor={runner.entryFor}
                            filter={selected ? "the linked filters and selected window" : controls.activeFilterSummary()}
                            project={target} projectId={props.project.id} token={token}
                            onExpired={sessionExpired} subscribe={subscribe} />
                        </div>
                      )}
                    </Show>
                  )}
                </For>
              </div>
            </section>
          )}
        </For>
      </div>
      <InspectDrawer item={inspected()} open={inspect() !== null} returnFocusTo={inspect()?.trigger}
        onClose={() => setInspect(null)} />
    </PageControlsProvider>
  );
}

function Tile(props: {
  item: ItemSpec;
  entryFor: (id: string) => ItemEntry | undefined;
  filter: string;
  project: { org: string; slug: string };
  projectId: string;
  token: () => string | undefined;
  onExpired: () => void;
  subscribe: ReturnType<typeof createDashboardLogSocket>;
}): JSX.Element {
  const itemToRender = createMemo(() => {
    const item = props.item;
    if (item.primitive !== "heatmap") return item;
    const query = props.entryFor(item.id)?.request.query;
    if (query?.kind !== "breakdown") return item;
    if (query.group_by.some((field) => field === item.config.x)
      && query.group_by.some((field) => field === item.config.y)) return item;
    const [x, y] = query.group_by;
    return x && y ? { ...item, config: { ...item.config, x, y } } : item;
  });
  const annotations = createAnnotations(() => props.projectId, () => props.item,
    () => props.entryFor(props.item.id));
  const data = createMemo(() => {
    const item = itemToRender();
    const project = { slug: props.project.slug, org: { slug: props.project.org } };
    const resolved = resolveLiveItem(item, props.entryFor, props.filter || "the selected window", project);
    const chartAnnotations = annotations();
    if (resolved.timeseries?.kind === "ready" && chartAnnotations?.kind === "ready") {
      const markers = toTimeSeriesAnnotations(chartAnnotations.prepared).map((annotation) => {
        const incident = annotation.kind === "alerts" && annotation.id.startsWith("alerts:")
          ? readIncidentId(annotation.id.slice("alerts:".length)) : null;
        return incident ? { ...annotation, href: `${projectPath(project, "alerts")}/incidents/${incident}` } : annotation;
      });
      return { ...resolved, timeseries: { ...resolved.timeseries, data: {
        ...resolved.timeseries.data, annotations: markers,
        incidentOverlay: chartAnnotations.incidentOverlay,
      } } };
    }
    if (item.primitive !== "entity_list") return resolved;
    const entry = props.entryFor(item.id);
    const link = item.config.row_link ?? item.link;
    if (!link || entry?.status !== "ready"
      || entry.data.kind !== "entities" || entry.request.query.kind !== "entities") return resolved;
    const { data, request: { query } } = entry;
    return { ...resolved, entityHref: (entity: typeof query.entity, id: string) => {
      if (link.to === "entity_timeline") return rankedEntityHref(project, link, query, data, entity, id);
      const row = entity === query.entity ? data.rows.find((entry) => entry.entity_value === id) : undefined;
      return row && link.to === "page" ? liveDrillDown(project, link, query, row, [], data.window)?.href ?? null : null;
    } };
  });
  const ready = createMemo(() => {
    const entry = props.entryFor(props.item.id);
    return entry?.status === "ready" ? fetchedLabel(entry.data) : undefined;
  });
  const logs = createMemo(() => {
    const item = props.item;
    const entry = props.entryFor(item.id);
    return item.primitive === "log_stream" && entry?.status === "ready" && entry.data.kind === "logs"
      ? { item, initial: entry.data }
      : null;
  }, { equals: (left, right) => left?.item === right?.item && left?.initial === right?.initial });
  const timeline = createMemo(() => {
    const item = props.item;
    const entry = props.entryFor(item.id);
    return item.primitive === "entity_timeline" && entry?.status === "ready"
      && entry.request.query.kind === "entity_timeline" && entry.data.kind === "entity_timeline"
      ? { item, query: entry.request.query, initial: entry.data }
      : null;
  }, { equals: (left, right) => left?.item === right?.item && left?.initial === right?.initial });
  return (
    <div class={grid.itemBody}>
      <Show when={supportsLiveData(props.item)} fallback={
        <Notice tone="info" title={props.item.title}>Live data for this item is unavailable.</Notice>
      }>
        <Show when={props.item.primitive === "table" || props.item.primitive === "note"}>
          <h4 class={styles.tileTitle}>{props.item.title}</h4>
        </Show>
        <Show when={logs()} keyed fallback={
          <Show when={timeline()} keyed fallback={
            <ItemRenderer item={itemToRender()} data={data()} catalog={EMPTY_CATALOG}
              activeFilterSummary={props.filter} project={props.project} />
          }>
            {(value) => <DashboardTimelineTile title={value.item.title} query={value.query} initial={value.initial}
              project={props.projectId} filter={props.filter || "the selected window"}
              token={props.token} onExpired={props.onExpired} />}
          </Show>
        }>
          {(value) => <DashboardLogTile item={value.item} initial={value.initial} project={props.projectId}
            filter={props.filter || "the selected window"} token={props.token} onExpired={props.onExpired}
            subscribe={props.subscribe} />}
        </Show>
        <Show when={ready()}>{(stamp) => <p class={styles.updated}>Queried {stamp()}</p>}</Show>
        <Show when={annotations()}>{(current) => {
          const value = current();
          if (value.kind === "unavailable") return <p class={styles.updated}>Annotations are unavailable.</p>;
          const count = value.prepared.collapsedCount;
          if (count > 0) return <p class={styles.updated}>{value.truncated ? "At least " : ""}{count} more annotations</p>;
          return value.truncated ? <p class={styles.updated}>Additional annotations are available.</p> : null;
        }}</Show>
      </Show>
    </div>
  );
}
