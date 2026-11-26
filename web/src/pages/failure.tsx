import { createMemo, onSettled, useContext } from "solid-js";
import { ApiFailure } from "../api/client.ts";
import { SessionContext } from "../session/session.tsx";
import { Button } from "../ui/button.tsx";
import { CenteredCard } from "../ui/centered-card.tsx";
import { Notice } from "../ui/notice.tsx";
import styles from "./message.module.css";

type Explanation = { title: string; detail: string };

export function explainFailure(error: unknown): Explanation {
  if (!(error instanceof ApiFailure)) {
    return { title: "Something went wrong", detail: "Bind hit an unexpected error. Try again, and reload the page if it keeps happening." };
  }
  const reason = error.reason;
  switch (reason.kind) {
    case "unreachable":
      return { title: "Bind can't reach its API", detail: `The request to ${error.path} got no answer. Check your connection, then try again.` };
    case "status":
      return {
        title: "Bind can't reach its API",
        detail: `${error.path} answered ${reason.status}${reason.code ? ` (${reason.code})` : ""}. ${error.message}`,
      };
    case "contract":
      return {
        title: "Bind's API answered in a shape this app does not understand",
        detail: `${error.path}: ${reason.detail}`,
      };
    default: {
      const exhaustive: never = reason;
      return exhaustive;
    }
  }
}

export function FailureScreen(props: { error: unknown; onRetry: () => void }) {
  const explanation = createMemo(() => explainFailure(props.error));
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

// A failed load inside the project shell. A 401 means the session ended, so the session reloads and the shell sends the
// user to sign in.
export function LoadFailure(props: { error: unknown; onRetry: () => void }) {
  const { reload } = useContext(SessionContext);
  const explanation = createMemo(() => explainFailure(props.error));
  onSettled(() => {
    if (props.error instanceof ApiFailure && props.error.reason.kind === "status" && props.error.reason.status === 401) {
      void reload().catch(() => undefined);
    }
  });
  return (
    <div class={styles.inline}>
      <Notice tone="danger" title={explanation().title}>
        {explanation().detail}
      </Notice>
      <div>
        <Button variant="primary" onClick={() => props.onRetry()}>
          Try again
        </Button>
      </div>
    </div>
  );
}

export function Splash() {
  return (
    <div class={styles.splash}>
      <span class="sr-only" role="status">
        Loading Bind
      </span>
    </div>
  );
}
