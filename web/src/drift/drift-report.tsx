import { For, Show } from "solid-js";
import type { DriftFinding, DriftRead, DriftReport, DriftSummary } from "../api/drift.ts";
import { dateTime } from "../lib/when.ts";
import { buttonClass } from "../ui/button.tsx";
import styles from "./drift.module.css";

const KIND_LABELS = {
  callsite_added: "Call site added",
  reworded: "Call site reworded",
  field_added: "Field added",
  field_changed: "Field changed",
  field_removed: "Field removed",
  callsite_removed: "Call site removed",
  severity_changed: "Severity changed",
  became_dynamic: "Call site became dynamic",
  pii_added: "PII added",
} satisfies Record<DriftFinding["kind"], string>;

const LEVEL_LABELS = { info: "Info", warning: "Warning", breaking: "Breaking" } satisfies Record<DriftFinding["level"], string>;

export function ReportStatus(props: { current: boolean }) {
  return <span class={[styles.badge, props.current && styles.info]}>{props.current ? "Current" : "Superseded"}</span>;
}

export function ReportPublication(props: { report: DriftSummary }) {
  return (
    <p class={styles.meta}>
      <time datetime={props.report.published_at} title={props.report.published_at}>
        {dateTime(new Date(props.report.published_at))}
      </time>
      <span>{props.report.finding_count} {props.report.finding_count === 1 ? "finding" : "findings"}</span>
    </p>
  );
}

export function ReportDetail(props: { data: DriftReport; path: string; read: Extract<DriftRead, { kind: "report" }> }) {
  const report = () => props.data.report;
  const after = () => props.read.after !== null && props.read.after !== "0";
  return (
    <>
      <div class={styles.card}>
        <div class={styles.row}>
          <ReportPublication report={report()} />
          <ReportStatus current={report().is_current} />
        </div>
        <dl class={[styles.facts, styles.commits]}>
          <Fact label="Head commit" value={report().head_sha} />
          <Fact label="Base commit" value={report().base_sha} />
          <Fact label="Merge base" value={report().merge_base_sha ?? "Unavailable"} />
        </dl>
      </div>
      <section class={styles.section} aria-labelledby="drift-findings-title">
        <div class={styles.row}>
          <h2 id="drift-findings-title">Findings</h2>
          <Show when={props.data.findings.length > 0}>
            <p class={styles.muted}>
              {props.data.findings[0]?.ordinal}–{props.data.findings.at(-1)?.ordinal} of {report().finding_count}
            </p>
          </Show>
        </div>
        <Show when={props.data.findings.length > 0} fallback={
          <p class={styles.card}>{report().finding_count === 0 ? "No findings in this report." : "No findings at this page position."}</p>
        }>
          <ol class={styles.list} aria-label="Findings">
            <For each={props.data.findings}>{(finding) => <FindingCard finding={finding} />}</For>
          </ol>
        </Show>
        <Show when={after() || props.data.next_after_finding}>
          <nav class={styles.actions} aria-label="Finding pages">
            <Show when={after()}>
              <a class={buttonClass({ size: "sm" })} href={props.path}>First findings</a>
            </Show>
            <Show when={props.data.next_after_finding}>
              {(cursor) => <a class={buttonClass({ size: "sm" })} href={`${props.path}?after_finding=${cursor()}`}>Next findings</a>}
            </Show>
          </nav>
        </Show>
      </section>
    </>
  );
}

function FindingCard(props: { finding: DriftFinding }) {
  const f = () => props.finding;
  return (
    <li class={styles.card}>
      <div class={styles.row}>
        <h3><span class={styles.muted}>#{f().ordinal}</span> {KIND_LABELS[f().kind]}</h3>
        <span class={[styles.badge, styles[f().level]]}>{LEVEL_LABELS[f().level]}</span>
      </div>
      <dl class={styles.facts}>
        <Fact label="Base call site ID" value={f().base_site_id} />
        <Fact label="Head call site ID" value={f().head_site_id} />
        <Fact label="Base hole" value={f().base_hole} />
        <Fact label="Head hole" value={f().head_hole} />
        <Fact label="Template ID" value={f().template_id} />
        <Fact label="Event type ID" value={f().event_type_id} />
        <Fact label="Field ID" value={f().field_id} />
        <Fact label="PII classification" value={f().pii_class} />
      </dl>
      <Show when={f().registry_ids_omitted}>
        <p class={styles.muted}>Some registry IDs exceed the report display limit.</p>
      </Show>
      <div class={styles.impact}>
        <References label="Dashboard items" count={f().item_count} ids={f().item_ids} />
        <References label="Alert rules" count={f().alert_rule_count} ids={f().alert_rule_ids} />
      </div>
    </li>
  );
}

function Fact(props: { label: string; value: string | null }) {
  return <Show when={props.value}>{(value) => <div><dt>{props.label}</dt><dd><code>{value()}</code></dd></div>}</Show>;
}

function References(props: { label: string; count: number | null; ids: string[] | null }) {
  return (
    <div class={styles.references}>
      <h4>{props.label}</h4>
      <Show when={props.count !== null ? props.ids : null} fallback={<p class={styles.muted}>Impact unknown</p>}>
        {(ids) => (
          <>
            <p class={styles.muted}>{props.count} affected</p>
            <Show when={ids().length > 0}>
              <ul class={styles.idList} aria-label={`Affected ${props.label.toLowerCase()} IDs`}>
                <For each={ids()}>{(id) => <li><code>{id}</code></li>}</For>
              </ul>
              <Show when={ids().length !== props.count}>
                <p class={styles.muted}>Showing {ids().length} of {props.count} IDs</p>
              </Show>
            </Show>
          </>
        )}
      </Show>
    </div>
  );
}
