import { createMemo, createSignal, createUniqueId, For, onCleanup, Show } from "solid-js";
import searchIcon from "lucide-static/icons/search.svg?raw";
import xIcon from "lucide-static/icons/x.svg?raw";
import { Button } from "../ui/button.tsx";
import { Icon } from "../ui/icon.tsx";
import {
  addFilter,
  describeFilter,
  FIELD_LABELS,
  MAX_FILTERS,
  MIN_SEVERITY_CHOICES,
  minSeverity,
  PICKER_OPS,
  removeFilter,
  TEXT_FIELDS,
  textProblem,
  withMinSeverity,
  type LogFilter,
  type PickerOp,
  type TextField,
} from "./filters.ts";
import { fromLocalInput, nowNs, RANGE_PRESETS, resolveRange, toLocalInput, type TimeRange } from "./time.ts";
import type { LogView } from "./view.ts";
import styles from "./toolbar.module.css";

const SEARCH_DEBOUNCE_MS = 300;

type Change = (next: Partial<LogView>, options?: { replace?: boolean }) => void;

export function Toolbar(props: { view: LogView; onChange: Change }) {
  return (
    <div class={styles.toolbar}>
      <SearchBox text={props.view.text} onCommit={(text) => props.onChange({ text }, { replace: true })} />
      <RangePicker range={props.view.range} onChange={(range) => props.onChange(range.kind === "absolute" ? { range, live: false } : { range })} />
      <SeverityPicker filters={props.view.filters} onChange={(filters) => props.onChange({ filters })} />
      <LiveToggle live={props.view.live} range={props.view.range} onChange={(live) => props.onChange({ live })} />
    </div>
  );
}

function SearchBox(props: { text: string; onCommit: (text: string) => void }) {
  const id = createUniqueId();
  const [draft, setDraft] = createSignal(() => props.text);
  const problem = createMemo(() => textProblem(draft()));
  let timer: ReturnType<typeof setTimeout> | undefined;
  onCleanup(() => clearTimeout(timer));

  function commit(text: string) {
    clearTimeout(timer);
    if (!textProblem(text) && text !== props.text) props.onCommit(text);
  }

  return (
    <div class={styles.search}>
      <label class="sr-only" for={id}>
        Search log lines
      </label>
      <Icon svg={searchIcon} class={styles.searchIcon} />
      <input
        id={id}
        class={styles.searchInput}
        type="search"
        placeholder="Search words in log lines"
        autocomplete="off"
        spellcheck="false"
        value={draft()}
        aria-invalid={problem() ? "true" : undefined}
        aria-describedby={problem() ? `${id}-problem` : undefined}
        onInput={(event) => {
          const text = event.currentTarget.value;
          setDraft(text);
          clearTimeout(timer);
          timer = setTimeout(() => commit(text), SEARCH_DEBOUNCE_MS);
        }}
        onKeyDown={(event) => {
          if (event.key === "Enter") commit(event.currentTarget.value);
        }}
      />
      <Show when={problem()}>
        {(text) => (
          <p id={`${id}-problem`} class={styles.problem}>
            {text()}
          </p>
        )}
      </Show>
    </div>
  );
}

function RangePicker(props: { range: TimeRange; onChange: (range: TimeRange) => void }) {
  const id = createUniqueId();
  const [custom, setCustom] = createSignal(() => props.range.kind === "absolute");
  const current = () => (custom() ? "custom" : props.range.kind === "relative" ? props.range.preset : "custom");
  const seed = createMemo(() => resolveRange(props.range, nowNs()));
  const [error, setError] = createSignal<string | null>(null);
  let from!: HTMLInputElement;
  let until!: HTMLInputElement;

  function apply(event: SubmitEvent) {
    event.preventDefault();
    const fromNs = fromLocalInput(from.value);
    const untilNs = fromLocalInput(until.value);
    if (fromNs === null || untilNs === null) return setError("Enter both times.");
    if (fromNs >= untilNs) return setError("The start must come before the end.");
    setError(null);
    props.onChange({ kind: "absolute", fromNs, untilNs });
  }

  return (
    <div class={styles.range}>
      <label class="sr-only" for={id}>
        Time range
      </label>
      <select
        id={id}
        class={styles.select}
        value={current()}
        onChange={(event) => {
          const value = event.currentTarget.value;
          if (value === "custom") return setCustom(true);
          setCustom(false);
          const preset = RANGE_PRESETS.find((p) => p.id === value);
          if (preset) props.onChange({ kind: "relative", preset: preset.id });
        }}
      >
        <For each={RANGE_PRESETS}>{(preset) => <option value={preset.id}>{preset.label}</option>}</For>
        <option value="custom">Custom range</option>
      </select>
      <Show when={custom()}>
        <form class={styles.custom} onSubmit={apply} aria-label="Custom time range">
          <label class={styles.inline}>
            <span>From</span>
            <input ref={from} class={styles.input} type="datetime-local" step="1" value={toLocalInput(seed().fromNs)} />
          </label>
          <label class={styles.inline}>
            <span>Until</span>
            <input ref={until} class={styles.input} type="datetime-local" step="1" value={toLocalInput(seed().untilNs)} />
          </label>
          <Button type="submit" size="sm">
            Apply range
          </Button>
          <Show when={error()}>
            {(text) => (
              <p class={styles.problem} role="alert">
                {text()}
              </p>
            )}
          </Show>
        </form>
      </Show>
    </div>
  );
}

