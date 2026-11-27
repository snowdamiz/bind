import { For, Show } from "solid-js";
import type { NormalizedAnnotation, PreparedAnnotations } from "./annotations.ts";
import { formatCollapsedSummary, formatUtcTimestamp } from "./format.ts";
import styles from "./annotation-bar.module.css";

export type AnnotationOverlayBarProps = {
  readonly prepared: PreparedAnnotations;
  readonly label?: string | undefined;
  readonly onSelectLink?: ((annotation: NormalizedAnnotation, href: string) => void) | undefined;
};

function kindBadge(annotation: NormalizedAnnotation): string {
  switch (annotation.kind) {
    case "deploys":
      return "Deploy";
    case "alerts":
      return `Alert · ${annotation.severity}`;
    case "parser_changes":
      return `Parser v${annotation.specVersion}`;
  }
}

function linkText(annotation: NormalizedAnnotation): string {
  switch (annotation.kind) {
    case "deploys":
      return "Commit";
    case "alerts":
      return "Incident";
    case "parser_changes":
      return "Diff";
  }
}

function spanSummary(annotation: NormalizedAnnotation): string {
  if (annotation.kind === "alerts") {
    const start = formatUtcTimestamp(annotation.openedAtMs);
    const end = annotation.resolvedAtMs !== null ? formatUtcTimestamp(annotation.resolvedAtMs) : "ongoing";
    return `${start} → ${end}`;
  }
  return formatUtcTimestamp(annotation.timestampMs);
}

/**
 * Renders rich annotation metadata (deploys with commit links, alert incident spans with
 * severity, parser changes with diff links, and collapsed counts above the 50-annotation cap).
 * Fits directly into `TimeSeriesSlots.footer` without modifying the timeseries primitive.
 */
export function AnnotationOverlayBar(props: AnnotationOverlayBarProps) {
  const collapsedSummary = () => formatCollapsedSummary(props.prepared);

  return (
    <Show when={props.prepared.visible.length > 0 || props.prepared.collapsedCount > 0}>
      <div class={styles.wrapper} role="region" aria-label={props.label ?? "Chart annotations"}>
        <div class={styles.header}>
          <span class={styles.summary}>
            {props.prepared.visible.length} {props.prepared.visible.length === 1 ? "annotation" : "annotations"} drawn
            <Show when={props.prepared.deduplicatedDeploys > 0}>
              {" "}
              · {props.prepared.deduplicatedDeploys} duplicate{" "}
              {props.prepared.deduplicatedDeploys === 1 ? "deploy" : "deploys"} merged
            </Show>
          </span>
          <Show when={collapsedSummary()}>
            {(summary) => (
              <span class={styles.collapsed} role="status">
                {summary()}
              </span>
            )}
          </Show>
        </div>

        <Show when={props.prepared.visible.length > 0}>
          <ul class={styles.list}>
            <For each={props.prepared.visible}>
              {(annotation) => (
                <li
                  class={styles.item}
                  data-kind={annotation.kind}
                  data-severity={annotation.kind === "alerts" ? annotation.severity : undefined}
                >
                  <span class={styles.badge} data-kind={annotation.kind}>
                    {kindBadge(annotation)}
                  </span>
                  <span class={styles.label}>{annotation.label}</span>
                  <time class={styles.time} datetime={annotation.iso}>
                    {spanSummary(annotation)}
                  </time>
                  <Show when={annotation.href}>
                    {(href) => (
                      <a
                        class={styles.link}
                        href={href()}
                        onClick={(event) => {
                          if (props.onSelectLink) {
                            event.preventDefault();
                            props.onSelectLink(annotation, href());
                          }
                        }}
                      >
                        {linkText(annotation)}
                      </a>
                    )}
                  </Show>
                </li>
              )}
            </For>
          </ul>
        </Show>
      </div>
    </Show>
  );
}
