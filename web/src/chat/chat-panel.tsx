import { createMemo, createSignal, For, onCleanup, Show } from "solid-js";
import { ItemRenderer } from "../dashboard/builder/item-renderer.tsx";
import { InspectDrawer, InspectableItemFrame, type InspectItem } from "../dashboard/inspect/index.ts";
import { Button } from "../ui/button.tsx";
import { Notice } from "../ui/notice.tsx";
import { type ChatAdapter, type ChatResult, type ContentFrame, questionProblem, type SaveOffer, type ThreadId } from "./protocol.ts";
import { createChatThread } from "./thread.ts";
import styles from "./chat-panel.module.css";

type Thread = ReturnType<typeof createChatThread>;
type Turn = ReturnType<Thread["turns"]>[number];
type ItemFrame = Extract<ContentFrame, { kind: "item" }>;
type Inspect = (item: InspectItem, trigger?: HTMLElement) => void;

export function ChatPanel(props: {
  scope: { projectId: string; userId: string };
  projectName: string;
  adapter: ChatAdapter;
}) {
  const thread = createChatThread(props.scope, props.adapter);
  const [draft, setDraft] = createSignal("");
  const [inputProblem, setInputProblem] = createSignal<string | null>(null);
  const [inspect, setInspect] = createSignal<{ item: InspectItem; trigger?: HTMLElement | undefined } | null>(null);
  let question: HTMLTextAreaElement | undefined;

  function submit(event: SubmitEvent) {
    event.preventDefault();
    const problem = questionProblem(draft());
    setInputProblem(problem);
    question?.focus();
    if (!problem && thread.ask(draft())) setDraft("");
  }

  const status = () => {
    switch (thread.connection()) {
      case "connecting": return "Connecting to chat…";
      case "restoring": return "Restoring conversation…";
      case "offline": return "Chat is disconnected.";
      case "blocked": return "Chat is unavailable.";
      case "ready":
        if (thread.pending()) return "Sending question…";
        return thread.turns()[0]?.content().length === 0 ? "Question saved." : "";
    }
  };

  return (
    <section class={styles.panel} aria-labelledby="chat-title">
      <header class={styles.header}>
        <div>
          <p class={styles.project}>{props.projectName}</p>
          <h1 id="chat-title">Chat</h1>
        </div>
        <Show when={thread.threadId() || thread.pending()}>
          <Button size="sm" variant="ghost" onClick={() => {
            setInspect(null);
            thread.newChat();
            question?.focus();
          }}>New chat</Button>
        </Show>
      </header>

      <form class={styles.composer} onSubmit={submit} aria-label="Ask a question">
        <label for="chat-question">Ask about this project</label>
        <textarea
          ref={question}
          id="chat-question"
          rows={3}
          placeholder="What changed in checkout errors this week?"
          value={draft()}
          aria-invalid={inputProblem() ? "true" : undefined}
          aria-describedby={inputProblem() ? "chat-question-error" : undefined}
          onInput={(event) => {
            setDraft(event.currentTarget.value);
            setInputProblem(null);
          }}
        />
        <Show when={inputProblem()}><p id="chat-question-error" class={styles.error} role="alert">{inputProblem()}</p></Show>
        <div class={styles.composerFooter}>
          <div class={styles.status} role="status">{status()}</div>
          <Show when={thread.connection() === "offline"}>
            <Button size="sm" onClick={thread.reconnect}>Reconnect</Button>
          </Show>
          <Button variant="primary" type="submit" disabled={thread.connection() !== "ready" || thread.pending()}>Send</Button>
        </div>
      </form>

      <Show when={thread.problem()}>{(message) => <Notice tone="danger" title={message()} />}</Show>
      <Show when={thread.turns().length > 0}>
        <ol class={styles.transcript} aria-label="Conversation, newest question first" role="list">
          <For each={thread.turns()}>
            {(turn) => (
              <li class={styles.turn}>
                <div class={styles.question}>
                  <h2>You</h2>
                  <p>{turn.question}</p>
                </div>
                <TurnAnswer
                  thread={thread} turn={turn} adapter={props.adapter}
                  onInspect={(item, trigger) => setInspect({ item, trigger })}
                />
              </li>
            )}
          </For>
        </ol>
      </Show>

      <InspectDrawer item={inspect()?.item ?? null} open={inspect() !== null}
        returnFocusTo={inspect()?.trigger} onClose={() => setInspect(null)} />
    </section>
  );
}

type LoadResult = NonNullable<NonNullable<ChatAdapter["content"]>["loadResult"]>;

