import { createMemo, createSignal, onCleanup, Show } from "solid-js";
import { ApiFailure } from "../../api/client.ts";
import { fetchDashboardQuery, type TimelineResult } from "../../api/dashboard.ts";
import { Button } from "../../ui/button.tsx";
import { ItemRenderer } from "../builder/item-renderer.tsx";
import type { ItemSpec } from "../builder/spec.ts";
import type { EntityTimelineQuery } from "../controls/query-ir.ts";
import type { EntityTimelineState, TimelineEvent } from "../primitives/entity_timeline/index.tsx";

const emptyCatalog = { events: [], entities: [], alertRules: [] };

export function DashboardTimelineTile(props: {
  item: Extract<ItemSpec, { primitive: "entity_timeline" }>;
  query: EntityTimelineQuery;
  initial: TimelineResult;
  project: string;
  filter: string;
  token: () => string | undefined;
  onExpired: () => void;
}) {
  const controller = new AbortController();
  onCleanup(() => controller.abort());
  const [timeline, setTimeline] = createSignal(props.initial);
  const [loading, setLoading] = createSignal(false);
  const [notice, setNotice] = createSignal("");
  const [unavailable, setUnavailable] = createSignal("");

  async function loadMore() {
    const csrfToken = props.token();
    const cursor = timeline().next_cursor;
    if (!csrfToken || !cursor || loading() || unavailable()) return;
    setLoading(true);
    setNotice("");
    try {
      const page = await fetchDashboardQuery({
        project: props.project, query: { ...props.query, time: props.initial.window },
        cursor, csrfToken, signal: controller.signal,
      });
      if (page.kind !== "entity_timeline") throw new Error("Unexpected timeline response.");
      if (page.window.from_ns !== props.initial.window.from_ns || page.window.until_ns !== props.initial.window.until_ns) {
        throw new Error("The continuation returned a different time window.");
      }
      if (!controller.signal.aborted) setTimeline((current) => {
        const seen = new Set(current.events.map((event) => event.rec_seq));
        return { ...page, events: [...current.events, ...page.events.filter((event) => !seen.has(event.rec_seq))] };
      });
    } catch (error) {
      if (controller.signal.aborted) return;
      const message = error instanceof Error ? error.message : "Events could not be loaded.";
      if (error instanceof ApiFailure && error.reason.kind === "status"
        && (error.reason.status === 401 || error.reason.status === 404)) {
        setUnavailable(message);
        if (error.reason.status === 401) props.onExpired();
      } else {
        setNotice(message);
      }
    } finally {
      if (!controller.signal.aborted) setLoading(false);
    }
  }

  const data = createMemo(() => {
    const result = timeline();
    const events = result.events.map<TimelineEvent>((event) => ({
      id: event.rec_seq,
      eventType: event.event,
      timestamp: new Date(Number(event.ts_ms)).toISOString(),
      summary: [event.service_name, event.env, event.release].filter(Boolean).join(" · "),
    }));
    const [first, ...rest] = events;
    const types = new Map(result.events.map((event) => [event.event, { id: event.event, name: event.name }]));
    const state: EntityTimelineState = unavailable()
      ? { kind: "error", message: unavailable() }
      : notice() ? { kind: "partial", events, reason: notice() }
        : first ? { kind: "ready", events: [first, ...rest] }
          : { kind: "empty", filter: props.filter };
    return {
      entity_timeline: state,
      timelineConfig: {
        entity: { kind: props.query.entity, id: props.query.entity_value ?? "" },
        event_types: [...types.values()],
        order: props.query.order ?? "asc",
      },
    };
  });

  return <>
    <ItemRenderer item={props.item} data={data()} catalog={emptyCatalog} activeFilterSummary={props.filter} />
    <Show when={timeline().next_cursor && !unavailable()}>
      <Button type="button" variant="secondary" onClick={() => void loadMore()} disabled={loading()}>
        {loading() ? "Loading events…" : "Load more events"}
      </Button>
    </Show>
  </>;
}
