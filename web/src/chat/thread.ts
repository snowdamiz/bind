import { createSignal, onCleanup, type Accessor } from "solid-js";
import * as v from "valibot";
import {
  decodeChatFrame, PendingAsk, questionProblem, RequestId, ThreadId,
  type ActionId, type AppliedAction, type ChatAdapter, type ChatCommand, type ContentFrame, type PendingAction,
} from "./protocol.ts";

const SavedThread = v.object({
  threadId: v.nullable(ThreadId),
  pending: v.nullable(PendingAsk),
});
type SavedThread = v.InferOutput<typeof SavedThread>;

type Turn = {
  requestId: RequestId;
  question: string;
  content: Accessor<readonly ContentFrame[]>;
};
type StoredTurn = { turn: Turn; append: (frame: ContentFrame) => void };
type ConfirmOffer =
  | { source: "fixture"; action_id: ActionId }
  | (Pick<PendingAction, "action_id" | "kind" | "target_id"> & { source: "server" });

const EMPTY_THREAD: SavedThread = { threadId: null, pending: null };
const RESPONSE_TIMEOUT_MS = 12_000;
const MAX_RECONNECTS = 5;

function restore(key: string): SavedThread {
  try {
    const saved = window.sessionStorage.getItem(key);
    if (saved) {
      const parsed = v.safeParse(SavedThread, JSON.parse(saved));
      if (parsed.success) return parsed.output;
    }
  } catch {
    // Chat can still work during this visit when browser storage is unavailable.
  }
  return EMPTY_THREAD;
}

const ERROR_MESSAGES = new Map(Object.entries({
  thread_not_found: "This conversation is unavailable. Start a new chat to continue.",
  invalid_cursor: "This conversation could not be restored. Start a new chat to continue.",
  invalid_question: "The question was rejected. Check its length and try again.",
  request_conflict: "The question conflicts with an earlier request. Send it again as a new question.",
  thread_limit: "This conversation is full. Start a new chat to continue.",
  no_pending_action: "This action is unavailable.",
}));

