import { render } from "@solidjs/web";
import * as v from "valibot";
import { QueryInspection } from "../../src/api/query-inspection.ts";
import { ChatPanel } from "../../src/chat/chat-panel.tsx";
import { ActionId, chatAdapter, RequestId, ThreadId, type ChatAdapter } from "../../src/chat/protocol.ts";
import type { ItemSpec } from "../../src/dashboard/builder/spec.ts";
import { inspectDashboardItem } from "../../src/dashboard/live/inspection.ts";
import { resolveLiveItem, type ItemEntry } from "../../src/dashboard/live/results.ts";
import "../../src/styles/tokens.css";
import "../../src/styles/base.css";

const PosInt = v.pipe(v.number(), v.safeInteger(), v.minValue(1));
const Fields = { seq: PosInt, reply_to: PosInt, thread_id: ThreadId, request_id: RequestId };
const Frame = v.variant("kind", [
  v.object({ ...Fields, kind: v.literal("text"), text: v.string() }),
  v.object({ ...Fields, kind: v.literal("result"), resultId: v.string() }),
  v.object({ ...Fields, kind: v.literal("item"), itemId: v.string(), resultId: v.string(), title: v.string() }),
  v.object({ ...Fields, kind: v.literal("action"), offer: v.object({
    actionId: ActionId, title: v.string(), page: v.string(), itemId: v.string(),
  }) }),
  v.object({ ...Fields, kind: v.literal("saved"), actionId: ActionId }),
]);

const fixtureItem = {
  id: "itm_chaterrors",
  primitive: "bar",
  title: "Errors by service",
  config: { orientation: "horizontal", format: "number" },
  query: {
    kind: "breakdown", source: { scope: "project" }, group_by: ["service"],
    measures: [{ agg: "count", name: "errors" }],
  },
  layout: { w: 8, h: 4 },
  ownership: { origin: "user", pinned: false, user_modified: [] },
  provenance: { created_by: "chat" },
} satisfies ItemSpec;

const ResultRows = v.object({
  rows: v.array(v.object({ d0: v.string(), m0: v.number() })),
  inspection: QueryInspection,
});
const catalog = { events: [], entities: [], alertRules: [] };

const adapter: ChatAdapter = {
  ...chatAdapter,
  content: {
    decode(frame) {
      const parsed = v.safeParse(Frame, frame);
      return parsed.success ? parsed.output : null;
    },
    async loadResult({ threadId, resultId, itemId, signal }) {
      if (itemId !== fixtureItem.id) throw new Error("Unknown fixture item");
      const response = await fetch(`/__fixture/chat/${threadId}/results/${encodeURIComponent(resultId)}`, { signal });
      if (!response.ok) throw new Error("Fixture result unavailable");
      const { rows, inspection } = v.parse(ResultRows, await response.json());
      const entry: ItemEntry = {
        status: "ready", runCount: 1,
        request: {
          requestId: resultId, itemId, bindingKey: null, primitive: "bar",
          query: fixtureItem.query, requestKey: resultId, activeFilterSummary: "",
        },
        data: {
          kind: "breakdown", rows, group_by: ["service"], measures: ["errors"],
          row_count: rows.length, queried_at_ms: Date.UTC(2026, 10, 27), inspection,
        },
      };
      const read = (id: string) => id === itemId ? entry : undefined;
      return {
        item: fixtureItem, catalog, data: resolveLiveItem(fixtureItem, read, ""),
        inspection: inspectDashboardItem(fixtureItem, read),
      };
    },
  },
};

const root = document.getElementById("fixture");
if (!root) throw new Error("Missing chat fixture root");

render(() => <ChatPanel scope={{ projectId: "42", userId: "fixture" }} projectName="Fixture project" adapter={adapter} />, root);
