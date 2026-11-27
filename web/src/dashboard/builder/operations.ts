import {
  canonicalJson,
  type ItemId,
  type PageItemBinding,
} from "../controls/index.ts";
import type { DashboardChangeRecord } from "./adapter.ts";
import {
  GRID_COLUMNS,
  clampLayout,
  createItemId,
  createSectionId,
  type DashboardSnapshot,
  type ItemLayout,
  type ItemSpec,
  type OwnershipSpec,
  type PageId,
  type PageSpec,
  type SectionId,
  type SectionSpec,
} from "./spec.ts";

export type GridPlacement = {
  readonly id: ItemId;
  readonly x: number;
  readonly y: number;
  readonly w: number;
  readonly h: number;
};

export function mergeUserModified(
  ownership: OwnershipSpec,
  paths: readonly string[],
): OwnershipSpec {
  if (ownership.origin === "user" || paths.length === 0) return ownership;
  const set = new Set(ownership.user_modified);
  let changed = false;
  for (const path of paths) {
    if (!set.has(path)) {
      set.add(path);
      changed = true;
    }
  }
  if (!changed) return ownership;
  return {
    ...ownership,
    user_modified: Array.from(set),
  };
}

export function diffItemModifiedPaths(previous: ItemSpec, next: ItemSpec): readonly string[] {
  const paths: string[] = [];
  if (previous.title !== next.title) paths.push("title");
  if ((previous.description ?? "") !== (next.description ?? "")) paths.push("description");
  if (previous.primitive !== next.primitive) paths.push("primitive");
  if (canonicalJson(previous.query ?? null) !== canonicalJson(next.query ?? null)) {
    paths.push("query");
  }
  if (canonicalJson(previous.config) !== canonicalJson(next.config)) {
    paths.push("config");
  }
  if (canonicalJson(previous.link ?? null) !== canonicalJson(next.link ?? null)) {
    paths.push("link");
  }
  if (previous.layout.w !== next.layout.w || previous.layout.h !== next.layout.h) {
    paths.push("layout");
  }
  return paths;
}

export function diffPageModifiedPaths(previous: PageSpec, next: PageSpec): readonly string[] {
  const paths: string[] = [];
  if (previous.title !== next.title) paths.push("title");
  if ((previous.icon ?? "") !== (next.icon ?? "")) paths.push("icon");
  if (canonicalJson(previous.filter_bar) !== canonicalJson(next.filter_bar)) {
    paths.push("filter_bar");
  }
  if (canonicalJson(previous.sections) !== canonicalJson(next.sections)) {
    paths.push("sections");
  }
  return paths;
}

export function normalizePageOrders(pages: readonly PageSpec[]): readonly PageSpec[] {
  return pages.map((page, index) => (page.order === index ? page : { ...page, order: index }));
}

export function sortPages(pages: readonly PageSpec[]): readonly PageSpec[] {
  return [...pages].sort((a, b) => a.order - b.order || a.id.localeCompare(b.id));
}

export function indexItemsById(items: readonly ItemSpec[]): ReadonlyMap<ItemId, ItemSpec> {
  return new Map(items.map((item) => [item.id, item]));
}

export function addPage(snapshot: DashboardSnapshot, page: PageSpec): DashboardSnapshot {
  const pages = normalizePageOrders([...sortPages(snapshot.pages), { ...page, order: snapshot.pages.length }]);
  return { ...snapshot, pages };
}

export function updatePage(
  snapshot: DashboardSnapshot,
  pageId: PageId,
  updater: (page: PageSpec) => PageSpec,
): DashboardSnapshot {
  const pages = snapshot.pages.map((page) => {
    if (page.id !== pageId) return page;
    const updated = updater(page);
    const modified = diffPageModifiedPaths(page, updated);
    return {
      ...updated,
      ownership: mergeUserModified(updated.ownership, modified),
    };
  });
  return { ...snapshot, pages };
}

export function deletePage(snapshot: DashboardSnapshot, pageId: PageId): DashboardSnapshot {
  const target = snapshot.pages.find((p) => p.id === pageId);
  if (!target) return snapshot;
  const removedItemIds = new Set<ItemId>();
  for (const section of target.sections) {
    for (const id of section.items) removedItemIds.add(id);
  }
  const pages = normalizePageOrders(sortPages(snapshot.pages.filter((p) => p.id !== pageId)));
  const items = snapshot.items.filter((item) => !removedItemIds.has(item.id));
  return { ...snapshot, pages, items };
}

