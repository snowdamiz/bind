import { useDocumentTitle } from "../lib/title.ts";
import { CenteredCard } from "../ui/centered-card.tsx";
import { buttonClass } from "../ui/button.tsx";
import styles from "./message.module.css";

export function NotFound() {
  useDocumentTitle(() => "Page not found");
  return (
    <CenteredCard>
      <div class={styles.message}>
        <h1>Page not found</h1>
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
