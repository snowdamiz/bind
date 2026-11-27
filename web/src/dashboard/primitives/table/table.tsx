import { createMemo, createSignal, For, Show } from "solid-js";
import { formatNumber, type NumberFormat } from "../../charts/format";
import styles from "./table.module.css";

export type TableColumn<Row> = {
  id: string;
  label: string;
} & (
  | { kind: "text"; value: (row: Row) => string | null }
  | { kind: "number"; value: (row: Row) => number | null; format?: NumberFormat }
);

export type TableSort = { column: string; direction: "ascending" | "descending" };

export type TableState<Row> =
  | { kind: "loading" }
  | { kind: "empty"; reason: string }
  | { kind: "error"; message: string }
  | { kind: "partial" | "stale"; rows: readonly Row[]; message: string }
  | { kind: "ready"; rows: readonly Row[] };

export interface TableProps<Row> {
  label: string;
  columns: readonly TableColumn<Row>[];
  state: TableState<Row>;
  sort?: TableSort;
  rowLink?: { label: (row: Row) => string; open: (row: Row) => void };
}

const collator = new Intl.Collator("en-US", { numeric: true });

function compare<Row>(column: TableColumn<Row>, left: Row, right: Row, direction: TableSort["direction"]) {
  const a = column.value(left);
  const b = column.value(right);
  const missing = (value: string | number | null) => value === null || (typeof value === "number" && !Number.isFinite(value));
  if (missing(a)) return missing(b) ? 0 : 1;
  if (missing(b)) return -1;
  const order = typeof a === "number" && typeof b === "number" ? a - b : collator.compare(String(a), String(b));
  return direction === "ascending" ? order : -order;
}

function display<Row>(column: TableColumn<Row>, row: Row) {
  if (column.kind === "number") {
    const value = column.value(row);
    return value === null ? "—" : formatNumber(value, column.format);
  }
  return column.value(row) ?? "—";
}

export function Table<Row>(props: TableProps<Row>) {
  const [selection, setSelection] = createSignal<TableSort>();
  const sort = () => selection() ?? props.sort;
  const rows = createMemo(() => {
    const state = props.state;
    if (!("rows" in state)) return [];
    const current = sort();
    const column = props.columns.find((column) => column.id === current?.column);
    return column && current
      ? [...state.rows].sort((a, b) => compare(column, a, b, current.direction))
      : state.rows;
  });
  const toggle = (column: string) => {
    const current = sort();
    setSelection({ column, direction: current?.column === column && current.direction === "ascending" ? "descending" : "ascending" });
  };
  const notice = () => {
    const state = props.state;
    switch (state.kind) {
      case "loading": return "Loading rows…";
      case "empty": return state.reason;
      case "error": return state.message;
      case "partial": return "Partial data · " + state.message;
      case "stale": return "Stale data · " + state.message;
      case "ready": return rows().length === 0 ? "No rows returned." : "";
    }
  };

  return (
    <section class={styles.panel} aria-label={props.label} aria-busy={props.state.kind === "loading" ? "true" : "false"}>
      <h2 class={styles.title}>{props.label}</h2>
      <Show when={notice()}>
        <p class={styles.notice} data-state={props.state.kind} role={props.state.kind === "error" ? "alert" : "status"}>{notice()}</p>
      </Show>
      <Show when={"rows" in props.state}>
        <div class={styles.scroll}>
          <table aria-label={props.label}>
            <thead>
              <tr>
                <For each={props.columns}>{(column) => (
                  <th scope="col" class={column.kind === "number" ? styles.numeric : undefined}
                    aria-sort={sort()?.column === column.id ? sort()?.direction : undefined}>
                    <button type="button" onClick={() => toggle(column.id)}>
                      {column.label}<span aria-hidden="true">{sort()?.column === column.id ? (sort()?.direction === "ascending" ? "↑" : "↓") : "↕"}</span>
                    </button>
                  </th>
                )}</For>
                <Show when={props.rowLink}><th scope="col">Details</th></Show>
              </tr>
            </thead>
            <tbody>
              <For each={rows()}>{(row) => (
                <tr>
                  <For each={props.columns}>{(column) => (
                    <td class={column.kind === "number" ? styles.numeric : undefined}>{display(column, row)}</td>
                  )}</For>
                  <Show when={props.rowLink}>{(link) => (
                    <td><button class={styles.link} type="button" onClick={() => link().open(row)}>{link().label(row)} <span aria-hidden="true">→</span></button></td>
                  )}</Show>
                </tr>
              )}</For>
            </tbody>
          </table>
        </div>
      </Show>
    </section>
  );
}
