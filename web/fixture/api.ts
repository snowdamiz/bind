import { randomBytes } from "node:crypto";
import type { IncomingMessage, ServerResponse } from "node:http";
import type { Duplex } from "node:stream";
import {
  FIXTURE_INGEST_ORIGIN,
  FIXTURE_ORGS,
  FRESH_ACCOUNT_MARKER,
  GITHUB_USER,
  OWNER_ACTIONS,
  SEEDED_FIRST_RECORDS,
  userForEmail,
  type FixtureFirstRecord,
  type FixtureOrg,
  type FixtureUser,
} from "./data.ts";
import { createLogStore, parseQuery, seedLogs } from "./logs.ts";
import { templateDetail, templateList } from "./registry.ts";
import { accept, readFrames, textFrame } from "./socket.ts";

const FIXTURE_HEADER = "x-bind-fixture";

const SESSION_COOKIE = "bind_fixture_session";
const NONCE_COOKIE = "bind_fixture_login_nonce";
const GITHUB_STATE_COOKIE = "bind_fixture_github_state";
const GITHUB_STATE_TTL_S = 10 * 60;
const LINK_TTL_MS = 15 * 60 * 1000;
const MAX_BODY_BYTES = 16 * 1024;
const SLUG = /^[a-z0-9]+(-[a-z0-9]+)*$/;
const RESERVED_ORG_SLUGS = new Set(["login", "new", "account"]);
const RESERVED_PROJECT_SLUGS = new Set(["settings"]);
const INSTALL_ROUTE = /^\/v1\/projects\/([^/]+)\/onboarding\/install$/;
const INSTALL_LIVE_ROUTE = /^\/v1\/projects\/([^/]+)\/onboarding\/install\/live$/;
const LOGS_QUERY_ROUTE = /^\/v1\/projects\/([^/]+)\/logs\/query$/;
const LOGS_LIVE_ROUTE = /^\/v1\/projects\/([^/]+)\/logs\/live$/;
const REGISTRY_ROUTE = /^\/v1\/projects\/([^/]+)\/registry\/templates(?:\/([^/]+))?$/;
const MAX_REGISTRY_DELAY_MS = 10_000;
const MAX_STREAM_LINES = 120_000;

type Session = { user: FixtureUser; csrf: string };
// Set per session by POST /__fixture/registry/conditions, so parallel browser tests never share them.
type RegistryConditions = { failNext: number; delayMs: number };
type Link = { email: string; nonce: string; returnTo: string; expiresAt: number; used: boolean };
type GitHubLogin = { returnTo: string; code: string | null };
type Mail = { to: string; url: string };
type IngestKey = { projectId: string; type: "server" | "public"; service: string; env: string };
type Next = (error?: unknown) => void;
type Request = IncomingMessage & { url: string };

export type FixtureApi = {
  middleware: (req: IncomingMessage, res: ServerResponse, next: Next) => void;
  upgrade: (req: IncomingMessage, socket: Duplex) => void;
};

const token = () => randomBytes(24).toString("base64url");

const BASE62 = "0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz";
const base62 = (bytes: number) => Array.from(randomBytes(bytes), (byte) => BASE62[byte % 62]).join("");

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
    return isRecord(value) ? value : null;
  } catch {
    return null;
  }
}

function isRecord(value: unknown): value is Record<string, unknown> {
  return typeof value === "object" && value !== null && !Array.isArray(value);
}

function text(value: unknown): string {
  return typeof value === "string" ? value.trim() : "";
}

