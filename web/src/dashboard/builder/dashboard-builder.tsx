import { createEffect, createMemo, createSignal, For, onCleanup, Show } from "solid-js";
import type { DashboardRevision } from "../../api/dashboard-history.ts";
import arrowDownIcon from "lucide-static/icons/arrow-down.svg?raw";
import arrowLeftIcon from "lucide-static/icons/arrow-left.svg?raw";
import arrowRightIcon from "lucide-static/icons/arrow-right.svg?raw";
import arrowUpIcon from "lucide-static/icons/arrow-up.svg?raw";
import checkIcon from "lucide-static/icons/check.svg?raw";
import pencilIcon from "lucide-static/icons/pencil.svg?raw";
import pinIcon from "lucide-static/icons/pin.svg?raw";
import plusIcon from "lucide-static/icons/plus.svg?raw";
import refreshIcon from "lucide-static/icons/refresh-cw.svg?raw";
import saveIcon from "lucide-static/icons/save.svg?raw";
import trashIcon from "lucide-static/icons/trash-2.svg?raw";
import {
  FilterBar,
  PageControlsProvider,
  applyControlsToQuery,
  createPageControls,
  type ControlSuggestions,
  type FieldId,
  type ItemId,
  type QueryIr,
} from "../controls/index.ts";
import {
  InspectDrawer,
  type InspectItem,
  type InspectQuerySource,
} from "../inspect/index.ts";
import { Button } from "../../ui/button.tsx";
import { Icon } from "../../ui/icon.tsx";
import { Notice } from "../../ui/notice.tsx";
import { Spinner } from "../../ui/spinner.tsx";
import {
  parseLoadDashboardResult,
  parseSaveDashboardResult,
  type DashboardBuilderAdapter,
  type DashboardDocument,
} from "./adapter.ts";
import { ItemForm } from "./item-form.tsx";
import type { ItemDataResolver, ResolvedItemRenderData } from "./item-renderer.tsx";
import {
  addItemToSection,
  addPage,
  addSection,
  applySectionGridPlacements,
  deleteItem,
  deletePage,
  deleteSection,
  diffDashboardChanges,
  duplicateItem,
  indexItemsById,
  moveItemInSection,
  moveItemToSection,
  renameSection,
  reorderPages,
  reorderSections,
  resizeItemLayout,
  snapshotsEqual,
  sortPages,
  toggleItemPin,
  togglePagePin,
  updateItem,
  updatePage,
  type GridPlacement,
} from "./operations.ts";
import { PageForm } from "./page-form.tsx";
import { SectionGrid, type BuilderMode } from "./section-grid.tsx";
import {
  SPEC_VERSION,
  type BuilderRegistryCatalog,
  type DashboardSnapshot,
  type ItemLayout,
  type ItemSpec,
  type PageId,
  type PageSpec,
  type SectionId,
} from "./spec.ts";
import { validateDashboardSnapshot, type ValidationIssue } from "./validation.ts";
import styles from "./builder.module.css";

export type DashboardBuilderProps = {
  readonly projectId: string;
  readonly projectLabel?: string;
  readonly project?: { readonly org: string; readonly slug: string } | undefined;
  readonly adapter: DashboardBuilderAdapter;
  readonly initialMode?: BuilderMode;
  readonly initialPageId?: string | undefined;
  readonly resolveItemData?: ItemDataResolver | undefined;
  readonly now?: (() => number) | undefined;
  readonly onSnapshotChange?: (info: {
    readonly snapshot: DashboardSnapshot;
    readonly revision: DashboardRevision | null;
    readonly dirty: boolean;
    readonly mode: BuilderMode;
  }) => void;
};

type LoadState =
  | { readonly kind: "loading" }
  | { readonly kind: "error"; readonly message: string; readonly retryable: boolean }
  | { readonly kind: "ready" };

type SaveBannerState =
  | { readonly kind: "idle" }
  | { readonly kind: "saving" }
  | { readonly kind: "saved"; readonly revision: DashboardRevision }
  | { readonly kind: "validation_error"; readonly message: string; readonly issues: readonly ValidationIssue[] }
  | { readonly kind: "error"; readonly message: string; readonly retryable: boolean }
  | {
      readonly kind: "stale_revision";
      readonly currentRevision: DashboardRevision | null;
      readonly serverDocument?: DashboardDocument;
      readonly message: string;
    };

type PageDialogState =
  | { readonly open: false }
  | { readonly open: true; readonly mode: "create" }
  | { readonly open: true; readonly mode: "edit"; readonly pageId: PageId };

type ItemDialogState =
  | { readonly open: false }
  | { readonly open: true; readonly mode: "create"; readonly sectionId: SectionId }
  | { readonly open: true; readonly mode: "edit"; readonly sectionId: SectionId; readonly itemId: ItemId };

const EMPTY_CATALOG: BuilderRegistryCatalog = {
  events: [],
  entities: [{ ref: "actor", label: "Actor" }],
  alertRules: [],
};

const EMPTY_SNAPSHOT: DashboardSnapshot = {
  spec_version: SPEC_VERSION,
  pages: [],
  items: [],
};

