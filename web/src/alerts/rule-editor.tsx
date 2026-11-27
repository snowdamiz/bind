import { useBeforeLeave, useNavigate } from "@solidjs/router";
import { createSignal, For, onCleanup, Show } from "solid-js";
import {
  newAlertRuleId, readThresholdNumber, saveAlertRule, validateThresholdSpec, type AlertRuleVersion, type ThresholdSpec,
} from "../api/alerts.ts";
import type { Project } from "../api/session.ts";
import { Button, buttonClass } from "../ui/button.tsx";
import { Notice } from "../ui/notice.tsx";
import { ActionError, alertsPath, createAlertAction, METRICS, OPERATORS } from "./shared.tsx";
import styles from "./alerts.module.css";

type Mode = { kind: "create" } | { kind: "edit"; spec: ThresholdSpec; version: AlertRuleVersion };
type Draft = {
  name: string;
  severity: string;
  enabled: boolean;
  metric: string;
  env: string;
  service: string;
  operator: string;
  value: string;
  recovery: string;
  window: string;
  hold: string;
};

const MAX_WINDOW_SECONDS = 30 * 24 * 3600;
const UNITS = new Map([["s", 1], ["m", 60], ["h", 3600], ["d", 86400], ["w", 604800]]);

function seconds(duration: string): number {
  const match = /^([1-9][0-9]{0,17})([smhdw])$/.exec(duration);
  if (duration === "0s") return 0;
  return match ? Number(match[1]) * (UNITS.get(match[2] ?? "") ?? NaN) : NaN;
}

function initialDraft(spec: ThresholdSpec | null): Draft {
  return {
    name: spec?.name ?? "",
    severity: spec?.severity ?? "warning",
    enabled: spec?.enabled ?? true,
    metric: spec?.query.builtin ?? "error_count",
    env: spec?.query.scope?.env ?? "",
    service: spec?.query.scope?.service ?? "",
    operator: spec?.condition.op ?? "gt",
    value: spec ? String(spec.condition.value) : "",
    recovery: spec && spec.condition.resolve_value !== spec.condition.value ? String(spec.condition.resolve_value) : "",
    window: spec?.window ?? "5m",
    hold: spec?.for ?? "5m",
  };
}

