import { useNavigate, useParams, useSearchParams } from "@solidjs/router";
import { createMemo, For, Loading, Show, useContext } from "solid-js";
import {
  acknowledgeAlert, fetchAlertEvents, fetchAlertIncident, fetchAlertIncidents, fetchAlertRules,
  incidentHistorySearch, readEventCursor, readIncidentFilters, readIncidentId,
  type AlertEventSequence, type AlertIncidentDetail, type AlertIncidentEvent, type AlertIncidentId, type IncidentFilters,
} from "../api/alerts.ts";
import type { Project } from "../api/session.ts";
import { useDocumentTitle } from "../lib/title.ts";
import { SessionContext, signedIn } from "../session/session.tsx";
import { ProjectContext } from "../shell/project-context.ts";
import { Button, buttonClass } from "../ui/button.tsx";
import { Notice } from "../ui/notice.tsx";
import { AlertsNav } from "./alerts-page.tsx";
import {
  ActionError, AlertHeading, AlertLoad, alertsPath, BackLink, createAlertAction, EditorOnly, EmptyState,
  IncidentBadges, Timestamp, withCursor,
} from "./shared.tsx";
import styles from "./alerts.module.css";

const EVENT_LABELS = {
  firing: "Incident opened",
  instance_firing: "Instance fired",
  instance_resolved: "Instance resolved",
  resolved: "Incident resolved",
  reopened: "Incident reopened",
  acknowledged: "Incident acknowledged",
  renotify: "Repeat notification requested",
} satisfies Record<AlertIncidentEvent["kind"], string>;

const DISPOSITIONS = {
  none: "",
  firing: "Firing notification requested",
  resolved: "Resolution notification requested",
  renotify: "Repeat notification requested",
  silenced: "Notification suppressed by window",
  grouped: "Grouped with an existing firing",
  acknowledged: "Notification suppressed by acknowledgement",
  not_due: "Repeat notification was not due",
} satisfies Record<AlertIncidentEvent["disposition"], string>;

export function AlertHistoryPage() {
  const project = useContext(ProjectContext);
  const [search] = useSearchParams();
  const before = createMemo(() => readIncidentId(search.before));
  const filters = createMemo(() => readIncidentFilters(search));
  const query = () => incidentHistorySearch(filters(), before());
  const base = () => `${alertsPath(project())}/incidents`;
  const rules = createMemo(async () => {
    const stored = await fetchAlertRules(project().id).catch(() => null);
    return stored?.rules.map(({ spec }) => spec.summary) ?? [];
  });
  useDocumentTitle(() => `Incident history · ${project().name}`);

  return (
    <section class={styles.page} aria-label="Incident history">
      <AlertsNav project={project()} active="history" />
      <div class={styles.sectionHead}><h2>Incident history</h2><p class={styles.muted}>Newest first</p></div>
      <Show when={incidentHistorySearch(filters(), null) || "all"} keyed>
        {(_key) => <HistoryFilters path={base()} filters={filters()} rules={rules} />}
      </Show>
      <Show when={search.before === undefined || before() !== null} fallback={
        <Notice tone="info" title="Invalid history link"><a href={base()}>Open latest incidents</a></Notice>
      }>
        <Show when={`${project().id}:${query()}`} keyed>
          {(_key) => (
            <AlertLoad label="Loading incident history" notFound="Incident history page not found">
              {() => <History project={project()} before={before()} filters={filters()} rules={rules} />}
            </AlertLoad>
          )}
        </Show>
      </Show>
    </section>
  );
}

type RuleOptions = () => readonly { id: string; name: string }[];