export function reorderPages(
  snapshot: DashboardSnapshot,
  pageId: PageId,
  direction: -1 | 1,
): DashboardSnapshot {
  const ordered = [...sortPages(snapshot.pages)];
  const index = ordered.findIndex((p) => p.id === pageId);
  const nextIndex = index + direction;
  if (index < 0 || nextIndex < 0 || nextIndex >= ordered.length) return snapshot;
  const [moved] = ordered.splice(index, 1);
  ordered.splice(nextIndex, 0, moved!);
  return { ...snapshot, pages: normalizePageOrders(ordered) };
}

export function togglePagePin(snapshot: DashboardSnapshot, pageId: PageId): DashboardSnapshot {
  return {
    ...snapshot,
    pages: snapshot.pages.map((page) =>
      page.id !== pageId
        ? page
        : {
            ...page,
            ownership: {
              ...page.ownership,
              pinned: !page.ownership.pinned,
            },
          },
    ),
  };
}

export function addSection(
  snapshot: DashboardSnapshot,
  pageId: PageId,
  title: string,
): { readonly snapshot: DashboardSnapshot; readonly sectionId: SectionId | null } {
  const page = snapshot.pages.find((p) => p.id === pageId);
  if (!page) return { snapshot, sectionId: null };
  const existing = new Set(page.sections.map((s) => s.id));
  const section: SectionSpec = {
    id: createSectionId(existing),
    title: title.trim() || "New section",
    items: [],
  };
  const next = updatePage(snapshot, pageId, (current) => ({
    ...current,
    sections: [...current.sections, section],
  }));
  return { snapshot: next, sectionId: section.id };
}

export function renameSection(
  snapshot: DashboardSnapshot,
  pageId: PageId,
  sectionId: SectionId,
  title: string,
): DashboardSnapshot {
  const trimmed = title.trim();
  if (!trimmed) return snapshot;
  return updatePage(snapshot, pageId, (page) => ({
    ...page,
    sections: page.sections.map((section) =>
      section.id === sectionId ? { ...section, title: trimmed } : section,
    ),
  }));
}

export function reorderSections(
  snapshot: DashboardSnapshot,
  pageId: PageId,
  sectionId: SectionId,
  direction: -1 | 1,
): DashboardSnapshot {
  return updatePage(snapshot, pageId, (page) => {
    const sections = [...page.sections];
    const index = sections.findIndex((s) => s.id === sectionId);
    const nextIndex = index + direction;
    if (index < 0 || nextIndex < 0 || nextIndex >= sections.length) return page;
    const [moved] = sections.splice(index, 1);
    sections.splice(nextIndex, 0, moved!);
    return { ...page, sections };
  });
}

export function deleteSection(
  snapshot: DashboardSnapshot,
  pageId: PageId,
  sectionId: SectionId,
): DashboardSnapshot {
  const page = snapshot.pages.find((p) => p.id === pageId);
  if (!page) return snapshot;
  const target = page.sections.find((s) => s.id === sectionId);
  if (!target) return snapshot;
  const removedItemIds = new Set(target.items);
  const nextPages = updatePage(snapshot, pageId, (current) => ({
    ...current,
    sections: current.sections.filter((s) => s.id !== sectionId),
  }));
  return {
    ...nextPages,
    items: nextPages.items.filter((item) => !removedItemIds.has(item.id)),
  };
}

export function addItemToSection(
  snapshot: DashboardSnapshot,
  pageId: PageId,
  sectionId: SectionId,
  item: ItemSpec,
): DashboardSnapshot {
  const cleanItem: ItemSpec = {
    ...item,
    layout: clampLayout(item.layout),
  };
  const nextWithItem = updatePage(snapshot, pageId, (page) => ({
    ...page,
    sections: page.sections.map((section) =>
      section.id === sectionId
        ? { ...section, items: [...section.items, cleanItem.id] }
        : section,
    ),
  }));
  return {
    ...nextWithItem,
    items: [...nextWithItem.items, cleanItem],
  };
}

export function updateItem(
  snapshot: DashboardSnapshot,
  itemId: ItemId,
  nextItem: ItemSpec,
): DashboardSnapshot {
  const items = snapshot.items.map((item) => {
    if (item.id !== itemId) return item;
    const cleanNext: ItemSpec = {
      ...nextItem,
      id: itemId,
      layout: clampLayout(nextItem.layout),
    };
    const modified = diffItemModifiedPaths(item, cleanNext);
    return {
      ...cleanNext,
      ownership: mergeUserModified(cleanNext.ownership, modified),
    };
  });
  return { ...snapshot, items };
}

