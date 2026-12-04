import assert from "node:assert/strict";
import { createHash } from "node:crypto";
import { execFileSync, spawn } from "node:child_process";
import { mkdtemp, readFile, rm, writeFile } from "node:fs/promises";
import http from "node:http";
import https from "node:https";
import net from "node:net";
import { createRequire } from "node:module";
import { dirname, join, resolve } from "node:path";
import { tmpdir } from "node:os";
import { fileURLToPath } from "node:url";
import { setTimeout as sleep } from "node:timers/promises";

const here = dirname(fileURLToPath(import.meta.url));
const root = resolve(here, "../../..");
const migrations = join(root, "db/migrations/postgres");
const meshc = process.env.MESHC || "meshc";
const pg = process.env.PG_BINDIR || execFileSync("pg_config", ["--bindir"], { encoding: "utf8" }).trim();
const requireWeb = createRequire(join(root, "web/package.json"));
const { chromium } = requireWeb(process.env.PLAYWRIGHT_ENTRY || "playwright");
const work = await mkdtemp(join(tmpdir(), "bind-oauth-normal-"));
const data = join(work, "pg");
const cert = join(work, "cert.pem");
const key = join(work, "key.pem");
const fixtureClientFile = join(work, "client.txt");
const binary = join(work, "api-fixture");
const fixtureClient = "fixture-oauth-client";
const fixtureValue = "synthetic-fixture-only";
const seededUser = "5f1f70ab-ed6f-4ce8-ae5d-ccbde56cf8b5";
const returnTo = "/org/project/logs?filter=a%2Bb#top";
const startPath = "/v1/auth/github/start";
const confirmPath = "/v1/auth/github/confirm";
const oauthMigration = "20261204185000_github_oauth";
const stateCookieName = "__Host-bind_github_oauth";
const sessionCookieName = "__Host-bind_session";
const endpoint = (port) => "http://127.0.0.1:" + port;
const digest = (bytes) => createHash("sha256").update(bytes).digest("hex");

function run(command, args, options = {}) {
  return execFileSync(command, args, {
    encoding: "utf8", timeout: 60_000, stdio: ["ignore", "pipe", "pipe"], ...options,
  }).trim();
}
async function listen(server) {
  await new Promise((resolve, reject) => {
    server.once("error", reject);
    server.listen(0, "127.0.0.1", resolve);
  });
  assert.equal(server.address().address, "127.0.0.1");
  return server.address().port;
}
async function close(server) {
  if (server?.listening) await new Promise((resolve) => server.close(resolve));
}
async function allocatePort() {
  const server = net.createServer();
  const port = await listen(server);
  await close(server);
  return port;
}
function json(res, object) {
  res.writeHead(200, { "Content-Type": "application/json" }).end(JSON.stringify(object));
}
let pgStarted = false;
let api, app, provider, browser;
let apiOrigin, appOrigin;
let expectedCallback;
let exchangeCount = 0, identityCount = 0, emailCount = 0;
const approvals = new Map();
const issued = new Set();
let providerFailure;

async function mockGithub(req, res) {
  const url = new URL(req.url, "http://127.0.0.1");
  if (url.pathname === "/login/oauth/authorize") {
    const fields = url.searchParams;
    assert.equal(fields.get("client_id"), fixtureClient);
    assert.equal(fields.get("redirect_uri"), expectedCallback);
    assert.equal(fields.get("scope"), "user:email");
    assert.equal(fields.get("code_challenge_method"), "S256");
    assert.match(fields.get("code_challenge"), /^[A-Za-z0-9_-]{43}$/);
    assert.match(fields.get("state"), /^[0-9a-f]{64}$/);
    const code = "fixture-code-" + (approvals.size + 1);
    approvals.set(code, fields.get("code_challenge"));
    const callback = new URL(expectedCallback);
    callback.searchParams.set("code", code);
    callback.searchParams.set("state", fields.get("state"));
    res.writeHead(200, { "Content-Type": "text/html" }).end(
      '<a id="approve" href="' + callback.href.replaceAll("&", "&amp;") + '">Approve mock sign-in</a>');
    return;
  }
  if (url.pathname === "/login/oauth/access_token") {
    let body = "";
    for await (const chunk of req) body += chunk;
    const fields = new URLSearchParams(body);
    assert.equal(fields.get("client_id"), fixtureClient);
    assert.equal(fields.get("client_secret"), fixtureValue);
    assert.equal(fields.get("redirect_uri"), expectedCallback);
    const code = fields.get("code");
    assert.ok(approvals.has(code));
    assert.equal(createHash("sha256").update(fields.get("code_verifier")).digest("base64url"),
      approvals.get(code));
    approvals.delete(code);
    const token = "fixture-access-" + (++exchangeCount);
    issued.add(token);
    json(res, { access_token: token, token_type: "bearer", scope: "user:email" });
    return;
  }
  if (url.pathname === "/user/emails" || url.pathname === "/user") {
    assert.ok(issued.has(req.headers.authorization?.replace(/^Bearer /, "")));
    if (url.pathname === "/user/emails") {
      emailCount++;
      json(res, [{ email: "Secondary@example.test", primary: false, verified: true },
        { email: "Linked@Example.test", primary: true, verified: true }]);
    } else {
      identityCount++;
      json(res, { id: 427, login: "fixture-user", name: "Fixture User" });
    }
    return;
  }
  res.writeHead(404).end();
}