export function RuleEditor(props: { project: Project; mode: Mode; reload: () => void }) {
  const navigate = useNavigate();
  const action = createAlertAction();
  const previous = props.mode.kind === "edit" ? props.mode.spec : null;
  const ruleId = previous?.id ?? newAlertRuleId();
  const cancelPath = previous ? `${alertsPath(props.project)}/rules/${ruleId}` : alertsPath(props.project);
  const initial = initialDraft(previous);
  const [draft, setDraft] = createSignal(initial);
  const [validation, setValidation] = createSignal<string | null>(null);
  let leavingAfterSave = false;
  const initialJson = JSON.stringify(initial);
  const dirty = () => JSON.stringify(draft()) !== initialJson;

  function setField<K extends keyof Draft>(key: K, value: Draft[K]) {
    setValidation(null);
    setDraft((current) => ({ ...current, [key]: value }));
  }

  useBeforeLeave((event) => {
    if (!leavingAfterSave && !event.defaultPrevented && dirty() && !window.confirm("Leave without saving your alert rule?")) {
      event.preventDefault();
    }
  });
  function guardReload(event: BeforeUnloadEvent) {
    if (!leavingAfterSave && dirty()) event.preventDefault();
  }
  window.addEventListener("beforeunload", guardReload);
  onCleanup(() => window.removeEventListener("beforeunload", guardReload));

  function submit(event: SubmitEvent) {
    event.preventDefault();
    const value = draft();
    const windowSeconds = seconds(value.window.trim());
    const holdSeconds = seconds(value.hold.trim());
    if (!(windowSeconds > 0 && windowSeconds <= MAX_WINDOW_SECONDS && windowSeconds % 60 === 0)) {
      setValidation("Use a whole-minute window from 1 minute to 30 days, such as 5m.");
      return;
    }
    if (!(holdSeconds >= 0 && holdSeconds <= MAX_WINDOW_SECONDS)) {
      setValidation("Use a hold from 0s to 30d, such as 5m.");
      return;
    }
    const threshold = value.value === "" ? NaN : readThresholdNumber(value.value);
    const recovery = value.recovery === "" ? threshold : readThresholdNumber(value.recovery);
    const upper = value.operator === "gt" || value.operator === "gte";
    if (upper ? recovery > threshold : recovery < threshold) {
      setValidation(upper
        ? "Set the recovery threshold at or below the firing threshold."
        : "Set the recovery threshold at or above the firing threshold.");
      return;
    }

    const activeActors = value.metric === "active_actors";
    const previousDelay = previous?.delay ?? "60s";
    const parsed = validateThresholdSpec({
      ...previous,
      id: ruleId,
      spec_version: 1,
      type: "threshold",
      name: value.name.trim(),
      severity: value.severity,
      enabled: value.enabled,
      query: {
        builtin: value.metric,
        scope: {
          ...(value.env !== "" || previous?.query.scope?.env === "" ? { env: value.env } : {}),
          ...(!activeActors && (value.service !== "" || previous?.query.scope?.service === "") ? { service: value.service } : {}),
        },
        ...(previous?.query.group_by ? { group_by: previous.query.group_by } : {}),
      },
      condition: { measure: value.metric, op: value.operator, value: threshold, resolve_value: recovery },
      window: value.window.trim(),
      for: value.hold.trim(),
      every: previous?.every ?? "1m",
      delay: activeActors && seconds(previousDelay) < 300 ? "5m" : previousDelay,
    });
    if (!parsed.success) {
      setValidation("Check the rule name, scope, and thresholds. Use finite values within the browser’s supported precision.");
      return;
    }

    const expectedVersion = props.mode.kind === "edit" ? props.mode.version : null;
    void action.run((csrfToken) => saveAlertRule({
      projectId: props.project.id, spec: parsed.output, expectedVersion, csrfToken,
    }), ({ id }) => {
      leavingAfterSave = true;
      navigate(`${alertsPath(props.project)}/rules/${id}`, { replace: true });
    });
  }

  return (
    <form class={styles.editor} onSubmit={submit} aria-busy={action.pending() ? "true" : undefined}>
      <fieldset disabled={action.pending()}>
        <legend>Rule details</legend>
        <div class={styles.formGrid}>
          <label class={styles.wide}>Rule name
            <input name="name" required maxlength={160} value={draft().name}
              onInput={(event) => setField("name", event.currentTarget.value)} />
          </label>
          <label>Severity
            <select name="severity" value={draft().severity} onChange={(event) => setField("severity", event.currentTarget.value)}>
              <option value="info">Info</option>
              <option value="warning">Warning</option>
              <option value="critical">Critical</option>
            </select>
          </label>
          <label class={styles.check}>
            <input type="checkbox" name="enabled" checked={draft().enabled}
              onChange={(event) => setField("enabled", event.currentTarget.checked)} />
            Rule enabled
          </label>
        </div>
      </fieldset>

      <fieldset disabled={action.pending()}>
        <legend>Metric and scope</legend>
        <div class={styles.formGrid}>
          <label class={styles.wide}>Metric
            <select name="metric" value={draft().metric} onChange={(event) => setField("metric", event.currentTarget.value)}>
              <For each={Object.entries(METRICS)}>{([metric, label]) => <option value={metric}>{label}</option>}</For>
            </select>
          </label>
          <label>Environment
            <input name="env" placeholder="All environments" maxlength={256} value={draft().env}
              onInput={(event) => setField("env", event.currentTarget.value)} />
          </label>
          <Show when={draft().metric !== "active_actors"} fallback={
            <p class={styles.hint}>Active actors can be scoped by environment and use at least a five-minute data delay.</p>
          }>
            <label>Service
              <input name="service" placeholder="All services" maxlength={256} value={draft().service}
                onInput={(event) => setField("service", event.currentTarget.value)} />
            </label>
          </Show>
        </div>
      </fieldset>

      <fieldset disabled={action.pending()}>
        <legend>Threshold and timing</legend>
        <div class={styles.formGrid}>
          <label>Condition
            <select name="condition" value={draft().operator} onChange={(event) => setField("operator", event.currentTarget.value)}>
              <For each={Object.entries(OPERATORS)}>{([op, option]) => <option value={op}>{option.label}</option>}</For>
            </select>
          </label>
          <label>Threshold
            <input type="number" name="threshold" step="any" required value={draft().value}
              onInput={(event) => setField("value", event.currentTarget.value)} />
          </label>
          <label class={styles.wide}>Recovery threshold <span class={styles.optional}>(optional)</span>
            <input type="number" name="recovery-threshold" step="any" placeholder="Same as firing threshold"
              value={draft().recovery} onInput={(event) => setField("recovery", event.currentTarget.value)} />
          </label>
          <label>Lookback window
            <input name="window" required value={draft().window} onInput={(event) => setField("window", event.currentTarget.value)} />
          </label>
          <label>Hold before firing
            <input name="hold" required value={draft().hold} onInput={(event) => setField("hold", event.currentTarget.value)} />
          </label>
          <p class={[styles.hint, styles.wide]}>Enter durations such as 5m or 1h. Use 0s to fire as soon as the condition is met.</p>
        </div>
      </fieldset>

      <Show when={validation()}>{(message) => <Notice tone="danger" title={message()} />}</Show>
      <ActionError failure={action.failure()} reload={props.reload} />
      <div class={styles.actions}>
        <Button variant="primary" type="submit" disabled={action.blocked()}>
          {action.pending() ? "Saving rule…" : props.mode.kind === "create" ? "Create rule" : "Save changes"}
        </Button>
        <a class={buttonClass({ variant: "ghost" })} href={cancelPath}>Cancel</a>
      </div>
    </form>
  );
}