export function duplicateItem(
  snapshot: DashboardSnapshot,
  pageId: PageId,
  sectionId: SectionId,
  itemId: ItemId,
): { readonly snapshot: DashboardSnapshot; readonly duplicatedId: ItemId | null } {
  const source = snapshot.items.find((i) => i.id === itemId);
  if (!source) return { snapshot, duplicatedId: null };
  const existingIds = new Set(snapshot.items.map((i) => i.id));
  const newId = createItemId(existingIds);
  const copyTitle = source.title.endsWith(" (copy)") ? source.title : `${source.title} (copy)`;
  const duplicated: ItemSpec = {
    ...structuredClone(source),
    id: newId,
    title: copyTitle.slice(0, 160),
    ownership: {
      origin: "user",
      pinned: false,
      user_modified: [],
    },
    provenance: {
      created_by: "user",
      reason: `Duplicated from ${source.title}.`,
    },
  };
  const next = updatePage(snapshot, pageId, (page) => ({
    ...page,
    sections: page.sections.map((section) => {
      if (section.id !== sectionId) return section;
      const idx = section.items.indexOf(itemId);
      const nextItems = [...section.items];
      nextItems.splice(idx >= 0 ? idx + 1 : nextItems.length, 0, newId);
      return { ...section, items: nextItems };
    }),
  }));
  return {
    snapshot: { ...next, items: [...next.items, duplicated] },
    duplicatedId: newId,
  };
}

export function deleteItem(snapshot: DashboardSnapshot, itemId: ItemId): DashboardSnapshot {
  const pages = snapshot.pages.map((page) => {
    const contains = page.sections.some((section) => section.items.includes(itemId));
    if (!contains) return page;
    const nextSections = page.sections.map((section) => ({
      ...section,
      items: section.items.filter((id) => id !== itemId),
    }));
    return {
      ...page,
      sections: nextSections,
      ownership: mergeUserModified(page.ownership, ["sections"]),
    };
  });
  return {
    ...snapshot,
    pages,
    items: snapshot.items.filter((item) => item.id !== itemId),
  };
}

export function moveItemToSection(
  snapshot: DashboardSnapshot,
  pageId: PageId,
  itemId: ItemId,
  targetSectionId: SectionId,
): DashboardSnapshot {
  return updatePage(snapshot, pageId, (page) => {
    if (!page.sections.some((s) => s.id === targetSectionId)) return page;
    return {
      ...page,
      sections: page.sections.map((section) => {
        const filtered = section.items.filter((id) => id !== itemId);
        if (section.id === targetSectionId) {
          return { ...section, items: [...filtered, itemId] };
        }
        return filtered.length === section.items.length ? section : { ...section, items: filtered };
      }),
    };
  });
}

export function toggleItemPin(snapshot: DashboardSnapshot, itemId: ItemId): DashboardSnapshot {
  return {
    ...snapshot,
    items: snapshot.items.map((item) =>
      item.id !== itemId
        ? item
        : {
            ...item,
            ownership: {
              ...item.ownership,
              pinned: !item.ownership.pinned,
            },
          },
    ),
  };
}

export function resizeItemLayout(
  snapshot: DashboardSnapshot,
  itemId: ItemId,
  layout: ItemLayout,
): DashboardSnapshot {
  const clamped = clampLayout(layout);
  return {
    ...snapshot,
    items: snapshot.items.map((item) => {
      if (item.id !== itemId) return item;
      if (item.layout.w === clamped.w && item.layout.h === clamped.h) return item;
      return {
        ...item,
        layout: clamped,
        ownership: mergeUserModified(item.ownership, ["layout"]),
      };
    }),
  };
}

export function moveItemInSection(
  snapshot: DashboardSnapshot,
  pageId: PageId,
  sectionId: SectionId,
  itemId: ItemId,
  direction: -1 | 1,
): DashboardSnapshot {
  return updatePage(snapshot, pageId, (page) => ({
    ...page,
    sections: page.sections.map((section) => {
      if (section.id !== sectionId) return section;
      const items = [...section.items];
      const idx = items.indexOf(itemId);
      const nextIdx = idx + direction;
      if (idx < 0 || nextIdx < 0 || nextIdx >= items.length) return section;
      const [moved] = items.splice(idx, 1);
      items.splice(nextIdx, 0, moved!);
      return { ...section, items };
    }),
  }));
}

/**
 * Computes deterministic ephemeral GridStack `(x, y, w, h)` placements from
 * persisted section item order and 12-column `{ w, h }` sizes.
 * Pixel/coordinate positions are derived on demand and NEVER persisted.
 */
