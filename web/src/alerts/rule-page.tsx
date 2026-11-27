import { useNavigate, useParams } from "@solidjs/router";
import { createMemo, Show, useContext } from "solid-js";
import { fetchAlertRule, fireAlertTest, readRuleId, type AlertRuleHead, type AlertRuleId } from "../api/alerts.ts";
import type { Project } from "../api/session.ts";
import { useDocumentTitle } from "../lib/title.ts";
import { ProjectContext } from "../shell/project-context.ts";
import { Button, buttonClass } from "../ui/button.tsx";
import { Notice } from "../ui/notice.tsx";
import { RuleEditor } from "./rule-editor.tsx";
import {
  ActionError, AlertHeading, AlertLoad, alertsPath, BackLink, createAlertAction, EditorOnly, EmptyState,
  METRICS, OPERATORS, RULE_TYPES, SeverityBadge, Timestamp,
} from "./shared.tsx";
import styles from "./alerts.module.css";

const ruleNotFound = "Alert rule not found";

function ViewOnly() {
  return <Notice tone="info" title="View-only access">A project editor can change alert rules.</Notice>;
}

export function NewAlertRulePage() {
  const project = useContext(ProjectContext);
  useDocumentTitle(() => `Create alert rule · ${project().name}`);
  return (
    <section class={styles.page} aria-label="Create alert rule">
      <BackLink href={alertsPath(project())}>Alert rules</BackLink>
      <AlertHeading>Create alert rule</AlertHeading>
      <Show when={project().id} keyed>
        {(_key) => (
          <EditorOnly project={project()} denied={<ViewOnly />}>
            <RuleEditor project={project()} mode={{ kind: "create" }} reload={() => undefined} />
          </EditorOnly>
        )}
      </Show>
    </section>
  );
}

export function AlertRulePage(props: { edit?: boolean }) {
  const project = useContext(ProjectContext);
  const params = useParams();
  const rule = createMemo(() => readRuleId(params.rule));
  const backPath = () => props.edit && rule() ? `${alertsPath(project())}/rules/${rule()}` : alertsPath(project());
  useDocumentTitle(() => `${props.edit ? "Edit alert rule" : "Alert rule"} · ${project().name}`);

  return (
    <section class={styles.page} aria-label={props.edit ? "Edit alert rule" : "Alert rule"}>
      <BackLink href={backPath()}>{props.edit ? "View rule" : "Alert rules"}</BackLink>
      <Show when={rule() ? `${project().id}:${rule()}:${Boolean(props.edit)}` : null} keyed fallback={
        <EmptyState title={ruleNotFound}>Choose a rule from Alerts.</EmptyState>
      }>
        {(_key) => (
          <AlertLoad label="Loading alert rule" notFound={ruleNotFound}>
            {(reload) => (
              <Show when={rule()} keyed>
                {(id) => <LoadedRule project={project()} id={id} edit={Boolean(props.edit)} reload={reload} />}
              </Show>
            )}
          </AlertLoad>
        )}
      </Show>
    </section>
  );
}

function LoadedRule(props: { project: Project; id: AlertRuleId; edit: boolean; reload: () => void }) {
  const rule = createMemo(() => fetchAlertRule(props.project.id, props.id));
  return (
    <Show when={props.edit} fallback={<RuleView project={props.project} rule={rule()} reload={props.reload} />}>
      <AlertHeading>Edit alert rule</AlertHeading>
      <p class={styles.muted}>Editing {rule().spec.summary.name} · Version {rule().version}</p>
      <EditorOnly project={props.project} denied={<ViewOnly />}>
        <Show when={rule().spec.editor} keyed fallback={
          <Notice tone="info" title="This rule cannot be edited here">This editor supports ungrouped threshold rules with a built-in metric.</Notice>
        }>
          {(spec) => (
            <RuleEditor project={props.project} mode={{ kind: "edit", spec, version: rule().version }}
              reload={() => {
                if (window.confirm("Reload the saved rule and discard your changes?")) props.reload();
              }} />
          )}
        </Show>
      </EditorOnly>
    </Show>
  );
}

