import { createEffect, createMemo, createSignal, For, Show } from "solid-js";
import { formatNumber, type NumberFormat } from "../../charts/format";
import styles from "./table.module.css";

export type TableColumn<Row> = {
  id: string;
  label: string;
  sortValue?: (row: Row) => string | number | bigint | null;
} & (
  | { kind: "text"; value: (row: Row) => string | null }
  | { kind: "number"; value: (row: Row) => number | null; format?: NumberFormat }
);

export type TableSort = { column: string; direction: "ascending" | "descending" };
export type TableRowDestination = { href: string; label: string };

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
  orderedBy?: TableSort;
  pageSize?: number;
  rowHref?: (row: Row) => TableRowDestination | null;
  rowLink?: { label: (row: Row) => string; open: (row: Row) => void };
}

const collator = new Intl.Collator("en-US", { numeric: true });

function compare<Row>(column: TableColumn<Row>, left: Row, right: Row, direction: TableSort["direction"]) {
  const value = column.sortValue ?? column.value;
  const a = value(left);
  const b = value(right);
  const missing = (value: string | number | bigint | null) => value === null || (typeof value === "number" && !Number.isFinite(value));
  if (missing(a)) return missing(b) ? 0 : 1;
  if (missing(b)) return -1;
  const order = typeof a === "number" && typeof b === "number" ? a - b
    : typeof a === "bigint" && typeof b === "bigint" ? a === b ? 0 : a < b ? -1 : 1
      : collator.compare(String(a), String(b));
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
  const [page, setPage] = createSignal(0);
  const sort = () => selection() ?? props.sort ?? props.orderedBy;
  const rows = createMemo(() => {
    const state = props.state;
    if (!("rows" in state)) return [];
    const current = sort();
    if (current?.column === props.orderedBy?.column && current?.direction === props.orderedBy?.direction) return state.rows;
    const column = props.columns.find((column) => column.id === current?.column);
    return column && current
      ? [...state.rows].sort((a, b) => compare(column, a, b, current.direction))
      : state.rows;
  });
  const pageSize = () => props.pageSize ?? Math.max(1, rows().length);
  const pageIndex = () => Math.min(page(), Math.max(0, Math.ceil(rows().length / pageSize()) - 1));
  const start = () => pageIndex() * pageSize();
  const end = () => Math.min(start() + pageSize(), rows().length);
  createEffect(() => props.state, () => { setPage(0); });
  const toggle = (column: string) => {
    const current = sort();
    setSelection({ column, direction: current?.column === column && current.direction === "ascending" ? "descending" : "ascending" });
    setPage(0);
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
        <Show when={rows().length > pageSize()}>
          <div class={styles.pagination}>
            <span role="status">Rows {start() + 1}–{end()} of {rows().length}</span>
            <button type="button" disabled={pageIndex() === 0} onClick={() => setPage(pageIndex() - 1)}>Previous page</button>
            <button type="button" disabled={end() === rows().length} onClick={() => setPage(pageIndex() + 1)}>Next page</button>
          </div>
        </Show>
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
                <Show when={props.rowHref || props.rowLink}><th scope="col">Details</th></Show>
              </tr>
            </thead>
            <tbody>
              <For each={rows().slice(start(), end())}>{(row) => (
                <tr>
                  <For each={props.columns}>{(column) => (
                    <td class={column.kind === "number" ? styles.numeric : undefined}>{display(column, row)}</td>
                  )}</For>
                  <Show when={props.rowHref || props.rowLink}>
                    <td><Show when={props.rowHref?.(row)} fallback={
                      <Show when={props.rowLink} fallback="—">{(action) => (
                        <button class={styles.link} type="button" onClick={() => action().open(row)}>
                          {action().label(row)} <span aria-hidden="true">→</span>
                        </button>
                      )}</Show>
                    }>{(link) => (
                      <a class={styles.link} href={link().href}>{link().label} <span aria-hidden="true">→</span></a>
                    )}</Show></td>
                  </Show>
                </tr>
              )}</For>
            </tbody>
          </table>
        </div>
      </Show>
    </section>
  );
}
