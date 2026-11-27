import { createEffect, createMemo, createSignal, For, Show } from "solid-js";
import xIcon from "lucide-static/icons/x.svg?raw";
import {
  DEFAULT_TIME_RANGE_PRESETS,
  type FieldId,
  type FilterBarControlSpec,
  type RelativeDuration,
} from "../controls/index.ts";
import { Button } from "../../ui/button.tsx";
import { Icon } from "../../ui/icon.tsx";
import { Notice } from "../../ui/notice.tsx";
import { activeCatalogEvents, createDefaultPage } from "./defaults.ts";
import { applyFormValues } from "./form-values.ts";
import {
  PAGE_ICONS,
  PAGE_ICON_LABELS,
  type BuilderRegistryCatalog,
  type PageIcon,
  type PageSpec,
} from "./spec.ts";
import { validatePageSpec, type ValidationIssue } from "./validation.ts";
import styles from "./builder.module.css";

export type PageFormProps = {
  readonly open: boolean;
  readonly mode: "create" | "edit";
  readonly initialPage: PageSpec | null;
  readonly nextOrder: number;
  readonly existingPageIds: ReadonlySet<string>;
  readonly catalog: BuilderRegistryCatalog;
  readonly onSave: (page: PageSpec) => void;
  readonly onCancel: () => void;
};

function controlKey(control: FilterBarControlSpec): string {
  return control.primitive === "field_filter" ? control.field : control.primitive;
}

