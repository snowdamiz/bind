import * as v from "valibot";
import { readBody, readError, send, unexpectedStatus, type ApiErrorBody } from "./client.ts";
import { safeReturnTo } from "../lib/return-to.ts";

export type Refusal = { message: string; fix: string | null };

function refusal(error: ApiErrorBody): Refusal {
  return { message: error.message, fix: error.fix ?? null };
}

const Confirmed = v.object({ return_to: v.string() });

const GITHUB_AUTHORIZE = "https://github.com/login/oauth/authorize";

export function isAuthorizationUrl(raw: string, appOrigin: string): boolean {
  if (!URL.canParse(raw)) return false;
  const url = new URL(raw);
  if (url.username || url.password) return false;
  const isGitHubAuthorizePage = url.origin + url.pathname === GITHUB_AUTHORIZE;
  const staysOnBind = url.origin === appOrigin;
  return isGitHubAuthorizePage || staysOnBind;
}

const Started = v.object({
  authorization_url: v.pipe(
    v.string(),
    v.check((url) => isAuthorizationUrl(url, window.location.origin), "authorization_url is not GitHub's authorize page"),
  ),
});

type GitHubStart = { kind: "redirect"; authorizationUrl: string } | ({ kind: "refused" } & Refusal);

export async function startGitHubSignIn(returnTo: string): Promise<GitHubStart> {
  const path = "/v1/auth/github/start";
  const response = await send(path, { method: "POST", json: { return_to: returnTo } });
  if (response.ok) {
    const body = await readBody(path, response, Started);
    return { kind: "redirect", authorizationUrl: body.authorization_url };
  }
  const error = await readError(response);
  if (error && response.status < 500) return { kind: "refused", ...refusal(error) };
  throw unexpectedStatus(path, response, error);
}

export type GitHubCallback = { code: string; state: string };

type GitHubConfirmation = { kind: "signed_in"; returnTo: string } | ({ kind: "refused" } & Refusal);

export async function confirmGitHubSignIn(callback: GitHubCallback): Promise<GitHubConfirmation> {
  const path = "/v1/auth/github/confirm";
  const response = await send(path, { method: "POST", json: { code: callback.code, state: callback.state } });
  if (response.ok) {
    const body = await readBody(path, response, Confirmed);
    return { kind: "signed_in", returnTo: safeReturnTo(body.return_to) };
  }
  const error = await readError(response);
  if (error && response.status < 500) return { kind: "refused", ...refusal(error) };
  throw unexpectedStatus(path, response, error);
}

type MagicLinkRequest = { kind: "sent" } | ({ kind: "refused" } & Refusal);

export async function requestMagicLink(input: { email: string; returnTo: string }): Promise<MagicLinkRequest> {
  const path = "/v1/auth/email";
  const response = await send(path, { method: "POST", json: { email: input.email, return_to: input.returnTo } });
  if (response.ok) return { kind: "sent" };
  const error = await readError(response);
  if (error && response.status < 500) return { kind: "refused", ...refusal(error) };
  throw unexpectedStatus(path, response, error);
}

type MagicLinkConfirmation =
  | { kind: "signed_in"; returnTo: string }
  | { kind: "other_browser" }
  | { kind: "expired" }
  | ({ kind: "refused" } & Refusal);

export async function confirmMagicLink(token: string): Promise<MagicLinkConfirmation> {
  const path = "/v1/auth/email/confirm";
  const response = await send(path, { method: "POST", json: { token } });
  if (response.ok) {
    const body = await readBody(path, response, Confirmed);
    return { kind: "signed_in", returnTo: safeReturnTo(body.return_to) };
  }
  const error = await readError(response);
  if (!error || response.status >= 500) throw unexpectedStatus(path, response, error);
  switch (error.code) {
    case "login_link_other_browser":
      return { kind: "other_browser" };
    case "login_link_expired":
      return { kind: "expired" };
    default:
      return { kind: "refused", ...refusal(error) };
  }
}

export async function signOut(csrfToken: string): Promise<void> {
  const path = "/v1/auth/logout";
  const response = await send(path, { method: "POST", json: {}, csrfToken });
  if (!response.ok) throw unexpectedStatus(path, response, await readError(response));
}
