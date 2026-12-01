import { createMemo, Show, useContext } from "solid-js";
import { useLocation, useParams } from "@solidjs/router";
import { loginPath, projectPath } from "../lib/paths.ts";
import { NotFound } from "../pages/not-found.tsx";
import { useRedirect } from "../session/redirect.ts";
import { SessionContext, signedIn } from "../session/session.tsx";

export function ProjectIndex() {
  const params = useParams();
  useRedirect(() => projectPath({ slug: params.project ?? "", org: { slug: params.org ?? "" } }));
  return null;
}

export function OrgIndex() {
  const { state } = useContext(SessionContext);
  const params = useParams();
  const location = useLocation();
  const target = createMemo(() => {
    const session = signedIn(state());
    if (!session) return loginPath(location.pathname);
    const project = session.orgs.find((org) => org.slug === params.org)?.projects[0];
    return project ? projectPath(project) : null;
  });
  useRedirect(target);
  return (
    <Show when={target() === null}>
      <NotFound />
    </Show>
  );
}
