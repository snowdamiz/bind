import { For } from "solid-js";
import { formatNumber, type NumberFormat } from "../../charts/format";
import styles from "./note.module.css";

export type NoteBinding = { readonly name: string; readonly format?: NumberFormat | undefined };
export type NoteConfig = {
  readonly text: string;
  readonly bindings?: readonly NoteBinding[];
};

type Scalars = Readonly<Record<string, number | null>>;
export type NoteState =
  | { kind: "loading" }
  | { kind: "empty"; filter: string }
  | { kind: "error"; message: string }
  | { kind: "partial"; values: Scalars; reason: string }
  | { kind: "stale"; values: Scalars; age: string }
  | { kind: "ready"; values: Scalars };

export type NoteProps = { config: NoteConfig; state: NoteState };

type Part =
  | { kind: "text"; text: string }
  | { kind: "link"; text: string; href: string }
  | { kind: "binding"; name: string };

// Only explicit HTTP(S) links and same-origin root-relative paths are accepted.
function validHref(input: string): string | undefined {
  if (/[\s\\\p{Cc}]/u.test(input)) return undefined;
  if (input.startsWith("/") && !input.startsWith("//")) return input;
  if (!/^https?:\/\//i.test(input) || !URL.canParse(input)) return undefined;
  const url = new URL(input);
  return url.username || url.password ? undefined : url.href;
}

function plain(text: string): string {
  // Literal digits, including non-ASCII numeric characters, are not query results.
  return text.replace(/\p{N}+/gu, "—");
}

export function noteParts(config: NoteConfig): Part[] {
  const parts: Part[] = [];
  const names = new Set(config.bindings?.map(binding => binding.name));
  const pattern = /\[([^\]\n]+)\]\(([^)\n]+)\)|\{\{([\w.-]+)\}\}/g;
  let cursor = 0;
  for (const match of config.text.matchAll(pattern)) {
    const index = match.index;
    if (index > cursor) parts.push({ kind: "text", text: plain(config.text.slice(cursor, index)) });
    const [, label, url, name] = match;
    if (label !== undefined && url !== undefined) {
      const href = validHref(url);
      parts.push(href
        ? { kind: "link", text: plain(label), href }
        : { kind: "text", text: plain(label) });
    } else if (name !== undefined) {
      parts.push(names.has(name)
        ? { kind: "binding", name }
        : { kind: "text", text: "—" });
    }
    cursor = index + match[0].length;
  }
  if (cursor < config.text.length) parts.push({ kind: "text", text: plain(config.text.slice(cursor)) });
  return parts;
}

function value(state: NoteState, name: string, format?: NumberFormat): string {
  if (!("values" in state) || !Object.hasOwn(state.values, name)) return "—";
  const scalar = state.values[name];
  return typeof scalar === "number" ? formatNumber(scalar, format) : "—";
}

function status(state: NoteState): string | undefined {
  switch (state.kind) {
    case "loading": return "Loading query values";
    case "empty": return `No query results for ${plain(state.filter)}.`;
    case "error": return plain(state.message);
    case "partial": return `Partial data · ${plain(state.reason)}`;
    case "stale": return `Stale data · ${plain(state.age)}`;
    case "ready": return undefined;
  }
}

export function Note(props: NoteProps) {
  return (
    <article class={styles.note} aria-label="Dashboard note" aria-busy={props.state.kind === "loading" ? "true" : "false"}>
      <p class={styles.body}>
        <For each={noteParts(props.config)}>{part => {
          switch (part.kind) {
            case "text": return part.text;
            case "link": return <a href={part.href}>{part.text}</a>;
            case "binding": return <strong class={styles.value}>
              {value(props.state, part.name, props.config.bindings?.find((binding) => binding.name === part.name)?.format)}
            </strong>;
          }
        }}</For>
      </p>
      {status(props.state) && (
        <p class={styles.status} data-state={props.state.kind} role={props.state.kind === "error" ? "alert" : "status"}>
          {status(props.state)}
        </p>
      )}
    </article>
  );
}