function HistoryFilters(props: { path: string; filters: IncidentFilters; rules: RuleOptions }) {
  const navigate = useNavigate();
  return (
    <form class={styles.editor} role="search" aria-label="Filter incidents" onSubmit={(event) => {
      event.preventDefault();
      const filters = readIncidentFilters(Object.fromEntries(new FormData(event.currentTarget)));
      navigate(props.path + incidentHistorySearch(filters, null));
    }}>
      <fieldset>
        <legend>Filters</legend>
        <div class={styles.formGrid}>
          <Loading fallback={<span>Loading rules…</span>}>
            <label>Rule
              <select name="rule_id" value={props.filters.rule_id ?? ""}>
                <option value="">All rules</option>
                <Show when={props.filters.rule_id && !props.rules().some(({ id }) => id === props.filters.rule_id)}>
                  <option value={props.filters.rule_id}>{props.filters.rule_id}</option>
                </Show>
                <For each={props.rules()}>{(rule) => <option value={rule.id}>{rule.name}</option>}</For>
              </select>
            </label>
          </Loading>
          <label>State
            <select name="state" value={props.filters.state ?? ""}>
              <option value="">Any state</option>
              <option value="open">Open</option>
              <option value="resolved">Resolved</option>
            </select>
          </label>
          <label>Severity
            <select name="severity" value={props.filters.severity ?? ""}>
              <option value="">Any severity</option>
              <option value="info">Info</option>
              <option value="warning">Warning</option>
              <option value="critical">Critical</option>
            </select>
          </label>
          <label>Service <input name="service" value={props.filters.service ?? ""} maxlength={512} /></label>
          <label>Opened from
            <input name="from" value={props.filters.from ?? ""} placeholder="2026-11-26T12:00:00Z" />
          </label>
          <label>Opened before
            <input name="until" value={props.filters.until ?? ""} placeholder="2026-11-27T12:00:00Z" />
          </label>
        </div>
      </fieldset>
      <div class={styles.actions}>
        <Button type="submit">Apply filters</Button>
        <Show when={incidentHistorySearch(props.filters, null)}>
          <a class={buttonClass({ variant: "ghost" })} href={props.path}>Clear filters</a>
        </Show>
      </div>
    </form>
  );
}

function History(props: { project: Project; before: AlertIncidentId | null; filters: IncidentFilters; rules: RuleOptions }) {
  const page = createMemo(() => fetchAlertIncidents(props.project.id, props.before, props.filters));
  const names = createMemo(() => new Map(props.rules().map(({ id, name }) => [id, name])));
  const base = () => `${alertsPath(props.project)}/incidents`;
  const filtered = () => incidentHistorySearch(props.filters, null);
  return (
    <>
      <Show when={page().incidents.length > 0} fallback={
        <EmptyState title={props.before ? "No older incidents" : filtered() ? "No incidents match" : "No incidents yet"}>
          {props.before || filtered() ? undefined : "Alert firings and test incidents appear here."}
        </EmptyState>
      }>
        <ol class={styles.list} aria-label="Incidents, newest first">
          <For each={page().incidents}>
            {(incident) => (
              <li class={styles.row}>
                <div class={styles.identity}>
                  <h3><a href={`${base()}/${incident.id}${incidentHistorySearch(props.filters, props.before)}`}>
                    {incident.rule_name ?? names().get(incident.rule_id) ?? incident.rule_id}
                  </a></h3>
                  <div class={styles.meta}><Timestamp at={incident.opened_at} /><span>Version {incident.rule_version}</span></div>
                </div>
                <IncidentBadges incident={incident} />
              </li>
            )}
          </For>
        </ol>
      </Show>
      <Show when={props.before || page().next_before}>
        <nav class={styles.actions} aria-label="Incident history pages">
          <Show when={props.before}><a class={buttonClass({ size: "sm" })} href={base() + filtered()}>Latest incidents</a></Show>
          <Show when={page().next_before}>
            {(cursor) => <a class={buttonClass({ size: "sm" })} href={base() + incidentHistorySearch(props.filters, cursor())}>Older incidents</a>}
          </Show>
        </nav>
      </Show>
    </>
  );
}

