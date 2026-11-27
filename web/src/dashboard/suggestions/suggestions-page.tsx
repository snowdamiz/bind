import { createMemo, createSignal, Errored, For, Loading, Show, useContext } from "solid-js";
import { ApiFailure } from "../../api/client.ts";
import { acceptDashboardSuggestion, dismissDashboardSuggestion, fetchDashboardSuggestions, type DashboardSuggestion } from "../../api/dashboard-suggestions.ts";
import type { Project } from "../../api/session.ts";
import { projectPath } from "../../lib/paths.ts";
import { useDocumentTitle } from "../../lib/title.ts";
import { dateTime } from "../../lib/when.ts";
import { LoadFailure } from "../../pages/failure.tsx";
import { SessionContext, signedIn } from "../../session/session.tsx";
import { ProjectContext } from "../../shell/project-context.ts";
import { Button } from "../../ui/button.tsx";
import { Notice } from "../../ui/notice.tsx";
import { Spinner } from "../../ui/spinner.tsx";
import styles from "./suggestions-page.module.css";

type Decision = "accept" | "dismiss";
type Selection = { decision: Decision; suggestion: DashboardSuggestion; opener: HTMLElement };

export function DashboardSuggestionsPage() {
  const project = useContext(ProjectContext);
  useDocumentTitle(() => `Dashboard suggestions · ${project().name}`);
  return <Show when={project().id} keyed>{(_key) => <Suggestions project={project()} />}</Show>;
}

function Suggestions(props: { project: Project }) {
  const { state, reload } = useContext(SessionContext);
  const [refresh, setRefresh] = createSignal(0);
  const [selection, setSelection] = createSignal<Selection | null>(null);
  const [pending, setPending] = createSignal(false);
  const [problem, setProblem] = createSignal<string | null>(null);
  const [notice, setNotice] = createSignal<string | null>(null);
  let dialog: HTMLDialogElement | undefined;
  let heading: HTMLHeadingElement | undefined;
  const retry = () => setRefresh((value) => value + 1);
  const accepting = () => selection()?.decision === "accept";

  function open(decision: Decision, suggestion: DashboardSuggestion, opener: HTMLElement) {
    setProblem(null);
    setNotice(null);
    setSelection({ decision, suggestion, opener });
    dialog?.showModal();
  }

  function close(restoreFocus: boolean) {
    const opener = selection()?.opener;
    dialog?.close();
    setSelection(null);
    if (restoreFocus && opener?.isConnected) opener.focus();
  }

  async function decide() {
    const choice = selection();
    const session = signedIn(state());
    if (!choice || !session || pending()) return;
    setPending(true);
    setProblem(null);
    try {
      let feedback: string;
      if (choice.decision === "accept") {
        const { revision } = await acceptDashboardSuggestion(props.project.id, choice.suggestion, session.csrfToken);
        feedback = `Suggestion accepted in revision ${revision}`;
      } else {
        await dismissDashboardSuggestion(props.project.id, choice.suggestion.id, session.csrfToken);
        feedback = "Suggestion dismissed";
      }
      if (!dialog?.isConnected) return;
      close(false);
      setNotice(feedback);
      retry();
      heading?.focus();
    } catch (error) {
      if (!dialog?.isConnected) return;
      if (error instanceof ApiFailure && error.reason.kind === "status" && error.reason.status === 401) {
        close(false);
        void reload().catch(() => undefined);
      } else if (error instanceof ApiFailure && error.reason.kind === "status" && error.reason.status === 409) {
        close(false);
        setNotice(error.message);
        retry();
        heading?.focus();
      } else {
        setProblem(error instanceof ApiFailure ? error.message : "The change could not be confirmed. Try again.");
      }
    } finally {
      setPending(false);
    }
  }

  return (
    <section class={styles.page} aria-labelledby="dashboard-suggestions-title">
      <header class={styles.header}>
        <a href={projectPath(props.project)}>Dashboards</a>
        <h1 id="dashboard-suggestions-title" tabindex="-1" ref={heading}>Dashboard suggestions</h1>
      </header>
      <Show when={notice()}>
        {(message) => <div role="status"><Notice tone="info" title={message()} /></div>}
      </Show>
      <Show when={refresh() + 1} keyed>
        {(_key) => (
          <Errored fallback={(failure) => <LoadFailure error={failure()} onRetry={retry} />}>
            <Loading fallback={<Spinner label="Loading dashboard suggestions" />}>
              <Offers projectId={props.project.id} onDecision={open} />
            </Loading>
          </Errored>
        )}
      </Show>
      <dialog ref={dialog} class={styles.dialog} aria-labelledby="suggestion-decision-title"
        aria-describedby="suggestion-decision-reason" aria-busy={pending() ? "true" : undefined} onCancel={(event) => {
          event.preventDefault();
          if (!pending()) close(true);
        }}>
        <h2 id="suggestion-decision-title">{accepting() ? "Accept this suggestion?" : "Dismiss this suggestion?"}</h2>
        <p>{selection()?.suggestion.reason}</p>
        <Show when={accepting()} fallback={
          <p id="suggestion-decision-reason">Bind will hide this suggestion and suppress related candidates for 90 days.</p>
        }>
          <p id="suggestion-decision-reason">Apply these changes in a new dashboard revision.</p>
          <ul class={styles.preview} aria-label="Proposed changes">
            <For each={selection()?.suggestion.preview}>{(step) => (
              <li>{step.summary}{step.title ? <> <strong>{step.title}</strong></> : undefined}</li>
            )}</For>
          </ul>
        </Show>
        <Show when={problem()}>{(message) => <Notice tone="danger" title={message()} />}</Show>
        <div class={styles.actions}>
          <Button autofocus aria-disabled={pending() ? "true" : undefined} onClick={() => { if (!pending()) close(true); }}>Cancel</Button>
          <Button variant="primary" aria-disabled={pending() ? "true" : undefined} onClick={() => { void decide(); }}>
            {accepting() ? (pending() ? "Accepting…" : "Accept suggestion") : (pending() ? "Dismissing…" : "Dismiss suggestion")}
          </Button>
        </div>
      </dialog>
    </section>
  );
}

function Offers(props: { projectId: string; onDecision: (decision: Decision, suggestion: DashboardSuggestion, opener: HTMLElement) => void }) {
  const inbox = createMemo(() => fetchDashboardSuggestions(props.projectId));
  return (
    <Show when={inbox().suggestions.length} fallback={<div class={styles.card}><h2>No open suggestions</h2></div>}>
      <ul class={styles.list} aria-label="Open suggestions">
        <For each={inbox().suggestions}>{(suggestion) => (
          <li class={styles.card}>
            <h2>{suggestion.reason}</h2>
            <div class={styles.meta}>
              <span>{suggestion.operation_count} {suggestion.operation_count === 1 ? "change" : "changes"}</span>
              <span>Score {Math.round(suggestion.score * 100)}%</span>
              <span>Expires <time datetime={suggestion.expires_at.toISOString()}>{dateTime(suggestion.expires_at)}</time></span>
            </div>
            <div class={styles.offerActions}>
              <Show when={suggestion.can_accept}>
                <Button size="sm" variant="primary" onClick={(event) => props.onDecision("accept", suggestion, event.currentTarget)}>Review</Button>
              </Show>
              <Button size="sm" onClick={(event) => props.onDecision("dismiss", suggestion, event.currentTarget)}>Dismiss</Button>
            </div>
          </li>
        )}</For>
      </ul>
    </Show>
  );
}
