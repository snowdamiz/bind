import { useSearchParams } from "@solidjs/router";
import { createMemo, createSignal, Errored, For, Loading, Show, useContext } from "solid-js";
import type { JSX } from "@solidjs/web";
import {
  fetchDashboardHistory, readRevision, revertDashboardEntry,
  type DashboardChange, type DashboardEntry, type DashboardRevision,
} from "../../api/dashboard-history.ts";
import type { ApiErrorBody } from "../../api/client.ts";
import type { Project } from "../../api/session.ts";
import { projectPath } from "../../lib/paths.ts";
import { useDocumentTitle } from "../../lib/title.ts";
import { dateTime } from "../../lib/when.ts";
import { LoadFailure } from "../../pages/failure.tsx";
import { SessionContext, signedIn } from "../../session/session.tsx";
import { ProjectContext } from "../../shell/project-context.ts";
import { Button, buttonClass } from "../../ui/button.tsx";
import { Notice } from "../../ui/notice.tsx";
import { Spinner } from "../../ui/spinner.tsx";
import styles from "./changelog-page.module.css";

const CHANGE_LABELS = new Map([
  ["add_item", "Added item"], ["change_item", "Changed item"], ["retire_item", "Removed item"],
  ["add_page", "Added page"], ["change_page", "Changed page"], ["retire_page", "Removed page"],
  ["set_text", "Edited text"], ["set_query", "Changed query"], ["set_config", "Changed display settings"],
  ["set_layout", "Changed layout"], ["move_item", "Moved item"], ["pin_item", "Pinned item"],
  ["unpin_item", "Unpinned item"], ["revert", "Reverted changes"],
]);

type RevertSelection = { entry: DashboardEntry; expectedHead: DashboardRevision; opener: HTMLElement };
type Feedback = { kind: "saved"; text: string } | { kind: "refresh"; text: string };
type RevertError = Pick<ApiErrorBody, "message" | "fix">;

export function ChangelogPage() {
  const project = useContext(ProjectContext);
  useDocumentTitle(() => `Changelog · ${project().name}`);
  return (
    <Show when={project().id} keyed>
      {(_key) => <ProjectChangelog project={project()} />}
    </Show>
  );
}

function ProjectChangelog(props: { project: Project }) {
  const { state, reload } = useContext(SessionContext);
  const [search, setSearch] = useSearchParams();
  const before = createMemo(() => readRevision(search.before));
  const [attempt, setAttempt] = createSignal(0);
  const [selected, setSelected] = createSignal<RevertSelection | null>(null);
  const [pending, setPending] = createSignal(false);
  const [error, setError] = createSignal<RevertError | null>(null);
  const [feedback, setFeedback] = createSignal<Feedback | null>(null);
  let dialog: HTMLDialogElement | undefined;
  let heading: HTMLHeadingElement | undefined;

  function retry() {
    setAttempt((value) => value + 1);
  }

  function showRevert(selection: RevertSelection) {
    setError(null);
    setSelected(selection);
    dialog?.showModal();
  }

  function dismiss(restoreFocus: boolean) {
    const opener = selected()?.opener;
    dialog?.close();
    setSelected(null);
    if (restoreFocus && opener?.isConnected) opener.focus();
  }

  function latest() {
    setSearch({ before: undefined }, { replace: true });
    retry();
    heading?.focus();
  }

  async function confirm() {
    const choice = selected();
    const session = signedIn(state());
    if (!choice || !session || pending()) return;
    setPending(true);
    setError(null);
    try {
      const result = await revertDashboardEntry({
        projectId: props.project.id,
        target: choice.entry.revision,
        expectedHead: choice.expectedHead,
        csrfToken: session.csrfToken,
      });
      // The project layout can change while the network request is in flight.
      if (!dialog?.isConnected) return;
      if (result.kind === "reverted") {
        dismiss(false);
        setFeedback({ kind: "saved", text: `Reverted revision ${choice.entry.revision} in revision ${result.revision}.` });
        latest();
      } else if (result.status === 401) {
        dismiss(false);
        void reload().catch(() => undefined);
      } else if (result.error?.code === "dashboard_revert_stale_head"
        || result.error?.code === "dashboard_save_authority_changed" || result.status === 403) {
        dismiss(false);
        setFeedback({ kind: "refresh", text: result.error?.message ?? "The dashboard or your access changed." });
        latest();
      } else {
        setError(result.error ?? { message: "The dashboard could not be reverted. Try again." });
      }
    } catch {
      if (dialog?.isConnected) setError({ message: "The revert could not be confirmed. Reload the changelog before trying again." });
    } finally {
      setPending(false);
    }
  }

  return (
    <section class={styles.page} aria-labelledby="changelog-title">
      <header class={styles.header}>
        <p class={styles.project}>{props.project.org.name} / {props.project.name}</p>
        <h1 id="changelog-title" tabindex="-1" ref={heading}>Changelog</h1>
      </header>
      <span role="status" class="sr-only">{feedback()?.text}</span>
      <Show when={feedback()}>
        {(notice) => (
          <Notice tone="info" title={notice().text}>
            {notice().kind === "refresh" ? "Review the latest revision before trying again." : undefined}
          </Notice>
        )}
      </Show>
      <Show when={`${before() ?? ""}:${attempt()}`} keyed>
        {(_key) => (
          <Errored fallback={(failure) => <LoadFailure error={failure()} onRetry={retry} />}>
            <Loading fallback={<div class={styles.center}><Spinner label="Loading dashboard history" /></div>}>
              <Entries project={props.project} before={before()} onRevert={showRevert} userId={signedIn(state())?.user.id} />
            </Loading>
          </Errored>
        )}
      </Show>
      <dialog ref={dialog} class={styles.dialog} aria-labelledby="revert-title" aria-describedby="revert-explanation"
        aria-busy={pending() ? "true" : undefined} onCancel={(event) => {
          event.preventDefault();
          if (!pending()) dismiss(true);
        }}>
        <h2 id="revert-title">Revert revision {selected()?.entry.revision}?</h2>
        <p id="revert-explanation">Bind will undo this entry’s changes and save a new dashboard revision.</p>
        <Show when={error()}>
          {(problem) => <Notice tone="danger" title={problem().message}>{problem().fix}</Notice>}
        </Show>
        <div class={styles.dialogActions}>
          <Button autofocus aria-disabled={pending() ? "true" : undefined} onClick={() => { if (!pending()) dismiss(true); }}>Cancel</Button>
          <Button variant="primary" aria-disabled={pending() ? "true" : undefined} onClick={() => { void confirm(); }}>
            {pending() ? "Reverting…" : "Revert revision"}
          </Button>
        </div>
      </dialog>
    </section>
  );
}

