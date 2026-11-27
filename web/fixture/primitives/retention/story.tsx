import { For } from "solid-js";
import { render } from "@solidjs/web";
import { Retention, type RetentionCohort, type RetentionState } from "../../../src/dashboard/primitives/retention/retention";
import "../../../src/styles/tokens.css";
import "../../../src/styles/base.css";
import "./story.css";

const cohorts: readonly RetentionCohort[] = [
  { label: "Nov 2", values: [1, 0.64, 0.51, 0.32, 0] },
  { label: "Nov 9", values: [1, 0.48, 0.21, 0.12, null] },
  { label: "Nov 16", values: [1, 0.56, 0.36] },
  { label: "Nov 23", values: [1, null, -0.1, 1.1, NaN] },
];
const states: readonly RetentionState[] = [
  { kind: "ready", cohorts },
  { kind: "loading" },
  { kind: "empty", filter: "environment = staging" },
  { kind: "error", message: "The cohort query timed out." },
  { kind: "partial", cohorts: cohorts.slice(0, 2), message: "Recent cohorts are still being indexed." },
  { kind: "stale", cohorts, fetchedAt: "Nov 26, 14:30 UTC" },
];

const root = document.getElementById("fixture");
if (!root) throw new Error("Missing retention fixture root");
render(() => <For each={states}>{state =>
  <Retention title={`Weekly retention · ${state.kind}`} config={{ period: "week", periods_shown: 5 }} state={state} />
}</For>, root);
