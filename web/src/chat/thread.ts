import { createSignal, onCleanup, type Accessor } from "solid-js";
import * as v from "valibot";
import {
  decodeChatFrame, PendingAsk, questionProblem, RequestId, ThreadId,
  type ActionId, type ChatAdapter, type ChatCommand, type ContentFrame,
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
  no_pending_action: "This save is unavailable.",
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
  const [saveProblem, setSaveProblem] = createSignal<{ actionId: ActionId; message: string } | null>(null);

  let socket: WebSocket | null = null;
  let retryTimer: number | undefined;
  let responseTimer: number | undefined;
  let retries = 0;
  let seq = 0;
  let cursor = 0;
  let gapHead = 0;
  let replay: { seq: number; after: number } | null = null;
  const askReplies = new Map<RequestId, number>();
  let confirmation: { seq: number; requestId: RequestId; actionId: ActionId } | null = null;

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
    previous?.close();
  }

  function block(message: string) {
    stopSocket();
    setConnection("blocked");
    setProblem(message);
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
        setSaveProblem({ actionId: confirmation.actionId, message: "Connection lost while saving. Check the conversation before retrying." });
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
          setSaveProblem({ actionId: confirmation.actionId, message });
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
        && confirmation.requestId === frame.request_id && confirmation.actionId === frame.actionId;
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
          if (confirmation?.actionId === frame.actionId) {
            confirmation = null;
            setSaving(null);
          }
          if (saveProblem()?.actionId === frame.actionId) setSaveProblem(null);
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
    turns, connection, problem, saving, saveProblem,
    threadId: () => saved().threadId,
    pending: () => saved().pending !== null,
    reconnect,
    newChat() {
      cursor = 0;
      remember(EMPTY_THREAD);
      byRequest.clear();
      setTurns([]);
      setSaveProblem(null);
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
    confirm(requestId: RequestId, actionId: ActionId) {
      const threadId = stored.threadId;
      if (!threadId || connection() !== "ready" || confirmation) return;
      const content = byRequest.get(requestId)?.turn.content();
      if (!content?.some((frame) => frame.kind === "action" && frame.action_id === actionId)
        || content.some((frame) => frame.kind === "saved" && frame.actionId === actionId)) return;
      confirmation = { seq: ++seq, requestId, actionId };
      setSaving(actionId);
      setSaveProblem(null);
      send({ kind: "confirm", seq, thread_id: threadId, action_id: actionId });
    },
  };
}
