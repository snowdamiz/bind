import * as v from "valibot";
import { apiUrl, readBody, readError, send, unexpectedStatus, type ApiErrorBody } from "./client.ts";
import { safeReturnTo } from "../lib/return-to.ts";

export function githubSignInUrl(returnTo: string): string {
  return apiUrl(`/v1/auth/github/start?return_to=${encodeURIComponent(returnTo)}`);
}

export type Refusal = { message: string; fix: string | null };

function refusal(error: ApiErrorBody): Refusal {
  return { message: error.message, fix: error.fix ?? null };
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

const Confirmed = v.object({ return_to: v.string() });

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