function RuleView(props: { project: Project; rule: AlertRuleHead; reload: () => void }) {
  const summary = () => props.rule.spec.summary;
  const scope = () => props.rule.spec.editor?.query.scope;
  return (
    <>
      <header class={styles.header}>
        <AlertHeading>{summary().name}</AlertHeading>
        <div class={styles.badges}>
          <span class={styles.badge}>{RULE_TYPES[summary().type]}</span>
          <SeverityBadge severity={summary().severity} />
          <span class={styles.badge}>{summary().enabled ? "Enabled" : "Disabled"}</span>
        </div>
      </header>
      <EditorOnly project={props.project}>
        <RuleActions project={props.project} rule={props.rule} reload={props.reload} />
      </EditorOnly>
      <section class={styles.panel} aria-label="Rule settings">
        <h2>Rule settings</h2>
        <dl class={styles.facts}>
          <div><dt>Version</dt><dd>{props.rule.version}</dd></div>
          <div><dt>Saved</dt><dd><Timestamp at={props.rule.created_at} /></dd></div>
          <Show when={props.rule.spec.builtin}>
            {(metric) => <div><dt>Metric</dt><dd>{METRICS[metric()]}</dd></div>}
          </Show>
          <Show when={props.rule.spec.threshold}>
            {(condition) => (
              <div><dt>Threshold</dt><dd>{OPERATORS[condition().op].symbol} {condition().value}</dd></div>
            )}
          </Show>
          <Show when={props.rule.spec.editor}>
            <>
              <div><dt>Environment</dt><dd>{scope()?.env ?? "All environments"}</dd></div>
              <Show when={props.rule.spec.builtin !== "active_actors"}>
                <div><dt>Service</dt><dd>{scope()?.service ?? "All services"}</dd></div>
              </Show>
            </>
          </Show>
          <div><dt>Lookback window</dt><dd>{summary().window}</dd></div>
          <div><dt>Hold before firing</dt><dd>{summary().for}</dd></div>
          <div><dt>Evaluation interval</dt><dd>{summary().every}</dd></div>
          <div><dt>Data delay</dt><dd>{summary().delay}</dd></div>
          <div><dt>Save validation</dt><dd>{props.rule.validation.execution === "measured" ? "Query measured" : "Not applicable"}</dd></div>
        </dl>
      </section>
    </>
  );
}

function RuleActions(props: { project: Project; rule: AlertRuleHead; reload: () => void }) {
  const navigate = useNavigate();
  const action = createAlertAction();
  const base = () => alertsPath(props.project);
  let requestId: string | undefined;

  function fire() {
    // Keep the same key if the browser cannot confirm the first response.
    const id = requestId ??= crypto.randomUUID();
    void action.run((csrfToken) => fireAlertTest({
      projectId: props.project.id, rule: props.rule.spec.summary.id, expectedVersion: props.rule.version,
      requestId: id, csrfToken,
    }), ({ incident_id }) => navigate(`${base()}/incidents/${incident_id}`));
  }

  return (
    <div class={styles.controls}>
      <div class={styles.actions}>
        <Button variant="primary" disabled={action.blocked()} onClick={fire}>
          {action.pending() ? "Firing test incident…" : action.failure() && !action.failure()?.needsReload
            ? "Retry test fire" : "Fire test incident"}
        </Button>
        <Show when={props.rule.spec.editor}>
          <a class={buttonClass({})} href={`${base()}/rules/${props.rule.spec.summary.id}/edit`}>Edit rule</a>
        </Show>
      </div>
      <p class={styles.hint}>Test incidents are marked in history and resolve after five minutes.</p>
      <ActionError failure={action.failure()} reload={props.reload} />
    </div>
  );
}
