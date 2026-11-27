import { createEffect, createMemo, createSignal, createUniqueId, For, Show } from "solid-js";
import chevronDownIcon from "lucide-static/icons/chevron-down.svg?raw";
import { Button } from "../../ui/button.tsx";
import { Icon } from "../../ui/icon.tsx";
import { normalizeTextValues, utf8ByteLength } from "./apply.ts";
import { MAX_LOG_TEXT_LENGTH, SCOPE_FIELDS, type BuiltinTextFilterField } from "./query-ir.ts";
import { useOptionalPageControls } from "./store.tsx";
import type { ScopeFilterControlSpec, ScopeSelection } from "./types.ts";
import styles from "./controls.module.css";

const SCOPE_FIELD_LABELS: Record<BuiltinTextFilterField, string> = {
  env: "Environment",
  service: "Service",
  release: "Release",
};

export type ScopeFilterControlProps = {
  readonly spec?: ScopeFilterControlSpec;
  readonly value?: ScopeSelection;
  readonly suggestions?: Partial<Record<BuiltinTextFilterField, readonly string[]>>;
  readonly onChange?: (field: BuiltinTextFilterField, values: readonly string[]) => void;
};

function ScopeDimensionPicker(props: {
  readonly field: BuiltinTextFilterField;
  readonly selected: readonly string[];
  readonly suggestions: readonly string[];
  readonly onChange: (values: readonly string[]) => void;
}) {
  const panelId = createUniqueId();
  const [open, setOpen] = createSignal(false);
  const [draft, setDraft] = createSignal("");
  const [error, setError] = createSignal<string | null>(null);
  let anchorRef: HTMLDivElement | undefined;
  let triggerRef: HTMLButtonElement | undefined;

  const label = () => SCOPE_FIELD_LABELS[props.field];

  const options = createMemo(() => {
    const merged = new Set<string>([...props.suggestions, ...props.selected]);
    return Array.from(merged).sort((a, b) => (a < b ? -1 : a > b ? 1 : 0));
  });

  const summary = createMemo(() => {
    if (props.selected.length === 0) return "All";
    if (props.selected.length === 1) return props.selected[0]!;
    return `${props.selected[0]} +${props.selected.length - 1}`;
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

  function toggleValue(option: string) {
    const next = props.selected.includes(option)
      ? props.selected.filter((item) => item !== option)
      : normalizeTextValues([...props.selected, option]);
    props.onChange(next);
  }

  function addCustom(event: SubmitEvent) {
    event.preventDefault();
    const trimmed = draft().trim();
    if (!trimmed) return;
    if (trimmed.length > MAX_LOG_TEXT_LENGTH || utf8ByteLength(trimmed) > MAX_LOG_TEXT_LENGTH) {
      setError(`Keep values to ${MAX_LOG_TEXT_LENGTH} bytes or fewer.`);
      return;
    }
    setError(null);
    props.onChange(normalizeTextValues([...props.selected, trimmed]));
    setDraft("");
  }

  return (
    <div ref={(el) => (anchorRef = el)} class={styles.popoverAnchor} data-scope-field={props.field}>
      <button
        ref={(el) => (triggerRef = el)}
        type="button"
        class={[styles.trigger, props.selected.length > 0 && styles.triggerActive]}
        aria-expanded={open() ? "true" : "false"}
        aria-controls={panelId}
        onClick={() => setOpen((prev) => !prev)}
      >
        <span class={styles.label}>{label()}:</span>
        <span class={styles.triggerValue}>{summary()}</span>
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
            <Show when={props.selected.length > 0}>
              <Button size="sm" variant="ghost" onClick={() => props.onChange([])}>
                Clear
              </Button>
            </Show>
          </div>

          <Show
            when={options().length > 0}
            fallback={<p class={styles.hint}>No observed values yet. Enter a value below.</p>}
          >
            <ul class={styles.optionList}>
              <For each={options()}>
                {(option) => (
                  <li>
                    <label class={styles.optionRow}>
                      <input
                        type="checkbox"
                        checked={props.selected.includes(option)}
                        onChange={() => toggleValue(option)}
                      />
                      <span>{option}</span>
                    </label>
                  </li>
                )}
              </For>
            </ul>
          </Show>

          <form class={styles.customForm} onSubmit={addCustom}>
            <input
              type="text"
              class={styles.input}
              aria-label={`Add ${label().toLowerCase()} value`}
              placeholder={`Add ${label().toLowerCase()}…`}
              autocomplete="off"
              spellcheck="false"
              value={draft()}
              aria-invalid={error() ? "true" : undefined}
              onInput={(event) => {
                setDraft(event.currentTarget.value);
                if (error()) setError(null);
              }}
            />
            <Button type="submit" size="sm">
              Add
            </Button>
          </form>

          <Show when={error()}>
            {(message) => (
              <p class={styles.error} role="alert">
                {message()}
              </p>
            )}
          </Show>
        </div>
      </Show>
    </div>
  );
}

export function ScopeFilterControl(props: ScopeFilterControlProps) {
  const store = useOptionalPageControls();

  const fields = (): readonly BuiltinTextFilterField[] => props.spec?.fields ?? SCOPE_FIELDS;

  const selection = (): ScopeSelection =>
    props.value ??
    store?.state().scope ?? {
      env: [],
      service: [],
      release: [],
    };

  const suggestionsFor = (field: BuiltinTextFilterField): readonly string[] =>
    props.suggestions?.[field] ?? store?.suggestions().scope?.[field] ?? [];

  function updateField(field: BuiltinTextFilterField, values: readonly string[]) {
    if (props.onChange) props.onChange(field, values);
    else store?.setScopeField(field, values);
  }

  return (
    <div
      class={styles.scopeGroup}
      role="group"
      aria-label={props.spec?.label ?? "Scope filters"}
      data-control="scope_filter"
    >
      <For each={fields()}>
        {(field) => (
          <ScopeDimensionPicker
            field={field}
            selected={selection()[field]}
            suggestions={suggestionsFor(field)}
            onChange={(values) => updateField(field, values)}
          />
        )}
      </For>
    </div>
  );
}
