import { createMemo, Show, useContext } from "solid-js";
import { firstProject, type SessionState } from "../api/session.ts";
import { recallProject } from "../lib/last-project.ts";
import { projectPath } from "../lib/paths.ts";
import { SessionContext } from "../session/session.tsx";
import { useRedirect } from "../session/redirect.ts";
import { CenteredCard, displayClass } from "#design";
import { SignOutButton } from "../shell/sign-out-button.tsx";
import styles from "./message.module.css";

type HomeTarget = { kind: "redirect"; to: string } | { kind: "no_projects" };

function homeTarget(state: SessionState): HomeTarget {
  if (state.kind === "signed_out") return { kind: "redirect", to: "/login" };
  const project = recallProject(state.session) ?? firstProject(state.session);
  return project ? { kind: "redirect", to: projectPath(project) } : { kind: "no_projects" };
}

export function Home() {
  const { state } = useContext(SessionContext);
  const target = createMemo(() => homeTarget(state()));
  useRedirect(() => {
    const t = target();
    return t.kind === "redirect" ? t.to : null;
  });
  return (
    <Show when={target().kind === "no_projects"}>
      <CenteredCard footer={<SignOutButton />}>
        <div class={styles.message}>
          <h1 class={displayClass("2xs")}>No projects yet</h1>
          <p>
            You are signed in, but no organization has given you access to a project. Ask an owner to invite you, then
            reload this page.
          </p>
        </div>
      </CenteredCard>
    </Show>
  );
}