export function AlertIncidentPage() {
  const project = useContext(ProjectContext);
  const params = useParams();
  const [search] = useSearchParams();
  const id = createMemo(() => readIncidentId(params.incident));
  const historyPath = () => alertsPath(project()) + "/incidents"
    + incidentHistorySearch(readIncidentFilters(search), readIncidentId(search.before));
  useDocumentTitle(() => `Alert incident · ${project().name}`);

  return (
    <article class={styles.page} aria-label="Alert incident">
      <BackLink href={historyPath()}>Incident history</BackLink>
      <Show when={id() ? `${project().id}:${id()}` : null} keyed fallback={
        <EmptyState title="Incident not found">Choose an incident from the history.</EmptyState>
      }>
        {(_key) => (
          <AlertLoad label="Loading incident" notFound="Incident not found">
            {(reload) => (
              <Show when={id()} keyed>
                {(incident) => <Incident project={project()} id={incident} reload={reload} />}
              </Show>
            )}
          </AlertLoad>
        )}
      </Show>
    </article>
  );
}

function Incident(props: { project: Project; id: AlertIncidentId; reload: () => void }) {
  const [search] = useSearchParams();
  const incident = createMemo(() => fetchAlertIncident(props.project.id, props.id));
  const after = createMemo(() => readEventCursor(search.after));
  const base = () => alertsPath(props.project);
  const self = () => `${base()}/incidents/${props.id}`
    + incidentHistorySearch(readIncidentFilters(search), readIncidentId(search.before));
  const { state } = useContext(SessionContext);
  const viewer = () => signedIn(state())?.user.id;

  return (
    <>
      <header class={styles.header}>
        <p class={styles.muted}>Alert incident</p>
        <AlertHeading>{incident().rule_name}</AlertHeading>
        <IncidentBadges incident={incident()} />
      </header>
      <div class={styles.actions}>
        <Button size="sm" onClick={props.reload}>Refresh incident</Button>
        <Show when={!incident().is_test && !incident().resolved_at && !incident().acknowledged_at}>
          <EditorOnly project={props.project}>
            <Acknowledge project={props.project} incident={incident()} reload={props.reload} />
          </EditorOnly>
        </Show>
      </div>
      <section class={styles.panel} aria-label="Incident details">
        <h2>Incident details</h2>
        <dl class={styles.facts}>
          <div><dt>Rule</dt><dd><a href={`${base()}/rules/${incident().rule_id}`}>{incident().rule_name}</a></dd></div>
          <div><dt>Opening rule version</dt><dd>{incident().rule_version}</dd></div>
          <div><dt>Opened</dt><dd><Timestamp at={incident().opened_at} /></dd></div>
          <div><dt>Firing since</dt><dd><Timestamp at={incident().firing_since} /></dd></div>
          <Show when={incident().resolved_at}>
            {(at) => <div><dt>Resolved</dt><dd><Timestamp at={at()} /></dd></div>}
          </Show>
          <Show when={incident().acknowledged_at}>
            {(at) => (
              <div><dt>Acknowledged</dt><dd><Timestamp at={at()} />
                <span class={styles.sub}>By {incident().acknowledged_by === viewer() ? "you" : incident().acknowledged_by}</span>
              </dd></div>
            )}
          </Show>
          <Show when={incident().opening_value !== null}>
            <div><dt>Opening value</dt><dd>{incident().opening_value}</dd></div>
          </Show>
          <Show when={incident().peak_value !== null}>
            <div><dt>Peak value</dt><dd>{incident().peak_value}</dd></div>
          </Show>
          <div><dt>Reopenings</dt><dd>{incident().flaps}</dd></div>
          <Show when={incident().was_silenced}>
            <div><dt>Suppression</dt><dd>A silence or maintenance window applied.</dd></div>
          </Show>
        </dl>
        <Show when={incident().is_test && !incident().resolved_at}>
          <p class={styles.hint}>Test incidents resolve five minutes after opening.</p>
        </Show>
      </section>
      <Show when={incident().instances.length > 0}>
        <section class={styles.panel} aria-label="Instances">
          <h2>Instances</h2>
          <ul class={styles.list}>
            <For each={incident().instances}>
              {(instance) => (
                <li class={styles.detailRow}>
                  <div class={styles.meta}><strong>{instance.key}</strong><span>{instance.firing ? "Firing" : "Resolved"}</span></div>
                  <Labels labels={instance.labels} />
                </li>
              )}
            </For>
          </ul>
        </section>
      </Show>
      <section class={styles.panel} aria-label="Incident timeline">
        <div class={styles.sectionHead}><h2>Timeline</h2><p class={styles.muted}>Oldest first</p></div>
        <Show when={search.after === undefined || after() !== null} fallback={
          <Notice tone="info" title="Invalid timeline link"><a href={self()}>Open first events</a></Notice>
        }>
          <Show when={`events:${after() ?? ""}`} keyed>
            {(_key) => (
              <AlertLoad label="Loading incident timeline">
                {() => <Timeline project={props.project} incident={props.id} after={after()} href={self()} viewer={viewer()} />}
              </AlertLoad>
            )}
          </Show>
        </Show>
      </section>
    </>
  );
}

