import { render } from "@solidjs/web";
import { For } from "solid-js";
import { Bar, type BarData, type BarState } from "../../../src/dashboard/primitives/bar/bar";
import "../../../src/styles/tokens.css";
import "../../../src/styles/base.css";
import "./story.css";

const data: BarData = {
  items: [{ label: "Checkout", value: 1240 }, { label: "Search", value: 880 }, { label: "Account", value: 415 }],
  other: { value: 215 },
};
const states: BarState[] = [
  { kind: "loading" },
  { kind: "empty", filter: "Environment: staging (last 24 hours)" },
  { kind: "error", message: "The query timed out. Try again." },
  { kind: "partial", data, reason: "One service has not reported." },
  { kind: "stale", data, lastFetched: "10:42 UTC" },
  { kind: "ready", data },
];

const root = document.getElementById("fixture");
if (!root) throw new Error("Missing bar story root");
render(() => <>
  <h1>Bar primitive</h1>
  <For each={states}>{state => <article aria-label={state.kind}>
    <Bar title="Requests by endpoint" orientation="horizontal" format="number" state={state} />
  </article>}</For>
  <article aria-label="vertical"><Bar title="Requests by endpoint" orientation="vertical" format="number" state={{ kind: "ready", data }} /></article>
</>, root);