function TurnAnswer(props: { thread: Thread; turn: Turn; adapter: ChatAdapter; onInspect: Inspect }) {
  const frames = () => props.turn.content();
  const loadResult = props.adapter.content?.loadResult;
  const sentences = createMemo(() => frames().filter((frame) => frame.kind === "text"));
  const items = createMemo(() => frames().filter((frame) => frame.kind === "item"));
  const offers = createMemo(() => frames().flatMap((frame) => {
    const offer = frame.kind === "action" ? props.adapter.content?.saveOffer?.(frame.action_id) : undefined;
    return offer ? [offer] : [];
  }));
  const feedback = createMemo(() => {
    if (frames().some((frame) => frame.kind === "status" && frame.status === "expired")) {
      return "Answer content expired.";
    }
    const terminal = frames().findLast((frame) => frame.kind === "done");
    if (!terminal || terminal.outcome === "complete") return null;
    if (terminal.outcome === "cancelled") return "Answer cancelled.";
    switch (terminal.code) {
      case "turn_timeout": return "The answer timed out.";
      case "authority_changed": return "Data access changed before the answer was ready.";
      case "source_expired": return "The source data expired before the answer was ready.";
      default: return "Could not complete the answer.";
    }
  });
  const hasAnswer = () => sentences().length > 0 || (loadResult && items().length > 0) || offers().length > 0 || feedback();

  function Save(propsForSave: { offer: SaveOffer }) {
    return <SaveAction thread={props.thread} offer={propsForSave.offer}
      saved={frames().some((frame) => frame.kind === "saved" && frame.actionId === propsForSave.offer.actionId)}
      onConfirm={() => props.thread.confirm(props.turn.requestId, propsForSave.offer.actionId)} />;
  }

  return (
    <div class={hasAnswer() ? styles.answer : undefined}>
      <Show when={hasAnswer()}><h3>Answer</h3></Show>
      <Show when={sentences().length > 0}>
        <div role="log" aria-label="Answer text" aria-relevant="additions" class={styles.sentences}>
          <For each={sentences()}>{(frame) => <span>{frame.text}</span>}</For>
        </div>
      </Show>
      <Show when={feedback()}>{(message) => <p role="status" class={styles.status}>{message()}</p>}</Show>
      {loadResult && <For each={items()}>
        {(item) => (
          <Show when={props.thread.threadId()}>
            {(threadId) => (
              <div class={styles.card}>
                <ResultCard item={item} threadId={threadId()} loadResult={loadResult} onInspect={props.onInspect} />
                <For each={offers().filter((offer) => offer.itemId === item.item_id)}>
                  {(offer) => <Save offer={offer} />}
                </For>
              </div>
            )}
          </Show>
        )}
      </For>}
      <For each={offers().filter((offer) => offer.itemId === undefined)}>
        {(offer) => <Save offer={offer} />}
      </For>
    </div>
  );
}

function ResultCard(props: { item: ItemFrame; threadId: ThreadId; loadResult: LoadResult; onInspect: Inspect }) {
  const [state, setState] = createSignal<"loading" | "error" | ChatResult>("loading");
  const controller = new AbortController();
  void props.loadResult({
    threadId: props.threadId, itemId: props.item.item_id, resultId: props.item.result_id, signal: controller.signal,
  }).then(
    (result) => {
      if (!controller.signal.aborted) setState(result);
    },
    () => {
      if (!controller.signal.aborted) setState("error");
    },
  );
  onCleanup(() => controller.abort());

  const loaded = () => {
    const result = state();
    return typeof result === "object" ? result : null;
  };

  return (
    <Show when={loaded()} fallback={
      <Show when={state() === "error"} fallback={<p class={styles.resultStatus} role="status">Loading result…</p>}>
        <Notice tone="danger" title="Could not load result" />
      </Show>
    }>
      {(result) => (
        <InspectableItemFrame item={result().inspection} onInspect={props.onInspect}>
          <ItemRenderer item={result().item} catalog={result().catalog} data={result().data} activeFilterSummary="" />
        </InspectableItemFrame>
      )}
    </Show>
  );
}

function SaveAction(props: { thread: Thread; offer: SaveOffer; saved: boolean; onConfirm: () => void }) {
  let dialog: HTMLDialogElement | undefined;
  let trigger: HTMLButtonElement | undefined;
  const saving = () => props.thread.saving() === props.offer.actionId;
  const problem = () => {
    const failure = props.thread.saveProblem();
    return failure?.actionId === props.offer.actionId ? failure.message : null;
  };

  return (
    <div class={styles.save}>
      <Button ref={trigger} type="button" size="sm" aria-haspopup="dialog"
        aria-label={`${props.saved ? "Saved" : "Save"} ${props.offer.title}`} aria-disabled={props.saved || saving() ? "true" : undefined}
        onClick={() => {
          if (!props.saved && !saving()) dialog?.showModal();
        }}>{props.saved ? "Saved" : "Save"}</Button>
      <dialog ref={dialog} class={styles.confirm} aria-label="Confirm save" onClose={() => trigger?.focus()}>
        <h4>Save to dashboard?</h4>
        <p>Add <strong>{props.offer.title}</strong> to <strong>{props.offer.page}</strong>.</p>
        <div class={styles.confirmActions}>
          <Button autofocus onClick={() => dialog?.close()}>Cancel</Button>
          <Button variant="primary" disabled={props.thread.connection() !== "ready" || props.thread.saving() !== null}
            onClick={() => {
              props.onConfirm();
              dialog?.close();
            }}>Confirm save</Button>
        </div>
      </dialog>
      <div role="status" class={styles.status}>
        {props.saved ? `Saved to ${props.offer.page}.` : saving() ? "Saving…" : ""}
      </div>
      <Show when={problem()}>{(message) => <p class={styles.error} role="alert">{message()}</p>}</Show>
    </div>
  );
}
