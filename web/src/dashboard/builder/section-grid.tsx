import { GridStack, type GridItemHTMLElement } from "gridstack";
import "gridstack/dist/gridstack.css";
import { createEffect, createMemo, For, onCleanup, Show } from "solid-js";
import copyIcon from "lucide-static/icons/copy.svg?raw";
import gripIcon from "lucide-static/icons/grip-vertical.svg?raw";
import infoIcon from "lucide-static/icons/info.svg?raw";
import pencilIcon from "lucide-static/icons/pencil.svg?raw";
import pinIcon from "lucide-static/icons/pin.svg?raw";
import trashIcon from "lucide-static/icons/trash-2.svg?raw";
import type { ItemId } from "../controls/index.ts";
import { formatOriginLabel, PRIMITIVE_LABELS } from "../inspect/index.ts";
import { Button } from "../../ui/button.tsx";
import { Icon } from "../../ui/icon.tsx";
import { ItemRenderer, type ResolvedItemRenderData } from "./item-renderer.tsx";
import { packSectionItems, type GridPlacement } from "./operations.ts";
import {
  MAX_LAYOUT_H,
  MAX_LAYOUT_W,
  MIN_LAYOUT_H,
  MIN_LAYOUT_W,
  type BuilderRegistryCatalog,
  type ItemLayout,
  type ItemSpec,
  type SectionId,
  type SectionSpec,
} from "./spec.ts";
import styles from "./builder.module.css";

export type BuilderMode = "view" | "edit";

export type SectionGridProps = {
  readonly mode: BuilderMode;
  readonly section: SectionSpec;
  readonly allSections: readonly SectionSpec[];
  readonly items: readonly ItemSpec[];
  readonly catalog: BuilderRegistryCatalog;
  readonly activeFilterSummary: string;
  readonly resolveData: (item: ItemSpec) => ResolvedItemRenderData;
  readonly project?: { readonly org: string; readonly slug: string } | undefined;
  readonly now?: (() => number) | undefined;
  readonly onInspectItem?: ((item: ItemSpec, trigger: HTMLElement | null) => void) | undefined;
  readonly onToggleItemPin: (itemId: ItemId) => void;
  readonly onEditItem: (item: ItemSpec) => void;
  readonly onDuplicateItem: (sectionId: SectionId, itemId: ItemId) => void;
  readonly onDeleteItem: (itemId: ItemId) => void;
  readonly onMoveItemToSection: (itemId: ItemId, targetSectionId: SectionId) => void;
  readonly onMoveItemOrder: (sectionId: SectionId, itemId: ItemId, direction: -1 | 1) => void;
  readonly onResizeItem: (itemId: ItemId, layout: ItemLayout) => void;
  readonly onGridCommit: (sectionId: SectionId, placements: readonly GridPlacement[]) => void;
  readonly onAnnounce: (message: string) => void;
};