export function packSectionItems(items: readonly ItemSpec[]): readonly GridPlacement[] {
  const occupied = new Set<string>();
  const key = (x: number, y: number) => `${x},${y}`;

  function fits(x: number, y: number, w: number, h: number): boolean {
    if (x < 0 || x + w > GRID_COLUMNS) return false;
    for (let dy = 0; dy < h; dy++) {
      for (let dx = 0; dx < w; dx++) {
        if (occupied.has(key(x + dx, y + dy))) return false;
      }
    }
    return true;
  }

  function occupy(x: number, y: number, w: number, h: number): void {
    for (let dy = 0; dy < h; dy++) {
      for (let dx = 0; dx < w; dx++) {
        occupied.add(key(x + dx, y + dy));
      }
    }
  }

  const placements: GridPlacement[] = [];
  for (const item of items) {
    const { w, h } = clampLayout(item.layout);
    let placedX = 0;
    let placedY = 0;
    let found = false;
    for (let y = 0; !found && y < 200; y++) {
      for (let x = 0; x <= GRID_COLUMNS - w; x++) {
        if (fits(x, y, w, h)) {
          placedX = x;
          placedY = y;
          found = true;
          break;
        }
      }
    }
    occupy(placedX, placedY, w, h);
    placements.push({ id: item.id, x: placedX, y: placedY, w, h });
  }
  return placements;
}

/**
 * Projects GridStack drag/resize placements back into the persisted spec:
 * - Updates section.items order sorted top-to-bottom (`y`), left-to-right (`x`)
 * - Updates each item's `layout: { w, h }` (clamped to 1..12 / 1..24)
 * - Drops all `x`, `y`, and pixel values so no pixel state enters the spec.
 */
export function applySectionGridPlacements(
  snapshot: DashboardSnapshot,
  pageId: PageId,
  sectionId: SectionId,
  placements: readonly GridPlacement[],
): DashboardSnapshot {
  const page = snapshot.pages.find((p) => p.id === pageId);
  const section = page?.sections.find((s) => s.id === sectionId);
  if (!page || !section || placements.length === 0) return snapshot;

  const validIds = new Set(section.items);
  const byId = new Map<ItemId, GridPlacement>();
  for (const placement of placements) {
    if (validIds.has(placement.id)) {
      byId.set(placement.id, placement);
    }
  }
  if (byId.size === 0) return snapshot;

  const originalIndex = new Map(section.items.map((id, i) => [id, i]));
  const orderedIds = [...section.items].sort((a, b) => {
    const pa = byId.get(a);
    const pb = byId.get(b);
    if (!pa || !pb) return (originalIndex.get(a) ?? 0) - (originalIndex.get(b) ?? 0);
    return pa.y - pb.y || pa.x - pb.x || (originalIndex.get(a) ?? 0) - (originalIndex.get(b) ?? 0);
  });

  const orderChanged = orderedIds.some((id, i) => section.items[i] !== id);
  let next = snapshot;

  if (orderChanged) {
    next = updatePage(next, pageId, (current) => ({
      ...current,
      sections: current.sections.map((s) =>
        s.id === sectionId ? { ...s, items: orderedIds } : s,
      ),
    }));
  }

  let layoutChanged = false;
  const nextItems = next.items.map((item) => {
    const placement = byId.get(item.id);
    if (!placement) return item;
    const clamped = clampLayout({ w: placement.w, h: placement.h });
    if (item.layout.w === clamped.w && item.layout.h === clamped.h) return item;
    layoutChanged = true;
    return {
      ...item,
      layout: clamped,
      ownership: mergeUserModified(item.ownership, ["layout"]),
    };
  });

  return layoutChanged ? { ...next, items: nextItems } : next;
}

export function itemToPageBinding(item: ItemSpec): PageItemBinding {
  if (item.primitive === "alert_list") {
    return { id: item.id, primitive: "alert_list" };
  }
  if (item.primitive === "note") {
    const bindings: Record<string, { readonly query: Extract<typeof item.config.bindings, object>[string]["query"] }> = {};
    if (item.config.bindings) {
      for (const [key, binding] of Object.entries(item.config.bindings)) {
        bindings[key] = { query: binding.query };
      }
    }
    return {
      id: item.id,
      primitive: "note",
      ...(Object.keys(bindings).length > 0 ? { bindings } : {}),
    };
  }
  return {
    id: item.id,
    primitive: item.primitive,
    query: item.query,
  };
}