function catalogToControlSuggestions(catalog: BuilderRegistryCatalog): ControlSuggestions {
  const fields: Record<FieldId, readonly (string | number | boolean)[]> = {};
  for (const ev of catalog.events) {
    if (ev.retired) continue;
    for (const f of ev.fields) {
      if (!f.retired && f.sampleValues && f.sampleValues.length > 0) {
        fields[f.id] = f.sampleValues;
      }
    }
  }
  return {
    ...(catalog.scopeSuggestions ? { scope: catalog.scopeSuggestions } : {}),
    fields,
  };
}

function buildFallbackInspectItem(
  item: ItemSpec,
  effectiveQuery: QueryIr | null,
  fetchedAt: string,
): InspectItem {
  let query: InspectQuerySource;
  if (item.primitive === "alert_list") {
    query = {
      kind: "alert_rules",
      rules: item.config.rules ?? [],
      states: item.config.states ?? ["firing", "acknowledged"],
    };
  } else if (item.primitive === "note") {
    const bindings: Record<string, { readonly query: Readonly<Record<string, unknown>>; readonly measure?: string; readonly format?: string }> = {};
    if (item.config.bindings) {
      for (const [key, binding] of Object.entries(item.config.bindings)) {
        bindings[key] = {
          query: binding.query as unknown as Readonly<Record<string, unknown>>,
          ...(binding.measure ? { measure: binding.measure } : {}),
          ...(binding.format ? { format: binding.format } : {}),
        };
      }
    }
    query = { kind: "bindings", bindings };
  } else {
    query = {
      kind: "ir",
      ir: (effectiveQuery ?? item.query) as unknown as Readonly<Record<string, unknown>>,
    };
  }
  return {
    id: item.id,
    title: item.title,
    ...(item.description ? { description: item.description } : {}),
    primitive: item.primitive,
    query,
    compiledSql: "-- Compiled SQL is supplied by the query execution API when connected.",
    sampleRows: [],
    ownership: item.ownership,
    ...(item.provenance ? { provenance: item.provenance } : {}),
    freshness: {
      fetchedAt,
      cacheState: "fresh",
    },
    ...(item.link ? { link: item.link } : {}),
  };
}