function ItemCardChrome(props: {
  readonly item: ItemSpec;
  readonly mode: BuilderMode;
  readonly index: number;
  readonly total: number;
  readonly sectionId: SectionId;
  readonly allSections: readonly SectionSpec[];
  readonly onInspect?: ((item: ItemSpec, trigger: HTMLElement | null) => void) | undefined;
  readonly onTogglePin: (itemId: ItemId) => void;
  readonly onEdit: (item: ItemSpec) => void;
  readonly onDuplicate: (sectionId: SectionId, itemId: ItemId) => void;
  readonly onDelete: (itemId: ItemId) => void;
  readonly onMoveToSection: (itemId: ItemId, targetSectionId: SectionId) => void;
  readonly onMoveOrder: (sectionId: SectionId, itemId: ItemId, direction: -1 | 1) => void;
  readonly onResize: (itemId: ItemId, layout: ItemLayout) => void;
  readonly onAnnounce: (message: string) => void;
}) {
  function adjustSize(dw: number, dh: number) {
    const nextW = Math.max(MIN_LAYOUT_W, Math.min(MAX_LAYOUT_W, props.item.layout.w + dw));
    const nextH = Math.max(MIN_LAYOUT_H, Math.min(MAX_LAYOUT_H, props.item.layout.h + dh));
    if (nextW === props.item.layout.w && nextH === props.item.layout.h) {
      props.onAnnounce(
        `${props.item.title} is already at the ${dw !== 0 ? "column width" : "row height"} limit (${nextW} by ${nextH}).`,
      );
      return;
    }
    props.onResize(props.item.id, { w: nextW, h: nextH });
    props.onAnnounce(
      `Resized ${props.item.title} to ${nextW} columns wide by ${nextH} rows tall.`,
    );
  }

  function nudgeOrder(direction: -1 | 1) {
    const target = props.index + direction;
    if (target < 0 || target >= props.total) {
      props.onAnnounce(
        `${props.item.title} is already ${direction < 0 ? "first" : "last"} in this section.`,
      );
      return;
    }
    props.onMoveOrder(props.sectionId, props.item.id, direction);
    props.onAnnounce(`Moved ${props.item.title} to position ${target + 1} of ${props.total}.`);
  }

  function onHandleKeyDown(event: KeyboardEvent) {
    if (props.mode !== "edit") return;
    if (event.shiftKey) {
      if (event.key === "ArrowRight") {
        event.preventDefault();
        adjustSize(1, 0);
      } else if (event.key === "ArrowLeft") {
        event.preventDefault();
        adjustSize(-1, 0);
      } else if (event.key === "ArrowDown") {
        event.preventDefault();
        adjustSize(0, 1);
      } else if (event.key === "ArrowUp") {
        event.preventDefault();
        adjustSize(0, -1);
      }
      return;
    }
    if (event.key === "ArrowLeft" || event.key === "ArrowUp") {
      event.preventDefault();
      nudgeOrder(-1);
    } else if (event.key === "ArrowRight" || event.key === "ArrowDown") {
      event.preventDefault();
      nudgeOrder(1);
    }
  }

  return (
    <header class={styles.itemChrome}>
      <div class={styles.itemChromeLead}>
        <Show when={props.mode === "edit"}>
          <button
            type="button"
            class={styles.dragHandle}
            data-drag-handle="true"
            aria-label={`Move or resize ${props.item.title}. Currently ${props.item.layout.w} columns by ${props.item.layout.h} rows. Use Arrow keys to reorder, Shift plus Arrow keys to resize.`}
            title="Drag to reorder, or focus and use Arrow keys to move and Shift+Arrow keys to resize"
            onKeyDown={onHandleKeyDown}
          >
            <Icon svg={gripIcon} />
          </button>
          <span class={styles.layoutBadge} data-item-layout={props.item.id}>
            {props.item.layout.w}×{props.item.layout.h}
          </span>
        </Show>

        <span class={styles.primitiveTag}>{PRIMITIVE_LABELS[props.item.primitive]}</span>
        <span class={styles.originTag}>{formatOriginLabel(props.item.ownership.origin)}</span>

        <Show when={props.item.ownership.pinned}>
          <span class={styles.pinnedTag} data-pinned-badge={props.item.id}>
            Pinned
          </span>
        </Show>
      </div>

      <div class={styles.itemChromeActions}>
        <button
          type="button"
          class={[styles.iconAction, props.item.ownership.pinned && styles.iconActionActive]}
          aria-pressed={props.item.ownership.pinned ? "true" : "false"}
          aria-label={`Pin ${props.item.title}`}
          title={props.item.ownership.pinned ? "Unpin item" : "Pin item"}
          onClick={() => {
            props.onTogglePin(props.item.id);
            props.onAnnounce(
              props.item.ownership.pinned
                ? `Unpinned ${props.item.title}.`
                : `Pinned ${props.item.title}.`,
            );
          }}
        >
          <Icon svg={pinIcon} />
          <span class={styles.actionText}>Pin</span>
        </button>

        <Show when={props.onInspect}>
          {(inspect) => (
            <button
              type="button"
              class={styles.iconAction}
              aria-label={`Inspect ${props.item.title}`}
              title="Inspect query, SQL, and sample rows"
              onClick={(event) => inspect()(props.item, event.currentTarget)}
            >
              <Icon svg={infoIcon} />
              <span class={styles.actionText}>Inspect</span>
            </button>
          )}
        </Show>

        <Show when={props.mode === "edit"}>
          <div class={styles.layoutControls} role="group" aria-label={`Layout controls for ${props.item.title}`}>
            <button
              type="button"
              class={styles.stepButton}
              aria-label={`Move ${props.item.title} earlier`}
              disabled={props.index === 0}
              onClick={() => nudgeOrder(-1)}
            >
              <span aria-hidden="true">←</span>
            </button>
            <button
              type="button"
              class={styles.stepButton}
              aria-label={`Move ${props.item.title} later`}
              disabled={props.index >= props.total - 1}
              onClick={() => nudgeOrder(1)}
            >
              <span aria-hidden="true">→</span>
            </button>
            <span class={styles.stepLabel} aria-hidden="true">
              W
            </span>
            <button
              type="button"
              class={styles.stepButton}
              aria-label={`Narrow ${props.item.title} width`}
              disabled={props.item.layout.w <= MIN_LAYOUT_W}
              onClick={() => adjustSize(-1, 0)}
            >
              <span aria-hidden="true">−</span>
            </button>
            <button
              type="button"
              class={styles.stepButton}
              aria-label={`Widen ${props.item.title} width`}
              disabled={props.item.layout.w >= MAX_LAYOUT_W}
              onClick={() => adjustSize(1, 0)}
            >
              <span aria-hidden="true">+</span>
            </button>
            <span class={styles.stepLabel} aria-hidden="true">
              H
            </span>
            <button
              type="button"
              class={styles.stepButton}
              aria-label={`Decrease ${props.item.title} height`}
              disabled={props.item.layout.h <= MIN_LAYOUT_H}
              onClick={() => adjustSize(0, -1)}
            >
              <span aria-hidden="true">−</span>
            </button>
            <button
              type="button"
              class={styles.stepButton}
              aria-label={`Increase ${props.item.title} height`}
              disabled={props.item.layout.h >= MAX_LAYOUT_H}
              onClick={() => adjustSize(0, 1)}
            >
              <span aria-hidden="true">+</span>
            </button>
          </div>

          <Show when={props.allSections.length > 1}>
            <select
              class={styles.sectionMoveSelect}
              aria-label={`Move ${props.item.title} to section`}
              value={props.sectionId}
              onChange={(event) => {
                const target = event.currentTarget.value as SectionId;
                if (target !== props.sectionId) {
                  props.onMoveToSection(props.item.id, target);
                  const dest = props.allSections.find((s) => s.id === target);
                  props.onAnnounce(`Moved ${props.item.title} to section ${dest?.title ?? target}.`);
                }
              }}
            >
              <For each={props.allSections}>
                {(section) => <option value={section.id}>{section.title}</option>}
              </For>
            </select>
          </Show>

          <Button
            size="sm"
            variant="ghost"
            aria-label={`Edit ${props.item.title}`}
            onClick={() => props.onEdit(props.item)}
          >
            <Icon svg={pencilIcon} />
            <span>Edit</span>
          </Button>

          <button
            type="button"
            class={styles.iconAction}
            aria-label={`Duplicate ${props.item.title}`}
            title="Duplicate item"
            onClick={() => props.onDuplicate(props.sectionId, props.item.id)}
          >
            <Icon svg={copyIcon} />
          </button>

          <button
            type="button"
            class={[styles.iconAction, styles.iconActionDanger]}
            aria-label={`Delete ${props.item.title}`}
            title="Delete item"
            onClick={() => props.onDelete(props.item.id)}
          >
            <Icon svg={trashIcon} />
          </button>
        </Show>
      </div>
    </header>
  );
}

