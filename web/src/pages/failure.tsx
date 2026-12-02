import { createMemo } from "solid-js";
import { ApiFailure } from "../api/client.ts";
import { Button } from "../ui/button.tsx";
import { CenteredCard } from "../ui/centered-card.tsx";
import { Notice } from "../ui/notice.tsx";
import styles from "./message.module.css";

type Explanation = { title: string; detail: string };

function explain(error: unknown): Explanation {
  if (!(error instanceof ApiFailure)) {
    return { title: "Something went wrong", detail: "Logturn hit an unexpected error. Try again, and reload the page if it keeps happening." };
  }
  const reason = error.reason;
  switch (reason.kind) {
    case "unreachable":
      return { title: "Logturn can't reach its API", detail: `The request to ${error.path} got no answer. Check your connection, then try again.` };
    case "status":
      return {
        title: "Logturn can't reach its API",
        detail: `${error.path} answered ${reason.status}${reason.code ? ` (${reason.code})` : ""}. ${error.message}`,
      };
    case "contract":
      return {
        title: "Logturn's API answered in a shape this app does not understand",
        detail: `${error.path}: ${reason.detail}`,
      };
    default: {
      const exhaustive: never = reason;
      return exhaustive;
    }
  }
}

export function FailureScreen(props: { error: unknown; onRetry: () => void }) {
  const explanation = createMemo(() => explain(props.error));
  return (
    <CenteredCard>
      <div class={styles.message}>
        <h1>{explanation().title}</h1>
        <Notice tone="danger" title="What happened">
          {explanation().detail}
        </Notice>
        <div class={styles.actions}>
          <Button variant="primary" onClick={() => props.onRetry()}>
            Try again
          </Button>
        </div>
      </div>
    </CenteredCard>
  );
}

export function Splash() {
  return (
    <div class={styles.splash}>
      <span class="sr-only" role="status">
        Loading Logturn
      </span>
    </div>
  );
}
