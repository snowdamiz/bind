import { randomBytes } from "node:crypto";
import type { IncomingMessage, ServerResponse } from "node:http";
import { FIXTURE_ORGS, GITHUB_USER, userForEmail, type FixtureUser } from "./data.ts";

const FIXTURE_HEADER = "x-bind-fixture";

const SESSION_COOKIE = "bind_fixture_session";
const NONCE_COOKIE = "bind_fixture_login_nonce";
const LINK_TTL_MS = 15 * 60 * 1000;
const MAX_BODY_BYTES = 16 * 1024;

type Link = { email: string; nonce: string; returnTo: string; expiresAt: number; used: boolean };
type Mail = { to: string; url: string };
type Next = (error?: unknown) => void;
type Request = IncomingMessage & { url: string };

type FixtureApi = (req: IncomingMessage, res: ServerResponse, next: Next) => void;

const token = () => randomBytes(24).toString("base64url");

function cookies(req: IncomingMessage): Map<string, string> {
  const jar = new Map<string, string>();
  for (const part of req.headers.cookie?.split(";") ?? []) {
    const [name, ...value] = part.trim().split("=");
    if (name) jar.set(name, decodeURIComponent(value.join("=")));
  }
  return jar;
}

function cookie(name: string, value: string, maxAge: number): string {
  return `${name}=${encodeURIComponent(value)}; Path=/; HttpOnly; SameSite=Lax; Max-Age=${maxAge}`;
}

function sameAppPath(raw: unknown): string {
  return typeof raw === "string" && raw.startsWith("/") && !raw.startsWith("//") && !raw.startsWith("/\\") ? raw : "/";
}

function send(res: ServerResponse, status: number, body?: unknown, headers: Record<string, string | string[]> = {}): void {
  res.writeHead(status, {
    [FIXTURE_HEADER]: "1",
    "Cache-Control": "no-store",
    ...(body === undefined ? {} : { "Content-Type": "application/json" }),
    ...headers,
  });
  res.end(body === undefined ? undefined : JSON.stringify(body));
}

function fail(res: ServerResponse, status: number, code: string, message: string, fix: string): void {
  send(res, status, { error: { code, message, fix } });
}

async function readJson(req: IncomingMessage): Promise<Record<string, unknown> | null> {
  let size = 0;
  const chunks: Buffer[] = [];
  for await (const chunk of req) {
    size += (chunk as Buffer).length;
    if (size > MAX_BODY_BYTES) return null;
    chunks.push(chunk as Buffer);
  }
  try {
    const value: unknown = JSON.parse(Buffer.concat(chunks).toString("utf8"));
    return typeof value === "object" && value !== null && !Array.isArray(value) ? (value as Record<string, unknown>) : null;
  } catch {
    return null;
  }
}

export function createFixtureApi(): FixtureApi {
  const sessions = new Map<string, FixtureUser>();
  const links = new Map<string, Link>();
  const outbox: Mail[] = [];

  function startSession(user: FixtureUser): string {
    const id = token();
    sessions.set(id, user);
    return cookie(SESSION_COOKIE, id, 14 * 24 * 3600);
  }

  function checkStateChange(req: Request, res: ServerResponse): boolean {
    const origin = req.headers.origin;
    if (origin !== `http://${req.headers.host}`) {
      fail(res, 403, "origin_mismatch", "This request did not come from the Bind web app.", "Send state-changing requests from the app origin.");
      return false;
    }
    if (!req.headers["content-type"]?.startsWith("application/json")) {
      fail(res, 415, "json_required", "State-changing requests must be JSON.", "Send Content-Type: application/json.");
      return false;
    }
    return true;
  }

  async function route(req: Request, res: ServerResponse, url: URL): Promise<void> {
    const jar = cookies(req);
    const key = `${req.method} ${url.pathname}`;

    if (key === "GET /v1/session") {
      const user = sessions.get(jar.get(SESSION_COOKIE) ?? "");
      if (!user) return fail(res, 401, "unauthenticated", "You are not signed in.", "Sign in at /login.");
      return send(res, 200, { user, orgs: FIXTURE_ORGS, flags: {} });
    }

    if (key === "GET /v1/auth/github/start") {
      const location = sameAppPath(url.searchParams.get("return_to"));
      return send(res, 302, undefined, { Location: location, "Set-Cookie": startSession(GITHUB_USER) });
    }

    if (key === "POST /v1/auth/email") {
      if (!checkStateChange(req, res)) return;
      const body = await readJson(req);
      const email = typeof body?.email === "string" ? body.email.trim().toLowerCase() : "";
      if (!email.includes("@")) {
        return fail(res, 422, "email_invalid", "That does not look like an email address.", "Check the address and send it again.");
      }
      if (email.split("@")[0]?.includes("+ratelimited")) {
        return fail(res, 429, "rate_limited", "Too many sign-in links were requested for this address.", "Wait an hour, or continue with GitHub.");
      }
      const linkToken = token();
      const nonce = token();
      links.set(linkToken, { email, nonce, returnTo: sameAppPath(body?.return_to), expiresAt: Date.now() + LINK_TTL_MS, used: false });
      outbox.push({ to: email, url: `http://${req.headers.host}/login/confirm?token=${linkToken}` });
      return send(res, 202, {}, { "Set-Cookie": cookie(NONCE_COOKIE, nonce, LINK_TTL_MS / 1000) });
    }

    if (key === "POST /v1/auth/email/confirm") {
      if (!checkStateChange(req, res)) return;
      const body = await readJson(req);
      const link = links.get(typeof body?.token === "string" ? body.token : "");
      if (!link || link.used || link.expiresAt < Date.now()) {
        return fail(res, 410, "login_link_expired", "This sign-in link has expired or was already used.", "Ask for a new link.");
      }
      if (jar.get(NONCE_COOKIE) !== link.nonce) {
        return fail(res, 403, "login_link_other_browser", "This link was requested from another browser.", "Open it in the browser where you asked for it.");
      }
      link.used = true;
      return send(res, 200, { return_to: link.returnTo }, {
        "Set-Cookie": [startSession(userForEmail(link.email)), cookie(NONCE_COOKIE, "", 0)],
      });
    }

    if (key === "POST /v1/auth/logout") {
      if (!checkStateChange(req, res)) return;
      sessions.delete(jar.get(SESSION_COOKIE) ?? "");
      return send(res, 204, undefined, { "Set-Cookie": cookie(SESSION_COOKIE, "", 0) });
    }

    if (key === "GET /__fixture/outbox") {
      const to = url.searchParams.get("to")?.toLowerCase();
      return send(res, 200, outbox.filter((mail) => mail.to === to));
    }

    return fail(res, 404, "not_found", `The fixture API has no route ${key}.`, "Add the route to web/fixture/api.ts, or run against the real api.");
  }

  return (req, res, next) => {
    const url = new URL(req.url ?? "/", "http://fixture.invalid");
    if (!url.pathname.startsWith("/v1/") && !url.pathname.startsWith("/__fixture/")) return next();
    route(req as Request, res, url).catch(next);
  };
}
