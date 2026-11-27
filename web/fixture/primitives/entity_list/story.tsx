import { For } from "solid-js";
import { render } from "@solidjs/web";
import { EntityList, type EntityListState, type EntityListConfig, type EntityRow } from "../../../src/dashboard/primitives/entity_list/entity-list";
import "../../../src/styles/tokens.css";
import "../../../src/styles/base.css";
import "./story.css";

const rows: readonly EntityRow[] = [
  { id: "northstar", rank: 2, measures: { revenue: 4210, orders: 94, error_rate: 0.012 } },
  { id: "acme", rank: 1, measures: { revenue: 5800, orders: 127, error_rate: 0 } },
  { id: "studio-17", rank: 3, measures: { revenue: 2300, orders: 51, error_rate: null } },
];
const config: EntityListConfig = {
  entity: "account",
  columns: [
    { measure: "revenue", label: "Revenue", format: "currency_usd" },
    { measure: "orders", label: "Orders", format: "number" },
    { measure: "error_rate", label: "Error rate", format: "percent" },
  ],
  row_link: "entity_timeline",
};
const stories: readonly EntityListState[] = [
  { kind: "ready", rows },
  { kind: "loading" },
  { kind: "empty", filter: "Environment = staging, last 7 days" },
  { kind: "error", message: "The query timed out. Try a shorter time range." },
  { kind: "partial", rows: rows.slice(0, 2), message: "The last 2 hours are not indexed yet." },
  { kind: "stale", rows, fetchedAt: "26 Nov 2026, 14:00 UTC" },
];

function Story() {
  return <div class="stories">
    <h1>Entity list</h1>
    <For each={stories}>{state => <div data-story={state.kind}>
      <h2 class="story-label">{state.kind}</h2>
      <EntityList title="Accounts by revenue" config={config} state={state}
        authorizedEntityHref={(entity, id) => id === "acme" ? "#timeline/" + entity + "/" + encodeURIComponent(id) : null} />
    </div>}</For>
    <div data-story="actor">
      <h2 class="story-label">Actor · links disabled</h2>
      <EntityList title="Actors by orders" config={{ entity: "actor", columns: [{ measure: "orders", label: "Orders", format: "number" }], row_link: null }}
        state={{ kind: "ready", rows: [{ id: "actor-123", rank: 1, measures: { orders: 5 } }] }}
        authorizedEntityHref={() => "#not-authorized-for-this-item"} />
    </div>
  </div>;
}

const root = document.getElementById("fixture");
if (!root) throw new Error("Missing entity-list fixture root");
render(() => <Story />, root);