function SeverityPicker(props: { filters: LogFilter[]; onChange: (filters: LogFilter[]) => void }) {
  const id = createUniqueId();
  return (
    <div>
      <label class="sr-only" for={id}>
        Minimum level
      </label>
      <select
        id={id}
        class={styles.select}
        value={String(minSeverity(props.filters) ?? "")}
        onChange={(event) => {
          const value = event.currentTarget.value;
          props.onChange(withMinSeverity(props.filters, value === "" ? null : Number(value)));
        }}
      >
        <option value="">All levels</option>
        <For each={MIN_SEVERITY_CHOICES}>{(choice) => <option value={String(choice.value)}>{choice.label}</option>}</For>
      </select>
    </div>
  );
}

function LiveToggle(props: { live: boolean; range: TimeRange; onChange: (live: boolean) => void }) {
  const hintId = createUniqueId();
  const absolute = () => props.range.kind === "absolute";
  return (
    <div class={styles.live}>
      <Button
        variant={props.live ? "primary" : "secondary"}
        aria-pressed={props.live ? "true" : "false"}
        disabled={absolute()}
        aria-describedby={absolute() ? hintId : undefined}
        onClick={() => props.onChange(!props.live)}
      >
        <span class={[styles.dot, props.live && styles.dotOn]} aria-hidden="true" />
        Live tail
      </Button>
      <Show when={absolute()}>
        <p id={hintId} class={styles.hint}>
          Live tail follows a relative range.
        </p>
      </Show>
    </div>
  );
}

export function FilterBar(props: {
  filters: LogFilter[];
  suggest: (field: TextField) => string[];
  onChange: (filters: LogFilter[]) => void;
}) {
  const listId = createUniqueId();
  const [field, setField] = createSignal<TextField>("service");
  const [op, setOp] = createSignal<PickerOp>("eq");
  const [value, setValue] = createSignal("");
  const [suggestions, setSuggestions] = createSignal<string[]>([]);
  const problem = createMemo(() => textProblem(value()));
  const chips = createMemo(() =>
    props.filters.map((filter, index) => ({ filter, index })).filter(({ filter }) => !(filter.field === "severity" && filter.op === "gte")),
  );
  const full = () => props.filters.length >= MAX_FILTERS;

  function add(event: SubmitEvent) {
    event.preventDefault();
    const text = value().trim();
    if (!text || problem() || full()) return;
    props.onChange(addFilter(props.filters, { field: field(), op: op(), value: text }));
    setValue("");
  }

  return (
    <div class={styles.filters}>
      <form class={styles.filterForm} onSubmit={add} aria-label="Add a filter">
        <select class={styles.select} aria-label="Filter field" value={field()} onChange={(event) => setField(event.currentTarget.value as TextField)}>
          <For each={TEXT_FIELDS}>{(name) => <option value={name}>{FIELD_LABELS[name]}</option>}</For>
        </select>
        <select class={styles.select} aria-label="Filter operator" value={op()} onChange={(event) => setOp(event.currentTarget.value as PickerOp)}>
          <For each={PICKER_OPS}>{(choice) => <option value={choice.op}>{choice.label}</option>}</For>
        </select>
        <input
          class={[styles.input, styles.value]}
          aria-label="Filter value"
          list={listId}
          autocomplete="off"
          spellcheck="false"
          value={value()}
          aria-invalid={problem() ? "true" : undefined}
          onFocus={() => setSuggestions(props.suggest(field()))}
          onInput={(event) => setValue(event.currentTarget.value)}
        />
        <datalist id={listId}>
          <For each={suggestions()}>{(item) => <option value={item} />}</For>
        </datalist>
        <Button type="submit" size="sm" disabled={full()}>
          Add filter
        </Button>
        <Show when={problem() ?? (full() ? `A view takes up to ${MAX_FILTERS} filters.` : null)}>
          {(text) => <p class={styles.problem}>{text()}</p>}
        </Show>
      </form>
      <Show when={chips().length > 0}>
        <ul class={styles.chips} aria-label="Applied filters">
          <For each={chips()}>
            {(chip) => (
              <li class={styles.chip}>
                <span>{describeFilter(chip.filter)}</span>
                <button
                  type="button"
                  class={styles.chipRemove}
                  aria-label={`Remove filter: ${describeFilter(chip.filter)}`}
                  onClick={() => props.onChange(removeFilter(props.filters, chip.index))}
                >
                  <Icon svg={xIcon} />
                </button>
              </li>
            )}
          </For>
        </ul>
      </Show>
    </div>
  );
}
