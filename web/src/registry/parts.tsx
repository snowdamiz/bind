import { For } from "solid-js";
import type { SkeletonPart, TemplateStatus } from "../api/registry.ts";
import { ago, dateTime } from "../lib/when.ts";
import { STATUS } from "./templates.ts";
import styles from "./parts.module.css";

export function Skeleton(props: { parts: SkeletonPart[] }) {
  return (
    <code class={styles.skeleton}>
      <For each={props.parts}>
        {(part) =>
          "lit" in part ? (
            part.lit
          ) : (
            <span class={styles.hole} title={`${part.hole}: ${part.class}`}>
              {`{${part.hole}}`}
            </span>
          )
        }
      </For>
    </code>
  );
}

export function StatusBadge(props: { status: TemplateStatus }) {
  return <span class={[styles.status, styles[props.status]]}>{STATUS[props.status].label}</span>;
}

export function SeenAt(props: { at: Date; now: Date }) {
  return (
    <time datetime={props.at.toISOString()} title={dateTime(props.at)}>
      {ago(props.at, props.now)}
    </time>
  );
}
