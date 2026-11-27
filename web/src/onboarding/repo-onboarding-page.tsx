import { useLocation } from "@solidjs/router";
import { createMemo, createSignal, For, onCleanup, onSettled, Show, useContext } from "solid-js";
import { ApiFailure } from "../api/client.ts";
import {
  fetchGitHubRepositories, linkGitHubRepositories, parseGitHubCallback, startGitHubConnection,
  type GitHubInstallationId, type GitHubRepoId, type GitHubRepository,
} from "../api/github-connection.ts";
import githubIcon from "../icons/github.svg?raw";
import { installPath } from "../lib/paths.ts";
import { useDocumentTitle } from "../lib/title.ts";
import { SessionContext, signedIn } from "../session/session.tsx";
import { ProjectContext } from "../shell/project-context.ts";
import { Button, buttonClass } from "../ui/button.tsx";
import { CodeBlock } from "../ui/code-block.tsx";
import { Icon } from "../ui/icon.tsx";
import { Notice } from "../ui/notice.tsx";
import { Spinner } from "../ui/spinner.tsx";
import { forgetFreshInstall, freshInstall } from "./fresh-install.ts";
import styles from "./repo-onboarding-page.module.css";

type Scope = {
  projectId: string;
  userId: string;
  csrfToken: string;
  callback: ReturnType<typeof parseGitHubCallback>;
};

export function RepoOnboardingPage() {
  const project = useContext(ProjectContext);
  const { state } = useContext(SessionContext);
  const location = useLocation();
  const callback = createMemo(() => parseGitHubCallback(location.search));
  const scope = createMemo((): Scope | null => {
    const session = signedIn(state());
    if (!session || !project().org.canManageProjects) return null;
    return { projectId: project().id, userId: session.user.id, csrfToken: session.csrfToken, callback: callback() };
  });

  let heading: HTMLHeadingElement | undefined;
  onSettled(() => heading?.focus({ preventScroll: true }));
  useDocumentTitle(() => `Connect GitHub · ${project().name}`);

  return (
    <section class={styles.page} aria-labelledby="repo-onboarding-title">
      <header class={styles.header}>
        <p class={styles.eyebrow}>{project().org.name} / {project().name}</p>
        <h1 id="repo-onboarding-title" ref={heading} tabindex="-1">Connect GitHub</h1>
        <p>Use the read-only Bind GitHub App to connect source repositories to this project.</p>
      </header>
      <Show when={scope()} keyed fallback={<p>Only organization owners and admins can connect repositories.</p>}>
        {(active) => <Connection scope={active} isCurrent={() => scope() === active} />}
      </Show>
      <div class={styles.actions}>
        <a class={buttonClass({ variant: "ghost" })} href={installPath(project())}>
          {callback().kind === "picker" && scope() ? "Continue to SDK installation" : "Connect later"}
        </a>
      </div>
    </section>
  );
}

type ReadState = { kind: "loading" } | { kind: "failed" } | { kind: "ready"; repositories: GitHubRepository[] };

function Connection(props: { scope: Scope; isCurrent: () => boolean }) {
  const { reload } = useContext(SessionContext);
  const { scope } = props;
  const controller = new AbortController();
  const request = { projectId: scope.projectId, csrfToken: scope.csrfToken, signal: controller.signal };
  const isCurrent = () => !controller.signal.aborted && props.isCurrent();
  onCleanup(() => controller.abort());

  const [read, setRead] = createSignal<ReadState>({ kind: "loading" });
  const [starting, setStarting] = createSignal(false);
  const [startFailed, setStartFailed] = createSignal(false);
  const [denied, setDenied] = createSignal(false);
  const [keys, setKeys] = createSignal(freshInstall(scope)?.keys);
  const resetStart = (event: PageTransitionEvent) => {
    if (event.persisted) setStarting(false);
  };
  window.addEventListener("pageshow", resetStart);
  onCleanup(() => window.removeEventListener("pageshow", resetStart));

  function handleRefusal(error: unknown) {
    if (!(error instanceof ApiFailure) || error.reason.kind !== "status") return;
    if (error.reason.status === 401) {
      setDenied(true);
      void reload().catch(() => undefined);
    } else if (error.reason.status === 403 && error.reason.code !== "csrf_mismatch") {
      // Remove actions if the server refuses access after the session was loaded.
      setDenied(true);
    }
  }

  async function start() {
    if (!isCurrent() || starting() || denied()) return;
    setStarting(true);
    setStartFailed(false);
    try {
      const url = await startGitHubConnection(request);
      if (!isCurrent()) return;
      window.location.assign(url);
      forgetFreshInstall(scope);
      setKeys(undefined);
    } catch (error) {
      if (!isCurrent()) return;
      handleRefusal(error);
      setStartFailed(true);
      setStarting(false);
    }
  }

  async function load(installationId: GitHubInstallationId) {
    if (!isCurrent() || starting() || denied()) return;
    setRead({ kind: "loading" });
    try {
      const repositories = await fetchGitHubRepositories({ ...request, installationId });
      if (isCurrent()) setRead({ kind: "ready", repositories });
    } catch (error) {
      if (!isCurrent()) return;
      handleRefusal(error);
      setRead({ kind: "failed" });
    }
  }

  const callback = scope.callback;
  onSettled(() => {
    if (callback.kind === "picker") void load(callback.installationId);
  });

  const connectButton = () => (
    <Button variant="primary" aria-disabled={starting() ? "true" : undefined} onClick={start}>
      <Icon svg={githubIcon} />
      {starting() ? "Opening GitHub…" : startFailed() ? "Try connecting again" : "Connect GitHub"}
    </Button>
  );

  const content = () => {
    if (callback.kind !== "picker") {
      return (
        <>
          <Show when={callback.kind === "invalid"}>
            <Notice tone="danger" title="This GitHub return link is invalid">Start the connection again.</Notice>
          </Show>
          <p>On GitHub, choose <strong>Only select repositories</strong> and grant access to the repositories you want to use.</p>
          <div>{connectButton()}</div>
        </>
      );
    }

    const { installationId } = callback;
    const result = read();
    switch (result.kind) {
      case "loading":
        return <Spinner label="Loading GitHub repositories" />;
      case "failed":
        return (
          <>
            <Notice tone="danger" title="Couldn’t load GitHub repositories">
              Try again to reload this installation. If it is unavailable for this project and account, reconnect on GitHub.
            </Notice>
            <div class={styles.actions}>
              <Button disabled={starting()} onClick={() => void load(installationId)}>Retry repository list</Button>
              {connectButton()}
            </div>
          </>
        );
      case "ready":
        return (
          <Show when={result.repositories.length > 0} fallback={
            <>
              <p>Your GitHub account has no repositories available in this installation for this project.</p>
              <div>{connectButton()}</div>
            </>
          }>
            <RepositoryPicker repositories={result.repositories} onLink={async (repoIds) => {
              if (!isCurrent() || denied()) return;
              try {
                const linked = await linkGitHubRepositories({ ...request, installationId, repoIds });
                if (isCurrent()) return linked;
              } catch (error) {
                if (isCurrent()) {
                  handleRefusal(error);
                  throw error;
                }
              }
            }} />
          </Show>
        );
    }
  };

  return (
    <div class={styles.panel}>
      <Show when={!denied()} fallback={
        <Notice tone="danger" title="GitHub connection access was refused">
          Reload this page to check your current access.
        </Notice>
      }>
        <Show when={keys()}>
          {(ingestKeys) => (
            <details class={styles.keys}>
              <summary>Save your ingest keys before opening GitHub</summary>
              <p>Keep the server key with your application secrets. Choose Connect later to copy the keys with your SDK snippets.</p>
              <CodeBlock label="Server ingest key" code={ingestKeys().server.key} />
              <CodeBlock label="Public ingest key" code={ingestKeys().public.key} />
            </details>
          )}
        </Show>
        <Show when={callback.kind === "picker" && callback.installationId}>
          {(id) => <p class={styles.muted}>GitHub installation <code>{id()}</code></p>}
        </Show>
        {content()}
        <Show when={startFailed()}>
          <Notice tone="danger" title="Couldn’t open GitHub">Try starting the GitHub connection again.</Notice>
        </Show>
      </Show>
    </div>
  );
}