function EditSectionGridStack(props: SectionGridProps) {
  let gridRoot: HTMLDivElement | undefined;
  let gridInstance: GridStack | null = null;
  let syncingFromProps = false;

  const itemIds = createMemo(() => props.items.map((item) => item.id));
  const itemById = createMemo(() => new Map(props.items.map((item) => [item.id, item])));
  const placements = createMemo(() => packSectionItems(props.items));
  const syncSignature = createMemo(() =>
    placements()
      .map((p) => `${p.id}:${p.x},${p.y},${p.w},${p.h}`)
      .join("|"),
  );

  function collectPlacements(grid: GridStack): GridPlacement[] {
    const out: GridPlacement[] = [];
    for (const node of grid.engine.nodes) {
      if (typeof node.id !== "string") continue;
      if (node.el && !node.el.isConnected) continue;
      out.push({
        id: node.id as ItemId,
        x: Math.max(0, Math.round(node.x ?? 0)),
        y: Math.max(0, Math.round(node.y ?? 0)),
        w: Math.max(MIN_LAYOUT_W, Math.min(MAX_LAYOUT_W, Math.round(node.w ?? 1))),
        h: Math.max(MIN_LAYOUT_H, Math.min(MAX_LAYOUT_H, Math.round(node.h ?? 1))),
      });
    }
    return out;
  }

  function ensureGrid(): GridStack | null {
    if (!gridRoot) return null;
    if (gridInstance) return gridInstance;

    const grid = GridStack.init(
      {
        column: 12,
        mode: "list",
        cellHeight: 96,
        margin: 8,
        animate: false,
        alwaysShowResizeHandle: true,
        draggable: {
          handle: "[data-drag-handle]",
        },
        resizable: {
          handles: "e,se,s",
        },
      },
      gridRoot,
    );
    if (!grid) return null;
    gridInstance = grid;

    const commitFromGrid = () => {
      if (syncingFromProps || !gridInstance) return;
      const next = collectPlacements(gridInstance);
      if (next.length > 0) {
        props.onGridCommit(props.section.id, next);
      }
    };

    grid.on("dragstop", commitFromGrid);
    grid.on("resizestop", commitFromGrid);
    return grid;
  }

  createEffect(
    () => ({ sig: syncSignature(), list: placements() }),
    ({ list }) => {
      const grid = ensureGrid();
      if (!grid || !gridRoot) return;

      syncingFromProps = true;
      try {
        grid.batchUpdate(true);

        const activeIds = new Set<string>(list.map((p) => p.id));

        // Detach removed or disconnected items without letting GridStack delete Solid DOM nodes.
        for (const node of [...grid.engine.nodes]) {
          const id = typeof node.id === "string" ? node.id : null;
          const disconnected = Boolean(node.el && !node.el.isConnected);
          if (!id || !activeIds.has(id) || disconnected) {
            if (node.el) {
              grid.removeWidget(node.el, false, false);
            } else {
              grid.engine.removeNode(node, false);
            }
          }
        }

        // Register any newly mounted DOM nodes and sync programmatic/keyboard placements.
        for (const placement of list) {
          const el = gridRoot.querySelector<GridItemHTMLElement>(
            `:scope > .grid-stack-item[gs-id="${CSS.escape(placement.id)}"]`,
          );
          if (!el) continue;

          if (!el.gridstackNode) {
            grid.makeWidget(el, {
              id: placement.id,
              x: placement.x,
              y: placement.y,
              w: placement.w,
              h: placement.h,
              minW: MIN_LAYOUT_W,
              maxW: MAX_LAYOUT_W,
              minH: MIN_LAYOUT_H,
              maxH: MAX_LAYOUT_H,
            });
          } else {
            const node = el.gridstackNode;
            if (
              node.x !== placement.x ||
              node.y !== placement.y ||
              node.w !== placement.w ||
              node.h !== placement.h
            ) {
              grid.update(el, {
                x: placement.x,
                y: placement.y,
                w: placement.w,
                h: placement.h,
                minW: MIN_LAYOUT_W,
                maxW: MAX_LAYOUT_W,
                minH: MIN_LAYOUT_H,
                maxH: MAX_LAYOUT_H,
              });
            }
          }
        }

        grid.batchUpdate(false);
      } finally {
        syncingFromProps = false;
      }
    },
  );

  onCleanup(() => {
    if (gridInstance) {
      gridInstance.destroy(false);
      gridInstance = null;
    }
  });

  return (
    <div
      ref={gridRoot}
      class={["grid-stack", styles.editGrid]}
      data-layout-mode="edit"
      data-section-grid={props.section.id}
    >
      <For each={itemIds()}>
        {(itemId, index) => {
          const item = createMemo(() => itemById().get(itemId));
          return (
            <div
              class={["grid-stack-item", styles.gridStackItem]}
              gs-id={itemId}
              data-item-id={itemId}
              data-item-primitive={item()?.primitive}
              data-col-span={item()?.layout.w}
              data-row-span={item()?.layout.h}
            >
              <Show when={item()}>
                {(resolved) => (
                  <div class={["grid-stack-item-content", styles.editCardContent]}>
                    <ItemCardChrome
                      item={resolved()}
                      mode="edit"
                      index={index()}
                      total={props.items.length}
                      sectionId={props.section.id}
                      allSections={props.allSections}
                      onInspect={props.onInspectItem}
                      onTogglePin={props.onToggleItemPin}
                      onEdit={props.onEditItem}
                      onDuplicate={props.onDuplicateItem}
                      onDelete={props.onDeleteItem}
                      onMoveToSection={props.onMoveItemToSection}
                      onMoveOrder={props.onMoveItemOrder}
                      onResize={props.onResizeItem}
                      onAnnounce={props.onAnnounce}
                    />
                    <Show when={resolved().description}>
                      {(desc) => <p class={styles.itemDescription}>{desc()}</p>}
                    </Show>
                    <div class={styles.itemBody} tabindex={0}>
                      <ItemRenderer
                        item={resolved()}
                        catalog={props.catalog}
                        data={props.resolveData(resolved())}
                        activeFilterSummary={props.activeFilterSummary}
                        project={props.project}
                        now={props.now}
                      />
                    </div>
                  </div>
                )}
              </Show>
            </div>
          );
        }}
      </For>
    </div>
  );
}