export function snapshotsEqual(a: DashboardSnapshot, b: DashboardSnapshot): boolean {
  return canonicalJson(a) === canonicalJson(b);
}

export function diffDashboardChanges(
  before: DashboardSnapshot,
  after: DashboardSnapshot,
): { readonly changes: readonly DashboardChangeRecord[]; readonly summary: string } {
  const changes: DashboardChangeRecord[] = [];
  const beforePages = new Map(before.pages.map((p) => [p.id, p]));
  const afterPages = new Map(after.pages.map((p) => [p.id, p]));

  for (const page of after.pages) {
    const prev = beforePages.get(page.id);
    if (!prev) {
      changes.push({ op: "page_added", targetId: page.id, reason: `Added page "${page.title}".` });
    } else {
      if (prev.ownership.pinned !== page.ownership.pinned) {
        changes.push({
          op: "page_pinned",
          targetId: page.id,
          reason: page.ownership.pinned ? `Pinned page "${page.title}".` : `Unpinned page "${page.title}".`,
        });
      }
      if (prev.order !== page.order) {
        changes.push({ op: "page_reordered", targetId: page.id, reason: `Reordered page "${page.title}".` });
      }
      if (
        prev.title !== page.title ||
        prev.icon !== page.icon ||
        canonicalJson(prev.filter_bar) !== canonicalJson(page.filter_bar)
      ) {
        changes.push({ op: "page_updated", targetId: page.id, reason: `Updated page "${page.title}".` });
      }
      const prevSections = new Map(prev.sections.map((s) => [s.id, s]));
      const nextSections = new Map(page.sections.map((s) => [s.id, s]));
      for (const section of page.sections) {
        const oldSec = prevSections.get(section.id);
        if (!oldSec) {
          changes.push({
            op: "section_added",
            targetId: section.id,
            reason: `Added section "${section.title}" to "${page.title}".`,
          });
        } else if (oldSec.title !== section.title || canonicalJson(oldSec.items) !== canonicalJson(section.items)) {
          changes.push({
            op: "section_updated",
            targetId: section.id,
            reason: `Updated section "${section.title}".`,
          });
        }
      }
      for (const oldSec of prev.sections) {
        if (!nextSections.has(oldSec.id)) {
          changes.push({
            op: "section_deleted",
            targetId: oldSec.id,
            reason: `Deleted section "${oldSec.title}".`,
          });
        }
      }
    }
  }
  for (const prev of before.pages) {
    if (!afterPages.has(prev.id)) {
      changes.push({ op: "page_deleted", targetId: prev.id, reason: `Deleted page "${prev.title}".` });
    }
  }

  const beforeItems = new Map(before.items.map((i) => [i.id, i]));
  const afterItems = new Map(after.items.map((i) => [i.id, i]));
  for (const item of after.items) {
    const prev = beforeItems.get(item.id);
    if (!prev) {
      changes.push({ op: "item_added", targetId: item.id, reason: `Added item "${item.title}".` });
    } else {
      if (prev.ownership.pinned !== item.ownership.pinned) {
        changes.push({
          op: "item_pinned",
          targetId: item.id,
          reason: item.ownership.pinned ? `Pinned item "${item.title}".` : `Unpinned item "${item.title}".`,
        });
      }
      if (prev.layout.w !== item.layout.w || prev.layout.h !== item.layout.h) {
        changes.push({
          op: "item_resized",
          targetId: item.id,
          reason: `Resized "${item.title}" to ${item.layout.w}×${item.layout.h}.`,
        });
      }
      const otherChanged =
        prev.title !== item.title ||
        prev.description !== item.description ||
        prev.primitive !== item.primitive ||
        canonicalJson(prev.query ?? null) !== canonicalJson(item.query ?? null) ||
        canonicalJson(prev.config) !== canonicalJson(item.config) ||
        canonicalJson(prev.link ?? null) !== canonicalJson(item.link ?? null);
      if (otherChanged) {
        changes.push({ op: "item_updated", targetId: item.id, reason: `Updated item "${item.title}".` });
      }
    }
  }
  for (const prev of before.items) {
    if (!afterItems.has(prev.id)) {
      changes.push({ op: "item_deleted", targetId: prev.id, reason: `Deleted item "${prev.title}".` });
    }
  }

  const summary =
    changes.length === 0
      ? "Saved dashboard layout."
      : changes.length === 1
        ? changes[0]!.reason
        : `Updated dashboard (${changes.length} changes).`;

  return { changes, summary };
}
