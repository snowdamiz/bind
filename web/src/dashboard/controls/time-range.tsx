import { createMemo, createSignal, createUniqueId, For, Show } from "solid-js";
import { Button } from "../../ui/button.tsx";
import { isValidAbsoluteRange } from "./apply.ts";
import { isRelativeDuration, type RelativeDuration } from "./query-ir.ts";
import { useOptionalPageControls } from "./store.tsx";
import {
  DEFAULT_RELATIVE_RANGE,
  DEFAULT_TIME_RANGE_PRESETS,
  type PageTimeState,
  type TimeRangeControlSpec,
  type TimeRangePreset,
  type TimeSelection,
} from "./types.ts";
import styles from "./controls.module.css";

const DURATION_MS: Record<"s" | "m" | "h" | "d" | "w", number> = {
  s: 1_000,
  m: 60_000,
  h: 3_600_000,
  d: 86_400_000,
  w: 604_800_000,
};

function durationToMs(duration: RelativeDuration): number {
  const unit = duration.slice(-1) as keyof typeof DURATION_MS;
  const amount = Number(duration.slice(0, -1));
  return Number.isFinite(amount) ? amount * DURATION_MS[unit] : 24 * DURATION_MS.h;
}

const pad2 = (n: number) => String(n).padStart(2, "0");

export function toLocalDateTimeInput(iso: string): string {
  const date = new Date(iso);
  if (Number.isNaN(date.getTime())) return "";
  return `${date.getFullYear()}-${pad2(date.getMonth() + 1)}-${pad2(date.getDate())}T${pad2(date.getHours())}:${pad2(date.getMinutes())}:${pad2(date.getSeconds())}`;
}

export function fromLocalDateTimeInput(input: string): string | null {
  if (!/^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}(:\d{2})?$/.test(input)) return null;
  const date = new Date(input);
  if (Number.isNaN(date.getTime())) return null;
  return date.toISOString();
}

export type TimeRangeControlProps = {
  readonly spec?: TimeRangeControlSpec;
  readonly value?: PageTimeState;
  readonly onSelectionChange?: (selection: TimeSelection) => void;
  readonly onCompareChange?: (compare: boolean) => void;
  readonly now?: () => number;
};

export function TimeRangeControl(props: TimeRangeControlProps) {
  const store = useOptionalPageControls();
  const selectId = createUniqueId();

  const time = (): PageTimeState =>
    props.value ??
    store?.state().time ?? {
      selection: { kind: "relative", range: DEFAULT_RELATIVE_RANGE },
      compare: false,
    };

  const allowCompare = () => props.spec?.allow_compare !== false;
  const label = () => props.spec?.label ?? "Time range";

  const presets = createMemo<readonly TimeRangePreset[]>(() => {
    const base = props.spec?.presets ?? DEFAULT_TIME_RANGE_PRESETS;
    const sel = time().selection;
    if (sel.kind === "relative" && !base.some((preset) => preset.range === sel.range)) {
      return [...base, { range: sel.range, label: `Last ${sel.range}` }];
    }
    return base;
  });

  const [customOpen, setCustomOpen] = createSignal(() => time().selection.kind === "absolute");
  const [error, setError] = createSignal<string | null>(null);

  const selectedOption = () => {
    if (customOpen()) return "custom";
    const sel = time().selection;
    return sel.kind === "relative" ? sel.range : "custom";
  };

  const seedBounds = createMemo(() => {
    const sel = time().selection;
    if (sel.kind === "absolute") {
      return { from: sel.from, until: sel.until };
    }
    const endMs = props.now ? props.now() : Date.now();
    const startMs = endMs - durationToMs(sel.range);
    return {
      from: new Date(startMs).toISOString(),
      until: new Date(endMs).toISOString(),
    };
  });

  let fromInput: HTMLInputElement | undefined;
  let untilInput: HTMLInputElement | undefined;

  function emitSelection(selection: TimeSelection) {
    if (props.onSelectionChange) props.onSelectionChange(selection);
    else store?.setTimeSelection(selection);
  }

  function emitCompare(compare: boolean) {
    if (props.onCompareChange) props.onCompareChange(compare);
    else store?.setCompare(compare);
  }

  function handleSelectChange(value: string) {
    setError(null);
    if (value === "custom") {
      setCustomOpen(true);
      return;
    }
    setCustomOpen(false);
    if (isRelativeDuration(value)) {
      emitSelection({ kind: "relative", range: value });
    }
  }

  function handleCustomSubmit(event: SubmitEvent) {
    event.preventDefault();
    const fromIso = fromInput ? fromLocalDateTimeInput(fromInput.value) : null;
    const untilIso = untilInput ? fromLocalDateTimeInput(untilInput.value) : null;
    if (!fromIso || !untilIso) {
      setError("Enter both start and end timestamps.");
      return;
    }
    if (!isValidAbsoluteRange(fromIso, untilIso)) {
      setError("Start time must be earlier than end time.");
      return;
    }
    setError(null);
    emitSelection({ kind: "absolute", from: fromIso, until: untilIso });
  }

  return (
    <div class={styles.controlUnit} data-control="time_range">
      <label class={styles.label} for={selectId}>
        {label()}
      </label>
      <select
        id={selectId}
        class={styles.select}
        value={selectedOption()}
        onChange={(event) => handleSelectChange(event.currentTarget.value)}
      >
        <For each={presets()}>
          {(preset) => <option value={preset.range}>{preset.label}</option>}
        </For>
        <option value="custom">Custom range</option>
      </select>

      <Show when={customOpen()}>
        <form class={styles.customRangeForm} onSubmit={handleCustomSubmit} aria-label="Custom time range">
          <label class={styles.inlineField}>
            <span>From</span>
            <input
              ref={(el) => (fromInput = el)}
              class={styles.input}
              type="datetime-local"
              step="1"
              aria-label="Custom range start"
              value={toLocalDateTimeInput(seedBounds().from)}
            />
          </label>
          <label class={styles.inlineField}>
            <span>Until</span>
            <input
              ref={(el) => (untilInput = el)}
              class={styles.input}
              type="datetime-local"
              step="1"
              aria-label="Custom range end"
              value={toLocalDateTimeInput(seedBounds().until)}
            />
          </label>
          <Button type="submit" size="sm">
            Apply
          </Button>
          <Show when={error()}>
            {(message) => (
              <p class={styles.error} role="alert">
                {message()}
              </p>
            )}
          </Show>
        </form>
      </Show>

      <Show when={allowCompare()}>
        <button
          type="button"
          class={styles.compareToggle}
          aria-pressed={time().compare ? "true" : "false"}
          onClick={() => emitCompare(!time().compare)}
        >
          <span class={styles.compareDot} aria-hidden="true" />
          Compare previous period
        </button>
      </Show>
    </div>
  );
}