try {
  run(meshc, ["build", join(here, "oauth"), "-o", binary]);
  const port = await allocatePort();
  run(join(pg, "initdb"), ["-D", data, "-U", "oauth_fixture", "-A", "trust", "--no-locale", "--encoding=UTF8"]);
  run(join(pg, "pg_ctl"), ["-D", data, "-l", join(work, "pg.log"), "-o",
    "-h 127.0.0.1 -k " + work + " -p " + port, "-w", "start"]);
  pgStarted = true;
  const db = "postgresql://oauth_fixture@127.0.0.1:" + port + "/postgres";
  const psql = (...args) => run(join(pg, "psql"), ["-XAt", "-v", "ON_ERROR_STOP=1", db, ...args]);
  assert.equal(psql("-c", "SHOW listen_addresses"), "127.0.0.1");
  assert.equal(psql("-c", "SELECT inet_server_addr()::text"), "127.0.0.1/32");
  psql("-c", "CREATE ROLE bind_api LOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE NOREPLICATION NOBYPASSRLS");
  psql("-1", ...[
    "20261126193942_accounts", "20261126193943_projects_and_ingest", "20261126193944_audit_log",
    "20261126200440_sign_in_attempts", "20261201184507_audit_log_account_retention",
    oauthMigration,
  ].flatMap((name) => ["-f", join(migrations, name + ".up.sql")]));
  psql("-1", "-f", join(migrations, oauthMigration + ".down.sql"), "-f", join(migrations, oauthMigration + ".up.sql"));
  assert.equal(psql("-c", "SELECT NOT rolsuper AND NOT rolbypassrls FROM pg_roles WHERE rolname='bind_api'"), "t");
  psql("-c", "INSERT INTO public.users (id) VALUES ('" + seededUser + "'); " +
    "INSERT INTO public.identities VALUES ('email','linked@example.test','" + seededUser + "','linked@example.test',true)");
  console.log("PASS: loopback database, canonical account/audit/session/OAuth migrations (up/down/up), restricted bind_api role");

  run("openssl", ["req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "1", "-keyout", key,
    "-out", cert, "-subj", "/CN=api.bind.test", "-addext", "subjectAltName=DNS:api.bind.test,DNS:app.bind.test"]);
  await writeFile(fixtureClientFile, fixtureValue, { mode: 0o600 });
  const tls = { key: await readFile(key), cert: await readFile(cert) };
  const spki = execFileSync("openssl", ["x509", "-in", cert, "-pubkey", "-noout"]);
  const der = execFileSync("openssl", ["pkey", "-pubin", "-outform", "DER"], { input: spki });
  const pin = createHash("sha256").update(der).digest("base64");
  app = https.createServer(tls, (_req, res) => res.writeHead(200, {
    "Content-Type": "text/html", "Referrer-Policy": "no-referrer",
  }).end("<!doctype html><title>Bind OAuth fixture</title><h1>Bind application</h1>"));
  appOrigin = "https://app.bind.test:" + await listen(app);
  provider = http.createServer((req, res) => mockGithub(req, res).catch((error) => {
    providerFailure = error;
    res.writeHead(500).end();
  }));
  const providerOrigin = endpoint(await listen(provider));
  const apiPort = await allocatePort();
  apiOrigin = "https://api.bind.test:" + apiPort;
  expectedCallback = apiOrigin + "/v1/auth/github/callback";
  api = spawn(binary, [], { stdio: ["ignore", "ignore", "inherit"], env: {
    PATH: process.env.PATH,
    HOME: work,
    BIND_FIXTURE_DB: db.replace("oauth_fixture@", "bind_api@"),
    BIND_FIXTURE_API_PORT: String(apiPort),
    BIND_FIXTURE_API_ORIGIN: apiOrigin,
    BIND_FIXTURE_APP_ORIGIN: appOrigin,
    BIND_FIXTURE_GITHUB_PROVIDER: providerOrigin,
    BIND_FIXTURE_CLIENT_FILE: fixtureClientFile,
    BIND_FIXTURE_CERT: cert,
    BIND_FIXTURE_KEY: key,
  } });
  for (let attempt = 0; ; attempt++) {
    if (api.exitCode !== null || attempt === 100) throw new Error("local API did not start");
    try {
      const bindings = run("lsof", ["-nP", "-a", "-p", String(api.pid), "-iTCP", "-sTCP:LISTEN", "-Fn"]);
      assert.equal(bindings.split("\n").filter((line) => line.startsWith("n")).join(""), "n127.0.0.1:" + apiPort);
      break;
    } catch { await sleep(50); }
  }
  console.log("PASS: app, mock provider and native Mesh TLS API bind only to loopback");
  browser = await chromium.launch({ args: [
    "--host-resolver-rules=MAP app.bind.test 127.0.0.1, MAP api.bind.test 127.0.0.1, EXCLUDE 127.0.0.1, MAP * ~NOTFOUND",
    "--no-proxy-server", "--ignore-certificate-errors-spki-list=" + pin,
  ] });
  const context = await browser.newContext();
  await context.route("**/*", (route) => {
    const origin = new URL(route.request().url()).origin;
    return [appOrigin, apiOrigin, providerOrigin].includes(origin) ? route.continue() : route.abort();
  });
  const page = await context.newPage();
  const health = await page.goto(apiOrigin + "/healthz");
  assert.equal(health.status(), 200);
  assert.deepEqual(await health.json(), { status: "ok", name: "api" });
  let previousHash;
  for (let round = 1; round <= 2; round++) {
    await page.goto(appOrigin + "/login");
    const authorization = await page.evaluate(async ({ apiOrigin, returnTo, startPath }) => {
      const response = await fetch(apiOrigin + startPath, {
        method: "POST", credentials: "include", headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ return_to: returnTo }),
      });
      if (response.status !== 200) throw new Error("start status " + response.status);
      return (await response.json()).authorization_url;
    }, { apiOrigin, returnTo, startPath });
    assert.equal(new URL(authorization).origin, providerOrigin);
    const state = (await context.cookies(apiOrigin)).find((cookie) => cookie.name === stateCookieName);
    assert.ok(state?.secure && state.httpOnly && state.sameSite === "Lax" && state.path === "/");
    assert.equal(psql("-c", "SELECT count(*) FROM public.github_oauth_states WHERE expires_at > clock_timestamp()"), "1");
    await page.goto(authorization);
    await page.locator("#approve").click();
    await page.waitForURL(appOrigin + "/login/github/confirm#*");
    assert.equal(exchangeCount, round - 1);
    assert.equal(psql("-c", "SELECT count(*) FROM public.github_oauth_states"), "1");
    const result = await page.evaluate(async ({ apiOrigin, confirmPath }) => {
      const params = Object.fromEntries(new URLSearchParams(location.hash.slice(1)));
      history.replaceState(null, "", location.pathname);
      const response = await fetch(apiOrigin + confirmPath, {
        method: "POST", credentials: "include", headers: { "Content-Type": "application/json" },
        body: JSON.stringify(params),
      });
      if (response.status !== 200) throw new Error("confirm status " + response.status);
      return response.json();
    }, { apiOrigin, confirmPath });
    assert.equal(result.return_to, returnTo);
    await page.goto(appOrigin + result.return_to);
    assert.equal(page.url(), appOrigin + returnTo);
    const cookie = (await context.cookies(apiOrigin)).find((item) => item.name === sessionCookieName);
    assert.ok(cookie?.secure && cookie.httpOnly && cookie.sameSite === "Lax" && cookie.path === "/");
    assert.match(cookie.value, /^[a-f0-9]{64}$/);
    const hash = digest(Buffer.from(cookie.value, "hex"));
    assert.notEqual(hash, previousHash);
    assert.equal(psql("-c", "SELECT user_id::text || ':' || encode(token_hash,'hex') FROM public.sessions"),
      seededUser + ":" + hash);
    assert.equal(psql("-c", "SELECT count(*) FROM public.github_oauth_states"), "0");
    assert.equal(psql("-c", "SELECT user_id::text || ':' || email_verified::text FROM public.identities WHERE provider='github' AND subject='427'"), seededUser + ":true");
    assert.equal(psql("-c", "SELECT count(*) FROM public.users"), "1");
    assert.equal(exchangeCount, round);
    assert.equal(emailCount, round);
    assert.equal(identityCount, round);
    assert.equal(psql("-c", "SELECT cardinality(attempts) FROM public.sign_in_attempts WHERE client_ip='127.0.0.1'"), String(round));
    previousHash = hash;
    console.log("PASS: browser sign-in " + round + ", verified email linkage, state consumed, real session hash and return path");
  }
  assert.equal(psql("-c", "SELECT string_agg(action, ',' ORDER BY created_at) FROM public.audit_log"), "identity_link,sign_in,sign_in");
  assert.equal(psql("-c", "SELECT count(*) FROM public.audit_log WHERE previous_hash IS NOT NULL AND org_id IS NULL"), "2");
  assert.equal(providerFailure, undefined);
  console.log("PASS: real session rotation, committed audit chain, two independent sign-in admissions");
} finally {
  if (browser) await browser.close();
  if (api && api.exitCode === null) {
    api.kill("SIGTERM");
    await Promise.race([new Promise((resolve) => api.once("exit", resolve)), sleep(5000)]);
    if (api.exitCode === null) { api.kill("SIGKILL"); await new Promise((resolve) => api.once("exit", resolve)); }
  }
  await close(provider);
  await close(app);
  if (pgStarted) run(join(pg, "pg_ctl"), ["-D", data, "-m", "fast", "-w", "stop"]);
  await rm(work, { recursive: true, force: true });
}
