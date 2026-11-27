import { createSignal } from "solid-js";
import { render } from "@solidjs/web";
import { LogStream, type LogStreamState } from "../../../src/dashboard/primitives/log_stream/log-stream";
import type { LogLine } from "../../../src/api/logs";
import "../../../src/styles/tokens.css";
import "../../../src/styles/base.css";
import "./fixture.css";

const first: LogLine = {
  tsNs: 1795705199123456789n, recSeq: 19n, env: "production", service: "checkout",
  release: "v2.4", severity: 17, templateId: "0", eventId: "0",
  body: "Payment provider timed out after 3000 ms.\nRetry scheduled with exponential backoff.",
};
const rows = [
  first,
  { ...first, recSeq: 18n, severity: 13, body: "Payment retry budget approaching limit" },
  { ...first, recSeq: 17n, severity: 9, service: "gateway", body: "POST /checkout accepted" },
];
const page = { rows, next: { tsNs: first.tsNs, recSeq: 17n } };
const states: Record<string, LogStreamState> = {
  loading: { kind: "loading" }, empty: { kind: "empty", filter: "service=checkout · last 15 minutes" },
  error: { kind: "error", message: "Logs could not be fetched. The query timed out." },
  partial: { kind: "partial", message: "One partition did not respond.", ...page },
  stale: { kind: "stale", fetchedAt: "2026-11-26 15:00 UTC", ...page },
  ready: { kind: "ready", ...page },
};
function Fixture() {
  const query = new URLSearchParams(location.search);
  const initial = states[query.get("state") ?? "ready"] ?? states.ready!;
  const [state, setState] = createSignal(initial);
  const [wrap, setWrap] = createSignal(query.get("wrap") !== "off");
  return <>
    <button onClick={() => setWrap(!wrap())}>Toggle wrap</button>
    <button onClick={() => setState({ kind: "ready", rows: [{ ...first, recSeq: 20n, body: "Payment recovered", severity: 9 }, ...rows], next: page.next })}>Receive line</button>
    <LogStream title="Checkout logs" config={{ live: query.has("live"), wrap: wrap() }} state={state()}
      onLoadOlder={(cursor) => setState((current) => ({ kind: "ready", rows: [...("rows" in current ? current.rows : []), { ...first, tsNs: cursor.tsNs - 1n, recSeq: 16n, body: "Checkout initiated" }], next: null }))} />
  </>;
}
const root = document.getElementById("fixture");
if (!root) throw new Error("Missing fixture root");
render(() => <Fixture />, root);
