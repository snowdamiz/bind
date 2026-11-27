import { createMemo, Show, useContext } from "solid-js";
import { useDocumentTitle } from "../lib/title.ts";
import { SessionContext, signedIn } from "../session/session.tsx";
import { ProjectContext } from "../shell/project-context.ts";
import { ChatPanel } from "./chat-panel.tsx";
import { chatAdapter } from "./protocol.ts";

export function ChatPage() {
  const project = useContext(ProjectContext);
  const { state } = useContext(SessionContext);
  const scope = createMemo(() => {
    const session = signedIn(state());
    return session ? { projectId: project().id, userId: session.user.id, csrfToken: session.csrfToken } : null;
  }, { equals: (left, right) => left?.projectId === right?.projectId
    && left?.userId === right?.userId && left?.csrfToken === right?.csrfToken });

  useDocumentTitle(() => `Chat · ${project().name}`);

  return (
    <Show when={scope()} keyed>
      {(current) => <ChatPanel scope={current} projectName={project().name} adapter={chatAdapter} />}
    </Show>
  );
}