function Acknowledge(props: { project: Project; incident: AlertIncidentDetail; reload: () => void }) {
  const action = createAlertAction();
  function acknowledge() {
    void action.run((csrfToken) => acknowledgeAlert({
      projectId: props.project.id,
      incident: props.incident.id,
      expectedFlaps: props.incident.flaps,
      csrfToken,
    }), props.reload);
  }
  return (
    <div class={styles.controls}>
      <Button size="sm" variant="primary" disabled={action.blocked()} onClick={acknowledge}>
        {action.pending() ? "Acknowledging…" : "Acknowledge"}
      </Button>
      <ActionError failure={action.failure()} reload={props.reload} reloadLabel="Reload incident" />
    </div>
  );
}

function Timeline(props: {
  project: Project; incident: AlertIncidentId; after: AlertEventSequence | null; href: string; viewer: string | undefined;
}) {
  const page = createMemo(() => fetchAlertEvents(props.project.id, props.incident, props.after));
  return (
    <>
      <Show when={page().events.length > 0} fallback={<p class={styles.muted}>No events on this page.</p>}>
        <ol class={styles.timeline} aria-label="Incident events, oldest first">
          <For each={page().events}>
            {(event) => (
              <li class={styles.timelineEvent}>
                <div class={styles.sectionHead}>
                  <h3>{EVENT_LABELS[event.kind]}</h3>
                  <Timestamp at={event.occurred_at} />
                </div>
                <div class={styles.meta}>
                  <Show when={event.rule_version}><span>Rule version {event.rule_version}</span></Show>
                  <Show when={event.instance_key}><span>Instance {event.instance_key}</span></Show>
                  <Show when={event.value !== null}><span>Value {event.value}</span></Show>
                  <Show when={event.actor_user_id}>
                    {(actor) => <span>By {actor() === props.viewer ? "you" : actor()}</span>}
                  </Show>
                </div>
                <Labels labels={event.labels} />
                <Show when={event.disposition !== "none" && event.disposition !== "renotify"}>
                  <p class={styles.muted}>{DISPOSITIONS[event.disposition]}</p>
                </Show>
                <Show when={event.window_id}><p class={styles.muted}>Suppression window {event.window_id}</p></Show>
              </li>
            )}
          </For>
        </ol>
      </Show>
      <Show when={props.after || page().next_after}>
        <nav class={styles.actions} aria-label="Timeline pages">
          <Show when={props.after}><a class={buttonClass({ size: "sm" })} href={props.href}>First events</a></Show>
          <Show when={page().next_after}>
            {(next) => <a class={buttonClass({ size: "sm" })} href={withCursor(props.href, "after", next())}>Later events</a>}
          </Show>
        </nav>
      </Show>
    </>
  );
}

function Labels(props: { labels: Record<string, string> | null }) {
  return (
    <div class={styles.meta}>
      <For each={Object.entries(props.labels ?? {})}>
        {([key, value]) => <span class={styles.badge}>{key}={value}</span>}
      </For>
    </div>
  );
}
