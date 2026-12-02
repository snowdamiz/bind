import type { JSX } from "@solidjs/web";
import { Logo } from "./logo.tsx";
import styles from "./centered-card.module.css";

export function CenteredCard(props: { children: JSX.Element; footer?: JSX.Element }) {
  return (
    <div class={styles.page}>
      <main class={styles.column}>
        <Logo size="lg" />
        <div class={styles.card}>{props.children}</div>
        {props.footer}
      </main>
    </div>
  );
}