function ActivePageCanvas(props: {
  readonly page: PageSpec;
  readonly mode: BuilderMode;
  readonly itemsById: ReadonlyMap<ItemId, ItemSpec>;
  readonly catalog: BuilderRegistryCatalog;
  readonly resolveItemData?: ItemDataResolver | undefined;
  readonly project?: { readonly org: string; readonly slug: string } | undefined;
  readonly now?: (() => number) | undefined;
  readonly onRenameSection: (sectionId: SectionId, title: string) => void;
  readonly onReorderSection: (sectionId: SectionId, direction: -1 | 1) => void;
  readonly onDeleteSection: (sectionId: SectionId) => void;
  readonly onAddSection: (title: string) => void;
  readonly onOpenAddItem: (sectionId: SectionId) => void;
  readonly onOpenEditItem: (sectionId: SectionId, item: ItemSpec) => void;
  readonly onInspectItem: (inspect: InspectItem, trigger: HTMLElement | null) => void;
  readonly onToggleItemPin: (itemId: ItemId) => void;
  readonly onDuplicateItem: (sectionId: SectionId, itemId: ItemId) => void;
  readonly onDeleteItem: (itemId: ItemId) => void;
  readonly onMoveItemToSection: (itemId: ItemId, targetSectionId: SectionId) => void;
  readonly onMoveItemOrder: (sectionId: SectionId, itemId: ItemId, direction: -1 | 1) => void;
  readonly onResizeItem: (itemId: ItemId, layout: ItemLayout) => void;
  readonly onGridCommit: (sectionId: SectionId, placements: readonly GridPlacement[]) => void;
  readonly onAnnounce: (message: string) => void;
}) {
  const [editingSectionId, setEditingSectionId] = createSignal<SectionId | null>(null);
  const [sectionDraftTitle, setSectionDraftTitle] = createSignal("");
  const [addingSection, setAddingSection] = createSignal(false);
  const [newSectionTitle, setNewSectionTitle] = createSignal("");

  const suggestions = createMemo(() => catalogToControlSuggestions(props.catalog));
  const controlsStore = createPageControls({
    spec: () => props.page.filter_bar,
    suggestions,
  });

  function effectiveQueryForItem(item: ItemSpec): QueryIr | null {
    if (item.primitive === "alert_list" || item.primitive === "note") return null;
    return applyControlsToQuery(item.query, controlsStore.state(), {
      spec: props.page.filter_bar,
      itemId: item.id,
    });
  }

  function resolveDataForItem(item: ItemSpec): ResolvedItemRenderData {
    const effective = effectiveQueryForItem(item);
    if (!props.resolveItemData) return {};
    return props.resolveItemData({
      item,
      effectiveQuery: effective,
      controlState: controlsStore.state(),
      activeFilterSummary: controlsStore.activeFilterSummary(),
    });
  }

  function handleInspect(item: ItemSpec, trigger: HTMLElement | null) {
    const data = resolveDataForItem(item);
    const effective = effectiveQueryForItem(item);
    const nowIso = new Date(props.now ? props.now() : Date.now()).toISOString();
    const inspectItem = data.inspect ?? buildFallbackInspectItem(item, effective, nowIso);
    props.onInspectItem(
      {
        ...inspectItem,
        ownership: item.ownership,
      },
      trigger,
    );
  }

  function submitSectionRename(sectionId: SectionId) {
    const trimmed = sectionDraftTitle().trim();
    if (trimmed) {
      props.onRenameSection(sectionId, trimmed);
      props.onAnnounce(`Renamed section to ${trimmed}.`);
    }
    setEditingSectionId(null);
  }

  function submitNewSection(event: SubmitEvent) {
    event.preventDefault();
    const trimmed = newSectionTitle().trim();
    if (!trimmed) return;
    props.onAddSection(trimmed);
    props.onAnnounce(`Added section ${trimmed}.`);
    setNewSectionTitle("");
    setAddingSection(false);
  }

  return (
    <PageControlsProvider store={controlsStore}>
      <div class={styles.pageCanvas} data-active-page={props.page.id}>
        <Show when={props.page.filter_bar.controls.length > 0}>
          <FilterBar
            label={`${props.page.title} filters`}
            {...(props.now ? { now: props.now } : {})}
          />
        </Show>

        <div class={styles.sectionList}>
          <For each={props.page.sections}>
            {(section, index) => {
              const sectionItems = createMemo(() =>
                section.items
                  .map((id) => props.itemsById.get(id))
                  .filter((item): item is ItemSpec => item !== undefined),
              );

              return (
                <section
                  class={styles.sectionBlock}
                  aria-label={section.title}
                  data-section-id={section.id}
                >
                  <header class={styles.sectionHeader}>
                    <Show
                      when={editingSectionId() === section.id}
                      fallback={
                        <div class={styles.sectionTitleGroup}>
                          <h2 class={styles.sectionTitle}>{section.title}</h2>
                          <span class={styles.sectionCount}>
                            {sectionItems().length} {sectionItems().length === 1 ? "item" : "items"}
                          </span>
                        </div>
                      }
                    >
                      <form
                        class={styles.inlineForm}
                        onSubmit={(e) => {
                          e.preventDefault();
                          submitSectionRename(section.id);
                        }}
                      >
                        <label class="sr-only" for={`rename-${section.id}`}>
                          Section title
                        </label>
                        <input
                          id={`rename-${section.id}`}
                          class={styles.textInput}
                          type="text"
                          value={sectionDraftTitle()}
                          onInput={(e) => setSectionDraftTitle(e.currentTarget.value)}
                        />
                        <Button size="sm" variant="primary" type="submit">
                          <Icon svg={checkIcon} />
                          <span>Save</span>
                        </Button>
                        <Button
                          size="sm"
                          variant="ghost"
                          onClick={() => setEditingSectionId(null)}
                        >
                          Cancel
                        </Button>
                      </form>
                    </Show>

                    <Show when={props.mode === "edit"}>
                      <div class={styles.sectionActions}>
                        <Button
                          size="sm"
                          variant="secondary"
                          onClick={() => props.onOpenAddItem(section.id)}
                        >
                          <Icon svg={plusIcon} />
                          <span>Add item</span>
                        </Button>
                        <Button
                          size="sm"
                          variant="ghost"
                          aria-label={`Rename section ${section.title}`}
                          onClick={() => {
                            setEditingSectionId(section.id);
                            setSectionDraftTitle(section.title);
                          }}
                        >
                          <Icon svg={pencilIcon} />
                          <span>Rename</span>
                        </Button>
                        <button
                          type="button"
                          class={styles.iconAction}
                          aria-label={`Move section ${section.title} up`}
                          disabled={index() === 0}
                          onClick={() => {
                            props.onReorderSection(section.id, -1);
                            props.onAnnounce(`Moved section ${section.title} up.`);
                          }}
                        >
                          <Icon svg={arrowUpIcon} />
                        </button>
                        <button
                          type="button"
                          class={styles.iconAction}
                          aria-label={`Move section ${section.title} down`}
                          disabled={index() >= props.page.sections.length - 1}
                          onClick={() => {
                            props.onReorderSection(section.id, 1);
                            props.onAnnounce(`Moved section ${section.title} down.`);
                          }}
                        >
                          <Icon svg={arrowDownIcon} />
                        </button>
                        <button
                          type="button"
                          class={[styles.iconAction, styles.iconActionDanger]}
                          aria-label={`Delete section ${section.title}`}
                          onClick={() => {
                            props.onDeleteSection(section.id);
                            props.onAnnounce(`Deleted section ${section.title}.`);
                          }}
                        >
                          <Icon svg={trashIcon} />
                        </button>
                      </div>
                    </Show>
                  </header>

                  <Show
                    when={sectionItems().length > 0}
                    fallback={
                      <div class={styles.emptySection}>
                        <p class={styles.emptySectionText}>No items in this section yet.</p>
                        <Show when={props.mode === "edit"}>
                          <Button
                            size="sm"
                            variant="secondary"
                            onClick={() => props.onOpenAddItem(section.id)}
                          >
                            <Icon svg={plusIcon} />
                            <span>Add item to {section.title}</span>
                          </Button>
                        </Show>
                      </div>
                    }
                  >
                    <SectionGrid
                      mode={props.mode}
                      section={section}
                      allSections={props.page.sections}
                      items={sectionItems()}
                      catalog={props.catalog}
                      activeFilterSummary={controlsStore.activeFilterSummary()}
                      resolveData={resolveDataForItem}
                      project={props.project}
                      now={props.now}
                      onInspectItem={handleInspect}
                      onToggleItemPin={props.onToggleItemPin}
                      onEditItem={(item) => props.onOpenEditItem(section.id, item)}
                      onDuplicateItem={props.onDuplicateItem}
                      onDeleteItem={props.onDeleteItem}
                      onMoveItemToSection={props.onMoveItemToSection}
                      onMoveItemOrder={props.onMoveItemOrder}
                      onResizeItem={props.onResizeItem}
                      onGridCommit={props.onGridCommit}
                      onAnnounce={props.onAnnounce}
                    />
                  </Show>
                </section>
              );
            }}
          </For>
        </div>

        <Show when={props.mode === "edit"}>
          <div class={styles.addSectionArea}>
            <Show
              when={addingSection()}
              fallback={
                <Button
                  size="sm"
                  variant="secondary"
                  onClick={() => {
                    setAddingSection(true);
                    setNewSectionTitle("");
                  }}
                >
                  <Icon svg={plusIcon} />
                  <span>Add section</span>
                </Button>
              }
            >
              <form class={styles.inlineForm} onSubmit={submitNewSection}>
                <label class={styles.formLabel} for="builder-new-section-title">
                  New section title
                </label>
                <input
                  id="builder-new-section-title"
                  class={styles.textInput}
                  type="text"
                  placeholder="e.g. Breakdown by plan"
                  value={newSectionTitle()}
                  onInput={(e) => setNewSectionTitle(e.currentTarget.value)}
                  required
                />
                <Button size="sm" variant="primary" type="submit">
                  Add section
                </Button>
                <Button size="sm" variant="ghost" onClick={() => setAddingSection(false)}>
                  Cancel
                </Button>
              </form>
            </Show>
          </div>
        </Show>
      </div>
    </PageControlsProvider>
  );
}

