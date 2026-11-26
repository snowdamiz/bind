import { createMemo, useContext } from "solid-js";
import { firstProject, type SessionState } from "../api/session.ts";
import { recallProject } from "../lib/last-project.ts";
import { projectPath } from "../lib/paths.ts";
import { SessionContext } from "../session/session.tsx";
import { useRedirect } from "../session/redirect.ts";

function homeTarget(state: SessionState): string {
  if (state.kind === "signed_out") return "/login";
  const project = recallProject(state.session) ?? firstProject(state.session);
  return project ? projectPath(project) : "/new";
}

export function Home() {
  const { state } = useContext(SessionContext);
  const target = createMemo(() => homeTarget(state()));
  useRedirect(target);
  return null;
}
