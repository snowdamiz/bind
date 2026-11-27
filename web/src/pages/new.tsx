import { createMemo, createSignal, flush, Show, useContext } from "solid-js";
import { useNavigate } from "@solidjs/router";
import { ApiFailure } from "../api/client.ts";
import { createOnboarding } from "../api/onboarding.ts";
import type { Session } from "../api/session.ts";
import type { Refusal } from "../api/auth.ts";
import { loginPath, repoOnboardingPath } from "../lib/paths.ts";
import { slugify, suggestNames } from "../lib/slug.ts";
import { useDocumentTitle } from "../lib/title.ts";
import { keepFreshInstall } from "../onboarding/fresh-install.ts";
import {
  DETAIL_FIELDS,
  fieldErrors,
  onboardingInput,
  trimFields,
  type FieldErrors,
  type FieldName,
  type Fields,
} from "../onboarding/new-form.ts";
import { useRedirect } from "../session/redirect.ts";
import { SessionContext, signedIn } from "../session/session.tsx";
import { SignOutButton } from "../shell/sign-out-button.tsx";
import { Button } from "../ui/button.tsx";
import { CenteredCard } from "../ui/centered-card.tsx";
import { Notice } from "../ui/notice.tsx";
import { TextField } from "../ui/text-field.tsx";
import styles from "./new.module.css";

const DEFAULT_ENV = "production";

type FormState = { kind: "editing"; errors: FieldErrors; refusal: Refusal | null } | { kind: "creating" };

export function NewProject() {
  const { state } = useContext(SessionContext);
  const session = createMemo(() => signedIn(state()));
  useDocumentTitle(() => "Create your project");
  useRedirect(() => (session() ? null : loginPath("/new")));
  return <Show when={session()}>{(s) => <NewProjectForm session={s()} />}</Show>;
}

