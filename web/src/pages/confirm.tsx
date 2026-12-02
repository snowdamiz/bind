import { createSignal, Match, onSettled, Switch, useContext } from "solid-js";
import { useNavigate, useSearchParams } from "@solidjs/router";
import { confirmMagicLink, type Refusal } from "../api/auth.ts";
import { useDocumentTitle } from "../lib/title.ts";
import { SessionContext } from "../session/session.tsx";
import { buttonClass, CenteredCard, displayClass, Notice, Spinner } from "#design";
import styles from "./message.module.css";

type Confirmation =
  | { kind: "confirming" }
  | { kind: "other_browser" }
  | { kind: "expired" }
  | ({ kind: "refused" } & Refusal)
  | { kind: "failed" };

export function ConfirmLink() {
  const { reload } = useContext(SessionContext);
  const [search] = useSearchParams();
  const navigate = useNavigate();
  const [confirmation, setConfirmation] = createSignal<Confirmation>({ kind: "confirming" });
  useDocumentTitle(() => "Sign in");

  onSettled(() => {
    const token = typeof search.token === "string" ? search.token : "";
    navigate("/login/confirm", { replace: true });
    if (!token) {
      setConfirmation({ kind: "expired" });
      return;
    }
    confirmMagicLink(token).then(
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
            <h1 class={displayClass("2xs")}>Signing you in</h1>
            <Spinner label="Checking your sign-in link" />
          </div>
        </Match>
        <Match when={confirmation().kind === "other_browser"}>
          <div class={styles.message}>
            <h1 class={displayClass("2xs")}>Open the link in the browser you asked from</h1>
            <p>
              A sign-in link only works in the browser that requested it, so a forwarded or intercepted link is useless
              to anyone else. This link is still unused. To sign in here instead, ask for a new link from this browser.
            </p>
            <div class={styles.actions}>
              <a class={buttonClass({ variant: "primary" })} href="/login">
                Ask for a new link here
              </a>
            </div>
          </div>
        </Match>
        <Match when={confirmation().kind === "expired"}>
          <div class={styles.message}>
            <h1 class={displayClass("2xs")}>This link no longer works</h1>
            <p>Sign-in links work once and expire after 15 minutes. Ask for a new one.</p>
            <div class={styles.actions}>
              <a class={buttonClass({ variant: "primary" })} href="/login">
                Ask for a new link
              </a>
            </div>
          </div>
        </Match>
        <Match when={refusal()}>
          {(r) => (
            <div class={styles.message}>
              <h1 class={displayClass("2xs")}>dipper could not sign you in</h1>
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
            <h1 class={displayClass("2xs")}>dipper could not check your link</h1>
            <Notice tone="danger" title="The sign-in service did not answer.">
              Your link is probably still valid. Check your connection, then open the link again.
            </Notice>
          </div>
        </Match>
      </Switch>
    </CenteredCard>
  );
}