function Entries(props: {
  project: Project;
  before: DashboardRevision | null;
  userId?: string | undefined;
  onRevert: (selection: RevertSelection) => void;
}) {
  const history = createMemo(() => fetchDashboardHistory(props.project.id, props.before));
  const basePath = () => projectPath(props.project, "changelog");
  return (
    <Show when={history().entries.length > 0} fallback={
      <div class={styles.empty}>
        <h2>{props.before ? "No earlier revisions" : "No dashboard changes yet"}</h2>
        <p>{props.before ? "Open the latest revision to return to the changelog." : "Dashboard revisions appear here after the first save."}</p>
        <Show when={props.before}><a class={buttonClass({ size: "sm" })} href={basePath()}>Latest revisions</a></Show>
      </div>
    }>
      <div class={styles.listHead}>
        <h2>Dashboard revisions</h2>
        <Show when={history().head_revision}>{(head) => <p>Current revision <span>{head()}</span></p>}</Show>
      </div>
      <ol class={styles.list} aria-label="Dashboard revisions">
        <For each={history().entries}>
          {(entry) => (
            <li class={styles.entry}>
              <EntryCard entry={entry} userId={props.userId} action={
                <Show when={history().can_revert ? history().head_revision : null}>
                  {(head) => <Button size="sm" aria-label={`Revert revision ${entry.revision}`}
                    onClick={(event) => props.onRevert({ entry, expectedHead: head(), opener: event.currentTarget })}>
                    Revert
                  </Button>}
                </Show>
              } />
            </li>
          )}
        </For>
      </ol>
      <Show when={props.before || history().next_before}>
        <nav class={styles.pagination} aria-label="Changelog pages">
          <Show when={props.before}><a class={buttonClass({ size: "sm" })} href={basePath()}>Latest revisions</a></Show>
          <Show when={history().next_before}>
            {(cursor) => <a class={buttonClass({ size: "sm" })} href={`${basePath()}?before=${cursor()}`}>Older revisions</a>}
          </Show>
        </nav>
      </Show>
    </Show>
  );
}

function actorLabel(actor: DashboardEntry["actor"], userId: string | undefined): string {
  switch (actor.kind) {
    case "user": return actor.id === userId ? "You" : `User ${actor.id}`;
    case "agent": return `Agent ${actor.id}`;
    case "chat": return `Chat ${actor.id}`;
    default: {
      const exhaustive: never = actor.kind;
      return exhaustive;
    }
  }
}

function EntryCard(props: { entry: DashboardEntry; userId?: string | undefined; action: JSX.Element }) {
  const entry = () => props.entry;
  return (
    <>
      <div class={styles.entryHead}>
        <div class={styles.identity}>
          <div class={styles.meta}>
            <span class={styles.revision}>Revision {entry().revision}</span>
            <time datetime={entry().created_at.toISOString()}>{dateTime(entry().created_at)}</time>
          </div>
          <h3>{entry().summary}</h3>
          <p class={styles.actor}>{actorLabel(entry().actor, props.userId)}</p>
        </div>
        {props.action}
      </div>
      <Show when={entry().reverts_revision}>{(target) => <p class={styles.linked}>Reverts revision {target()}</p>}</Show>
      <Show when={entry().changes.length > 0} fallback={<p class={styles.linked}>No item or page changes recorded.</p>}>
        <ul class={styles.changes} aria-label="Changes">
          <For each={entry().changes}>{(change) => <ChangeRow change={change} />}</For>
        </ul>
      </Show>
      <Show when={entry().suggested > 0}>
        <p class={styles.linked}>{entry().suggested} {entry().suggested === 1 ? "suggestion" : "suggestions"}</p>
      </Show>
    </>
  );
}

function ChangeRow(props: { change: DashboardChange | null }) {
  const references = createMemo(() => {
    const change = props.change;
    if (!change) return [];
    return [change.page, ...(change.pages ?? []), change.item, ...(change.items ?? [])]
      .filter((value) => value !== undefined);
  });
  return (
    <li class={styles.change}>
      <div class={styles.changeHeading}>
        <strong>{props.change ? CHANGE_LABELS.get(props.change.op) ?? "Dashboard change" : "Change details unavailable"}</strong>
        <For each={references()}>{(ref) => <code>{ref}</code>}</For>
      </div>
      <Show when={props.change?.reason}>{(reason) => <p>{reason()}</p>}</Show>
    </li>
  );
}
