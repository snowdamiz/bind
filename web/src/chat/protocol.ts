import * as v from "valibot";
import { apiSocketUrl } from "../api/client.ts";
import type { ResolvedItemRenderData } from "../dashboard/builder/item-renderer.tsx";
import type { BuilderRegistryCatalog, ItemSpec } from "../dashboard/builder/spec.ts";
import type { InspectItem } from "../dashboard/inspect/index.ts";

const Uuid = v.pipe(v.string(), v.regex(/^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/));
export const ThreadId = v.pipe(Uuid, v.brand("ChatThreadId"));
export const RequestId = v.pipe(Uuid, v.brand("ChatRequestId"));
export const ActionId = v.pipe(Uuid, v.brand("ChatActionId"));
export type ThreadId = v.InferOutput<typeof ThreadId>;
export type RequestId = v.InferOutput<typeof RequestId>;
export type ActionId = v.InferOutput<typeof ActionId>;

export const QUESTION_BYTES = 6_000;

export function questionProblem(text: string): string | null {
  if (!text.trim()) return "Enter a question.";
  if (text.includes("\0")) return "Questions cannot contain a null character.";
  if (new TextEncoder().encode(text).length > QUESTION_BYTES) return "Keep the question to 6,000 UTF-8 bytes or fewer.";
  return null;
}

export const PendingAsk = v.object({
  thread_id: v.nullable(ThreadId),
  request_id: RequestId,
  text: v.pipe(v.string(), v.check((text) => questionProblem(text) === null)),
});
export type PendingAsk = v.InferOutput<typeof PendingAsk>;

export type ChatCommand =
  | (PendingAsk & { kind: "ask"; seq: number })
  | { kind: "resume"; seq: number; thread_id: ThreadId; after_seq: number }
  | { kind: "confirm"; seq: number; thread_id: ThreadId; action_id: ActionId };

const Cursor = v.pipe(v.number(), v.safeInteger(), v.minValue(0));
const PositiveSeq = v.pipe(v.number(), v.safeInteger(), v.minValue(1));
const SequencedFrame = v.object({ seq: PositiveSeq, reply_to: PositiveSeq, thread_id: ThreadId, request_id: RequestId });
const Sequenced = SequencedFrame.entries;
const Receipt = v.variant("kind", [
  v.object({ ...Sequenced, kind: v.literal("status"), status: v.literal("stored"), text: PendingAsk.entries.text }),
  v.object({ ...Sequenced, kind: v.literal("done"), outcome: v.literal("stored") }),
]);
const Replay = v.object({
  kind: v.literal("status"), status: v.literal("replayed"), seq: v.literal(0), reply_to: PositiveSeq,
  thread_id: ThreadId, next_seq: Cursor, head_seq: Cursor, has_more: v.boolean(),
});
const ErrorFrame = v.object({ kind: v.literal("error"), seq: v.literal(0), reply_to: Cursor, code: v.string() });

type Receipt = v.InferOutput<typeof Receipt>;
type Replay = v.InferOutput<typeof Replay>;
type ErrorFrame = v.InferOutput<typeof ErrorFrame>;

export type SaveOffer = {
  actionId: ActionId;
  title: string;
  page: string;
  itemId?: string;
};

// Adapter output for later server capabilities. These are UI types, independent of the future wire shape.
export type ContentFrame = v.InferOutput<typeof SequencedFrame> & (
  | { kind: "text"; text: string }
  | { kind: "result"; resultId: string }
  | { kind: "item"; itemId: string; resultId: string; title: string }
  | { kind: "action"; offer: SaveOffer }
  | { kind: "saved"; actionId: ActionId }
);

export type ChatResult = {
  item: ItemSpec;
  catalog: BuilderRegistryCatalog;
  data: ResolvedItemRenderData;
  inspection: InspectItem;
};

export type ChatAdapter = {
  connect: (projectId: string) => WebSocket;
  content?: {
    decode: (frame: unknown) => ContentFrame | null;
    loadResult: (request: {
      threadId: ThreadId; resultId: string; itemId: string; signal: AbortSignal;
    }) => Promise<ChatResult>;
  };
};

export const chatAdapter: ChatAdapter = {
  connect: (projectId) => new WebSocket(apiSocketUrl(`/v1/ws/chat/${encodeURIComponent(projectId)}`)),
};

export function decodeChatFrame(message: unknown, adapter: ChatAdapter): Receipt | Replay | ErrorFrame | ContentFrame | null {
  if (typeof message !== "string") return null;
  let body: unknown;
  try {
    body = JSON.parse(message);
  } catch {
    return null;
  }
  const receipt = v.safeParse(Receipt, body);
  if (receipt.success) return receipt.output;
  const replay = v.safeParse(Replay, body);
  if (replay.success) return replay.output;
  const error = v.safeParse(ErrorFrame, body);
  if (error.success) return error.output;
  return adapter.content?.decode(body) ?? null;
}
