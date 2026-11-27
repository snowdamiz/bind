import { createMemo, createSignal, Errored, Loading, onCleanup, onSettled, Show, useContext } from "solid-js";
import type { JSX } from "@solidjs/web";
import arrowLeft from "lucide-static/icons/arrow-left.svg?raw";
import { AlertApiFailure, fetchAlertEditorAccess, type AlertIncident, type ThresholdSpec } from "../api/alerts.ts";
import { ApiFailure } from "../api/client.ts";
import type { Project } from "../api/session.ts";
import { projectPath } from "../lib/paths.ts";
import { dateTime } from "../lib/when.ts";
import { LoadFailure } from "../pages/failure.tsx";
import { SessionContext, signedIn } from "../session/session.tsx";
import { Button } from "../ui/button.tsx";
import { Icon } from "../ui/icon.tsx";
import { Notice } from "../ui/notice.tsx";
import { Spinner } from "../ui/spinner.tsx";
import styles from "./alerts.module.css";

export const METRICS = {
  error_count: "Error count",
  error_rate: "Error rate (%)",
  log_count: "Log count",
  event_count: "Event count",
  active_actors: "Active actors",
} satisfies Record<ThresholdSpec["query"]["builtin"], string>;

export const OPERATORS = {
  gt: { symbol: ">", label: "Greater than" },
  gte: { symbol: "≥", label: "At least" },
  lt: { symbol: "<", label: "Less than" },
  lte: { symbol: "≤", label: "At most" },
} satisfies Record<ThresholdSpec["condition"]["op"], { symbol: string; label: string }>;

export const RULE_TYPES = {
  threshold: "Threshold",
  change: "Change",
  anomaly: "Anomaly",
  absence: "Absence",
  ingestion_stopped: "Ingestion stopped",
  quota: "Quota",
  new_error_template: "New error template",
  drift: "Drift",
};

export function alertsPath(project: Project) {
  return projectPath(project, "alerts");
}

export function withCursor(path: string, name: "before" | "after", value: string | null) {
  if (!value) return path;
  return `${path}${path.includes("?") ? "&" : "?"}${name}=${encodeURIComponent(value)}`;
}

export function BackLink(props: { href: string; children: JSX.Element }) {
  return <a class={styles.back} href={props.href}><Icon svg={arrowLeft} />{props.children}</a>;
}

export function AlertHeading(props: { children: JSX.Element }) {
  let heading: HTMLHeadingElement | undefined;
  onSettled(() => heading?.focus());
  return <h1 ref={heading} tabindex="-1">{props.children}</h1>;
}

export function Timestamp(props: { at: Date }) {
  return <time datetime={props.at.toISOString()}>{dateTime(props.at)}</time>;
}

export function EmptyState(props: { title: string; children?: JSX.Element }) {
  return <div class={styles.empty}><h2>{props.title}</h2><Show when={props.children}><p>{props.children}</p></Show></div>;
}

export function AlertLoad(props: {
  label: string;
  notFound?: string;
  children: (reload: () => void) => JSX.Element;
}) {
  const [attempt, setAttempt] = createSignal(0);
  const retry = () => setAttempt((value) => value + 1);
  return (
    <Show when={attempt() + 1} keyed>
      {(_key) => (
        <Errored fallback={(error) => {
          const failure = error();
          if (props.notFound && failure instanceof ApiFailure && failure.reason.kind === "status" && failure.reason.status === 404) {
            return <EmptyState title={props.notFound}>Check the link or return to Alerts.</EmptyState>;
          }
          return <LoadFailure error={failure} onRetry={retry} />;
        }}>
          <Loading fallback={<div class={styles.loading}><Spinner label={props.label} /></div>}>
            {props.children(retry)}
          </Loading>
        </Errored>
      )}
    </Show>
  );
}

export function EditorOnly(props: {
  project: Project;
  denied?: JSX.Element;
  children: JSX.Element;
}) {
  return (
    <AlertLoad label="Checking alert permissions">
      {() => <PermissionGate projectId={props.project.id} denied={() => props.denied}>{props.children}</PermissionGate>}
    </AlertLoad>
  );
}

function PermissionGate(props: { projectId: string; denied: () => JSX.Element; children: JSX.Element }) {
  const allowed = createMemo(() => fetchAlertEditorAccess(props.projectId));
  return <Show when={allowed()} fallback={props.denied()}>{props.children}</Show>;
}

export function IncidentBadges(props: { incident: AlertIncident }) {
  return (
    <div class={styles.badges}>
      <Show when={props.incident.is_test}><span class={[styles.badge, styles.testBadge]}>Test</span></Show>
      <span class={[styles.badge, !props.incident.resolved_at && !props.incident.acknowledged_at && styles.activeBadge]}>
        {props.incident.resolved_at ? "Resolved" : props.incident.acknowledged_at ? "Acknowledged" : "Firing"}
      </span>
      <SeverityBadge severity={props.incident.severity} />
    </div>
  );
}

export function SeverityBadge(props: { severity: AlertIncident["severity"] }) {
  return <span class={[styles.badge, styles.severity]} data-severity={props.severity}>{props.severity}</span>;
}

type ActionFailure = { message: string; detail?: string | undefined; needsReload?: boolean };

export function createAlertAction() {
  const { state, reload } = useContext(SessionContext);
  const [pending, setPending] = createSignal(false);
  const [failure, setFailure] = createSignal<ActionFailure | null>(null);
  let inFlight = false;
  let disposed = false;
  onCleanup(() => { disposed = true; });

  async function run<T>(request: (csrfToken: string) => Promise<T>, success: (result: T) => void) {
    const session = signedIn(state());
    if (!session || inFlight || failure()?.needsReload) return;
    inFlight = true;
    setPending(true);
    setFailure(null);
    try {
      const result = await request(session.csrfToken);
      if (!disposed) success(result);
    } catch (error) {
      if (disposed) return;
      if (error instanceof AlertApiFailure && error.reason.kind === "status") {
        const { status, code } = error.reason;
        if (status === 401) void reload().catch(() => undefined);
        setFailure({
          message: error.message,
          detail: error.error?.fix,
          needsReload: code === "alert_head_conflict" || code === "alert_authority_changed"
            || code === "incident_changed" || code === "incident_resolved",
        });
      } else {
        setFailure({ message: "Bind could not confirm the request. Try again." });
      }
    } finally {
      inFlight = false;
      if (!disposed) setPending(false);
    }
  }

  return { run, pending, failure, blocked: () => pending() || Boolean(failure()?.needsReload) };
}

export function ActionError(props: { failure: ActionFailure | null; reload?: () => void; reloadLabel?: string }) {
  return (
    <Show when={props.failure}>
      {(failure) => (
        <div class={styles.error}>
          <Notice tone="danger" title={failure().message}>{failure().detail}</Notice>
          <Show when={failure().needsReload && props.reload}>
            {(retry) => <Button size="sm" onClick={retry()}>{props.reloadLabel ?? "Reload rule"}</Button>}
          </Show>
        </div>
      )}
    </Show>
  );
}
