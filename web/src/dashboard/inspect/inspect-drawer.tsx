import { createEffect, createMemo, For, Show } from "solid-js";
import type { JSX } from "@solidjs/web";
import xIcon from "lucide-static/icons/x.svg?raw";
import { Button } from "../../ui/button.tsx";
import { CodeBlock } from "../../ui/code-block.tsx";
import { Icon } from "../../ui/icon.tsx";
import { AnnotationOverlayBar } from "./annotation-bar.tsx";
import type { NormalizedAnnotation } from "./annotations.ts";
import {
  describeLinkDestination,
  resolveDrillDown,
  type ResolvedDrillDown,
} from "./drill-down.ts";
import {
  cacheStateLabel,
  formatCellValue,
  formatCreatorLabel,
  formatDurationMs,
  formatOriginLabel,
  formatQuerySource,
  formatRelativeFreshness,
  formatRowSummary,
  formatUtcTimestamp,
  normalizeSampleRows,
} from "./format.ts";
import { MAX_SAMPLE_ROWS, PRIMITIVE_LABELS, type InspectItem } from "./types.ts";
import styles from "./inspect-drawer.module.css";

export type InspectDrawerProps = {
  readonly item: InspectItem | null;
  readonly open: boolean;
  readonly onClose: () => void;
  /** Optional explicit element to receive focus when the drawer closes. */
  readonly returnFocusTo?: HTMLElement | null | undefined;
  /** Deterministic reference clock for relative freshness labels in tests and stories. */
  readonly now?: Date | undefined;
  readonly onDrillDown?: ((resolved: ResolvedDrillDown, item: InspectItem) => void) | undefined;
  readonly onSelectAnnotationLink?: ((annotation: NormalizedAnnotation, href: string) => void) | undefined;
  readonly onAskAbout?: ((item: InspectItem) => void) | undefined;
  readonly onPinToggle?: ((item: InspectItem) => void) | undefined;
};

