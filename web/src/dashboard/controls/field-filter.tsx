import { createEffect, createMemo, createSignal, createUniqueId, For, Show } from "solid-js";
import chevronDownIcon from "lucide-static/icons/chevron-down.svg?raw";
import { Button } from "../../ui/button.tsx";
import { Icon } from "../../ui/icon.tsx";
import { describeFieldFilter, normalizeFieldFilterSelection } from "./apply.ts";
import { MAX_LOG_TEXT_LENGTH, type FieldId } from "./query-ir.ts";
import { useOptionalPageControls } from "./store.tsx";
import type {
  FieldFilterControlSpec,
  FieldFilterOp,
  FieldFilterSelection,
  FieldValueType,
} from "./types.ts";
import styles from "./controls.module.css";

const DEFAULT_OPS: Record<FieldValueType, readonly FieldFilterOp[]> = {
  string: ["eq", "ne", "in", "contains", "exists"],
  number: ["eq", "ne", "gt", "gte", "lt", "lte", "in", "exists"],
  boolean: ["eq", "ne", "exists"],
};

const OP_LABELS: Record<FieldFilterOp, string> = {
  eq: "is",
  ne: "is not",
  in: "is any of",
  gt: "greater than",
  gte: "at least",
  lt: "less than",
  lte: "at most",
  contains: "contains",
  exists: "exists",
};

export type FieldFilterControlProps = {
  readonly spec: FieldFilterControlSpec;
  readonly value?: FieldFilterSelection | undefined;
  readonly suggestions?: readonly (string | number | boolean)[];
  readonly onChange?: (filter: FieldFilterSelection) => void;
  readonly onClear?: (field: FieldId) => void;
};

function parseScalar(raw: string, valueType: FieldValueType): string | number | boolean | null {
  const trimmed = raw.trim();
  if (!trimmed) return null;
  if (valueType === "number") {
    const num = Number(trimmed);
    return Number.isFinite(num) ? num : null;
  }
  if (valueType === "boolean") {
    if (trimmed === "true") return true;
    if (trimmed === "false") return false;
    return null;
  }
  if (trimmed.length > MAX_LOG_TEXT_LENGTH) return null;
  return trimmed;
}

