import { createSignal, Match, onSettled, Switch, useContext } from "solid-js";
import { useNavigate } from "@solidjs/router";
import { confirmGitHubSignIn, type GitHubCallback, type Refusal } from "../api/auth.ts";
import { useDocumentTitle } from "../lib/title.ts";
import { SessionContext } from "../session/session.tsx";
import { buttonClass } from "../ui/button.tsx";
import { CenteredCard } from "../ui/centered-card.tsx";
import { Notice } from "../ui/notice.tsx";
import { Spinner } from "../ui/spinner.tsx";
import styles from "./message.module.css";

const CONFIRM_PATH = "/login/github/confirm";

type Confirmation = { kind: "confirming" } | { kind: "incomplete" } | ({ kind: "refused" } & Refusal) | { kind: "failed" };

function parseCallback(hash: string): GitHubCallback | null {
  const params = new URLSearchParams(hash.slice(1));
  const code = params.get("code");
  const state = params.get("state");
  return code && state ? { code, state } : null;
}

// The router writes history only after its transition settles, so the code leaves the address bar
// and the history entry here, before the request that spends it is sent.
function takeCallback(): GitHubCallback | null {
  const callback = parseCallback(window.location.hash);
  window.history.replaceState(window.history.state, "", CONFIRM_PATH);
  return callback;
}

export function GitHubConfirm() {
  const { reload } = useContext(SessionContext);
  const navigate = useNavigate();
  const [confirmation, setConfirmation] = createSignal<Confirmation>({ kind: "confirming" });
  useDocumentTitle(() => "Sign in");

  onSettled(() => {
    const callback = takeCallback();
    navigate(CONFIRM_PATH, { replace: true });
    if (!callback) {
      setConfirmation({ kind: "incomplete" });
      return;
    }
    confirmGitHubSignIn(callback).then(
      (result) => {
        if (result.kind === "signed_in") {
          reload();
          navigate(result.returnTo, { replace: true });
        } else {
          setConfirmation(result);
        }
      },
      () => setConfirmation({ kind: "failed" }),
    );
  });

  const refusal = () => {
    const c = confirmation();
    return c.kind === "refused" ? c : null;
  };

  return (
    <CenteredCard>
      <Switch>
        <Match when={confirmation().kind === "confirming"}>
          <div class={styles.message}>
            <h1>Signing you in</h1>
            <Spinner label="Finishing GitHub sign-in" />
          </div>
        </Match>
        <Match when={confirmation().kind === "incomplete"}>
          <div class={styles.message}>
            <h1>GitHub sign-in did not finish</h1>
            <p>GitHub sent you back without a sign-in code. If you cancelled on GitHub, nothing changed. Start again to sign in.</p>
            <div class={styles.actions}>
              <a class={buttonClass({ variant: "primary" })} href="/login">
                Back to sign in
              </a>
            </div>
          </div>
        </Match>
        <Match when={refusal()}>
          {(r) => (
            <div class={styles.message}>
              <h1>Bind could not sign you in</h1>
              <Notice tone="danger" title={r().message}>
                {r().fix}
              </Notice>
              <div class={styles.actions}>
                <a class={buttonClass({ variant: "secondary" })} href="/login">
                  Back to sign in
                </a>
              </div>
            </div>
          )}
        </Match>
        <Match when={confirmation().kind === "failed"}>
          <div class={styles.message}>
            <h1>Bind could not finish signing you in</h1>
            <Notice tone="danger" title="The sign-in service did not answer.">
              Check your connection, then start again. Each GitHub sign-in works only once.
            </Notice>
            <div class={styles.actions}>
              <a class={buttonClass({ variant: "primary" })} href="/login">
                Back to sign in
              </a>
            </div>
          </div>
        </Match>
      </Switch>
    </CenteredCard>
  );
}
