import { Show } from "solid-js";
import type { JSX } from "@solidjs/web";
import styles from "./notice.module.css";

export function Notice(props: { tone: "danger" | "info"; title: string; children?: JSX.Element }) {
  return (
    <div class={[styles.notice, styles[props.tone]]} role={props.tone === "danger" ? "alert" : undefined}>
      <p class={styles.title}>{props.title}</p>
      <Show when={props.children}>
        <div class={styles.detail}>{props.children}</div>
      </Show>
    </div>
  );
}
