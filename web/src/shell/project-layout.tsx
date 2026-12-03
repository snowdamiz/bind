import { createEffect, createMemo, For, Show, useContext } from "solid-js";
import type { JSX } from "@solidjs/web";
import { useLocation, useParams } from "@solidjs/router";
import { findProject, type Project, type Session } from "../api/session.ts";
import { AREAS } from "../lib/areas.ts";
import { rememberProject } from "../lib/last-project.ts";
import { loginPath, projectPath } from "../lib/paths.ts";
import { useDocumentTitle } from "../lib/title.ts";
import { useRedirect } from "../session/redirect.ts";
import { SessionContext, signedIn } from "../session/session.tsx";
import { displayClass, Icon, Logo } from "#design";
import { MenuSheet } from "./menu-sheet.tsx";
import { ProjectContext } from "./project-context.ts";
import { ProjectSwitcher } from "./project-switcher.tsx";
import { SignOutButton } from "./sign-out-button.tsx";
import styles from "./project-layout.module.css";

export function ProjectLayout(props: { children?: JSX.Element }) {
  const { state } = useContext(SessionContext);
  const params = useParams();
  const location = useLocation();
  const session = createMemo(() => signedIn(state()));
  const project = createMemo(() => {
    const s = session();
    return s ? findProject(s, params.org ?? "", params.project ?? "") : undefined;
  });

  useRedirect(() => (session() ? null : loginPath(location.pathname + location.search)));
  createEffect(project, (p) => {
    if (p) rememberProject(p);
  });

  return (
    <Show when={session()}>
      {(s) => (
        <Frame session={s()} project={project()}>
          <Show when={project()} fallback={<ProjectNotFound org={params.org ?? ""} project={params.project ?? ""} />}>
            {(p) => <ProjectContext value={p}>{props.children}</ProjectContext>}
          </Show>
        </Frame>
      )}
    </Show>
  );
}

function Frame(props: { session: Session; project: Project | undefined; children: JSX.Element }) {
  return (
    <div class={styles.frame}>
      <a class="skip-link" href="#main" target="_self">
        Skip to content
      </a>
      <MenuSheet project={props.project}>
        <Navigation session={props.session} project={props.project} />
      </MenuSheet>
      <aside class={styles.sidebar}>
        <div class={styles.brand}>
          <Logo />
        </div>
        <Navigation session={props.session} project={props.project} />
      </aside>
      <main id="main" class={styles.main} tabindex="-1">
        {props.children}
      </main>
    </div>
  );
}

function Navigation(props: { session: Session; project: Project | undefined }) {
  return (
    <>
      <ProjectSwitcher session={props.session} current={props.project} />
      <Show when={props.project}>
        {(p) => (
          <nav class={styles.nav} aria-label="Project">
            <ul>
              <For each={AREAS}>
                {(area) => (
                  <li>
                    <a class={styles.navLink} href={projectPath(p(), area.slug)}>
                      <Icon svg={area.icon} />
                      {area.label}
                    </a>
                  </li>
                )}
              </For>
            </ul>
          </nav>
        )}
      </Show>
      <div class={styles.account}>
        <div class={styles.user}>
          <span class={styles.avatar} aria-hidden="true">
            {initials(props.session.user.displayName)}
          </span>
          <span class={styles.userText}>
            <span class={styles.userName}>{props.session.user.displayName}</span>
            <span class={styles.userEmail}>{props.session.user.email}</span>
          </span>
        </div>
        <SignOutButton />
      </div>
    </>
  );
}

function initials(name: string): string {
  const letters = name
    .split(/[\s@._-]+/)
    .filter(Boolean)
    .slice(0, 2)
    .map((part) => part[0]?.toUpperCase());
  return letters.join("") || "?";
}

function ProjectNotFound(props: { org: string; project: string }) {
  useDocumentTitle(() => "Project not found");
  return (
    <div class={styles.notFound}>
      <h1 class={displayClass("xs")}>Project not found</h1>
      <p>
        There is no project <code>{`${props.org}/${props.project}`}</code> that you can open. It may have been renamed, or you may not have access. Pick a project from the switcher.
      </p>
    </div>
  );
}