export function PageForm(props: PageFormProps) {
  const [title, setTitle] = createSignal("");
  let initialControls: readonly FilterBarControlSpec[] = [];
  const [icon, setIcon] = createSignal<PageIcon>("grid");
  const [pinned, setPinned] = createSignal(false);
  const [initialSectionTitle, setInitialSectionTitle] = createSignal("Overview");
  const [includeTimeRange, setIncludeTimeRange] = createSignal(true);
  const [defaultRange, setDefaultRange] = createSignal<RelativeDuration>("24h");
  const [allowCompare, setAllowCompare] = createSignal(true);
  const [includeScope, setIncludeScope] = createSignal(true);
  const [defaultEnv, setDefaultEnv] = createSignal("");
  const [selectedFieldFilters, setSelectedFieldFilters] = createSignal<readonly FieldId[]>([]);
  const [issues, setIssues] = createSignal<readonly ValidationIssue[]>([]);

  let titleInput: HTMLInputElement | undefined;
  let restoreFocusTo: HTMLElement | null = null;

  const availableFields = createMemo(() =>
    activeCatalogEvents(props.catalog).flatMap((event) =>
      event.fields
        .filter((f) => !f.retired)
        .map((field) => ({
          id: field.id,
          label: `${event.label}: ${field.label}`,
          shortLabel: field.label,
          eventId: event.id,
          valueType: field.type === "number" || field.type === "money"
            ? ("number" as const)
            : field.type === "boolean"
              ? ("boolean" as const)
              : ("string" as const),
        })),
    ),
  );

  createEffect(
    () => ({ open: props.open, page: props.initialPage, mode: props.mode }),
    ({ open, page, mode }) => {
      if (!open) {
        if (restoreFocusTo) {
          const target = restoreFocusTo;
          restoreFocusTo = null;
          if (target.isConnected) queueMicrotask(() => target.focus());
        }
        return;
      }

      if (!restoreFocusTo && document.activeElement instanceof HTMLElement && document.activeElement !== document.body) {
        restoreFocusTo = document.activeElement;
      }

      setIssues([]);
      initialControls = [];
      if (mode === "edit" && page) {
        setTitle(page.title);
        setIcon(page.icon ?? "grid");
        setPinned(page.ownership.pinned);
        setInitialSectionTitle(page.sections[0]?.title ?? "Overview");

        const timeCtrl = page.filter_bar.controls.find((c) => c.primitive === "time_range");
        setIncludeTimeRange(Boolean(timeCtrl));
        setDefaultRange(
          timeCtrl && typeof timeCtrl.default === "string" ? timeCtrl.default : "24h",
        );
        setAllowCompare(timeCtrl?.allow_compare !== false);

        const scopeCtrl = page.filter_bar.controls.find((c) => c.primitive === "scope_filter");
        setIncludeScope(Boolean(scopeCtrl));
        const envDef = scopeCtrl?.default?.env;
        setDefaultEnv(typeof envDef === "string" ? envDef : Array.isArray(envDef) ? (envDef[0] ?? "") : "");

        const fieldIds = page.filter_bar.controls
          .filter((c): c is Extract<FilterBarControlSpec, { primitive: "field_filter" }> => c.primitive === "field_filter")
          .map((c) => c.field);
        setSelectedFieldFilters(fieldIds);
      } else {
        setTitle("");
        setIcon("grid");
        setPinned(false);
        setInitialSectionTitle("Overview");
        setIncludeTimeRange(true);
        setDefaultRange("24h");
        setAllowCompare(true);
        setIncludeScope(true);
        setDefaultEnv(props.catalog.scopeSuggestions?.env?.[0] ?? "");
        setSelectedFieldFilters([]);
      }

      queueMicrotask(() => {
        if (!props.open || props.initialPage !== page) return;
        if (mode === "edit" && page) initialControls = buildFilterBarControls();
        titleInput?.focus();
      });

      const onKeyDown = (event: KeyboardEvent) => {
        if (event.key === "Escape") {
          event.preventDefault();
          props.onCancel();
        }
      };
      window.addEventListener("keydown", onKeyDown);
      return () => window.removeEventListener("keydown", onKeyDown);
    },
  );

  function toggleFieldFilter(fieldId: FieldId) {
    setSelectedFieldFilters((prev) =>
      prev.includes(fieldId) ? prev.filter((id) => id !== fieldId) : [...prev, fieldId],
    );
  }

  function buildFilterBarControls(): FilterBarControlSpec[] {
    const controls: FilterBarControlSpec[] = [];
    if (includeTimeRange()) {
      controls.push({
        primitive: "time_range",
        default: defaultRange(),
        allow_compare: allowCompare(),
      });
    }
    if (includeScope()) {
      const env = defaultEnv().trim();
      controls.push({
        primitive: "scope_filter",
        ...(env ? { default: { env } } : {}),
      });
    }
    const fieldMap = new Map(availableFields().map((f) => [f.id, f]));
    for (const fieldId of selectedFieldFilters()) {
      const meta = fieldMap.get(fieldId);
      controls.push({
        primitive: "field_filter",
        field: fieldId,
        ...(meta ? { label: meta.shortLabel, value_type: meta.valueType, event_types: [meta.eventId] } : {}),
      });
    }
    return controls;
  }

  function handleSubmit(event: SubmitEvent) {
    event.preventDefault();
    const editedControls = buildFilterBarControls();
    const saved = props.mode === "edit" ? props.initialPage : null;
    const baselineByKey = new Map(initialControls.map((control) => [controlKey(control), control]));
    const editedByKey = new Map(editedControls.map((control) => [controlKey(control), control]));
    const savedControls = saved?.filter_bar.controls.flatMap((control): unknown[] => {
      const key = controlKey(control);
      const before = baselineByKey.get(key);
      if (!before) return [control];
      const after = editedByKey.get(key);
      return after ? [applyFormValues(control, before, after)] : [];
    }) ?? [];
    const filter_bar = { controls: [...savedControls, ...editedControls.filter((control) => !baselineByKey.has(controlKey(control)))] };

    const candidate =
      saved
        ? {
            ...saved,
            title: title().trim(),
            ...(icon() !== (saved.icon ?? "grid") ? { icon: icon() } : {}),
            filter_bar,
            ownership: {
              ...saved.ownership,
              pinned: pinned(),
            },
          }
        : createDefaultPage(props.catalog, {
            title: title().trim(),
            icon: icon(),
            order: props.nextOrder,
            filter_bar: { controls: editedControls },
            pinned: pinned(),
            existingPageIds: props.existingPageIds,
            initialSectionTitle: initialSectionTitle().trim() || "Overview",
          });

    const result = validatePageSpec(candidate, { catalog: props.catalog });
    if (!result.ok) {
      setIssues(result.issues);
      return;
    }
    setIssues([]);
    props.onSave(result.value);
  }

  return (
    <Show when={props.open}>
      <div
        class={styles.dialogBackdrop}
        onClick={(event) => {
          if (event.target === event.currentTarget) props.onCancel();
        }}
      >
        <div
          class={styles.dialog}
          role="dialog"
          aria-modal="true"
          aria-labelledby="page-form-title"
        >
          <header class={styles.dialogHeader}>
            <h2 id="page-form-title" class={styles.dialogTitle}>
              {props.mode === "edit" ? "Edit page" : "Create page"}
            </h2>
            <Button size="sm" variant="ghost" aria-label="Close page dialog" onClick={props.onCancel}>
              <Icon svg={xIcon} />
            </Button>
          </header>

          <form class={styles.dialogForm} onSubmit={handleSubmit} novalidate>
            <Show when={issues().length > 0}>
              <Notice tone="danger" title="Fix page settings before saving">
                <ul class={styles.issueList}>
                  <For each={issues()}>
                    {(issue) => (
                      <li>
                        <code>{issue.path}</code>: {issue.message}
                      </li>
                    )}
                  </For>
                </ul>
              </Notice>
            </Show>

            <div class={styles.formField}>
              <label class={styles.formLabel} for="builder-page-title">
                Page title
              </label>
              <input
                ref={titleInput}
                id="builder-page-title"
                class={styles.textInput}
                type="text"
                placeholder="e.g. Revenue, Checkout Health, Reliability"
                value={title()}
                onInput={(e) => setTitle(e.currentTarget.value)}
                required
              />
            </div>

            <div class={styles.formRow}>
              <div class={styles.formField}>
                <label class={styles.formLabel} for="builder-page-icon">
                  Icon
                </label>
                <select
                  id="builder-page-icon"
                  class={styles.selectInput}
                  value={icon()}
                  onChange={(e) => setIcon(e.currentTarget.value as PageIcon)}
                >
                  <For each={PAGE_ICONS}>
                    {(option) => <option value={option}>{PAGE_ICON_LABELS[option]}</option>}
                  </For>
                </select>
              </div>

              <Show when={props.mode === "create"}>
                <div class={styles.formField}>
                  <label class={styles.formLabel} for="builder-page-first-section">
                    First section title
                  </label>
                  <input
                    id="builder-page-first-section"
                    class={styles.textInput}
                    type="text"
                    value={initialSectionTitle()}
                    onInput={(e) => setInitialSectionTitle(e.currentTarget.value)}
                  />
                </div>
              </Show>
            </div>

            <label class={styles.checkboxRow}>
              <input
                type="checkbox"
                checked={pinned()}
                onChange={(e) => setPinned(e.currentTarget.checked)}
              />
              <span>Pin this page (protects it from agent rearrangement or removal)</span>
            </label>

            <fieldset class={styles.fieldset}>
              <legend class={styles.fieldsetLegend}>Page filter bar</legend>

              <label class={styles.checkboxRow}>
                <input
                  type="checkbox"
                  checked={includeTimeRange()}
                  onChange={(e) => setIncludeTimeRange(e.currentTarget.checked)}
                />
                <span>Include time range control</span>
              </label>

              <Show when={includeTimeRange()}>
                <div class={styles.formRow}>
                  <div class={styles.formField}>
                    <label class={styles.formLabel} for="builder-page-default-range">
                      Default range
                    </label>
                    <select
                      id="builder-page-default-range"
                      class={styles.selectInput}
                      value={defaultRange()}
                      onChange={(e) => setDefaultRange(e.currentTarget.value as RelativeDuration)}
                    >
                      <For each={DEFAULT_TIME_RANGE_PRESETS}>
                        {(preset) => <option value={preset.range}>{preset.label}</option>}
                      </For>
                    </select>
                  </div>

                  <label class={styles.checkboxRow}>
                    <input
                      type="checkbox"
                      checked={allowCompare()}
                      onChange={(e) => setAllowCompare(e.currentTarget.checked)}
                    />
                    <span>Allow previous period comparison</span>
                  </label>
                </div>
              </Show>

              <label class={styles.checkboxRow}>
                <input
                  type="checkbox"
                  checked={includeScope()}
                  onChange={(e) => setIncludeScope(e.currentTarget.checked)}
                />
                <span>Include scope filter (env, service, release)</span>
              </label>

              <Show when={includeScope()}>
                <div class={styles.formField}>
                  <label class={styles.formLabel} for="builder-page-default-env">
                    Default environment (optional)
                  </label>
                  <input
                    id="builder-page-default-env"
                    class={styles.textInput}
                    type="text"
                    placeholder="e.g. production"
                    value={defaultEnv()}
                    onInput={(e) => setDefaultEnv(e.currentTarget.value)}
                  />
                </div>
              </Show>

              <Show when={availableFields().length > 0}>
                <div class={styles.formField}>
                  <span class={styles.formLabel}>Field filters</span>
                  <div class={styles.checkboxGrid}>
                    <For each={availableFields()}>
                      {(field) => (
                        <label class={styles.checkboxRow}>
                          <input
                            type="checkbox"
                            checked={selectedFieldFilters().includes(field.id)}
                            onChange={() => toggleFieldFilter(field.id)}
                          />
                          <span>{field.label}</span>
                        </label>
                      )}
                    </For>
                  </div>
                </div>
              </Show>
            </fieldset>

            <footer class={styles.dialogFooter}>
              <Button variant="secondary" onClick={props.onCancel}>
                Cancel
              </Button>
              <Button variant="primary" type="submit">
                {props.mode === "edit" ? "Save page" : "Create page"}
              </Button>
            </footer>
          </form>
        </div>
      </div>
    </Show>
  );
}
