import { render } from "@solidjs/web";
import { For } from "solid-js";
import { Note, type NoteConfig, type NoteState } from "../../../src/dashboard/primitives/note/note";
import "../../../src/styles/tokens.css";
import "../../../src/styles/base.css";
import "./story.css";

const config: NoteConfig = {
  text: "Checkout completed {{orders}} orders with {{errors}} errors.\nSee the [checkout runbook](https://example.com/runbook) for follow-up.",
  bindings: [{ name: "orders" }, { name: "errors" }],
};
const states: NoteState[] = [
  { kind: "loading" },
  { kind: "empty", filter: "Environment: staging" },
  { kind: "error", message: "Checkout query could not load. Refresh to try again." },
  { kind: "partial", values: { orders: 1240 }, reason: "Error count unavailable" },
  { kind: "stale", values: { orders: 1180, errors: 0 }, age: "From the previous refresh" },
  { kind: "ready", values: { orders: 1240, errors: 8 } },
];
const root = document.getElementById("fixture");
if (!root) throw new Error("Missing note fixture root");
render(() => (
  <For each={states}>{state =>
    <section aria-label={state.kind}>
      <h2>{state.kind}</h2>
      <Note config={config} state={state} />
    </section>
  }</For>
), root);
