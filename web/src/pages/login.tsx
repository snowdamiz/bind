import { createEffect, createMemo, createSignal, Match, onSettled, Switch, useContext } from "solid-js";
import { useSearchParams } from "@solidjs/router";
import githubIcon from "../icons/github.svg?raw";
import mailIcon from "lucide-static/icons/mail.svg?raw";
import { githubSignInUrl, requestMagicLink } from "../api/auth.ts";
import { safeReturnTo } from "../lib/return-to.ts";
import { useDocumentTitle } from "../lib/title.ts";
import { SessionContext } from "../session/session.tsx";
import { useRedirect } from "../session/redirect.ts";
import { Button, buttonClass } from "../ui/button.tsx";
import { CenteredCard } from "../ui/centered-card.tsx";
import { Icon } from "../ui/icon.tsx";
import { Spinner } from "../ui/spinner.tsx";
import { TextField } from "../ui/text-field.tsx";
import styles from "./login.module.css";

const POLL_MS = 2000;

type EmailStep =
  | { kind: "editing"; email: string; error: string | null }
  | { kind: "sending"; email: string }
  | { kind: "sent"; email: string };

export function Login() {
  const { state, reload } = useContext(SessionContext);
  const [search] = useSearchParams();
  const returnTo = createMemo(() => safeReturnTo(typeof search.return_to === "string" ? search.return_to : null));
  const [step, setStep] = createSignal<EmailStep>({ kind: "editing", email: "", error: null });

  useRedirect(() => (state().kind === "signed_in" ? returnTo() : null));

  const sentTo = createMemo(() => {
    const s = step();
    return s.kind === "sent" ? s.email : null;
  });
  const emailError = createMemo(() => {
    const s = step();
    return s.kind === "editing" ? s.error : null;
  });
  useDocumentTitle(() => (sentTo() === null ? "Sign in" : "Check your inbox"));

  const waiting = createMemo(() => sentTo() !== null);
  createEffect(waiting, (isWaiting) => {
    if (!isWaiting) return;
    const timer = setInterval(reload, POLL_MS);
    window.addEventListener("focus", reload);
    return () => {
      clearInterval(timer);
      window.removeEventListener("focus", reload);
    };
  });

  async function submit(event: SubmitEvent & { currentTarget: HTMLFormElement }) {
    event.preventDefault();
    const email = String(new FormData(event.currentTarget).get("email") ?? "").trim();
    setStep({ kind: "sending", email });
    try {
      const result = await requestMagicLink({ email, returnTo: returnTo() });
      setStep(
        result.kind === "sent"
          ? { kind: "sent", email }
          : { kind: "editing", email, error: result.fix ? `${result.message} ${result.fix}` : result.message },
      );
    } catch {
      setStep({ kind: "editing", email, error: "Logturn could not send the link. Check your connection and try again." });
    }
  }

  return (
    <CenteredCard
      footer={<p class={styles.footnote}>New to Logturn? Signing in creates your account.</p>}
    >
      <Switch>
        <Match when={sentTo()}>
          {(email) => <CheckInbox email={email()} onBack={() => setStep({ kind: "editing", email: email(), error: null })} />}
        </Match>
        <Match when={sentTo() === null}>
          <div class={styles.heading}>
            <h1>Sign in to Logturn</h1>
            <p>Continue with GitHub, or get a sign-in link by email.</p>
          </div>
          <a class={buttonClass({ variant: "primary", size: "lg", block: true })} href={githubSignInUrl(returnTo())} target="_self">
            <Icon svg={githubIcon} />
            Continue with GitHub
          </a>
          <div class={styles.divider} role="separator">
            <span>or</span>
          </div>
          <form class={styles.form} onSubmit={submit}>
            <TextField
              label="Work email"
              name="email"
              type="email"
              autocomplete="email"
              placeholder="you@company.com"
              required
              defaultValue={step().email}
              error={emailError()}
            />
            <Button type="submit" size="lg" block disabled={step().kind === "sending"}>
              <Icon svg={mailIcon} />
              {step().kind === "sending" ? "Sending link…" : "Email me a sign-in link"}
            </Button>
          </form>
        </Match>
      </Switch>
    </CenteredCard>
  );
}

function CheckInbox(props: { email: string; onBack: () => void }) {
  let heading: HTMLHeadingElement | undefined;
  onSettled(() => heading?.focus());
  return (
    <div class={styles.sent}>
      <div class={styles.sentIcon}>
        <Icon svg={mailIcon} />
      </div>
      <h1 ref={heading} tabindex="-1">
        Check your inbox
      </h1>
      <p>
        We sent a sign-in link to <strong>{props.email}</strong>. Open it in this browser, and this page signs you in by
        itself.
      </p>
      <Spinner label="Waiting for you to open the link" />
      <p class={styles.hint}>The link works once, for 15 minutes.</p>
      <Button variant="ghost" onClick={() => props.onBack()}>
        Use a different email
      </Button>
    </div>
  );
}
