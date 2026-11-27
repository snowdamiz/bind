import { For } from "solid-js";
import styles from "./alert-list.module.css";

export type IncidentState = "firing" | "acknowledged" | "resolved";
export type Incident = {
  readonly id: string;
  readonly ruleId: string;
  readonly ruleName: string;
  readonly state: IncidentState;
  readonly openedAt: number;
};
export type AlertListConfig = {
  readonly rules: readonly string[];
  readonly states: readonly IncidentState[];
};
export type AlertListState =
  | { readonly kind: "loading" }
  | { readonly kind: "empty" }
  | { readonly kind: "error"; readonly message: string }
  | { readonly kind: "partial"; readonly incidents: readonly Incident[]; readonly message: string }
  | { readonly kind: "stale"; readonly incidents: readonly Incident[]; readonly fetchedAt: number }
  | { readonly kind: "ready"; readonly incidents: readonly Incident[] };

type Props = {
  readonly title: string;
  readonly config: AlertListConfig;
  readonly state: AlertListState;
  readonly project: { readonly org: string; readonly slug: string };
  readonly now: number;
};

const labels: Record<IncidentState, string> = {
  firing: "Firing",
  acknowledged: "Acknowledged (open)",
  resolved: "Resolved",
};

function age(now: number, timestamp: number): string {
  const minutes = Math.max(0, Math.floor((now - timestamp) / 60_000));
  if (minutes < 1) return "just now";
  if (minutes < 60) return `${minutes}m ago`;
  if (minutes < 1440) return `${Math.floor(minutes / 60)}h ago`;
  return `${Math.floor(minutes / 1440)}d ago`;
}

function incidentLink(project: Props["project"], id: string): string | undefined {
  const segments = [project.org, project.slug, id];
  if (!segments.every((segment) => /^[A-Za-z0-9_-]+$/.test(segment))) return undefined;
  return `/${project.org}/${project.slug}/alerts/incidents/${id}`;
}

export function AlertList(props: Props) {
  function empty() {
    return <p class={styles.empty}>No incidents match {props.config.rules.length ? "the selected rules" : "any rule"} and {props.config.states.length ? props.config.states.map((state) => labels[state]).join(", ") : "the selected states"}.</p>;
  }

  function rows(incidents: readonly Incident[]) {
    const matching = incidents.filter((incident) =>
      (props.config.rules.length === 0 || props.config.rules.includes(incident.ruleId)) &&
      props.config.states.includes(incident.state),
    ).sort((a, b) => b.openedAt - a.openedAt);
    if (!matching.length) return empty();
    return (
      <ul class={styles.list}>
        <For each={matching}>{(incident) => {
          const href = incidentLink(props.project, incident.id);
          return (
            <li class={styles.row}>
              <div class={styles.identity}>
                {href ? <a href={href}>{incident.ruleName}</a> : <span>{incident.ruleName}</span>}
                <span class={styles.age}>Opened <time datetime={new Date(incident.openedAt).toISOString()}>{age(props.now, incident.openedAt)}</time></span>
              </div>
              <span class={styles.badge} data-state={incident.state}>{labels[incident.state]}</span>
            </li>
          );
        }}</For>
      </ul>
    );
  }

  function content(state: AlertListState) {
    switch (state.kind) {
      case "loading": return <p class={styles.empty} role="status">Loading incidents…</p>;
      case "empty": return empty();
      case "error": return <p class={styles.error} role="alert">Could not load incidents. {state.message}</p>;
      case "partial": return <><p class={styles.notice} role="status">Partial data · {state.message}</p>{rows(state.incidents)}</>;
      case "stale": return <><p class={styles.notice} role="status">Showing saved incidents · Updated {age(props.now, state.fetchedAt)}</p>{rows(state.incidents)}</>;
      case "ready": return rows(state.incidents);
    }
  }

  return (
    <section class={styles.card} aria-label={props.title} aria-busy={props.state.kind === "loading" ? "true" : "false"}>
      <h2 class={styles.title}>{props.title}</h2>
      {content(props.state)}
    </section>
  );
}