export function InspectDrawer(props: InspectDrawerProps) {
  let headingEl: HTMLHeadingElement | undefined;
  let drawerEl: HTMLDivElement | undefined;
  let restoreFocusTo: HTMLElement | null = null;

  createEffect(
    () => ({ open: props.open, itemId: props.item?.id ?? null }),
    ({ open, itemId }) => {
      if (open && itemId) {
        if (!restoreFocusTo) {
          if (props.returnFocusTo) {
            restoreFocusTo = props.returnFocusTo;
          } else if (
            document.activeElement instanceof HTMLElement &&
            document.activeElement !== document.body
          ) {
            restoreFocusTo = document.activeElement;
          }
        }
        queueMicrotask(() => headingEl?.focus());
        const onKeyDown = (event: KeyboardEvent) => {
          if (event.key === "Escape") {
            event.preventDefault();
            props.onClose();
          }
          if (event.key === "Tab" && drawerEl) {
            const stops = Array.from(drawerEl.querySelectorAll<HTMLElement>(
              "button:not([disabled]), a[href], [tabindex='0']",
            )).filter((element) => element.getClientRects().length > 0);
            const first = stops[0];
            const last = stops.at(-1);
            const active = document.activeElement;
            if (first && last && (!stops.some((element) => element === active)
              || active === (event.shiftKey ? first : last))) {
              event.preventDefault();
              (event.shiftKey ? last : first).focus();
            }
          }
        };
        window.addEventListener("keydown", onKeyDown);
        return () => {
          window.removeEventListener("keydown", onKeyDown);
        };
      }

      if (restoreFocusTo) {
        const target = restoreFocusTo;
        restoreFocusTo = null;
        if (target.isConnected) {
          queueMicrotask(() => target.focus());
        }
      }
      return undefined;
    },
  );

  return (
    <Show when={props.open && props.item}>
      {(activeItem) => {
        const queryBlock = createMemo(() => formatQuerySource(activeItem().query));
        const samples = createMemo(() =>
          normalizeSampleRows(activeItem().sampleRows, activeItem().sampleColumns, MAX_SAMPLE_ROWS),
        );
        const resolvedLink = createMemo(() => {
          const item = activeItem();
          if (!item.link || !item.drillDownContext) return null;
          return resolveDrillDown(item.link, item.drillDownContext);
        });
        const duration = () => formatDurationMs(activeItem().freshness.durationMs);

        return (
          <div
            class={styles.backdrop}
            data-inspect-backdrop="true"
            onClick={(event) => {
              if (event.target === event.currentTarget) props.onClose();
            }}
          >
            <div
              ref={drawerEl}
              class={styles.drawer}
              role="dialog"
              aria-modal="true"
              aria-labelledby="inspect-drawer-title"
              data-primitive={activeItem().primitive}
            >
              <header class={styles.header}>
                <div class={styles.titleBlock}>
                  <div class={styles.badges}>
                    <span class={styles.primitiveBadge}>
                      {PRIMITIVE_LABELS[activeItem().primitive]}
                    </span>
                    <span class={styles.metaBadge}>
                      {formatOriginLabel(activeItem().ownership.origin)}
                    </span>
                    <Show when={activeItem().ownership.pinned}>
                      <span class={styles.pinnedBadge}>Pinned</span>
                    </Show>
                  </div>
                  <h2
                    id="inspect-drawer-title"
                    class={styles.title}
                    ref={(el) => {
                      headingEl = el;
                    }}
                    tabindex="-1"
                  >
                    Inspect: {activeItem().title}
                  </h2>
                  <Show when={activeItem().description}>
                    {(description) => <p class={styles.description}>{description()}</p>}
                  </Show>
                </div>
                <Button
                  variant="ghost"
                  size="sm"
                  aria-label="Close inspect drawer"
                  onClick={() => props.onClose()}
                >
                  <Icon svg={xIcon} />
                </Button>
              </header>

              <div class={styles.body}>
                <section class={styles.section} aria-labelledby="inspect-freshness-heading">
                  <h3 id="inspect-freshness-heading" class={styles.sectionHeading}>
                    Freshness &amp; execution
                  </h3>
                  <dl class={styles.facts}>
                    <div>
                      <dt>Last fetched</dt>
                      <dd>
                        <Show when={activeItem().freshness.fetchedAt}
                          fallback={activeItem().freshness.rowCount === undefined ? "No result yet" : "Unavailable"}>
                          {(time) => <>
                            <time datetime={time()}>{formatUtcTimestamp(time())}</time>
                            <span class={styles.subvalue}>{formatRelativeFreshness(time(), props.now ?? new Date())}</span>
                          </>}
                        </Show>
                      </dd>
                    </div>
                    <Show when={activeItem().freshness.fetchedAt || activeItem().freshness.staleReason}>
                      <div>
                        <dt>Status</dt>
                        <dd>
                          <Show when={activeItem().freshness.fetchedAt}>
                            <span class={styles.statusChip} data-cache-state={activeItem().freshness.cacheState ?? "fresh"}>
                              {cacheStateLabel(activeItem().freshness.cacheState)}
                            </span>
                          </Show>
                          <Show when={activeItem().freshness.staleReason}>
                            {(reason) => <span class={styles.subvalue}>{reason()}</span>}
                          </Show>
                        </dd>
                      </div>
                    </Show>
                    <Show when={duration()}>
                      {(ms) => (
                        <div>
                          <dt>Duration</dt>
                          <dd class={styles.mono}>{ms()}</dd>
                        </div>
                      )}
                    </Show>
                    <div>
                      <dt>Rows</dt>
                      <dd class={styles.mono}>
                        {formatRowSummary(activeItem().freshness, samples().rows.length)}
                      </dd>
                    </div>
                  </dl>
                </section>

                <section class={styles.section} aria-labelledby="inspect-query-heading">
                  <h3 id="inspect-query-heading" class={styles.sectionHeading}>
                    Query
                  </h3>
                  <CodeBlock label={queryBlock().label} code={queryBlock().code} />
                  <Show when={queryBlock().logicalSql}>
                    {(sql) => <CodeBlock label="Logical SQL" code={sql()} />}
                  </Show>
                </section>

                <section class={styles.section} aria-labelledby="inspect-sql-heading">
                  <h3 id="inspect-sql-heading" class={styles.sectionHeading}>
                    Compiled SQL
                  </h3>
                  <Show when={activeItem().compiledSql} fallback={<p class={styles.empty}>No statement available.</p>}>
                    {(sql) => <CodeBlock label="Compiled SQL" code={sql()} />}
                  </Show>
                </section>

                <section class={styles.section} aria-labelledby="inspect-samples-heading">
                  <div class={styles.sectionHeader}>
                    <h3 id="inspect-samples-heading" class={styles.sectionHeading}>
                      Sample rows
                    </h3>
                    <span class={styles.rowCount} data-testid="inspect-sample-count">
                      {samples().rows.length}{" "}
                      {samples().rows.length === 1 ? "row" : "rows"}
                      {samples().truncated ? ` (capped from ${samples().totalProvided})` : ""}
                    </span>
                  </div>
                  <Show
                    when={samples().rows.length > 0 && samples().columns.length > 0}
                    fallback={<p class={styles.empty}>No sample rows available for this item.</p>}
                  >
                    <div
                      class={styles.tableScroll}
                      tabindex="0"
                      role="region"
                      aria-label="Sample rows table"
                    >
                      <table class={styles.table}>
                        <thead>
                          <tr>
                            <For each={samples().columns}>
                              {(column) => <th scope="col">{column.label}</th>}
                            </For>
                          </tr>
                        </thead>
                        <tbody>
                          <For each={samples().rows}>
                            {(row) => (
                              <tr>
                                <For each={samples().columns}>
                                  {(column) => {
                                    const raw = () => row[column.key];
                                    const isNumeric = () => typeof raw() === "number";
                                    return (
                                      <td class={isNumeric() ? styles.numeric : undefined}>
                                        {formatCellValue(raw())}
                                      </td>
                                    );
                                  }}
                                </For>
                              </tr>
                            )}
                          </For>
                        </tbody>
                      </table>
                    </div>
                  </Show>
                </section>

                <section class={styles.section} aria-labelledby="inspect-provenance-heading">
                  <h3 id="inspect-provenance-heading" class={styles.sectionHeading}>
                    Provenance &amp; ownership
                  </h3>
                  <dl class={styles.facts}>
                    <div>
                      <dt>Created by</dt>
                      <dd>
                        {activeItem().provenance
                          ? formatCreatorLabel(activeItem().provenance!.created_by)
                          : formatOriginLabel(activeItem().ownership.origin)}
                      </dd>
                    </div>
                    <Show when={activeItem().provenance?.reason}>
                      {(reason) => (
                        <div class={styles.fullSpan}>
                          <dt>Why</dt>
                          <dd>{reason()}</dd>
                        </div>
                      )}
                    </Show>
                    <Show when={activeItem().provenance?.archetype}>
                      {(archetype) => (
                        <div>
                          <dt>Archetype</dt>
                          <dd class={styles.mono}>{archetype()}</dd>
                        </div>
                      )}
                    </Show>
                    <Show when={activeItem().provenance?.run}>
                      {(run) => (
                        <div>
                          <dt>Agent run</dt>
                          <dd class={styles.mono}>{run()}</dd>
                        </div>
                      )}
                    </Show>
                    <Show when={activeItem().provenance?.thread}>
                      {(thread) => (
                        <div>
                          <dt>Chat thread</dt>
                          <dd class={styles.mono}>{thread()}</dd>
                        </div>
                      )}
                    </Show>
                    <div>
                      <dt>Item ID</dt>
                      <dd class={styles.mono}>{activeItem().id}</dd>
                    </div>
                    <div>
                      <dt>User modified</dt>
                      <dd class={styles.mono}>
                        {activeItem().ownership.user_modified.length > 0
                          ? activeItem().ownership.user_modified.join(", ")
                          : "None"}
                      </dd>
                    </div>
                  </dl>
                </section>

                <Show when={activeItem().link}>
                  {(link) => (
                    <section class={styles.section} aria-labelledby="inspect-drilldown-heading">
                      <h3 id="inspect-drilldown-heading" class={styles.sectionHeading}>
                        Drill-down destination
                      </h3>
                      <dl class={styles.facts}>
                        <div>
                          <dt>Destination</dt>
                          <dd>{describeLinkDestination(link())}</dd>
                        </div>
                        <div>
                          <dt>Propagated filters</dt>
                          <dd class={styles.mono}>
                            {(link().filters_from ?? ["time", "scope", "group"]).join(", ")}
                          </dd>
                        </div>
                      </dl>
                      <Show
                        when={resolvedLink()}
                        fallback={
                          <p class={styles.empty}>
                            Select a data point, bar, or entity row to resolve this destination.
                          </p>
                        }
                      >
                        {(resolved) => (
                          <div class={styles.drillDownBox}>
                            <code class={styles.hrefPreview}>{resolved().href}</code>
                            <a
                              class={styles.drillDownLink}
                              href={resolved().href}
                              onClick={(event) => {
                                if (props.onDrillDown) {
                                  event.preventDefault();
                                  props.onDrillDown(resolved(), activeItem());
                                }
                              }}
                            >
                              {resolved().label} →
                            </a>
                            <Show
                              when={
                                resolved().kind === "logs" &&
                                (resolved() as Extract<ResolvedDrillDown, { kind: "logs" }>).droppedFilters
                                  .length > 0
                              }
                            >
                              <p class={styles.note}>
                                Not carried to logs:{" "}
                                {(
                                  resolved() as Extract<ResolvedDrillDown, { kind: "logs" }>
                                ).droppedFilters.join("; ")}
                              </p>
                            </Show>
                          </div>
                        )}
                      </Show>
                    </section>
                  )}
                </Show>

                <Show when={activeItem().annotations}>
                  {(annotations) => (
                    <section class={styles.section} aria-labelledby="inspect-annotations-heading">
                      <h3 id="inspect-annotations-heading" class={styles.sectionHeading}>
                        Annotations
                      </h3>
                      <AnnotationOverlayBar
                        prepared={annotations()}
                        label="Item annotations"
                        onSelectLink={props.onSelectAnnotationLink}
                      />
                    </section>
                  )}
                </Show>
              </div>

              <Show when={props.onAskAbout || props.onPinToggle}>
                <footer class={styles.footer}>
                  <Show when={props.onPinToggle}>
                    <Button
                      variant="secondary"
                      size="sm"
                      onClick={() => props.onPinToggle?.(activeItem())}
                    >
                      {activeItem().ownership.pinned ? "Unpin item" : "Pin item"}
                    </Button>
                  </Show>
                  <Show when={props.onAskAbout}>
                    <Button
                      variant="primary"
                      size="sm"
                      onClick={() => props.onAskAbout?.(activeItem())}
                    >
                      Ask about this
                    </Button>
                  </Show>
                </footer>
              </Show>
            </div>
          </div>
        );
      }}
    </Show>
  );
}

