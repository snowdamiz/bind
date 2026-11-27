import { createMemo, createSignal, For, onCleanup, Show } from "solid-js";
import { ItemRenderer } from "../dashboard/builder/item-renderer.tsx";
import { formatCellValue, InspectDrawer, InspectableItemFrame, normalizeSampleRows, type InspectItem } from "../dashboard/inspect/index.ts";
import { Button } from "../ui/button.tsx";
import { Notice } from "../ui/notice.tsx";
import { ActionCard, SaveAction } from "./action-card.tsx";
import { type ChatAdapter, type ChatResult, type ContentFrame, questionProblem, type SaveOffer } from "./protocol.ts";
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

  function closeResultInspect(item: InspectItem) {
    if (inspect()?.item === item) setInspect(null);
  }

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
                  projectId={props.scope.projectId} thread={thread} turn={turn} adapter={props.adapter}
                  onInspect={(item, trigger) => setInspect({ item, trigger })}
                  onResultRemoved={closeResultInspect}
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

function TurnAnswer(props: {
  projectId: string;
  thread: Thread;
  turn: Turn;
  adapter: ChatAdapter;
  onInspect: Inspect;
  onResultRemoved: (item: InspectItem) => void;
}) {
  const frames = () => props.turn.content();
  const loadResult = props.adapter.content?.loadResult;
  const loadAction = props.adapter.content?.loadAction;
  const sentences = createMemo(() => frames().filter((frame) => frame.kind === "text"));
  const items = createMemo(() => frames().filter((frame) => frame.kind === "item"));
  const actions = createMemo(() => [...new Set(frames().flatMap((frame) => frame.kind === "action" ? [frame.action_id] : []))]);
  const offers = createMemo(() => actions().flatMap((actionId) => {
    const offer = props.adapter.content?.saveOffer?.(actionId);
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
  const showActions = () => loadAction && props.thread.connection() === "ready" && props.thread.threadId();
  const showResults = () => props.thread.connection() !== "blocked";
  const hasAnswer = () => sentences().length > 0 || (loadResult && showResults() && items().length > 0)
    || (showActions() && actions().length > 0) || offers().length > 0 || feedback();

  function Save(propsForSave: { offer: SaveOffer }) {
    return <SaveAction thread={props.thread} offer={propsForSave.offer}
      saved={frames().some((frame) => frame.kind === "saved" && frame.actionId === propsForSave.offer.actionId)}
      onConfirm={() => props.thread.confirm(props.turn.requestId, { source: "fixture", action_id: propsForSave.offer.actionId })} />;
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
          <Show when={showResults() && props.thread.threadId() === item.thread_id}>
            <div class={styles.card}>
              <ResultCard item={item} projectId={props.projectId} loadResult={loadResult}
                onInspect={props.onInspect} onRemoved={props.onResultRemoved} />
              <For each={offers().filter((offer) => offer.itemId === item.item_id)}>
                {(offer) => <Save offer={offer} />}
              </For>
            </div>
          </Show>
        )}
      </For>}
      <For each={offers().filter((offer) => offer.itemId === undefined)}>
        {(offer) => <Save offer={offer} />}
      </For>
      {loadAction && <Show when={showActions()} keyed>
        {(threadId) => <For each={actions()}>
          {(actionId) => <ActionCard thread={props.thread} actionId={actionId} requestId={props.turn.requestId}
            projectId={props.projectId} threadId={threadId} loadAction={loadAction} />}
        </For>}
      </Show>}
    </div>
  );
}

function ResultCard(props: {
  item: ItemFrame;
  projectId: string;
  loadResult: LoadResult;
  onInspect: Inspect;
  onRemoved: (item: InspectItem) => void;
}) {
  const [state, setState] = createSignal<"loading" | "error" | "unavailable" | ChatResult>("loading");
  const controller = new AbortController();
  void props.loadResult({
    projectId: props.projectId, threadId: props.item.thread_id, itemId: props.item.item_id,
    resultId: props.item.result_id, signal: controller.signal,
  }).then(
    (result) => {
      if (!controller.signal.aborted) setState(result ?? "unavailable");
    },
    () => {
      if (!controller.signal.aborted) setState("error");
    },
  );
  const loaded = () => {
    const result = state();
    return typeof result === "object" ? result : null;
  };
  onCleanup(() => {
    controller.abort();
    const result = loaded();
    if (result) props.onRemoved(result.inspection);
  });

  return (
    <Show when={loaded()} fallback={
      state() === "error" ? <Notice tone="danger" title="Could not load result" />
        : <p class={styles.resultStatus} role="status">{state() === "unavailable" ? "This result is unavailable." : "Loading result…"}</p>
    }>
      {(result) => (
        <InspectableItemFrame item={result().inspection} onInspect={props.onInspect}>
          {(() => {
            const current = result();
            return current.kind === "dashboard"
              ? <ItemRenderer item={current.item} catalog={current.catalog} data={current.data} activeFilterSummary="" frozen />
              : <PreviewRows inspection={current.inspection} />;
          })()}
        </InspectableItemFrame>
      )}
    </Show>
  );
}

function PreviewRows(props: { inspection: InspectItem }) {
  const table = createMemo(() => normalizeSampleRows(props.inspection.sampleRows));
  const columns = () => table().columns.slice(0, 12);
  return (
    <section aria-label={props.inspection.title}>
      <h4 class={styles.previewTitle}>{props.inspection.title}</h4>
      <Show when={table().rows.length > 0} fallback={<p>This preview has no result rows.</p>}>
        <p>Showing {table().rows.length} of {props.inspection.freshness.rowCount} result rows.</p>
        <div class={styles.previewRows} role="region" aria-label="Preview result rows" tabindex="0">
          <table aria-label="Result rows">
            <thead><tr><For each={columns()}>{(column) => <th scope="col">{column.label}</th>}</For></tr></thead>
            <tbody><For each={table().rows}>{(row) => (
              <tr><For each={columns()}>{(column) => {
                const cell = formatCellValue(row[column.key]);
                return <td>{cell.length <= 240 ? cell : cell.slice(0, 239) + "…"}</td>;
              }}</For></tr>
            )}</For></tbody>
          </table>
        </div>
      </Show>
    </section>
  );
}
