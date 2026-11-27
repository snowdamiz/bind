import { createMemo, For, Show } from "solid-js";
import xIcon from "lucide-static/icons/x.svg?raw";
import { Button } from "../../ui/button.tsx";
import { Icon } from "../../ui/icon.tsx";
import { describeFieldFilter } from "./apply.ts";
import { FieldFilterControl } from "./field-filter.tsx";
import { GroupSwitchControl } from "./group-switch.tsx";
import { SCOPE_FIELDS, type BuiltinTextFilterField, type FieldId } from "./query-ir.ts";
import { ScopeFilterControl } from "./scope-filter.tsx";
import { usePageControls } from "./store.tsx";
import { TimeRangeControl } from "./time-range.tsx";
import { groupSwitchKey, type FilterBarSpec } from "./types.ts";
import styles from "./controls.module.css";

const SCOPE_CHIP_LABELS: Record<BuiltinTextFilterField, string> = {
  env: "env",
  service: "service",
  release: "release",
};

type ActiveChip =
  | { readonly kind: "scope"; readonly field: BuiltinTextFilterField; readonly text: string }
  | { readonly kind: "field"; readonly field: FieldId; readonly text: string };

export type FilterBarProps = {
  readonly spec?: FilterBarSpec;
  readonly label?: string;
  readonly now?: () => number;
};

export function FilterBar(props: FilterBarProps) {
  const store = usePageControls();
  const activeSpec = () => props.spec ?? store.spec();

  const fieldLabelMap = createMemo<Record<string, string>>(() => {
    const map: Record<string, string> = {};
    for (const control of activeSpec().controls) {
      if (control.primitive === "field_filter" && control.label) {
        map[control.field] = control.label;
      }
    }
    return map;
  });

  const chips = createMemo<readonly ActiveChip[]>(() => {
    const state = store.state();
    const list: ActiveChip[] = [];
    for (const field of SCOPE_FIELDS) {
      const values = state.scope[field];
      if (values.length === 1) {
        list.push({ kind: "scope", field, text: `${SCOPE_CHIP_LABELS[field]} = ${values[0]}` });
      } else if (values.length > 1) {
        list.push({
          kind: "scope",
          field,
          text: `${SCOPE_CHIP_LABELS[field]} in (${values.join(", ")})`,
        });
      }
    }
    const labels = fieldLabelMap();
    const orderedFields = Object.keys(state.fieldFilters).sort((a, b) => (a < b ? -1 : a > b ? 1 : 0)) as FieldId[];
    for (const field of orderedFields) {
      const filter = state.fieldFilters[field];
      if (!filter) continue;
      list.push({ kind: "field", field, text: describeFieldFilter(filter, labels) });
    }
    return list;
  });

  function removeChip(chip: ActiveChip) {
    if (chip.kind === "scope") store.clearScopeField(chip.field);
    else store.clearFieldFilter(chip.field);
  }

  return (
    <section
      class={styles.filterBar}
      aria-label={props.label ?? "Dashboard filters"}
      data-control="filter_bar"
    >
      <div class={styles.controlsRow}>
        <For each={activeSpec().controls}>
          {(control, index) => {
            switch (control.primitive) {
              case "time_range":
                return (
                  <TimeRangeControl
                    spec={control}
                    {...(props.now ? { now: props.now } : {})}
                  />
                );
              case "scope_filter":
                return <ScopeFilterControl spec={control} />;
              case "field_filter":
                return <FieldFilterControl spec={control} />;
              case "group_switch":
                return (
                  <GroupSwitchControl
                    spec={control}
                    switchKey={groupSwitchKey(control, index())}
                  />
                );
            }
          }}
        </For>
      </div>

      <Show when={chips().length > 0 || store.isModified()}>
        <div class={styles.summaryRow}>
          <Show when={chips().length > 0} fallback={<span class={styles.hint}>No active filters</span>}>
            <ul class={styles.chips} aria-label="Active dashboard filters">
              <For each={chips()}>
                {(chip) => (
                  <li class={styles.chip}>
                    <span>{chip.text}</span>
                    <button
                      type="button"
                      class={styles.chipRemove}
                      aria-label={`Remove filter: ${chip.text}`}
                      onClick={() => removeChip(chip)}
                    >
                      <Icon svg={xIcon} />
                    </button>
                  </li>
                )}
              </For>
            </ul>
          </Show>

          <Show when={store.isModified()}>
            <Button size="sm" variant="ghost" onClick={() => store.reset()}>
              Reset filters
            </Button>
          </Show>
        </div>
      </Show>
    </section>
  );
}