export function DashboardBuilder(props: DashboardBuilderProps) {
  const [loadState, setLoadState] = createSignal<LoadState>({ kind: "loading" });
  const [saveBanner, setSaveBanner] = createSignal<SaveBannerState>({ kind: "idle" });
  const [mode, setMode] = createSignal<BuilderMode>(props.initialMode ?? "view");

  const [baseRevision, setBaseRevision] = createSignal<DashboardRevision | null>(null);
  const [baseSnapshot, setBaseSnapshot] = createSignal<DashboardSnapshot>(EMPTY_SNAPSHOT);
  const [draftSnapshot, setDraftSnapshot] = createSignal<DashboardSnapshot>(EMPTY_SNAPSHOT);
  const [catalog, setCatalog] = createSignal<BuilderRegistryCatalog>(EMPTY_CATALOG);
  const [activePageId, setActivePageId] = createSignal<PageId | null>(null);

  const [pageDialog, setPageDialog] = createSignal<PageDialogState>({ open: false });
  const [itemDialog, setItemDialog] = createSignal<ItemDialogState>({ open: false });
  const [inspectState, setInspectState] = createSignal<{
    readonly item: InspectItem | null;
    readonly trigger: HTMLElement | null;
  }>({ item: null, trigger: null });
  const [announcement, setAnnouncement] = createSignal("");

  let loadCounter = 0;
  let activeLoadController: AbortController | null = null;
  let activeSaveController: AbortController | null = null;

  onCleanup(() => {
    activeLoadController?.abort();
    activeSaveController?.abort();
  });

  const sortedPages = createMemo(() => sortPages(draftSnapshot().pages));
  const itemsById = createMemo(() => indexItemsById(draftSnapshot().items));
  const existingPageIds = createMemo(() => new Set<string>(draftSnapshot().pages.map((p) => p.id)));
  const existingItemIds = createMemo(() => new Set<string>(draftSnapshot().items.map((i) => i.id)));

  const activePage = createMemo<PageSpec | null>(() => {
    const pages = sortedPages();
    if (pages.length === 0) return null;
    const chosen = activePageId();
    return pages.find((p) => p.id === chosen) ?? pages[0]!;
  });

  const isDirty = createMemo(() => !snapshotsEqual(baseSnapshot(), draftSnapshot()));

  function announce(message: string) {
    // Clear then set so repeated announcements still trigger polite live regions.
    setAnnouncement("");
    queueMicrotask(() => setAnnouncement(message));
  }

  function applyLoadedDocument(doc: DashboardDocument) {
    setBaseRevision(doc.revision);
    setBaseSnapshot(doc.snapshot);
    setDraftSnapshot(structuredClone(doc.snapshot));
    setCatalog(doc.catalog);
    const ordered = sortPages(doc.snapshot.pages);
    setActivePageId((current) =>
      ordered.find((page) => page.id === (current ?? props.initialPageId))?.id ?? ordered[0]?.id ?? null,
    );
    setSaveBanner({ kind: "idle" });
    setLoadState({ kind: "ready" });
  }

  async function loadDashboard() {
    activeLoadController?.abort();
    const controller = new AbortController();
    activeLoadController = controller;
    const seq = ++loadCounter;
    setLoadState({ kind: "loading" });

    try {
      const raw = await props.adapter.load(props.projectId, controller.signal);
      if (seq !== loadCounter || controller.signal.aborted) return;
      const result = parseLoadDashboardResult(raw);
      if (result.kind === "ok") {
        applyLoadedDocument(result.document);
      } else {
        setLoadState({ kind: "error", message: result.message, retryable: result.retryable });
      }
    } catch (error: unknown) {
      if (seq !== loadCounter || controller.signal.aborted) return;
      const message = error instanceof Error ? error.message : "Could not load dashboard.";
      setLoadState({ kind: "error", message, retryable: true });
    }
  }

  createEffect(
    () => ({ projectId: props.projectId, adapter: props.adapter }),
    () => {
      void loadDashboard();
    },
  );

  createEffect(
    () => ({
      snapshot: draftSnapshot(),
      revision: baseRevision(),
      dirty: isDirty(),
      mode: mode(),
      ready: loadState().kind === "ready",
    }),
    ({ snapshot, revision, dirty, mode: currentMode, ready }) => {
      if (!ready) return;
      props.onSnapshotChange?.({ snapshot, revision, dirty, mode: currentMode });
    },
  );

  function mutateDraft(updater: (current: DashboardSnapshot) => DashboardSnapshot) {
    setDraftSnapshot((prev) => updater(prev));
    if (saveBanner().kind === "saved" || saveBanner().kind === "validation_error" || saveBanner().kind === "error") {
      setSaveBanner({ kind: "idle" });
    }
  }

  async function persistDashboard(expectedRevisionOverride?: DashboardRevision | null) {
    if (saveBanner().kind === "saving") return;
    const currentDraft = draftSnapshot();
    const checked = validateDashboardSnapshot(currentDraft, catalog());
    if (!checked.ok) {
      setSaveBanner({
        kind: "validation_error",
        message: "Resolve validation issues before saving.",
        issues: checked.issues,
      });
      announce("Save blocked by validation errors.");
      return;
    }

    activeSaveController?.abort();
    const controller = new AbortController();
    activeSaveController = controller;
    setSaveBanner({ kind: "saving" });

    const expected = expectedRevisionOverride !== undefined ? expectedRevisionOverride : baseRevision();
    const { changes, summary } = diffDashboardChanges(baseSnapshot(), checked.value);

    try {
      const raw = await props.adapter.save(
        {
          projectId: props.projectId,
          expectedRevision: expected,
          snapshot: checked.value,
          summary,
          changes,
        },
        controller.signal,
      );
      if (controller.signal.aborted) return;
      const result = parseSaveDashboardResult(raw);

      switch (result.kind) {
        case "saved": {
          setBaseRevision(result.document.revision);
          setBaseSnapshot(result.document.snapshot);
          // A form can change the draft while the earlier snapshot is being saved.
          if (draftSnapshot() === currentDraft) {
            setDraftSnapshot(structuredClone(result.document.snapshot));
          }
          setCatalog(result.document.catalog);
          setSaveBanner({ kind: "saved", revision: result.document.revision });
          announce(`Saved dashboard revision ${result.document.revision}.`);
          break;
        }
        case "stale_revision": {
          setSaveBanner({
            kind: "stale_revision",
            currentRevision: result.currentRevision,
            ...(result.serverDocument ? { serverDocument: result.serverDocument } : {}),
            message: result.message,
          });
          announce("Save conflict. The dashboard changed on the server.");
          break;
        }
        case "validation_error": {
          setSaveBanner({
            kind: "validation_error",
            message: result.message,
            issues: result.issues,
          });
          announce("Save rejected by server validation.");
          break;
        }
        case "error": {
          setSaveBanner({
            kind: "error",
            message: result.message,
            retryable: result.retryable,
          });
          announce(`Save failed: ${result.message}`);
          break;
        }
      }
    } catch (error: unknown) {
      if (controller.signal.aborted) return;
      const message = error instanceof Error ? error.message : "Could not save dashboard.";
      setSaveBanner({ kind: "error", message, retryable: true });
      announce(`Save failed: ${message}`);
    }
  }

  async function handleReloadLatest() {
    const banner = saveBanner();
    if (banner.kind === "stale_revision" && banner.serverDocument) {
      applyLoadedDocument(banner.serverDocument);
      announce("Reloaded latest dashboard.");
      return;
    }
    await loadDashboard();
    announce("Reloaded latest dashboard.");
  }

  function handleDiscardChanges() {
    setDraftSnapshot(structuredClone(baseSnapshot()));
    const ordered = sortPages(baseSnapshot().pages);
    setActivePageId((current) =>
      current && ordered.some((p) => p.id === current) ? current : (ordered[0]?.id ?? null),
    );
    setSaveBanner({ kind: "idle" });
    announce("Discarded unsaved dashboard changes.");
  }

  function handleSavePageForm(page: PageSpec) {
    const dlg = pageDialog();
    if (!dlg.open) return;
    if (dlg.mode === "create") {
      mutateDraft((curr) => addPage(curr, page));
      setActivePageId(page.id);
      setMode("edit");
      announce(`Created page ${page.title}.`);
    } else {
      mutateDraft((curr) => updatePage(curr, dlg.pageId, () => page));
      announce(`Updated page ${page.title}.`);
    }
    setPageDialog({ open: false });
  }

  function handleSaveItemForm(item: ItemSpec) {
    const dlg = itemDialog();
    const page = activePage();
    if (!dlg.open || !page) return;
    if (dlg.mode === "create") {
      mutateDraft((curr) => addItemToSection(curr, page.id, dlg.sectionId, item));
      announce(`Added ${item.title}.`);
    } else {
      mutateDraft((curr) => updateItem(curr, dlg.itemId, item));
      announce(`Updated ${item.title}.`);
    }
    setItemDialog({ open: false });
  }

  const editingPage = createMemo(() => {
    const dlg = pageDialog();
    if (!dlg.open || dlg.mode !== "edit") return null;
    return draftSnapshot().pages.find((p) => p.id === dlg.pageId) ?? null;
  });

  const editingItem = createMemo(() => {
    const dlg = itemDialog();
    if (!dlg.open || dlg.mode !== "edit") return null;
    return draftSnapshot().items.find((i) => i.id === dlg.itemId) ?? null;
  });

  const itemDialogSectionTitle = createMemo(() => {
    const dlg = itemDialog();
    const page = activePage();
    if (!dlg.open || !page) return "Section";
    return page.sections.find((s) => s.id === dlg.sectionId)?.title ?? "Section";
  });

  return (
    <div class={styles.builder} data-builder-mode={mode()} data-builder-status={loadState().kind}>
      <div class="sr-only" role="status" aria-live="polite" data-builder-announcer="true">
        {announcement()}
      </div>

      <header class={styles.topBar}>
        <div class={styles.topBarLead}>
          <h1 class={styles.builderHeading}>{props.projectLabel ?? "Dashboards"}</h1>
          <Show when={loadState().kind === "ready"}>
            <span class={styles.revisionBadge} data-revision-badge="true">
              {baseRevision() === null ? "Unpublished" : `Rev ${baseRevision()}`}
            </span>
          </Show>
          <Show when={isDirty()}>
            <span class={styles.dirtyBadge} data-dirty-badge="true">
              Unsaved changes
            </span>
          </Show>
        </div>

        <Show when={loadState().kind === "ready"}>
          <div class={styles.topBarActions}>
            <Button
              size="sm"
              variant={mode() === "edit" ? "secondary" : "primary"}
              aria-pressed={mode() === "edit" ? "true" : "false"}
              onClick={() => {
                const next: BuilderMode = mode() === "edit" ? "view" : "edit";
                setMode(next);
                announce(next === "edit" ? "Entered edit mode." : "Switched to view mode.");
              }}
            >
              <Icon svg={mode() === "edit" ? checkIcon : pencilIcon} />
              <span>{mode() === "edit" ? "Done editing" : "Edit dashboard"}</span>
            </Button>

            <Show when={isDirty()}>
              <Button size="sm" variant="ghost" disabled={saveBanner().kind === "saving"} onClick={handleDiscardChanges}>
                Discard
              </Button>
            </Show>

            <Button
              size="sm"
              variant="primary"
              disabled={!isDirty() || saveBanner().kind === "saving"}
              onClick={() => void persistDashboard()}
            >
              <Show when={saveBanner().kind === "saving"} fallback={<Icon svg={saveIcon} />}>
                <Spinner />
              </Show>
              <span>{saveBanner().kind === "saving" ? "Saving…" : "Save revision"}</span>
            </Button>
          </div>
        </Show>
      </header>

      <Show when={saveBanner().kind === "saved"}>
        <div class={styles.savedToast} role="status" data-save-status="saved">
          <Icon svg={checkIcon} />
          <span>
            Saved revision {(saveBanner() as Extract<SaveBannerState, { kind: "saved" }>).revision}.
          </span>
        </div>
      </Show>

      <Show when={saveBanner().kind === "validation_error"}>
        {(() => {
          const err = saveBanner() as Extract<SaveBannerState, { kind: "validation_error" }>;
          return (
            <Notice tone="danger" title={err.message}>
              <Show when={err.issues.length > 0}>
                <ul class={styles.issueList}>
                  <For each={err.issues}>
                    {(issue) => (
                      <li>
                        <code>{issue.path}</code>: {issue.message}
                      </li>
                    )}
                  </For>
                </ul>
              </Show>
            </Notice>
          );
        })()}
      </Show>

      <Show when={saveBanner().kind === "error"}>
        {(() => {
          const err = saveBanner() as Extract<SaveBannerState, { kind: "error" }>;
          return (
            <Notice tone="danger" title="Could not save dashboard">
              <p>{err.message}</p>
              <Show when={err.retryable}>
                <div class={styles.noticeActions}>
                  <Button size="sm" variant="secondary" onClick={() => void persistDashboard()}>
                    <Icon svg={refreshIcon} />
                    <span>Retry save</span>
                  </Button>
                </div>
              </Show>
            </Notice>
          );
        })()}
      </Show>

      <Show when={saveBanner().kind === "stale_revision"}>
        {(() => {
          const conflict = saveBanner() as Extract<SaveBannerState, { kind: "stale_revision" }>;
          return (
            <Notice
              tone="danger"
              title={conflict.currentRevision ? `Revision conflict (server is at revision ${conflict.currentRevision})` : "Revision conflict"}
            >
              <p>{conflict.message}</p>
              <div class={styles.noticeActions}>
                <Button size="sm" variant="primary" onClick={() => void handleReloadLatest()}>
                  <Icon svg={refreshIcon} />
                  <span>{conflict.currentRevision ? `Reload latest (Rev ${conflict.currentRevision})` : "Reload latest"}</span>
                </Button>
                <Button
                  size="sm"
                  variant="secondary"
                  onClick={() => void persistDashboard(conflict.currentRevision)}
                >
                  {conflict.currentRevision ? `Save my changes over Rev ${conflict.currentRevision}` : "Save my changes"}
                </Button>
              </div>
            </Notice>
          );
        })()}
      </Show>

      <Show when={loadState().kind === "loading"}>
        <div class={styles.loadingState} role="status" aria-busy="true">
          <Spinner />
          <span>Loading dashboard specification…</span>
        </div>
      </Show>

      <Show when={loadState().kind === "error"}>
        {(() => {
          const err = loadState() as Extract<LoadState, { kind: "error" }>;
          return (
            <Notice tone="danger" title="Could not load dashboard">
              <p>{err.message}</p>
              <Show when={err.retryable}>
                <div class={styles.noticeActions}>
                  <Button size="sm" variant="secondary" onClick={() => void loadDashboard()}>
                    <Icon svg={refreshIcon} />
                    <span>Retry</span>
                  </Button>
                </div>
              </Show>
            </Notice>
          );
        })()}
      </Show>

      <Show when={loadState().kind === "ready"}>
        <Show
          when={sortedPages().length > 0}
          fallback={
            <section class={styles.emptyDashboard} aria-label="Empty dashboard">
              <h2 class={styles.emptyTitle}>This dashboard starts with zero pages</h2>
              <p class={styles.emptyBody}>
                Build a page by hand with sections, closed display primitives, and 12-column grid layout.
              </p>
              <Button
                variant="primary"
                onClick={() => setPageDialog({ open: true, mode: "create" })}
              >
                <Icon svg={plusIcon} />
                <span>Create first page</span>
              </Button>
            </section>
          }
        >
          <nav class={styles.pageNav} aria-label="Dashboard pages">
            <div class={styles.pageTabs} role="tablist" aria-label="Pages">
              <For each={sortedPages()}>
                {(page) => {
                  const selected = () => activePage()?.id === page.id;
                  return (
                    <button
                      type="button"
                      role="tab"
                      aria-selected={selected() ? "true" : "false"}
                      class={[styles.pageTab, selected() && styles.pageTabActive]}
                      data-page-tab={page.id}
                      onClick={() => setActivePageId(page.id)}
                    >
                      <span>{page.title}</span>
                      <Show when={page.ownership.pinned}>
                        <span class={styles.tabPinDot} title="Pinned page" aria-label="Pinned">
                          <Icon svg={pinIcon} />
                        </span>
                      </Show>
                    </button>
                  );
                }}
              </For>
            </div>

            <div class={styles.pageNavActions}>
              <Button
                size="sm"
                variant="secondary"
                onClick={() => setPageDialog({ open: true, mode: "create" })}
              >
                <Icon svg={plusIcon} />
                <span>New page</span>
              </Button>
            </div>
          </nav>

          <Show when={activePage()}>
            {(page) => {
              const pageIndex = () => sortedPages().findIndex((p) => p.id === page().id);
              return (
                <>
                  <div class={styles.pageActionBar}>
                    <div class={styles.pageMeta}>
                      <span class={styles.pageMetaTitle}>{page().title}</span>
                      <Show when={page().ownership.pinned}>
                        <span class={styles.pinnedTag} data-page-pinned={page().id}>
                          Pinned page
                        </span>
                      </Show>
                    </div>

                    <div class={styles.pageMetaActions}>
                      <button
                        type="button"
                        class={[styles.iconAction, page().ownership.pinned && styles.iconActionActive]}
                        aria-pressed={page().ownership.pinned ? "true" : "false"}
                        aria-label={`Pin page ${page().title}`}
                        onClick={() => {
                          const wasPinned = page().ownership.pinned;
                          mutateDraft((curr) => togglePagePin(curr, page().id));
                          announce(wasPinned ? `Unpinned page ${page().title}.` : `Pinned page ${page().title}.`);
                        }}
                      >
                        <Icon svg={pinIcon} />
                        <span>Pin page</span>
                      </button>

                      <Show when={mode() === "edit"}>
                        <Button
                          size="sm"
                          variant="ghost"
                          onClick={() => setPageDialog({ open: true, mode: "edit", pageId: page().id })}
                        >
                          <Icon svg={pencilIcon} />
                          <span>Page settings</span>
                        </Button>
                        <button
                          type="button"
                          class={styles.iconAction}
                          aria-label={`Move page ${page().title} left`}
                          disabled={pageIndex() <= 0}
                          onClick={() => {
                            mutateDraft((curr) => reorderPages(curr, page().id, -1));
                            announce(`Moved page ${page().title} left.`);
                          }}
                        >
                          <Icon svg={arrowLeftIcon} />
                        </button>
                        <button
                          type="button"
                          class={styles.iconAction}
                          aria-label={`Move page ${page().title} right`}
                          disabled={pageIndex() >= sortedPages().length - 1}
                          onClick={() => {
                            mutateDraft((curr) => reorderPages(curr, page().id, 1));
                            announce(`Moved page ${page().title} right.`);
                          }}
                        >
                          <Icon svg={arrowRightIcon} />
                        </button>
                        <button
                          type="button"
                          class={[styles.iconAction, styles.iconActionDanger]}
                          aria-label={`Delete page ${page().title}`}
                          onClick={() => {
                            const id = page().id;
                            const name = page().title;
                            mutateDraft((curr) => deletePage(curr, id));
                            announce(`Deleted page ${name}.`);
                          }}
                        >
                          <Icon svg={trashIcon} />
                        </button>
                      </Show>
                    </div>
                  </div>

                  <ActivePageCanvas
                    page={page()}
                    mode={mode()}
                    itemsById={itemsById()}
                    catalog={catalog()}
                    resolveItemData={props.resolveItemData}
                    project={props.project}
                    now={props.now}
                    onRenameSection={(sectionId, title) =>
                      mutateDraft((curr) => renameSection(curr, page().id, sectionId, title))
                    }
                    onReorderSection={(sectionId, dir) =>
                      mutateDraft((curr) => reorderSections(curr, page().id, sectionId, dir))
                    }
                    onDeleteSection={(sectionId) =>
                      mutateDraft((curr) => deleteSection(curr, page().id, sectionId))
                    }
                    onAddSection={(title) =>
                      mutateDraft((curr) => addSection(curr, page().id, title).snapshot)
                    }
                    onOpenAddItem={(sectionId) =>
                      setItemDialog({ open: true, mode: "create", sectionId })
                    }
                    onOpenEditItem={(sectionId, item) =>
                      setItemDialog({ open: true, mode: "edit", sectionId, itemId: item.id })
                    }
                    onInspectItem={(inspect, trigger) => setInspectState({ item: inspect, trigger })}
                    onToggleItemPin={(itemId) =>
                      mutateDraft((curr) => toggleItemPin(curr, itemId))
                    }
                    onDuplicateItem={(sectionId, itemId) => {
                      mutateDraft((curr) => duplicateItem(curr, page().id, sectionId, itemId).snapshot);
                      announce("Duplicated item.");
                    }}
                    onDeleteItem={(itemId) => {
                      const target = itemsById().get(itemId);
                      mutateDraft((curr) => deleteItem(curr, itemId));
                      announce(`Deleted ${target?.title ?? "item"}.`);
                    }}
                    onMoveItemToSection={(itemId, targetSectionId) =>
                      mutateDraft((curr) => moveItemToSection(curr, page().id, itemId, targetSectionId))
                    }
                    onMoveItemOrder={(sectionId, itemId, dir) =>
                      mutateDraft((curr) => moveItemInSection(curr, page().id, sectionId, itemId, dir))
                    }
                    onResizeItem={(itemId, layout: ItemLayout) =>
                      mutateDraft((curr) => resizeItemLayout(curr, itemId, layout))
                    }
                    onGridCommit={(sectionId, placements) => {
                      mutateDraft((curr) =>
                        applySectionGridPlacements(curr, page().id, sectionId, placements),
                      );
                      announce("Updated 12-column grid layout.");
                    }}
                    onAnnounce={announce}
                  />
                </>
              );
            }}
          </Show>
        </Show>
      </Show>

      <PageForm
        open={pageDialog().open}
        mode={pageDialog().open ? (pageDialog() as Extract<PageDialogState, { open: true }>).mode : "create"}
        initialPage={editingPage()}
        nextOrder={sortedPages().length}
        existingPageIds={existingPageIds()}
        catalog={catalog()}
        onSave={handleSavePageForm}
        onCancel={() => setPageDialog({ open: false })}
      />

      <ItemForm
        open={itemDialog().open}
        mode={itemDialog().open ? (itemDialog() as Extract<ItemDialogState, { open: true }>).mode : "create"}
        initialItem={editingItem()}
        sectionTitle={itemDialogSectionTitle()}
        existingItemIds={existingItemIds()}
        pages={sortedPages()}
        catalog={catalog()}
        onSave={handleSaveItemForm}
        onCancel={() => setItemDialog({ open: false })}
      />

      <InspectDrawer
        open={inspectState().item !== null}
        item={inspectState().item}
        returnFocusTo={inspectState().trigger}
        now={props.now ? new Date(props.now()) : undefined}
        onClose={() => setInspectState({ item: null, trigger: null })}
        onPinToggle={(inspected) => {
          const id = inspected.id as ItemId;
          mutateDraft((curr) => toggleItemPin(curr, id));
          const updated = itemsById().get(id);
          if (updated) {
            setInspectState((prev) =>
              prev.item ? { ...prev, item: { ...prev.item, ownership: updated.ownership } } : prev,
            );
          }
        }}
      />
    </div>
  );
}
