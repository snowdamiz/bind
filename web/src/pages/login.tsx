import { createEffect, createMemo, createSignal, flush, Match, onSettled, Show, Switch, useContext } from "solid-js";
import { useSearchParams } from "@solidjs/router";
import githubIcon from "../icons/github.svg?raw";
import mailIcon from "lucide-static/icons/mail.svg?raw";
import { githubSignInUrl, requestMagicLink } from "../api/auth.ts";
import { focusVisibleAfter } from "../lib/focus.ts";
import { safeReturnTo } from "../lib/return-to.ts";
import { useDocumentTitle } from "../lib/title.ts";
import { SessionContext } from "../session/session.tsx";
import { useRedirect } from "../session/redirect.ts";
import { Button, buttonClass, CenteredCard, displayClass, Icon, Spinner, TextField } from "#design";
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
  let form!: HTMLFormElement;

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

  function edit(email: string, error: string | null, focusVisible: boolean) {
    setStep({ kind: "editing", email, error });
    // Render the form and its error before focus moves there.
    flush();
    form.querySelector<HTMLInputElement>("input[name=email]")?.focus({ focusVisible });
  }

  async function submit(event: SubmitEvent) {
    event.preventDefault();
    if (step().kind === "sending") return;
    const email = String(new FormData(form).get("email") ?? "").trim();
    setStep({ kind: "sending", email });
    let error: string;
    try {
      const result = await requestMagicLink({ email, returnTo: returnTo() });
      if (result.kind === "sent") {
        setStep({ kind: "sent", email });
        return;
      }
      error = result.fix ? `${result.message} ${result.fix}` : result.message;
    } catch {
      error = "dipper could not send the link. Check your connection and try again.";
    }
    edit(email, error, focusVisibleAfter());
  }

  return (
    <CenteredCard
      footer={<p class={styles.footnote}>New to dipper? Signing in creates your account.</p>}
    >
      <Switch>
        <Match when={sentTo()}>
          {(email) => <CheckInbox email={email()} onBack={(click) => edit(email(), null, focusVisibleAfter(click))} />}
        </Match>
        <Match when={sentTo() === null}>
          <div class={styles.heading}>
            <h1 class={displayClass("2xs")}>Sign in to dipper</h1>
            <p>Continue with GitHub, or get a sign-in link by email.</p>
          </div>
          <a class={buttonClass({ variant: "primary", size: "lg", block: true })} href={githubSignInUrl(returnTo())} target="_self">
            <Icon svg={githubIcon} />
            Continue with GitHub
          </a>
          <div class={styles.divider} role="separator">
            <span>or</span>
          </div>
          <form ref={form} class={styles.form} onSubmit={submit}>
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
            {/* Disabling the focused button would drop focus to the body. */}
            <Button type="submit" size="lg" block aria-disabled={step().kind === "sending" ? "true" : undefined}>
              <Icon svg={mailIcon} />
              {step().kind === "sending" ? "Sending link…" : "Email me a sign-in link"}
            </Button>
            {/* After Enter in the field, focus is already there and moves nowhere, so only an alert
                reads the message out. */}
            <Show when={emailError()}>
              {(error) => (
                <p class="sr-only" role="alert">
                  {error()}
                </p>
              )}
            </Show>
          </form>
        </Match>
      </Switch>
    </CenteredCard>
  );
}

function CheckInbox(props: { email: string; onBack: (click: MouseEvent) => void }) {
  let heading: HTMLHeadingElement | undefined;
  onSettled(() => heading?.focus());
  return (
    <div class={styles.sent}>
      <div class={styles.sentIcon}>
        <Icon svg={mailIcon} />
      </div>
      <h1 class={displayClass("2xs")} ref={heading} tabindex="-1">
        Check your inbox
      </h1>
      <p>
        We sent a sign-in link to <strong>{props.email}</strong>. Open it in this browser, and this page signs you in by
        itself.
      </p>
      <Spinner label="Waiting for you to open the link" />
      <p class={styles.hint}>The link works once, for 15 minutes.</p>
      <Button variant="ghost" onClick={props.onBack}>
        Use a different email
      </Button>
    </div>
  );
}