function NewProjectForm(props: { session: Session }) {
  const { reload } = useContext(SessionContext);
  const navigate = useNavigate();
  const suggested = suggestNames(props.session.user);

  const [orgName, setOrgName] = createSignal(suggested.org);
  const [projectName, setProjectName] = createSignal(suggested.project);
  const [orgSlugEdit, setOrgSlugEdit] = createSignal<string | null>(null);
  const [projectSlugEdit, setProjectSlugEdit] = createSignal<string | null>(null);
  const [serviceEdit, setServiceEdit] = createSignal<string | null>(null);
  const [env, setEnv] = createSignal(DEFAULT_ENV);
  const [detailsOpen, setDetailsOpen] = createSignal(false);
  const [form, setForm] = createSignal<FormState>({ kind: "editing", errors: {}, refusal: null });

  const orgSlug = () => orgSlugEdit() ?? slugify(orgName());
  const projectSlug = () => projectSlugEdit() ?? slugify(projectName());
  const service = () => serviceEdit() ?? projectSlug();

  const errors = (): FieldErrors => {
    const f = form();
    return f.kind === "editing" ? f.errors : {};
  };
  const refusal = () => {
    const f = form();
    return f.kind === "editing" ? f.refusal : null;
  };
  const creating = () => form().kind === "creating";

  let formElement: HTMLFormElement | undefined;

  function showErrors(next: FieldErrors, nextRefusal: Refusal | null = null) {
    if (DETAIL_FIELDS.some((name) => next[name])) setDetailsOpen(true);
    setForm({ kind: "editing", errors: next, refusal: nextRefusal });
    flush();
    formElement?.querySelector<HTMLInputElement>('[aria-invalid="true"]')?.focus();
  }

  async function submit(event: SubmitEvent) {
    event.preventDefault();
    if (creating()) return;
    const fields: Fields = trimFields({
      orgName: orgName(),
      orgSlug: orgSlug(),
      projectName: projectName(),
      projectSlug: projectSlug(),
      service: service(),
      env: env(),
    });
    const following = new Set<FieldName>();
    if (orgSlugEdit() === null) following.add("orgSlug");
    if (projectSlugEdit() === null) following.add("projectSlug");
    if (serviceEdit() === null) following.add("service");
    const problems = fieldErrors(fields, following);
    if (Object.keys(problems).length > 0) return showErrors(problems);

    const { user, csrfToken } = props.session;
    setForm({ kind: "creating" });
    let result: Awaited<ReturnType<typeof createOnboarding>>;
    try {
      result = await createOnboarding(onboardingInput(fields), csrfToken);
    } catch (error) {
      const fix = error instanceof ApiFailure ? error.message : "Check your connection and try again.";
      return showErrors({}, { message: "Bind could not create the project.", fix });
    }
    switch (result.kind) {
      case "created":
        keepFreshInstall({ projectId: result.project.id, userId: user.id }, {
          service: fields.service, env: result.env, keys: result.keys,
        });
        await reload().catch(() => undefined);
        navigate(repoOnboardingPath({ slug: result.project.slug, org: result.org }));
        return;
      case "slug_taken":
        return showErrors({ orgSlug: [result.error.message, result.error.fix].filter(Boolean).join(" ") });
      case "refused":
        return showErrors({}, { message: result.error.message, fix: result.error.fix ?? null });
      case "signed_out":
        await reload().catch(() => undefined);
        return showErrors({}, { message: "Your session ended.", fix: "Sign in again, then create the project." });
      default: {
        const exhaustive: never = result;
        return exhaustive;
      }
    }
  }

  return (
    <CenteredCard
      footer={
        <div class={styles.footer}>
          <p>
            Signed in as <strong>{props.session.user.email}</strong>. Joining a team instead? Ask an owner to invite this
            address.
          </p>
          <SignOutButton />
        </div>
      }
    >
      <div class={styles.heading}>
        <h1>Create your project</h1>
        <p>An organization holds your team and billing. Each project gets its own keys, logs and dashboards.</p>
      </div>
      <form ref={(el) => (formElement = el)} class={styles.form} onSubmit={submit} novalidate>
        <fieldset class={styles.fields} disabled={creating()}>
          <TextField
            label="Organization name"
            name="org_name"
            autocomplete="organization"
            value={orgName()}
            onInput={setOrgName}
            error={errors().orgName ?? null}
          />
          <TextField
            label="Project name"
            name="project_name"
            autocomplete="off"
            value={projectName()}
            onInput={setProjectName}
            hint={`Its address will be /${orgSlug() || "…"}/${projectSlug() || "…"}`}
            error={errors().projectName ?? null}
          />
          <details class={styles.details} open={detailsOpen()} onToggle={(event) => setDetailsOpen(event.currentTarget.open)}>
            <summary>Addresses, service and environment</summary>
            <div class={styles.detailFields}>
              <TextField
                label="Organization URL name"
                name="org_slug"
                autocomplete="off"
                spellcheck={false}
                value={orgSlug()}
                onInput={setOrgSlugEdit}
                error={errors().orgSlug ?? null}
              />
              <TextField
                label="Project URL name"
                name="project_slug"
                autocomplete="off"
                spellcheck={false}
                value={projectSlug()}
                onInput={setProjectSlugEdit}
                error={errors().projectSlug ?? null}
              />
              <TextField
                label="Service"
                name="service"
                autocomplete="off"
                spellcheck={false}
                value={service()}
                onInput={setServiceEdit}
                hint="The name your app reports its logs under. The public key for device apps is bound to it."
                error={errors().service ?? null}
              />
              <TextField
                label="Environment"
                name="env"
                autocomplete="off"
                spellcheck={false}
                value={env()}
                onInput={setEnv}
                hint="Such as production, staging or development."
                error={errors().env ?? null}
              />
            </div>
          </details>
        </fieldset>
        <Show when={refusal()}>
          {(r) => (
            <Notice tone="danger" title={r().message}>
              {r().fix}
            </Notice>
          )}
        </Show>
        <Button type="submit" variant="primary" size="lg" block disabled={creating()}>
          {creating() ? "Creating project…" : "Create project"}
        </Button>
      </form>
    </CenteredCard>
  );
}
