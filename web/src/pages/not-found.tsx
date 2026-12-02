import { useDocumentTitle } from "../lib/title.ts";
import { buttonClass, CenteredCard, displayClass } from "#design";
import styles from "./message.module.css";

export function NotFound() {
  useDocumentTitle(() => "Page not found");
  return (
    <CenteredCard>
      <div class={styles.message}>
        <h1 class={displayClass("2xs")}>Page not found</h1>
        <p>There is nothing at this address. It may have moved, or the link may be incomplete.</p>
        <div class={styles.actions}>
          <a class={buttonClass({ variant: "primary" })} href="/">
            Go to your projects
          </a>
        </div>
      </div>
    </CenteredCard>
  );
}
