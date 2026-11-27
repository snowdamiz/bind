import { createSignal, onCleanup, Show, useContext } from "solid-js";
import * as v from "valibot";
import { ApiFailure } from "../../api/client.ts";
import { DashboardRunId, newDashboardRunId, requestDashboardRun, type DashboardRunReceipt } from "../../api/dashboard-runs.ts";
import type { Project } from "../../api/session.ts";
import { projectPath } from "../../lib/paths.ts";
import { SessionContext, signedIn } from "../../session/session.tsx";
import { Button } from "../../ui/button.tsx";
import styles from "./dashboard-page.module.css";

const Pending = v.object({ id: DashboardRunId, admitted: v.boolean() });
type Pending = v.InferOutput<typeof Pending>;
type Feedback =
  | { kind: "idle" }
  | { kind: "working"; message: string }
  | { kind: "retry"; message: string }
  | { kind: "done"; message: string; review: boolean };

const FIRST_POLL_MS = 2_000;
const MAX_POLL_MS = 30_000;
const RESPONSE_TIMEOUT_MS = 15_000;

function restorePending(key: string): Pending | null {
  try {
    return v.parse(v.nullable(Pending), JSON.parse(window.sessionStorage.getItem(key) ?? "null"));
  } catch {
    return null;
  }
}

function terminalFeedback(receipt: DashboardRunReceipt): Feedback {
  switch (receipt.run_status) {
    case "finished": {
      const count = receipt.suggested;
      if (count === null) return { kind: "done", message: "Suggestion request finished.", review: true };
      if (count === 0) return { kind: "done", message: "No new suggestions were prepared.", review: false };
      return {
        kind: "done",
        message: count === 1 ? "1 suggestion was prepared." : `${count} suggestions were prepared.`,
        review: true,
      };
    }
    case "expired":
      return { kind: "done", message: "The suggestion request expired. You can request suggestions again.", review: false };
    case "stale_revision":
      return { kind: "done", message: "The dashboard revision changed during the request. You can request suggestions again.", review: false };
    case "deletion_changed":
      return { kind: "done", message: "Project data changed during the request. You can request suggestions again.", review: false };
    default:
      return { kind: "done", message: "The suggestion request ended without results.", review: false };
  }
}

function requestFailure(error: unknown): Feedback {
  if (error instanceof ApiFailure && error.reason.kind === "status") {
    const { status, code } = error.reason;
    if (status === 401) return { kind: "retry", message: "Sign in again to check this request." };
    if (status === 429) {
      return { kind: "retry", message: "This project has reached its limit of six suggestion requests per hour. Try again later." };
    }
    switch (code) {
      case "dashboard_run_active":
        return { kind: "retry", message: "Another dashboard run is active. Retry after it finishes." };
      case "dashboard_run_deletion_changed":
        return { kind: "retry", message: "Project data is changing. Retry when the change is complete." };
      case "csrf_mismatch":
        return { kind: "retry", message: "The request could not be verified. Reload the page and try again." };
      case "origin_mismatch":
      case "dashboard_edit_denied":
      case "project_not_found":
      case "dashboard_run_request_conflict":
      case "invalid_dashboard_run_request":
      case "json_required":
        return { kind: "done", message: error.message, review: false };
    }
  }
  return { kind: "retry", message: "The suggestion request could not be confirmed. Retry to check the same request." };
}

export function DashboardSuggestionRequest(props: { project: Project }) {
  const { state } = useContext(SessionContext);
  return (
    <Show when={signedIn(state())?.user.id} keyed>
      {(userId) => <SuggestionRequest project={props.project} userId={userId} />}
    </Show>
  );
}

function SuggestionRequest(props: { project: Project; userId: string }) {
  const { state, reload } = useContext(SessionContext);
  const projectId = props.project.id;
  const key = `bind.dashboard-run:${JSON.stringify([props.userId, projectId])}`;
  let pending = restorePending(key);
  let checking = false;
  let poll: number | undefined;
  let pollDelay = FIRST_POLL_MS;
  const scope = new AbortController();
  const [feedback, setFeedback] = createSignal<Feedback>(pending
    ? pending.admitted
      ? { kind: "working", message: "Checking suggestion request status…" }
      : { kind: "retry", message: "Retry to check your previous suggestion request." }
    : { kind: "idle" });
  const message = () => {
    const current = feedback();
    return current.kind === "idle" ? "" : current.message;
  };
  const canReview = () => {
    const current = feedback();
    return current.kind === "done" && current.review;
  };

  onCleanup(() => {
    window.clearTimeout(poll);
    scope.abort();
  });

  function remember(next: Pending | null) {
    pending = next;
    try {
      if (next) window.sessionStorage.setItem(key, JSON.stringify(next));
      else window.sessionStorage.removeItem(key);
    } catch {
      // The UUID remains available in this view when browser storage is unavailable.
    }
  }

  function schedule(delay: number) {
    poll = window.setTimeout(() => { void check(); }, delay);
  }

  async function check() {
    const session = signedIn(state());
    if (!session || session.user.id !== props.userId || checking || scope.signal.aborted) return;
    checking = true;
    const attempt = pending ?? { id: newDashboardRunId(), admitted: false };
    if (!pending) remember(attempt);
    if (feedback().kind !== "working") {
      setFeedback({ kind: "working", message: attempt.admitted ? "Checking suggestion request status…" : "Checking suggestion request…" });
    }
    try {
      const receipt = await requestDashboardRun({
        projectId,
        id: attempt.id,
        csrfToken: session.csrfToken,
        signal: AbortSignal.any([scope.signal, AbortSignal.timeout(RESPONSE_TIMEOUT_MS)]),
      });
      if (scope.signal.aborted) return;
      if (receipt.run_status === "active") {
        if (!attempt.admitted) remember({ id: attempt.id, admitted: true });
        setFeedback({
          kind: "working",
          message: receipt.dispatch === "pending" ? "Request queued. Waiting for a worker…" : "Preparing suggestions…",
        });
        schedule(pollDelay);
        pollDelay = Math.min(pollDelay * 2, MAX_POLL_MS);
      } else {
        remember(null);
        pollDelay = FIRST_POLL_MS;
        setFeedback(terminalFeedback(receipt));
      }
    } catch (error) {
      if (scope.signal.aborted) return;
      pollDelay = FIRST_POLL_MS;
      const failure = requestFailure(error);
      if (failure.kind === "done") remember(null);
      setFeedback(failure);
      if (error instanceof ApiFailure && error.reason.kind === "status" && error.reason.status === 401) {
        void reload().catch(() => undefined);
      }
    } finally {
      checking = false;
    }
  }

  if (pending?.admitted) schedule(0);

  return (
    <>
      <Button size="sm" aria-disabled={feedback().kind === "working" ? "true" : undefined}
        onClick={() => { if (feedback().kind !== "working") void check(); }}>
        {feedback().kind === "retry" ? "Retry suggestion request" : "Suggest items"}
      </Button>
      <div class={styles.suggestionStatus}>
        <p role="status">{message()}</p>
        <Show when={canReview()}>
          <a href={projectPath(props.project, "suggestions")}>Review suggestions</a>
        </Show>
      </div>
    </>
  );
}