export function createFixtureApi(): FixtureApi {
  const sessions = new Map<string, Session>();
  const links = new Map<string, Link>();
  const githubLogins = new Map<string, GitHubLogin>();
  const outbox: Mail[] = [];
  const createdOrgs = new Map<string, FixtureOrg[]>();
  const keys = new Map<string, IngestKey>();
  const firstRecords = new Map<string, FixtureFirstRecord>(Object.entries(SEEDED_FIRST_RECORDS));
  const watchers = new Map<string, Set<Duplex>>();
  const registryConditions = new WeakMap<Session, RegistryConditions>();
  const logs = createLogStore();
  seedLogs(logs, BigInt(Date.now()) * 1_000_000n);

  function startSession(user: FixtureUser): string {
    const id = token();
    sessions.set(id, { user, csrf: token() });
    return cookie(SESSION_COOKIE, id, 14 * 24 * 3600);
  }

  function sessionOf(req: IncomingMessage): Session | undefined {
    return sessions.get(cookies(req).get(SESSION_COOKIE) ?? "");
  }

  function orgsFor(user: FixtureUser): FixtureOrg[] {
    const base = user.email.split("@")[0]?.includes(FRESH_ACCOUNT_MARKER) ? [] : FIXTURE_ORGS;
    return [...base, ...(createdOrgs.get(user.id) ?? [])];
  }

  function slugTaken(slug: string): boolean {
    return [FIXTURE_ORGS, ...createdOrgs.values()].some((orgs) => orgs.some((org) => org.slug === slug));
  }

  function visibleProject(user: FixtureUser, projectId: string): boolean {
    return orgsFor(user).some((org) => org.projects.some((project) => project.id === projectId));
  }

  function sameOrigin(req: IncomingMessage): boolean {
    return req.headers.origin === `http://${req.headers.host}`;
  }

  function checkStateChange(req: Request, res: ServerResponse): boolean {
    if (!sameOrigin(req)) {
      fail(res, 403, "origin_mismatch", "This request did not come from the Bind web app.", "Send state-changing requests from the app origin.");
      return false;
    }
    if (!req.headers["content-type"]?.startsWith("application/json")) {
      fail(res, 415, "json_required", "State-changing requests must be JSON.", "Send Content-Type: application/json.");
      return false;
    }
    return true;
  }

  function signedInMutation(req: Request, res: ServerResponse): Session | null {
    if (!checkStateChange(req, res)) return null;
    const session = sessionOf(req);
    if (!session) {
      fail(res, 401, "unauthenticated", "You are not signed in.", "Sign in at /login.");
      return null;
    }
    if (req.headers["x-csrf-token"] !== session.csrf) {
      fail(res, 403, "csrf_token_invalid", "This request is missing the session's CSRF token.", "Reload the page and try again.");
      return null;
    }
    return session;
  }

  function issueKey(prefix: "bsk" | "bpk", key: IngestKey): { id: string; key: string } {
    const id = base62(8);
    const secret = `${prefix}_${id}_${base62(43)}`;
    keys.set(secret, key);
    return { id, key: secret };
  }

  function broadcast(projectId: string): void {
    const frame = textFrame(JSON.stringify({ type: "install", first_record: firstRecords.get(projectId) ?? null }));
    for (const socket of watchers.get(projectId) ?? []) socket.write(frame);
  }

  async function createOnboarding(req: Request, res: ServerResponse): Promise<void> {
    const session = signedInMutation(req, res);
    if (!session) return;
    const body = await readJson(req);
    const org = isRecord(body?.org) ? body.org : {};
    const project = isRecord(body?.project) ? body.project : {};
    const input = {
      orgName: text(org.name),
      orgSlug: text(org.slug),
      projectName: text(project.name),
      projectSlug: text(project.slug),
      service: text(body?.service),
      env: text(body?.env),
    };
    if (Object.values(input).some((value) => value === "")) {
      return fail(res, 422, "onboarding_invalid", "Every field needs a value.", "Fill in the organization, project, service and environment.");
    }
    if (!SLUG.test(input.orgSlug) || !SLUG.test(input.projectSlug) || RESERVED_ORG_SLUGS.has(input.orgSlug) || RESERVED_PROJECT_SLUGS.has(input.projectSlug)) {
      return fail(res, 422, "slug_invalid", "A URL name can use lowercase letters, digits and single hyphens.", "Choose another URL name.");
    }
    if (slugTaken(input.orgSlug)) {
      return fail(res, 409, "org_slug_taken", `The organization URL name ${input.orgSlug} is taken.`, "Choose another URL name for your organization.");
    }
    const created: FixtureOrg = {
      id: `org_fx_${base62(10)}`,
      slug: input.orgSlug,
      name: input.orgName,
      role: "owner",
      projects: [{ id: `prj_fx_${base62(10)}`, slug: input.projectSlug, name: input.projectName, actions: OWNER_ACTIONS }],
    };
    const createdProject = created.projects[0]!;
    createdOrgs.set(session.user.id, [...(createdOrgs.get(session.user.id) ?? []), created]);
    const binding = { projectId: createdProject.id, service: input.service, env: input.env };
    return send(res, 201, {
      org: { id: created.id, slug: created.slug, name: created.name },
      project: { id: createdProject.id, slug: createdProject.slug, name: createdProject.name },
      env: input.env,
      keys: { server: issueKey("bsk", { ...binding, type: "server" }), public: issueKey("bpk", { ...binding, type: "public" }) },
    });
  }

  async function ingest(req: Request, res: ServerResponse): Promise<void> {
    const secret = req.headers.authorization?.replace(/^Bearer /, "") ?? "";
    const key = keys.get(secret);
    if (!key) return fail(res, 401, "ingest_key_invalid", "This ingest key is unknown to the fixture.", "Use a key from POST /v1/onboarding.");
    const body = await readJson(req);
    const service = text(body?.service) || key.service;
    const env = text(body?.env) || key.env;
    if (key.type === "public" && (service !== key.service || env !== key.env)) {
      return fail(res, 403, "ingest_key_scope", `This public key sends for ${key.service} in ${key.env} only.`, "Send with the service and environment the key is bound to.");
    }
    if (!firstRecords.has(key.projectId)) {
      firstRecords.set(key.projectId, {
        received_at: new Date().toISOString(),
        service,
        env,
        release: text(body?.release) || null,
        severity: typeof body?.severity === "number" ? body.severity : 9,
        body: body?.body ?? "",
        shape: { kind: "no_repo" },
      });
      broadcast(key.projectId);
    }
    const raw = body?.body ?? "";
    logs.append(key.projectId, {
      env,
      service,
      release: text(body?.release),
      severity: typeof body?.severity === "number" ? body.severity : 9,
      body: typeof raw === "string" ? raw : JSON.stringify(raw),
    });
    return send(res, 202, { accepted: 1 });
  }

  function keyOf(req: IncomingMessage): IngestKey | undefined {
    return keys.get(req.headers.authorization?.replace(/^Bearer /, "") ?? "");
  }

  async function queryLogs(req: Request, res: ServerResponse, rawProjectId: string): Promise<void> {
    const session = signedInMutation(req, res);
    if (!session) return;
    const projectId = decodeURIComponent(rawProjectId);
    if (!visibleProject(session.user, projectId)) {
      return fail(res, 404, "project_not_found", "There is no such project that you can open.", "Pick a project from the switcher.");
    }
    const query = parseQuery(await readJson(req), false);
    if ("message" in query) return fail(res, 422, "logs_query_invalid", query.message, query.fix);
    return send(res, 200, logs.query(projectId, query));
  }

  async function streamLogs(req: Request, res: ServerResponse): Promise<void> {
    const key = keyOf(req);
    if (!key) return fail(res, 401, "ingest_key_invalid", "This ingest key is unknown to the fixture.", "Use a key from POST /v1/onboarding.");
    const body = await readJson(req);
    const rate = typeof body?.rate === "number" ? body.rate : 0;
    const seconds = typeof body?.seconds === "number" ? body.seconds : 0;
    const tickMs = typeof body?.tick_ms === "number" ? body.tick_ms : 10;
    if (rate <= 0 || seconds <= 0 || rate * seconds > MAX_STREAM_LINES || tickMs < 1) {
      return fail(res, 422, "stream_invalid", "rate and seconds must be positive, for up to 120,000 lines.", "Send { rate, seconds, tick_ms?, run? }.");
    }
    const run = text(body?.run) || "run";
    return send(res, 200, await logs.stream(key.projectId, { rate, seconds, tickMs, run }));
  }

  async function answerRegistry(req: Request, res: ServerResponse, match: RegExpExecArray): Promise<void> {
    const session = sessionOf(req);
    if (!session) return fail(res, 401, "unauthenticated", "You are not signed in.", "Sign in at /login.");
    const projectId = decodeURIComponent(match[1]!);
    if (!visibleProject(session.user, projectId)) {
      return fail(res, 404, "project_not_found", "There is no such project that you can open.", "Pick a project from the switcher.");
    }
    const conditions = registryConditions.get(session);
    if (conditions && conditions.delayMs > 0) await new Promise((resolve) => setTimeout(resolve, conditions.delayMs));
    if (conditions && conditions.failNext > 0) {
      conditions.failNext -= 1;
      return fail(res, 503, "registry_unavailable", "The registry did not answer.", "Try again in a moment.");
    }
    if (match[2] === undefined) return send(res, 200, templateList(projectId));
    const detail = templateDetail(projectId, decodeURIComponent(match[2]));
    if (!detail) return fail(res, 404, "template_not_found", "There is no such template in this project.", "Pick a template from the registry.");
    return send(res, 200, detail);
  }

  async function setRegistryConditions(req: Request, res: ServerResponse): Promise<void> {
    const session = sessionOf(req);
    if (!session) return fail(res, 401, "unauthenticated", "Registry conditions apply to a signed-in session.", "Sign in first.");
    const body = await readJson(req);
    const failNext = typeof body?.fail_next === "number" ? body.fail_next : 0;
    const delayMs = typeof body?.delay_ms === "number" ? body.delay_ms : 0;
    if (!Number.isInteger(failNext) || failNext < 0 || !Number.isInteger(delayMs) || delayMs < 0 || delayMs > MAX_REGISTRY_DELAY_MS) {
      return fail(res, 422, "conditions_invalid", "fail_next and delay_ms must be whole numbers, with delay_ms up to 10,000.", "Send { fail_next?, delay_ms? }.");
    }
    registryConditions.set(session, { failNext, delayMs });
    return send(res, 200, { fail_next: failNext, delay_ms: delayMs });
  }

  async function route(req: Request, res: ServerResponse, url: URL): Promise<void> {
    const jar = cookies(req);
    const key = `${req.method} ${url.pathname}`;

    if (key === "GET /v1/session") {
      const session = sessionOf(req);
      if (!session) return fail(res, 401, "unauthenticated", "You are not signed in.", "Sign in at /login.");
      return send(res, 200, { user: session.user, orgs: orgsFor(session.user), flags: {}, csrf_token: session.csrf });
    }

    if (key === "POST /v1/auth/github/start") {
      if (!checkStateChange(req, res)) return;
      const body = await readJson(req);
      const state = token();
      githubLogins.set(state, { returnTo: sameAppPath(body?.return_to), code: null });
      const origin = `http://${req.headers.host}`;
      const authorize = new URL("/__fixture/github/authorize", origin);
      authorize.search = new URLSearchParams({
        client_id: "bind-fixture",
        redirect_uri: `${origin}/v1/auth/github/callback`,
        scope: "user:email",
        state,
      }).toString();
      return send(res, 200, { authorization_url: authorize.href }, { "Set-Cookie": cookie(GITHUB_STATE_COOKIE, state, GITHUB_STATE_TTL_S) });
    }

    if (key === "GET /__fixture/github/authorize") {
      const state = url.searchParams.get("state") ?? "";
      const login = githubLogins.get(state);
      const redirectUri = url.searchParams.get("redirect_uri");
      if (!login || !redirectUri) {
        return fail(res, 400, "github_authorize_invalid", "The stand-in for GitHub got no known state or redirect_uri.", "Start from POST /v1/auth/github/start.");
      }
      login.code = token();
      const back = new URL(redirectUri);
      back.search = new URLSearchParams({ code: login.code, state }).toString();
      return send(res, 302, undefined, { Location: back.href });
    }

    if (key === "GET /v1/auth/github/callback") {
      const fragment = new URLSearchParams();
      for (const name of ["code", "state"]) {
        const value = url.searchParams.get(name);
        if (value) fragment.set(name, value);
      }
      return send(res, 302, undefined, { Location: `/login/github/confirm#${fragment}` });
    }

    if (key === "POST /v1/auth/github/confirm") {
      if (!checkStateChange(req, res)) return;
      const body = await readJson(req);
      const state = typeof body?.state === "string" ? body.state : "";
      const login = githubLogins.get(state);
      if (!login?.code || login.code !== body?.code) {
        return fail(res, 410, "github_code_invalid", "This GitHub sign-in has expired or was already used.", "Start again from the sign-in page.");
      }
      if (jar.get(GITHUB_STATE_COOKIE) !== state) {
        return fail(res, 403, "github_state_mismatch", "This GitHub sign-in was started in another browser.", "Start again from the sign-in page in this browser.");
      }
      githubLogins.delete(state);
      return send(res, 200, { return_to: login.returnTo }, {
        "Set-Cookie": [startSession(GITHUB_USER), cookie(GITHUB_STATE_COOKIE, "", 0)],
      });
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
      if (!signedInMutation(req, res)) return;
      sessions.delete(jar.get(SESSION_COOKIE) ?? "");
      return send(res, 204, undefined, { "Set-Cookie": cookie(SESSION_COOKIE, "", 0) });
    }

    if (key === "POST /v1/onboarding") return createOnboarding(req, res);

    const install = req.method === "GET" ? INSTALL_ROUTE.exec(url.pathname) : null;
    if (install) {
      const session = sessionOf(req);
      if (!session) return fail(res, 401, "unauthenticated", "You are not signed in.", "Sign in at /login.");
      const projectId = decodeURIComponent(install[1]!);
      if (!visibleProject(session.user, projectId)) {
        return fail(res, 404, "project_not_found", "There is no such project that you can open.", "Pick a project from the switcher.");
      }
      return send(res, 200, { ingest_origin: FIXTURE_INGEST_ORIGIN, first_record: firstRecords.get(projectId) ?? null });
    }

    const logsQuery = req.method === "POST" ? LOGS_QUERY_ROUTE.exec(url.pathname) : null;
    if (logsQuery) return queryLogs(req, res, logsQuery[1]!);

    const dashboard = req.method === "GET" ? /^\/v1\/projects\/([^/]+)\/dashboard$/.exec(url.pathname) : null;
    if (dashboard?.[1]) {
      const session = sessionOf(req);
      if (!session) return fail(res, 401, "unauthenticated", "You are not signed in.", "Sign in at /login.");
      if (!visibleProject(session.user, decodeURIComponent(dashboard[1]))) {
        return fail(res, 404, "project_not_found", "There is no such project that you can open.", "Pick a project from the switcher.");
      }
      return send(res, 200, { revision: null, snapshot: { spec_version: 1, pages: [], items: [] } });
    }

    const registry = req.method === "GET" ? REGISTRY_ROUTE.exec(url.pathname) : null;
    if (registry) return answerRegistry(req, res, registry);

    if (key === "POST /__fixture/registry/conditions") return setRegistryConditions(req, res);

    if (key === "POST /__fixture/ingest") return ingest(req, res);

    if (key === "POST /__fixture/logs/stream") return streamLogs(req, res);

    if (key === "POST /__fixture/drop-live") {
      const ingestKey = keyOf(req);
      if (!ingestKey) return fail(res, 401, "ingest_key_invalid", "This ingest key is unknown to the fixture.", "Use a key from POST /v1/onboarding.");
      const sockets = watchers.get(ingestKey.projectId) ?? new Set<Duplex>();
      const dropped = sockets.size + logs.dropLive(ingestKey.projectId);
      for (const socket of sockets) socket.destroy();
      sockets.clear();
      return send(res, 200, { dropped });
    }

    if (key === "GET /__fixture/outbox") {
      const to = url.searchParams.get("to")?.toLowerCase();
      return send(res, 200, outbox.filter((mail) => mail.to === to));
    }

    return fail(res, 404, "not_found", `The fixture API has no route ${key}.`, "Add the route to web/fixture/api.ts, or run against the real api.");
  }

  function refuseUpgrade(socket: Duplex, status: string): void {
    socket.end(`HTTP/1.1 ${status}\r\n${FIXTURE_HEADER}: 1\r\nConnection: close\r\nContent-Length: 0\r\n\r\n`);
  }

  return {
    middleware(req, res, next) {
      const url = new URL(req.url ?? "/", "http://fixture.invalid");
      if (!url.pathname.startsWith("/v1/") && !url.pathname.startsWith("/__fixture/")) return next();
      route(req as Request, res, url).catch(next);
    },

    upgrade(req, socket) {
      const url = new URL(req.url ?? "/", "http://fixture.invalid");
      if (!url.pathname.startsWith("/v1/")) return;
      const install = INSTALL_LIVE_ROUTE.exec(url.pathname);
      const tail = LOGS_LIVE_ROUTE.exec(url.pathname);
      const session = sessionOf(req);
      let projectId = "";
      try {
        projectId = decodeURIComponent((install ?? tail)?.[1] ?? "");
      } catch {
        return refuseUpgrade(socket, "400 Bad Request");
      }
      if ((!install && !tail) || typeof req.headers["sec-websocket-key"] !== "string") return refuseUpgrade(socket, "404 Not Found");
      if (!sameOrigin(req) || !session) return refuseUpgrade(socket, "403 Forbidden");
      if (!visibleProject(session.user, projectId)) return refuseUpgrade(socket, "404 Not Found");
      accept(req, socket, `${FIXTURE_HEADER}: 1`);
      socket.on("error", () => socket.destroy());

      if (tail) {
        let subscribed = false;
        readFrames(socket, (message) => {
          if (subscribed) return;
          subscribed = true;
          let body: unknown = null;
          try {
            body = JSON.parse(message);
          } catch {
            body = null;
          }
          const query = parseQuery(isRecord(body) ? body : null, true);
          if ("message" in query) logs.refuse(socket, query);
          else logs.subscribe(projectId, socket, query);
        });
        return;
      }

      const set = watchers.get(projectId) ?? new Set<Duplex>();
      watchers.set(projectId, set.add(socket));
      const forget = () => set.delete(socket);
      socket.on("close", forget);
      socket.on("error", forget);
      readFrames(socket, () => undefined);
      socket.write(textFrame(JSON.stringify({ type: "install", first_record: firstRecords.get(projectId) ?? null })));
    },
  };
}
