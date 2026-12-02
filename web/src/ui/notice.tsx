import { Show } from "solid-js";
import type { JSX } from "@solidjs/web";
import alertIcon from "lucide-static/icons/circle-alert.svg?raw";
import infoIcon from "lucide-static/icons/info.svg?raw";
import { Icon } from "./icon.tsx";
import styles from "./notice.module.css";

export function Notice(props: { tone: "danger" | "info"; title: string; children?: JSX.Element }) {
  return (
    <div class={[styles.notice, styles[props.tone]]} role={props.tone === "danger" ? "alert" : undefined}>
      <Icon svg={props.tone === "danger" ? alertIcon : infoIcon} class={styles.icon} />
      <div class={styles.body}>
        <p class={styles.title}>{props.title}</p>
        <Show when={props.children}>
          <div class={styles.detail}>{props.children}</div>
        </Show>
      </div>
    </div>
  );
}