function RepositoryPicker(props: {
  repositories: GitHubRepository[];
  onLink: (ids: readonly GitHubRepoId[]) => Promise<GitHubRepoId[] | undefined>;
}) {
  const [selected, setSelected] = createSignal<readonly GitHubRepoId[]>([]);
  const [linked, setLinked] = createSignal<ReadonlySet<GitHubRepoId>>(
    new Set(props.repositories.filter((repo) => repo.linked).map((repo) => repo.repo_id)),
  );
  const [saving, setSaving] = createSignal(false);
  const [failed, setFailed] = createSignal(false);
  const [linkedCount, setLinkedCount] = createSignal(0);

  async function submit(event: SubmitEvent) {
    event.preventDefault();
    const ids = selected();
    if (saving() || ids.length === 0) return;
    setSaving(true);
    setFailed(false);
    setLinkedCount(0);
    try {
      const confirmed = await props.onLink(ids);
      if (confirmed === undefined) return;
      setLinked((existing) => new Set([...existing, ...confirmed]));
      setSelected(ids.filter((id) => !linked().has(id)));
      setLinkedCount(confirmed.length);
      setFailed(confirmed.length !== ids.length);
    } catch {
      setFailed(true);
    } finally {
      setSaving(false);
    }
  }

  return (
    <form class={styles.form} onSubmit={submit}>
      <fieldset class={styles.repositories} disabled={saving()}>
        <legend>Choose repositories to link</legend>
        <For each={props.repositories}>
          {(repo) => {
            const isLinked = () => linked().has(repo.repo_id);
            return (
              <label class={styles.repository}>
                <input type="checkbox" value={repo.repo_id} disabled={isLinked()}
                  checked={isLinked() || selected().includes(repo.repo_id)}
                  onChange={(event) => {
                    const { checked } = event.currentTarget;
                    setSelected((ids) => checked ? [...ids, repo.repo_id] : ids.filter((id) => id !== repo.repo_id));
                    setFailed(false);
                  }} />
                <span class={styles.repoDetail}>
                  <span class={styles.repoName}>{repo.full_name ?? "Unnamed repository"}</span>
                  <span class={styles.muted}>ID <code>{repo.repo_id}</code> · <code>{repo.default_ref}</code>
                    {repo.private === null ? "" : repo.private ? " · Private" : " · Public"}
                    {isLinked() ? " · Linked" : ""}
                  </span>
                </span>
              </label>
            );
          }}
        </For>
      </fieldset>
      <Show when={failed()}>
        <Notice tone="danger" title="Couldn’t confirm all selected repositories">
          Try linking the remaining selection again.
        </Notice>
      </Show>
      <div class={styles.actions}>
        <Button type="submit" variant="primary" aria-disabled={saving() || selected().length === 0 ? "true" : undefined}>
          {saving() ? "Linking repositories…" : failed() ? "Retry linking repositories" : "Link selected repositories"}
        </Button>
        <span class={styles.muted} role="status">
          {linkedCount() === 1 ? "1 repository linked." : linkedCount() > 1 ? `${linkedCount()} repositories linked.` : ""}
        </span>
      </div>
    </form>
  );
}
