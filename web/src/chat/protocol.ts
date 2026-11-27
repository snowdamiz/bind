import * as v from "valibot";
import { apiSocketUrl } from "../api/client.ts";
import type { ResolvedItemRenderData } from "../dashboard/builder/item-renderer.tsx";
import type { BuilderRegistryCatalog, ItemSpec } from "../dashboard/builder/spec.ts";
import type { InspectItem } from "../dashboard/inspect/index.ts";

const Uuid = v.pipe(v.string(), v.regex(/^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/));
export const ThreadId = v.pipe(Uuid, v.brand("ChatThreadId"));
export const RequestId = v.pipe(Uuid, v.brand("ChatRequestId"));
export const ActionId = v.pipe(Uuid, v.brand("ChatActionId"));
const ResultId = v.pipe(v.string(), v.regex(/^r[1-9][0-9]{0,8}$/), v.brand("ChatResultId"));
export const PreviewId = v.pipe(Uuid, v.brand("ChatPreviewId"));
export type ThreadId = v.InferOutput<typeof ThreadId>;
export type RequestId = v.InferOutput<typeof RequestId>;
export type ActionId = v.InferOutput<typeof ActionId>;
type ResultId = v.InferOutput<typeof ResultId>;
type PreviewId = v.InferOutput<typeof PreviewId>;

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
const Answer = v.variant("kind", [
  v.object({ ...Sequenced, kind: v.literal("text"), text: v.string() }),
  v.object({ ...Sequenced, kind: v.literal("result"), result_id: ResultId }),
  v.object({ ...Sequenced, kind: v.literal("item"), result_id: ResultId, item_id: PreviewId }),
  v.object({ ...Sequenced, kind: v.literal("action"), action_id: ActionId }),
  v.object({ ...Sequenced, kind: v.literal("status"), status: v.literal("expired") }),
  v.object({
    ...Sequenced, kind: v.literal("done"), outcome: v.picklist(["complete", "failed", "cancelled"]),
    code: v.optional(v.picklist(["turn_timeout", "authority_changed", "source_expired"])),
  }),
]);

type Receipt = v.InferOutput<typeof Receipt>;
type Replay = v.InferOutput<typeof Replay>;
type ErrorFrame = v.InferOutput<typeof ErrorFrame>;

export type SaveOffer = {
  actionId: ActionId;
  title: string;
  page: string;
  itemId?: PreviewId;
};

type SavedAction = v.InferOutput<typeof SequencedFrame> & { kind: "saved"; actionId: ActionId };
export type ContentFrame = v.InferOutput<typeof Answer> | SavedAction;

export type ChatResult = {
  item: ItemSpec;
  catalog: BuilderRegistryCatalog;
  data: ResolvedItemRenderData;
  inspection: InspectItem;
};

export type ChatAdapter = {
  connect: (projectId: string) => WebSocket;
  content?: {
    decodeSaved?: (frame: unknown) => SavedAction | null;
    saveOffer?: (actionId: ActionId) => SaveOffer | undefined;
    loadResult?: (request: {
      threadId: ThreadId; resultId: ResultId; itemId: PreviewId; signal: AbortSignal;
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
  const answer = v.safeParse(Answer, body);
  if (answer.success) return answer.output;
  return adapter.content?.decodeSaved?.(body) ?? null;
}
