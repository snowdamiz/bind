import { createMemo, createSignal, Errored, For, Loading, Show, useContext } from "solid-js";
import { ApiFailure } from "../api/client.ts";
import { LoadFailure } from "../pages/failure.tsx";
import { SessionContext, signedIn } from "../session/session.tsx";
import { Button } from "../ui/button.tsx";
import { Notice } from "../ui/notice.tsx";
import { Spinner } from "../ui/spinner.tsx";
import { fetchModelProcessing, saveModelProcessing, type ModelProcessing } from "./model-processing.ts";
import styles from "./project-settings-page.module.css";

const OPTIONS = [{ enabled: true, label: "Enabled" }, { enabled: false, label: "Disabled" }];

export function ModelProcessingPanel(props: { projectId: string }) {
  const [attempt, setAttempt] = createSignal(1);
  const [conflict, setConflict] = createSignal(false);
  const retry = () => setAttempt((value) => value + 1);

  return (
    <section class={styles.panel} aria-labelledby="model-processing-title">
      <h2 id="model-processing-title">Model processing</h2>
      <div>
        <p class={styles.description} id="model-processing-description">
          This setting applies to dashboard generation, chat, and other model requests.
          Turning it off stops new model requests. Requests already admitted can finish.
        </p>
        <div role="status" class={styles.conflict}>
          <Show when={conflict()}>
            <Notice tone="info" title="Model processing changed">
              Review the current setting. To try again, select the option you want and save.
            </Notice>
          </Show>
        </div>
      </div>
      <Show when={attempt()} keyed>
        {(_attempt) => (
          <Errored fallback={(failure) => <LoadFailure error={failure()} onRetry={retry} />}>
            <Loading fallback={<Spinner label="Loading model processing" />}>
              <ModelProcessingSetting projectId={props.projectId}
                onConflict={() => { setConflict(true); retry(); }} onSaved={() => setConflict(false)} />
            </Loading>
          </Errored>
        )}
      </Show>
    </section>
  );
}

function ModelProcessingSetting(props: { projectId: string; onConflict: () => void; onSaved: () => void }) {
  const initial = createMemo(() => fetchModelProcessing(props.projectId));
  return (
    <Show when={initial()} keyed>
      {(setting) => <ModelProcessingForm projectId={props.projectId} initial={setting}
        onConflict={props.onConflict} onSaved={props.onSaved} />}
    </Show>
  );
}

function ModelProcessingForm(props: {
  projectId: string;
  initial: ModelProcessing;
  onConflict: () => void;
  onSaved: () => void;
}) {
  const { state, reload } = useContext(SessionContext);
  const [current, setCurrent] = createSignal(props.initial);
  const [chosen, setChosen] = createSignal(props.initial.enabled);
  const [pending, setPending] = createSignal(false);
  const [saved, setSaved] = createSignal(false);
  const [problem, setProblem] = createSignal<string | null>(null);
  let form: HTMLFormElement | undefined;

  async function submit() {
    const session = signedIn(state());
    const setting = current();
    const enabled = chosen();
    if (!session || !setting.can_edit || pending() || enabled === setting.enabled) return;

    setProblem(null);
    setSaved(false);
    setPending(true);
    try {
      const updated = await saveModelProcessing({
        projectId: props.projectId,
        enabled,
        expectedRevision: setting.revision,
        csrfToken: session.csrfToken,
      });
      if (!form?.isConnected) return;
      setCurrent(updated);
      setChosen(updated.enabled);
      setSaved(true);
      props.onSaved();
    } catch (error) {
      if (!form?.isConnected) return;
      if (error instanceof ApiFailure && error.reason.kind === "status") {
        if (error.reason.status === 401) {
          void reload().catch(() => undefined);
        } else if (error.reason.status === 409) {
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
    <Show when={current().can_edit} fallback={
      <>
        <p>Model processing is <strong>{current().enabled ? "enabled" : "disabled"}</strong>.</p>
        <p class={styles.description}>Project owners and admins can change this setting.</p>
      </>
    }>
      <form ref={form} class={styles.form} onSubmit={(event) => { event.preventDefault(); void submit(); }}>
        <fieldset disabled={pending()} aria-describedby="model-processing-description">
          <legend>Allow new model requests?</legend>
          <div class={styles.options}>
            <For each={OPTIONS}>{(option) => (
              <div class={styles.option}>
                <input id={`model-processing-${option.enabled}`} name="model-processing" type="radio"
                  checked={chosen() === option.enabled} onChange={() => { setSaved(false); setChosen(option.enabled); }} />
                <label for={`model-processing-${option.enabled}`}>{option.label}</label>
              </div>
            )}</For>
          </div>
        </fieldset>
        <Show when={problem()}>{(message) => <Notice tone="danger" title={message()} />}</Show>
        <div class={styles.actions}>
          <Button type="submit" variant="primary" disabled={pending() || chosen() === current().enabled}>
            {pending() ? "Saving…" : "Save model processing"}
          </Button>
          <span role="status">{saved() ? "Model processing saved" : ""}</span>
        </div>
      </form>
    </Show>
  );
}
