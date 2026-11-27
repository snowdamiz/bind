import { createSignal, onCleanup, Show } from "solid-js";
import type { JSX } from "@solidjs/web";
import { Button } from "../ui/button.tsx";
import type { ActionDetails, ActionId, ChatAdapter, RequestId, SaveOffer, ThreadId } from "./protocol.ts";
import type { createChatThread } from "./thread.ts";
import styles from "./chat-panel.module.css";

type Thread = ReturnType<typeof createChatThread>;
type LoadAction = NonNullable<NonNullable<ChatAdapter["content"]>["loadAction"]>;

const actionLabels: Record<ActionDetails["kind"], string> = {
  save_item: "Save dashboard item",
  update_item: "Update dashboard item",
  create_alert: "Create alert",
};

export function ActionCard(props: {
  thread: Thread; projectId: string; threadId: ThreadId; requestId: RequestId; actionId: ActionId; loadAction: LoadAction;
}) {
  const [state, setState] = createSignal<ActionDetails | "loading" | "error" | null>("loading");
  let controller: AbortController | undefined;

  function load() {
    controller?.abort();
    const request = new AbortController();
    controller = request;
    setState("loading");
    void props.loadAction({
      projectId: props.projectId, threadId: props.threadId, actionId: props.actionId, signal: request.signal,
    }).then(
      (details) => { if (!request.signal.aborted) setState(details); },
      () => { if (!request.signal.aborted) setState("error"); },
    );
  }

  function retry() {
    props.thread.clearSaveProblem(props.actionId);
    load();
  }

  load();
  onCleanup(() => controller?.abort());

  const action = () => {
    const details = state();
    if (typeof details !== "object" || !details) return null;
    return props.thread.appliedActions().get(props.actionId) ?? details;
  };
  const pending = () => {
    const details = action();
    return details?.status === "pending" ? details : null;
  };
  const saving = () => props.thread.saving() === props.actionId;
  const problem = () => pending() && props.thread.saveProblems().get(props.actionId);
  const status = () => {
    const details = action();
    if (details?.status === "applied") return `Applied at version ${details.version}.`;
    return saving() ? "Applying action…" : "";
  };

  return (
    <>
      <Show when={state() === "loading"}><p class={styles.resultStatus} role="status">Loading action…</p></Show>
      <Show when={state() === "error"}>
        <div class={styles.save}>
          <p class={styles.error} role="alert">Could not load action details.</p>
          <Button size="sm" onClick={retry}>Retry</Button>
        </div>
      </Show>
      <Show when={action()}>{(details) => (
        <div class={styles.card}>
          <p class={styles.actionSummary}>{actionLabels[details().kind]} <strong>{pending()?.title ?? details().target_id}</strong></p>
          <div class={styles.save}>
            <ConfirmationDialog
              triggerText={pending() ? "Review action" : "Applied"}
              triggerLabel={pending() ? `Review action for ${pending()?.title}` : `Applied action for ${details().target_id}`}
              canOpen={Boolean(pending()) && !saving() && !problem()}
              canConfirm={props.thread.connection() === "ready" && props.thread.saving() === null}
              label="Confirm action"
              heading={actionLabels[details().kind]}
              onConfirm={() => {
                const offer = pending();
                if (offer) props.thread.confirm(props.requestId, {
                  source: "server", action_id: offer.action_id, kind: offer.kind, target_id: offer.target_id,
                });
              }}
            >
              <p>{pending()?.title}</p>
              <Show when={pending()?.changed_fields?.join(", ")}>
                {(fields) => <p>Fields to update <strong>{fields()}</strong></p>}
              </Show>
            </ConfirmationDialog>
            <div role="status" class={styles.status}>{status()}</div>
            <Show when={problem()}>{(message) => (
              <>
                <p class={styles.error} role="alert">{message()}</p>
                <Button size="sm" onClick={retry}>Retry</Button>
              </>
            )}</Show>
          </div>
        </div>
      )}</Show>
    </>
  );
}

export function SaveAction(props: { thread: Thread; offer: SaveOffer; saved: boolean; onConfirm: () => void }) {
  const saving = () => props.thread.saving() === props.offer.actionId;
  return (
    <div class={styles.save}>
      <ConfirmationDialog
        triggerText={props.saved ? "Saved" : "Save"}
        triggerLabel={`${props.saved ? "Saved" : "Save"} ${props.offer.title}`}
        canOpen={!props.saved && !saving()}
        canConfirm={props.thread.connection() === "ready" && props.thread.saving() === null}
        label="Confirm save"
        heading="Save to dashboard?"
        onConfirm={props.onConfirm}
      >
        <p>Add <strong>{props.offer.title}</strong> to <strong>{props.offer.page}</strong>.</p>
      </ConfirmationDialog>
      <div role="status" class={styles.status}>
        {props.saved ? `Saved to ${props.offer.page}.` : saving() ? "Saving…" : ""}
      </div>
      <Show when={props.thread.saveProblems().get(props.offer.actionId)}>
        {(message) => <p class={styles.error} role="alert">{message()}</p>}
      </Show>
    </div>
  );
}

function ConfirmationDialog(props: {
  triggerText: string; triggerLabel: string; canOpen: boolean; canConfirm: boolean;
  label: string; heading: string; onConfirm: () => void; children: JSX.Element;
}) {
  let dialog: HTMLDialogElement | undefined;
  let trigger: HTMLButtonElement | undefined;
  return (
    <>
      <Button ref={trigger} size="sm" aria-haspopup="dialog" aria-label={props.triggerLabel}
        aria-disabled={props.canOpen ? undefined : "true"}
        onClick={() => { if (props.canOpen) dialog?.showModal(); }}>{props.triggerText}</Button>
      <dialog ref={dialog} class={styles.confirm} aria-label={props.label} onClose={() => trigger?.focus()}>
        <h4>{props.heading}</h4>
        {props.children}
        <div class={styles.confirmActions}>
          <Button autofocus onClick={() => dialog?.close()}>Cancel</Button>
          <Button variant="primary" disabled={!props.canOpen || !props.canConfirm} onClick={() => {
            if (!props.canOpen || !props.canConfirm) return;
            props.onConfirm();
            dialog?.close();
          }}>{props.label}</Button>
        </div>
      </dialog>
    </>
  );
}