export function SectionGrid(props: SectionGridProps) {
  const itemIds = createMemo(() => props.items.map((item) => item.id));
  const itemById = createMemo(() => new Map(props.items.map((item) => [item.id, item])));

  return (
    <Show
      when={props.mode === "edit"}
      fallback={
        <div
          class={styles.viewGrid}
          data-layout-mode="view"
          data-section-grid={props.section.id}
        >
          <For each={itemIds()}>
            {(itemId, index) => {
              const item = createMemo(() => itemById().get(itemId));
              return (
                <Show when={item()}>
                  {(resolved) => (
                    <div
                      class={styles.viewCard}
                      data-item-id={resolved().id}
                      data-item-primitive={resolved().primitive}
                      data-col-span={resolved().layout.w}
                      data-row-span={resolved().layout.h}
                    >
                      <ItemCardChrome
                        item={resolved()}
                        mode="view"
                        index={index()}
                        total={props.items.length}
                        sectionId={props.section.id}
                        allSections={props.allSections}
                        onInspect={props.onInspectItem}
                        onTogglePin={props.onToggleItemPin}
                        onEdit={props.onEditItem}
                        onDuplicate={props.onDuplicateItem}
                        onDelete={props.onDeleteItem}
                        onMoveToSection={props.onMoveItemToSection}
                        onMoveOrder={props.onMoveItemOrder}
                        onResize={props.onResizeItem}
                        onAnnounce={props.onAnnounce}
                      />
                      <Show when={resolved().description}>
                        {(desc) => <p class={styles.itemDescription}>{desc()}</p>}
                      </Show>
                      <div class={styles.itemBody}>
                        <ItemRenderer
                          item={resolved()}
                          catalog={props.catalog}
                          data={props.resolveData(resolved())}
                          activeFilterSummary={props.activeFilterSummary}
                          project={props.project}
                          now={props.now}
                        />
                      </div>
                    </div>
                  )}
                </Show>
              );
            }}
          </For>
        </div>
      }
    >
      <EditSectionGridStack {...props} />
    </Show>
  );
}
