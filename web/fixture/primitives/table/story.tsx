import { createSignal, For } from "solid-js";
import { render } from "@solidjs/web";
import { Table, type TableColumn, type TableState } from "../../../src/dashboard/primitives/table/table";
import "../../../src/styles/tokens.css";
import "../../../src/styles/base.css";
import "./story.css";

type Row = { service: string; requests: number | null; latency: number };
const rows: readonly Row[] = [
  { service: "Checkout", requests: 1200, latency: 240 },
  { service: "Search", requests: 900, latency: 80 },
  { service: "Account", requests: 900, latency: 110 },
  { service: "Billing", requests: null, latency: 180 },
];
const columns: readonly TableColumn<Row>[] = [
  { id: "service", label: "Service", kind: "text", value: (row) => row.service },
  { id: "requests", label: "Requests", kind: "number", value: (row) => row.requests },
  { id: "latency", label: "p95 latency", kind: "number", value: (row) => row.latency, format: "duration_ms" },
];
const stories: readonly { label: string; state: TableState<Row> }[] = [
  { label: "Loading", state: { kind: "loading" } },
  { label: "Empty", state: { kind: "empty", reason: "No requests match environment: staging." } },
  { label: "Error", state: { kind: "error", message: "Query timed out. Try a shorter time range." } },
  { label: "Partial", state: { kind: "partial", rows: rows.slice(0, 2), message: "Two services have not reported yet." } },
  { label: "Stale", state: { kind: "stale", rows, message: "Last updated 12 minutes ago." } },
  { label: "Ready", state: { kind: "ready", rows } },
];
function Story() {
  const [selected, setSelected] = createSignal("");
  return <>
    <For each={stories}>{(story) => <Table label={story.label} columns={columns} state={story.state}
      sort={{ column: "requests", direction: "descending" }}
      {...(story.label === "Ready" ? { rowLink: { label: (row: Row) => "View " + row.service, open: (row: Row) => setSelected(row.service) } } : {})} />}</For>
    <output aria-label="Opened service">{selected()}</output>
  </>;
}

const root = document.getElementById("fixture");
if (!root) throw new Error("Missing fixture root");
render(() => <Story />, root);