export function createChatThread(scope: { projectId: string; userId: string }, adapter: ChatAdapter) {
  const key = `bind.chat:${JSON.stringify([scope.userId, scope.projectId])}`;
  // Socket handlers use the current receipt state synchronously. Signals publish it to the panel.
  let stored = restore(key);
  const [saved, setSaved] = createSignal(stored);
  const [turns, setTurns] = createSignal<readonly Turn[]>([]);
  const byRequest = new Map<RequestId, StoredTurn>();
  const [connection, setConnection] = createSignal<"connecting" | "restoring" | "ready" | "offline" | "blocked">("connecting");
  const [problem, setProblem] = createSignal<string | null>(null);
  const [saving, setSaving] = createSignal<ActionId | null>(null);
  const [saveProblems, setSaveProblems] = createSignal<ReadonlyMap<ActionId, string>>(new Map());
  const [appliedActions, setAppliedActions] = createSignal<ReadonlyMap<ActionId, AppliedAction>>(new Map());

  let socket: WebSocket | null = null;
  let retryTimer: number | undefined;
  let responseTimer: number | undefined;
  let retries = 0;
  let seq = 0;
  let cursor = 0;
  let gapHead = 0;
  let replay: { seq: number; after: number } | null = null;
  const askReplies = new Map<RequestId, number>();
  let confirmation: { seq: number; threadId: ThreadId; requestId: RequestId; offer: ConfirmOffer } | null = null;

  function remember(next: SavedThread) {
    stored = next;
    setSaved(next);
    try {
      window.sessionStorage.setItem(key, JSON.stringify(next));
    } catch {
      // The active connection retains its thread and pending request in memory.
    }
  }

  function send(command: ChatCommand) {
    if (socket?.readyState !== WebSocket.OPEN) return;
    socket.send(JSON.stringify(command));
    watchResponse();
  }

  function watchResponse() {
    window.clearTimeout(responseTimer);
    if (!replay && !stored.pending && !confirmation) return;
    responseTimer = window.setTimeout(() => socket?.close(), RESPONSE_TIMEOUT_MS);
  }

  function resume() {
    const threadId = stored.threadId;
    if (!threadId || replay) return;
    setConnection("restoring");
    replay = { seq: ++seq, after: cursor };
    send({ kind: "resume", seq, thread_id: threadId, after_seq: cursor });
  }

  function sendPending() {
    const pending = stored.pending;
    if (!pending) return;
    askReplies.set(pending.request_id, ++seq);
    send({ kind: "ask", seq, ...pending });
  }

  function catchUp() {
    setConnection("ready");
    if (stored.pending) sendPending();
    else retries = 0;
  }

  function stopSocket() {
    window.clearTimeout(retryTimer);
    window.clearTimeout(responseTimer);
    const previous = socket;
    socket = null;
    replay = null;
    gapHead = 0;
    askReplies.clear();
    confirmation = null;
    setSaving(null);
    setAppliedActions(new Map());
    previous?.close();
  }

  function block(message: string) {
    stopSocket();
    setConnection("blocked");
    setProblem(message);
  }

  function saveProblem(actionId: ActionId, message: string) {
    setSaveProblems((problems) => new Map(problems).set(actionId, message));
  }

  function clearSaveProblem(actionId: ActionId) {
    setSaveProblems((problems) => {
      if (!problems.has(actionId)) return problems;
      const remaining = new Map(problems);
      remaining.delete(actionId);
      return remaining;
    });
  }

  function connect() {
    setConnection("connecting");
    let active: WebSocket;
    try {
      active = adapter.connect(scope.projectId);
    } catch {
      setConnection("offline");
      return;
    }
    socket = active;
    responseTimer = window.setTimeout(() => active.close(), RESPONSE_TIMEOUT_MS);

    active.onopen = () => {
      if (socket !== active) return;
      window.clearTimeout(responseTimer);
      if (stored.threadId) resume();
      else catchUp();
    };

    active.onclose = (event) => {
      if (socket !== active) return;
      if (confirmation) {
        saveProblem(confirmation.offer.action_id, "Connection lost while applying the action.");
      }
      stopSocket();
      if (event.code === 1008) {
        block("Chat access ended. Reload the page to check your session.");
      } else if (retries < MAX_RECONNECTS) {
        setConnection("connecting");
        retryTimer = window.setTimeout(connect, 250 * 2 ** retries++);
      } else {
        setConnection("offline");
      }
    };

    active.onmessage = (event: MessageEvent<unknown>) => {
      if (socket !== active) return;
      const frame = decodeChatFrame(event.data, adapter);
      if (!frame) return;

      if (frame.kind === "error") {
        const message = ERROR_MESSAGES.get(frame.code) ?? "Chat could not complete the request.";
        if (confirmation?.seq === frame.reply_to) {
          saveProblem(confirmation.offer.action_id, message);
          confirmation = null;
          setSaving(null);
        } else if (replay?.seq === frame.reply_to || frame.reply_to === 0) {
          if (frame.code === "storage_unavailable") active.close();
          else block(message);
          return;
        } else {
          const pending = stored.pending;
          if (!pending || askReplies.get(pending.request_id) !== frame.reply_to) return;
          if (frame.code === "storage_unavailable") {
            active.close();
            return;
          }
          remember({ ...stored, pending: null });
          askReplies.delete(pending.request_id);
          retries = 0;
          setProblem(message);
          if (frame.code === "thread_not_found") block(message);
        }
        watchResponse();
        return;
      }

      if (frame.kind === "action" && frame.status === "applied") {
        const attempt = confirmation;
        if (!attempt || attempt.offer.source !== "server" || attempt.seq !== frame.reply_to
          || attempt.threadId !== frame.thread_id || attempt.offer.action_id !== frame.action_id
          || attempt.offer.kind !== frame.action_kind || attempt.offer.target_id !== frame.target_id) return;
        confirmation = null;
        setSaving(null);
        const action: AppliedAction = {
          status: "applied", action_id: frame.action_id, kind: frame.action_kind,
          target_id: frame.target_id, version: frame.version,
        };
        setAppliedActions((applied) => new Map(applied).set(frame.action_id, action));
        watchResponse();
        return;
      }

      const fromReplay = frame.reply_to === replay?.seq;
      if (frame.kind === "status" && frame.status === "replayed") {
        if (!replay || !fromReplay || frame.thread_id !== stored.threadId) return;
        if (frame.next_seq !== cursor || frame.head_seq < cursor || frame.has_more !== (cursor < frame.head_seq)
          || (frame.has_more && cursor <= replay.after)) {
          block("Chat history could not be restored. Start a new chat to continue.");
          return;
        }
        replay = null;
        if (frame.has_more) resume();
        else if (cursor < gapHead) active.close();
        else {
          gapHead = 0;
          watchResponse();
          catchUp();
        }
        return;
      }

      const fromAsk = askReplies.get(frame.request_id) === frame.reply_to;
      const fromConfirm = frame.kind === "saved" && confirmation?.seq === frame.reply_to
        && confirmation.offer.source === "fixture"
        && confirmation.requestId === frame.request_id && confirmation.offer.action_id === frame.actionId;
      if (frame.kind === "saved") {
        if (!fromReplay && !fromConfirm) return;
      } else if (!fromReplay && !fromAsk) {
        return;
      }

      const pending = stored.pending;
      if (fromAsk && frame.request_id === pending?.request_id) {
        const storedQuestion = frame.kind === "status" && frame.status === "stored";
        const storedReceipt = frame.kind === "done" && frame.outcome === "stored";
        if (storedQuestion && frame.text !== pending.text) return;
        if (stored.threadId === null && (storedQuestion || storedReceipt)) {
          remember({ ...stored, threadId: frame.thread_id });
        }
      }
      if (frame.thread_id !== stored.threadId || frame.seq <= cursor) return;

      if (replay && !fromReplay) {
        gapHead = Math.max(gapHead, frame.seq);
        return;
      }
      if (frame.seq !== cursor + 1) {
        if (fromReplay) {
          block("Chat history has a missing entry. Start a new chat to continue.");
        } else {
          gapHead = frame.seq;
          resume();
        }
        return;
      }
      cursor = frame.seq;

      if (frame.kind === "status" && frame.status === "stored") {
        if (!byRequest.has(frame.request_id)) {
          const [content, setContent] = createSignal<readonly ContentFrame[]>([]);
          const turn = { requestId: frame.request_id, question: frame.text, content };
          byRequest.set(frame.request_id, {
            turn,
            append: (entry) => setContent((all) => {
              if (entry.kind !== "status") return [...all, entry];
              // A later replay page can mask an answer whose earlier slots were still live.
              return [...all.filter((prior) => prior.kind === "status" || prior.kind === "done" || prior.kind === "saved"), entry];
            }),
          });
          setTurns((history) => [turn, ...history]);
        }
      } else if (frame.kind === "done" && frame.outcome === "stored") {
        if (frame.request_id === pending?.request_id && byRequest.get(frame.request_id)?.turn.question === pending.text) {
          remember({ ...stored, pending: null });
          retries = 0;
        }
      } else {
        byRequest.get(frame.request_id)?.append(frame);
        if (frame.kind === "saved") {
          if (confirmation?.offer.source === "fixture" && confirmation.offer.action_id === frame.actionId) {
            confirmation = null;
            setSaving(null);
          }
          clearSaveProblem(frame.actionId);
        }
      }
      watchResponse();
    };
  }

  function reconnect() {
    stopSocket();
    setProblem(null);
    retries = 0;
    connect();
  }

  connect();
  onCleanup(stopSocket);

  return {
    turns, connection, problem, saving, saveProblems, appliedActions, clearSaveProblem,
    threadId: () => saved().threadId,
    pending: () => saved().pending !== null,
    reconnect,
    newChat() {
      cursor = 0;
      remember(EMPTY_THREAD);
      byRequest.clear();
      setTurns([]);
      setSaveProblems(new Map());
      reconnect();
    },
    ask(text: string) {
      if (connection() !== "ready" || stored.pending || questionProblem(text)) return false;
      setProblem(null);
      remember({ ...stored, pending: {
        thread_id: stored.threadId,
        request_id: v.parse(RequestId, crypto.randomUUID()),
        text,
      } });
      sendPending();
      return true;
    },
    confirm(requestId: RequestId, offer: ConfirmOffer) {
      const threadId = stored.threadId;
      if (!threadId || connection() !== "ready" || confirmation) return;
      const actionId = offer.action_id;
      const content = byRequest.get(requestId)?.turn.content();
      if (appliedActions().has(actionId)
        || !content?.some((frame) => frame.kind === "action" && frame.action_id === actionId)
        || content.some((frame) => frame.kind === "saved" && frame.actionId === actionId)) return;
      confirmation = { seq: ++seq, threadId, requestId, offer };
      setSaving(actionId);
      clearSaveProblem(actionId);
      send({ kind: "confirm", seq, thread_id: threadId, action_id: actionId });
    },
  };
}
