import { createMemo, createSignal, Errored, For, Loading, Show, useContext } from "solid-js";
import { ApiFailure } from "../api/client.ts";
import { useDocumentTitle } from "../lib/title.ts";
import { LoadFailure } from "../pages/failure.tsx";
import { SessionContext, signedIn } from "../session/session.tsx";
import { ProjectContext } from "../shell/project-context.ts";
import { Button } from "../ui/button.tsx";
import { Notice } from "../ui/notice.tsx";
import { Spinner } from "../ui/spinner.tsx";
import { fetchDashboardAutonomy, saveDashboardAutonomy, type DashboardAutonomy, type DashboardAutonomyMode } from "./dashboard-autonomy.ts";
import { ModelProcessingPanel } from "./model-processing-panel.tsx";
import styles from "./project-settings-page.module.css";

const MODES = {
  automatic: { name: "Automatic", detail: "Apply eligible dashboard changes automatically." },
  suggest_only: { name: "Suggest only", detail: "Send every proposed change to the Suggestions inbox for review." },
  off: { name: "Off", detail: "Run the dashboard agent only when a developer requests suggestions." },
} satisfies Record<DashboardAutonomyMode, { name: string; detail: string }>;

const MODE_ORDER: readonly DashboardAutonomyMode[] = ["automatic", "suggest_only", "off"];

export function ProjectSettingsPage() {
  const project = useContext(ProjectContext);
  const [attempt, setAttempt] = createSignal(0);
  const [conflict, setConflict] = createSignal(false);
  const retry = () => setAttempt((value) => value + 1);
  useDocumentTitle(() => `Project settings · ${project().name}`);

  return (
    <section class={styles.page} aria-labelledby="project-settings-title">
      <h1 id="project-settings-title">Project settings</h1>
      <Show when={conflict()}>
        <Notice tone="info" title="Dashboard autonomy changed">Review the current setting before saving.</Notice>
      </Show>
      <Show when={`${project().id}:${attempt()}`} keyed>
        {(_key) => (
          <Errored fallback={(failure) => <LoadFailure error={failure()} onRetry={retry} />}>
            <Loading fallback={<Spinner label="Loading project settings" />}>
              <AutonomyPanel projectId={project().id} onConflict={() => { setConflict(true); retry(); }}
                onSaved={() => setConflict(false)} />
            </Loading>
          </Errored>
        )}
      </Show>
      <Show when={project().id} keyed>
        {(projectId) => <ModelProcessingPanel projectId={projectId} />}
      </Show>
    </section>
  );
}

function AutonomyPanel(props: { projectId: string; onConflict: () => void; onSaved: () => void }) {
  const current = createMemo(() => fetchDashboardAutonomy(props.projectId));
  return (
    <section class={styles.panel} aria-labelledby="dashboard-autonomy-title">
      <h2 id="dashboard-autonomy-title">Dashboard agent autonomy</h2>
      <Show when={current().can_edit} fallback={
        <>
          <p><strong>{MODES[current().mode].name}</strong> {MODES[current().mode].detail}</p>
          <p class={styles.description}>Project owners and admins can change this setting.</p>
        </>
      }>
        <AutonomyForm projectId={props.projectId} initial={current()} onConflict={props.onConflict} onSaved={props.onSaved} />
      </Show>
    </section>
  );
}

function AutonomyForm(props: { projectId: string; initial: DashboardAutonomy; onConflict: () => void; onSaved: () => void }) {
  const { state, reload } = useContext(SessionContext);
  const [current, setCurrent] = createSignal(props.initial);
  const [chosen, setChosen] = createSignal<DashboardAutonomyMode>(props.initial.mode);
  const [pending, setPending] = createSignal(false);
  const [saved, setSaved] = createSignal(false);
  const [problem, setProblem] = createSignal<string | null>(null);
  let form: HTMLFormElement | undefined;

  async function submit() {
    const session = signedIn(state());
    if (!session || pending() || chosen() === current().mode) return;
    setProblem(null);
    setSaved(false);
    setPending(true);
    try {
      const updated = await saveDashboardAutonomy(props.projectId, chosen(), current().version, session.csrfToken);
      if (!form?.isConnected) return;
      setCurrent(updated);
      setChosen(updated.mode);
      setSaved(true);
      props.onSaved();
    } catch (error) {
      if (!form?.isConnected) return;
      if (error instanceof ApiFailure && error.reason.kind === "status") {
        const { status } = error.reason;
        if (status === 401) {
          void reload().catch(() => undefined);
        } else if (status === 409) {
          props.onConflict();
        } else {
          setProblem(error.message);
        }
      } else {
        setProblem("The change could not be confirmed. Try again.");
      }
    } finally {
      setPending(false);
    }
  }

  return (
    <form ref={form} class={styles.form} onSubmit={(event) => { event.preventDefault(); void submit(); }}>
      <fieldset disabled={pending()}>
        <legend>How should the dashboard agent make changes?</legend>
        <div class={styles.options}>
          <For each={MODE_ORDER}>{(mode) => (
            <div class={styles.option}>
              <input id={`dashboard-autonomy-${mode}`} name="dashboard-autonomy" type="radio" value={mode}
                checked={chosen() === mode} aria-describedby={`dashboard-autonomy-${mode}-detail`}
                onChange={() => { setSaved(false); setChosen(mode); }} />
              <label for={`dashboard-autonomy-${mode}`}>{MODES[mode].name}</label>
              <p class={styles.description} id={`dashboard-autonomy-${mode}-detail`}>{MODES[mode].detail}</p>
            </div>
          )}</For>
        </div>
      </fieldset>
      <Show when={problem()}>{(message) => <Notice tone="danger" title={message()} />}</Show>
      <div class={styles.actions}>
        <Button type="submit" variant="primary" disabled={pending() || chosen() === current().mode}>
          {pending() ? "Saving…" : "Save autonomy setting"}
        </Button>
        <span role="status">{saved() ? "Dashboard autonomy saved" : ""}</span>
      </div>
    </form>
  );
}