export function FieldFilterControl(props: FieldFilterControlProps) {
  const store = useOptionalPageControls();
  const panelId = createUniqueId();
  const listId = createUniqueId();
  const [open, setOpen] = createSignal(false);
  const [error, setError] = createSignal<string | null>(null);
  let anchorRef: HTMLDivElement | undefined;
  let triggerRef: HTMLButtonElement | undefined;

  const valueType = (): FieldValueType => props.spec.value_type ?? "string";
  const label = () => props.spec.label ?? props.spec.field;

  const allowedOps = createMemo<readonly FieldFilterOp[]>(() => {
    const defaults = DEFAULT_OPS[valueType()];
    if (!props.spec.operators || props.spec.operators.length === 0) return defaults;
    return props.spec.operators.filter((op) => defaults.includes(op));
  });

  const active = (): FieldFilterSelection | undefined =>
    props.value !== undefined ? props.value : store?.state().fieldFilters[props.spec.field];

  const suggestions = createMemo<readonly (string | number | boolean)[]>(() => {
    const raw = props.suggestions ?? store?.suggestions().fields?.[props.spec.field] ?? [];
    const seen = new Set<string>();
    const result: (string | number | boolean)[] = [];
    for (const item of raw) {
      const key = `${typeof item}:${String(item)}`;
      if (!seen.has(key)) {
        seen.add(key);
        result.push(item);
      }
    }
    return result;
  });

  const [op, setOp] = createSignal<FieldFilterOp>(() => active()?.op ?? allowedOps()[0] ?? "eq");
  const [draft, setDraft] = createSignal<string>(() => {
    const current = active();
    if (!current) return "";
    if (current.op === "in") return "";
    if (current.op === "exists") return current.value ? "true" : "false";
    return String(current.value);
  });
  const [multiValues, setMultiValues] = createSignal<readonly (string | number | boolean)[]>(() => {
    const current = active();
    return current?.op === "in" ? [...current.value] : [];
  });
  const [existsValue, setExistsValue] = createSignal<boolean>(() => {
    const current = active();
    return current?.op === "exists" ? current.value : true;
  });

  createEffect(open, (isOpen) => {
    if (!isOpen) return;
    function onPointerDown(event: PointerEvent) {
      if (anchorRef && !anchorRef.contains(event.target as Node)) {
        setOpen(false);
      }
    }
    function onKeyDown(event: KeyboardEvent) {
      if (event.key === "Escape") {
        setOpen(false);
        triggerRef?.focus();
      }
    }
    document.addEventListener("pointerdown", onPointerDown);
    document.addEventListener("keydown", onKeyDown);
    return () => {
      document.removeEventListener("pointerdown", onPointerDown);
      document.removeEventListener("keydown", onKeyDown);
    };
  });

  function commit(filter: FieldFilterSelection) {
    const normalized = normalizeFieldFilterSelection(filter);
    if (!normalized) {
      setError("Enter a valid filter value.");
      return;
    }
    setError(null);
    if (props.onChange) props.onChange(normalized);
    else store?.setFieldFilter(normalized);
  }

  function clear() {
    setError(null);
    setDraft("");
    setMultiValues([]);
    if (props.onClear) props.onClear(props.spec.field);
    else store?.clearFieldFilter(props.spec.field);
    setOpen(false);
  }

  function applySuggestion(item: string | number | boolean) {
    setError(null);
    const currentOp = op();
    if (currentOp === "in") {
      const exists = multiValues().some((v) => v === item);
      const next = exists ? multiValues().filter((v) => v !== item) : [...multiValues(), item];
      setMultiValues(next);
      if (next.length === 0) {
        if (props.onClear) props.onClear(props.spec.field);
        else store?.clearFieldFilter(props.spec.field);
      } else {
        commit({ field: props.spec.field, op: "in", value: next });
      }
      return;
    }
    if (currentOp === "exists") {
      const boolVal = Boolean(item);
      setExistsValue(boolVal);
      commit({ field: props.spec.field, op: "exists", value: boolVal });
      setOpen(false);
      return;
    }
    if (currentOp === "contains") {
      const text = String(item);
      setDraft(text);
      commit({ field: props.spec.field, op: "contains", value: text });
      setOpen(false);
      return;
    }
    if (currentOp === "gt" || currentOp === "gte" || currentOp === "lt" || currentOp === "lte") {
      if (typeof item === "boolean") return;
      setDraft(String(item));
      commit({ field: props.spec.field, op: currentOp, value: item });
      setOpen(false);
      return;
    }
    setDraft(String(item));
    commit({ field: props.spec.field, op: currentOp, value: item });
    setOpen(false);
  }

  function handleSubmit(event: SubmitEvent) {
    event.preventDefault();
    const currentOp = op();
    if (currentOp === "exists") {
      commit({ field: props.spec.field, op: "exists", value: existsValue() });
      setOpen(false);
      return;
    }
    if (currentOp === "in") {
      const parsedDraft = draft().trim() ? parseScalar(draft(), valueType()) : null;
      if (draft().trim() && parsedDraft === null) {
        setError(valueType() === "number" ? "Enter a valid number." : "Enter a valid value.");
        return;
      }
      const combined = parsedDraft !== null ? [...multiValues(), parsedDraft] : multiValues();
      if (combined.length === 0) {
        setError("Select or enter at least one value.");
        return;
      }
      setMultiValues(combined);
      setDraft("");
      commit({ field: props.spec.field, op: "in", value: combined });
      setOpen(false);
      return;
    }
    if (currentOp === "contains") {
      const text = draft().trim();
      if (!text || text.length > MAX_LOG_TEXT_LENGTH) {
        setError(`Enter between 1 and ${MAX_LOG_TEXT_LENGTH} characters.`);
        return;
      }
      commit({ field: props.spec.field, op: "contains", value: text });
      setOpen(false);
      return;
    }
    const parsed = parseScalar(draft(), valueType());
    if (parsed === null) {
      setError(
        valueType() === "number"
          ? "Enter a valid number."
          : valueType() === "boolean"
            ? "Select true or false."
            : "Enter a value.",
      );
      return;
    }
    if (currentOp === "gt" || currentOp === "gte" || currentOp === "lt" || currentOp === "lte") {
      if (typeof parsed === "boolean") {
        setError("Ordered comparisons require a number or string.");
        return;
      }
      commit({ field: props.spec.field, op: currentOp, value: parsed });
      setOpen(false);
      return;
    }
    commit({ field: props.spec.field, op: currentOp, value: parsed });
    setOpen(false);
  }

  const triggerSummary = createMemo(() => {
    const current = active();
    if (!current) return "Any";
    const full = describeFieldFilter(current, { [props.spec.field]: "" }).trim();
    return full;
  });

  const isSuggestionSelected = (item: string | number | boolean): boolean => {
    const current = active();
    if (!current) return false;
    if (current.op === "in") return current.value.includes(item);
    if (current.op === "exists") return false;
    return current.value === item;
  };

  return (
    <div
      ref={(el) => (anchorRef = el)}
      class={styles.popoverAnchor}
      data-control="field_filter"
      data-field-id={props.spec.field}
    >
      <button
        ref={(el) => (triggerRef = el)}
        type="button"
        class={[styles.trigger, active() !== undefined && styles.triggerActive]}
        aria-expanded={open() ? "true" : "false"}
        aria-controls={panelId}
        onClick={() => setOpen((prev) => !prev)}
      >
        <span class={styles.label}>{label()}:</span>
        <span class={styles.triggerValue}>{triggerSummary()}</span>
        <Icon svg={chevronDownIcon} class={styles.chevron} />
      </button>

      <Show when={open()}>
        <div
          id={panelId}
          class={styles.popover}
          role="group"
          aria-label={`Filter by ${label()}`}
        >
          <div class={styles.popoverHeader}>
            <span class={styles.popoverTitle}>{label()}</span>
            <Show when={active()}>
              <Button size="sm" variant="ghost" onClick={clear}>
                Clear
              </Button>
            </Show>
          </div>

          <form class={styles.fieldFilterForm} onSubmit={handleSubmit}>
            <div class={styles.fieldFilterRow}>
              <select
                class={styles.select}
                aria-label={`${label()} operator`}
                value={op()}
                onChange={(event) => {
                  setOp(event.currentTarget.value as FieldFilterOp);
                  setError(null);
                }}
              >
                <For each={allowedOps()}>
                  {(choice) => <option value={choice}>{OP_LABELS[choice]}</option>}
                </For>
              </select>

              <Show
                when={op() === "exists"}
                fallback={
                  <Show
                    when={valueType() === "boolean"}
                    fallback={
                      <>
                        <input
                          type={valueType() === "number" ? "number" : "text"}
                          step={valueType() === "number" ? "any" : undefined}
                          class={styles.input}
                          aria-label={`${label()} value`}
                          placeholder={op() === "in" ? "Add value…" : "Enter value…"}
                          list={listId}
                          autocomplete="off"
                          spellcheck="false"
                          value={draft()}
                          aria-invalid={error() ? "true" : undefined}
                          onInput={(event) => {
                            setDraft(event.currentTarget.value);
                            if (error()) setError(null);
                          }}
                        />
                        <datalist id={listId}>
                          <For each={suggestions()}>
                            {(item) => <option value={String(item)} />}
                          </For>
                        </datalist>
                      </>
                    }
                  >
                    <select
                      class={styles.select}
                      aria-label={`${label()} value`}
                      value={draft() || "true"}
                      onChange={(event) => setDraft(event.currentTarget.value)}
                    >
                      <option value="true">true</option>
                      <option value="false">false</option>
                    </select>
                  </Show>
                }
              >
                <select
                  class={styles.select}
                  aria-label={`${label()} existence`}
                  value={existsValue() ? "true" : "false"}
                  onChange={(event) => setExistsValue(event.currentTarget.value === "true")}
                >
                  <option value="true">Exists</option>
                  <option value="false">Does not exist</option>
                </select>
              </Show>
            </div>

            <Show when={suggestions().length > 0 && op() !== "exists"}>
              <div>
                <p class={styles.hint}>Observed values</p>
                <div class={styles.suggestionsList} role="group" aria-label={`Observed ${label()} values`}>
                  <For each={suggestions()}>
                    {(item) => (
                      <button
                        type="button"
                        class={[
                          styles.suggestionButton,
                          isSuggestionSelected(item) && styles.suggestionSelected,
                        ]}
                        aria-pressed={isSuggestionSelected(item) ? "true" : "false"}
                        onClick={() => applySuggestion(item)}
                      >
                        {String(item)}
                      </button>
                    )}
                  </For>
                </div>
              </div>
            </Show>

            <Show when={error()}>
              {(message) => (
                <p class={styles.error} role="alert">
                  {message()}
                </p>
              )}
            </Show>

            <div class={styles.popoverActions}>
              <Button size="sm" variant="ghost" onClick={() => setOpen(false)}>
                Close
              </Button>
              <Button type="submit" size="sm" variant="primary">
                Apply
              </Button>
            </div>
          </form>
        </div>
      </Show>
    </div>
  );
}