export type InspectableItemFrameProps = {
  readonly item: InspectItem;
  readonly onInspect: (item: InspectItem, trigger?: HTMLElement) => void;
  readonly onDrillDown?: ((resolved: ResolvedDrillDown, item: InspectItem) => void) | undefined;
  readonly children: JSX.Element;
};

/**
 * Lightweight wrapper adding built-in Inspect and Drill-down affordances around any existing
 * display primitive without modifying the primitive itself.
 */
export function InspectableItemFrame(props: InspectableItemFrameProps) {
  const resolved = createMemo(() => {
    if (!props.item.link || !props.item.drillDownContext) return null;
    return resolveDrillDown(props.item.link, props.item.drillDownContext);
  });

  return (
    <div class={styles.itemShell} data-inspect-item={props.item.id} data-primitive={props.item.primitive}>
      <div class={styles.itemToolbar}>
        <span class={styles.itemKind}>{PRIMITIVE_LABELS[props.item.primitive]}</span>
        <div class={styles.itemActions}>
          <Show when={resolved()}>
            {(target) => (
              <a
                class={styles.toolbarLink}
                href={target().href}
                onClick={(event) => {
                  if (props.onDrillDown) {
                    event.preventDefault();
                    props.onDrillDown(target(), props.item);
                  }
                }}
              >
                {target().label}
              </a>
            )}
          </Show>
          <Button
            variant="ghost"
            size="sm"
            aria-label={`Inspect ${props.item.title}`}
            onClick={(event) => {
              // WebKit on macOS does not focus buttons on pointer click; focus explicitly
              // so closing the inspect drawer reliably returns focus to this trigger.
              event.currentTarget.focus();
              props.onInspect(props.item, event.currentTarget);
            }}
          >
            Inspect
          </Button>
        </div>
      </div>
      <div class={styles.itemContent}>{props.children}</div>
    </div>
  );
}
