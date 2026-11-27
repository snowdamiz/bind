import { createEffect, createUniqueId, For, Show } from "solid-js";
import type { EventGroupByDimension } from "./query-ir.ts";
import { useOptionalPageControls } from "./store.tsx";
import { groupSwitchKey, type GroupSwitchControlSpec } from "./types.ts";
import styles from "./controls.module.css";

const NONE_SENTINEL = "__none__";

export type GroupSwitchControlProps = {
  readonly spec: GroupSwitchControlSpec;
  /** Stable state key in PageControlState.groupBy (defaults to groupSwitchKey(spec)). */
  readonly switchKey?: string;
  /** Set true when rendered outside FilterBar so the page store tracks its target_items/allowed spec. */
  readonly register?: boolean;
  readonly variant?: "select" | "segmented";
  readonly value?: EventGroupByDimension | null | undefined;
  readonly onChange?: (dimension: EventGroupByDimension | null) => void;
};

export function GroupSwitchControl(props: GroupSwitchControlProps) {
  const store = useOptionalPageControls();
  const selectId = createUniqueId();
  const key = () => props.switchKey ?? groupSwitchKey(props.spec);
  const label = () => props.spec.label ?? "Group by";
  const variant = () => props.variant ?? "select";

  createEffect(
    () => ({ register: Boolean(props.register), key: key(), spec: props.spec }),
    ({ register, key: switchKey, spec }) => {
      if (!register || !store) return;
      return store.registerGroupSwitch({ key: switchKey, spec });
    },
  );

  const selected = (): EventGroupByDimension | null => {
    if (props.value !== undefined) return props.value;
    const fromStore = store?.state().groupBy[key()];
    if (fromStore !== undefined) return fromStore;
    if (props.spec.default !== undefined) return props.spec.default;
    if (props.spec.allow_none) return null;
    return props.spec.allowed[0]?.value ?? null;
  };

  function emit(next: EventGroupByDimension | null) {
    if (next === null && !props.spec.allow_none) return;
    if (next !== null && !props.spec.allowed.some((option) => option.value === next)) return;
    if (props.onChange) props.onChange(next);
    else store?.setGroupBy(key(), next);
  }

  return (
    <div
      class={styles.controlUnit}
      data-control="group_switch"
      data-switch-key={key()}
    >
      <Show
        when={variant() === "segmented"}
        fallback={
          <>
            <label class={styles.label} for={selectId}>
              {label()}
            </label>
            <select
              id={selectId}
              class={styles.select}
              value={selected() ?? NONE_SENTINEL}
              onChange={(event) => {
                const raw = event.currentTarget.value;
                if (raw === NONE_SENTINEL) emit(null);
                else emit(raw as EventGroupByDimension);
              }}
            >
              <Show when={props.spec.allow_none}>
                <option value={NONE_SENTINEL}>None</option>
              </Show>
              <For each={props.spec.allowed}>
                {(option) => <option value={option.value}>{option.label}</option>}
              </For>
            </select>
          </>
        }
      >
        <span class={styles.label} id={selectId}>
          {label()}
        </span>
        <div class={styles.segmented} role="group" aria-labelledby={selectId}>
          <Show when={props.spec.allow_none}>
            <button
              type="button"
              class={styles.segmentButton}
              aria-pressed={selected() === null ? "true" : "false"}
              onClick={() => emit(null)}
            >
              None
            </button>
          </Show>
          <For each={props.spec.allowed}>
            {(option) => (
              <button
                type="button"
                class={styles.segmentButton}
                aria-pressed={selected() === option.value ? "true" : "false"}
                onClick={() => emit(option.value)}
              >
                {option.label}
              </button>
            )}
          </For>
        </div>
      </Show>
    </div>
  );
}
