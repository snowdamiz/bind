import assert from "node:assert/strict";
import { createHash } from "node:crypto";
import { execFileSync, spawn } from "node:child_process";
import { mkdtemp, readFile, rm, writeFile } from "node:fs/promises";
import http from "node:http";
import https from "node:https";
import { createRequire } from "node:module";
import net from "node:net";
import { tmpdir } from "node:os";
import { dirname, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { setTimeout as delay } from "node:timers/promises";

const fixture = dirname(fileURLToPath(import.meta.url));
const repo = resolve(fixture, "../../../..");
const migrations = join(repo, "db/migrations/postgres");
const meshc = process.env.MESHC || "meshc";
const postgres = process.env.PG_BINDIR || execFileSync("pg_config", ["--bindir"], { encoding: "utf8" }).trim();
const webRequire = createRequire(join(repo, "web/package.json"));
const { chromium } = webRequire(process.env.PLAYWRIGHT_ENTRY || "playwright");
const directory = await mkdtemp(join(tmpdir(), "bind-github-oauth-"));
const data = join(directory, "pg");
const key = join(directory, "key.pem");
const cert = join(directory, "cert.pem");
const binary = join(directory, "oauth-fixture");
const clientId = "fixture-oauth-client";
const clientSecret = "fixture+oauth&credential";
const startPath = "/v1/auth/github/start";
const callbackPath = "/v1/auth/github/callback";
const confirmPath = "/v1/auth/github/confirm";
const confirmPage = "/login/github/confirm";
const stateCookie = "__Host-bind_github_oauth";
const sessionCookie = "__Host-bind_session";
const seededUser = "5f1f70ab-ed6f-4ce8-ae5d-ccbde56cf8b5";
const defaultIdentity = {
  id: 427,
  login: "fixture-user",
  name: "Fixture User",
  emails: [
    { email: "secondary@example.test", primary: false, verified: true },
    { email: "Linked@Example.test", primary: true, verified: true },
  ],
};

function run(command, ...args) {
  return execFileSync(command, args, { encoding: "utf8", timeout: 30_000, stdio: ["ignore", "pipe", "pipe"] }).trim();
}

async function listen(server) {
  await new Promise((accept, reject) => {
    server.once("error", reject);
    server.listen(0, "127.0.0.1", accept);
  });
  return server.address().port;
}

async function close(server) {
  if (!server?.listening) return;
  await new Promise((accept) => server.close(accept));
}

async function allocatePort() {
  const listener = net.createServer();
  const port = await listen(listener);
  await close(listener);
  return port;
}

function json(res, value) {
  res.writeHead(200, { "Content-Type": "application/json" }).end(JSON.stringify(value));
}

const approvals = new Map();
const accessTokens = new Map();
let scenario = defaultIdentity;
let exchangeCount = 0;
let mockFailure;
let callbackURL;

async function mockGithub(req, res) {
  const url = new URL(req.url, "http://localhost");
  if (url.pathname === "/favicon.ico") {
    res.writeHead(204).end();
    return;
  }
  if (url.pathname === "/login/oauth/authorize") {
    assert.equal(url.searchParams.get("scope"), "user:email");
    assert.equal(url.searchParams.get("client_id"), clientId);
    assert.equal(url.searchParams.get("redirect_uri"), callbackURL);
    assert.equal(url.searchParams.get("code_challenge_method"), "S256");
    const challenge = url.searchParams.get("code_challenge");
    const state = url.searchParams.get("state");
    assert.match(challenge, /^[\w-]{43}$/);
    assert.match(state, /^[0-9a-f]{64}$/);
    assert.equal(url.searchParams.has("return_to"), false);
    const code = "fixture+code&" + state;
    approvals.set(code, { challenge, identity: scenario });
    const callback = new URL(callbackURL);
    callback.search = new URLSearchParams({ state, code, return_to: "https://invalid.example/" });
    res.writeHead(200, { "Content-Type": "text/html" }).end(
      '<a id="approve" href="' + callback.href.replaceAll("&", "&amp;") + '">Approve</a>',
    );
    return;
  }
  if (url.pathname === "/login/oauth/access_token") {
    exchangeCount++;
    assert.equal(req.method, "POST");
    assert.equal(url.search, "");
    assert.equal(req.headers.accept, "application/json");
    assert.equal(req.headers["content-type"], "application/x-www-form-urlencoded");
    let body = "";
    for await (const chunk of req) body += chunk;
    const fields = new URLSearchParams(body);
    assert.equal(fields.get("client_id"), clientId);
    assert.equal(fields.get("client_secret"), clientSecret);
    assert.equal(fields.get("redirect_uri"), callbackURL);
    const code = fields.get("code");
    const approval = approvals.get(code);
    assert.ok(approval, "authorization code must be issued and used once");
    approvals.delete(code);
    const verifier = fields.get("code_verifier");
    assert.match(verifier, /^[0-9a-f]{64}$/);
    assert.equal(createHash("sha256").update(verifier).digest("base64url"), approval.challenge);
    if (approval.identity.tokenRedirect) {
      res.writeHead(302, { Location: "/must-not-follow" }).end();
      return;
    }
    const token = "fixture_access_" + code.slice(-64);
    accessTokens.set(token, approval.identity);
    json(res, { access_token: token, token_type: "bearer", scope: approval.identity.scope || "user:email" });
    return;
  }
  assert.ok(url.pathname === "/user" || url.pathname === "/user/emails", "unexpected provider request");
  assert.equal(req.method, "GET");
  assert.equal(req.headers.accept, "application/vnd.github+json");
  const token = req.headers.authorization?.replace(/^Bearer /, "");
  const identity = accessTokens.get(token);
  assert.ok(identity, "identity reads need the access token");
  if (url.pathname === "/user") {
    json(res, { id: identity.id, login: identity.login, name: identity.name });
    return;
  }
  assert.equal(url.searchParams.get("per_page"), "100");
  const first = (Number(url.searchParams.get("page")) - 1) * 100;
  json(res, identity.emails.slice(first, first + 100));
}

let pgStarted = false;
let api;
let apiExit;
let provider;
let app;
let edge;
let browser;

try {
  run(meshc, "build", fixture, "-o", binary);
  const pgPort = await allocatePort();
  run(join(postgres, "initdb"), "-D", data, "-U", "oauth_fixture", "-A", "trust", "--no-locale", "--encoding=UTF8");
  run(join(postgres, "pg_ctl"), "-D", data, "-l", join(directory, "pg.log"),
    "-o", "-h 127.0.0.1 -k " + directory + " -p " + pgPort, "-w", "start");
  pgStarted = true;
  const database = "postgresql://oauth_fixture@127.0.0.1:" + pgPort + "/postgres";
  const psql = (...args) => run(join(postgres, "psql"), "-XAt", "-v", "ON_ERROR_STOP=1", database, ...args);
  psql("-1", "-f", join(migrations, "20261126193942_accounts.up.sql"),
    "-f", join(migrations, "20261126201745_github_oauth.up.sql"));
  psql("-1", "-f", join(migrations, "20261126201745_github_oauth.down.sql"),
    "-f", join(migrations, "20261126201745_github_oauth.up.sql"));
  psql("-c", "INSERT INTO public.users (id) VALUES ('" + seededUser + "'); " +
    "INSERT INTO public.identities VALUES ('email', 'linked@example.test', '" + seededUser +
    "', 'linked@example.test', true), ('email', 'unverified@example.test', '" + seededUser +
    "', 'unverified@example.test', false);");

  psql("-c", "CREATE ROLE oauth_api_fixture LOGIN NOSUPERUSER NOBYPASSRLS; " +
    "CREATE TABLE public.fixture_confirmation_checks (checked_at timestamptz DEFAULT statement_timestamp()); " +
    "GRANT INSERT, SELECT ON public.users TO oauth_api_fixture; " +
    "GRANT SELECT, INSERT, UPDATE ON public.identities TO oauth_api_fixture; " +
    "GRANT SELECT, INSERT, DELETE ON public.github_oauth_states TO oauth_api_fixture; " +
    "GRANT INSERT ON public.fixture_confirmation_checks TO oauth_api_fixture; " +
    "GRANT INSERT ON public.sessions TO oauth_api_fixture;");
  const apiDatabase = database.replace("oauth_fixture@", "oauth_api_fixture@");

  run("openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-subj", "/CN=api.bind.test",
    "-days", "1", "-keyout", key, "-out", cert);
  await writeFile(join(directory, "github_oauth_client_secret"), clientSecret + "\n", { mode: 0o600 });
  const tls = { key: await readFile(key), cert: await readFile(cert) };
  const meshPort = await allocatePort();
  const confirmPageRequests = [];
  app = https.createServer(tls, (req, res) => {
    if (req.url === confirmPage) {
      confirmPageRequests.push({ target: req.url, referrer: req.headers.referer });
      res.writeHead(200, { "Content-Type": "text/html" }).end(`<!doctype html>
        <body><script type="module">
          const fragment = new URLSearchParams(location.hash.slice(1));
          history.replaceState(null, "", location.pathname);
          if (location.hash) throw new Error("OAuth fragment is still present");
          const response = await fetch(${JSON.stringify(apiOrigin + confirmPath)}, {
            method: "POST",
            credentials: "include",
            headers: { "Content-Type": "application/json" },
            body: JSON.stringify({ code: fragment.get("code"), state: fragment.get("state") }),
          });
          const result = await response.json();
          if (response.ok) location.replace(result.return_to);
          else document.body.textContent = result.error.code;
        </script>`);
      return;
    }
    res.writeHead(200, { "Content-Type": "text/html" }).end("<h1>Bind application</h1>");
  });
  const appOrigin = "https://app.bind.test:" + await listen(app);
  // Model the API edge's credentialed CORS. The Mesh routes enforce the POST origin themselves.
  edge = https.createServer(tls, (req, res) => {
    const path = new URL(req.url, "https://api.bind.test").pathname;
    const isOAuthPost = path === startPath || path === confirmPath;
    if (isOAuthPost) res.setHeader("Vary", "Origin");
    if (isOAuthPost && req.headers.origin === appOrigin) {
      res.setHeader("Access-Control-Allow-Origin", appOrigin);
      res.setHeader("Access-Control-Allow-Credentials", "true");
      if (req.method === "OPTIONS") {
        res.setHeader("Access-Control-Allow-Methods", "POST");
        res.setHeader("Access-Control-Allow-Headers", "Content-Type");
        res.writeHead(204).end();
        return;
      }
    }
    const upstream = https.request({
      hostname: "127.0.0.1", port: meshPort, path: req.url, method: req.method,
      headers: req.headers, rejectUnauthorized: false,
    }, (response) => {
      res.writeHead(response.statusCode, response.headers);
      response.pipe(res);
    });
    upstream.on("error", () => res.writeHead(502).end());
    req.pipe(upstream);
  });
  const apiOrigin = "https://api.bind.test:" + await listen(edge);
  callbackURL = apiOrigin + callbackPath;
  provider = http.createServer((req, res) => {
    mockGithub(req, res).catch((error) => {
      mockFailure = error;
      res.writeHead(500).end();
    });
  });
  const providerOrigin = "http://127.0.0.1:" + await listen(provider);
  api = spawn(binary, [], { stdio: "inherit", env: {
    ...process.env,
    CREDENTIALS_DIRECTORY: directory,
    BIND_GITHUB_OAUTH_CLIENT_ID: clientId,
    BIND_OAUTH_TEST_DATABASE_URL: apiDatabase,
    BIND_OAUTH_TEST_PROVIDER_ORIGIN: providerOrigin,
    BIND_OAUTH_TEST_APP_ORIGIN: appOrigin,
    BIND_OAUTH_TEST_API_ORIGIN: apiOrigin,
    BIND_OAUTH_TEST_API_PORT: String(meshPort),
    BIND_OAUTH_TEST_CERT: cert,
    BIND_OAUTH_TEST_KEY: key,
  } });
  apiExit = new Promise((accept, reject) => {
    api.once("exit", accept);
    api.once("error", reject);
  });
  for (let attempt = 0; ; attempt++) {
    assert.ok(attempt < 100 && api.exitCode === null, "Mesh TLS listener did not start");
    const listening = await new Promise((accept) => {
      const socket = net.connect(meshPort, "127.0.0.1");
      socket.once("error", () => accept(false));
      socket.once("connect", () => { socket.destroy(); accept(true); });
    });
    if (listening) break;
    await delay(50);
  }

  browser = await chromium.launch({ args: [
    "--host-resolver-rules=MAP api.bind.test 127.0.0.1, MAP app.bind.test 127.0.0.1",
    "--no-proxy-server",
    "--ignore-certificate-errors",
  ] });
  const context = await browser.newContext({ ignoreHTTPSErrors: true });
  const page = await context.newPage();
  const other = await browser.newContext({ ignoreHTTPSErrors: true });
  const otherPage = await other.newPage();
  const startURL = apiOrigin + startPath;
  const confirmURL = apiOrigin + confirmPath;
  const returnTo = "/org/project/logs?filter=a%2Bb#top";
  const appJson = { Origin: appOrigin, "Content-Type": "application/json; charset=UTF-8" };
  async function start(browserPage, path = returnTo) {
    await browserPage.goto(appOrigin);
    const authorization = await browserPage.evaluate(async ({ url, return_to }) => {
      const response = await fetch(url, {
        method: "POST",
        credentials: "include",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ return_to }),
      });
      if (response.status !== 200) throw new Error(await response.text());
      return (await response.json()).authorization_url;
    }, { url: startURL, return_to: path });
    const response = await browserPage.goto(authorization);
    assert.equal(response.status(), 200, mockFailure?.stack);
    assert.ok(browserPage.url().startsWith(providerOrigin));
    return browserPage.locator("#approve").getAttribute("href");
  }
  async function expectError(request, status, code) {
    const response = await request;
    assert.equal(response.status(), status, mockFailure?.stack);
    assert.equal((await response.json()).error.code, code);
    assert.equal(response.headers()["cache-control"], "no-store");
    assert.equal(response.headers()["set-cookie"], undefined);
  }

  async function requestApi(url, { method = "GET", headers = {}, body } = {}, client = context) {
    const target = new URL(url);
    target.hostname = "127.0.0.1";
    const cookies = await client.cookies(apiOrigin);
    const cookie = cookies.map(({ name, value }) => name + "=" + value).join("; ");
    return client.request.fetch(target.href, { method, maxRedirects: 0, headers: { ...headers, Cookie: cookie }, data: body });
  }
  function credentials(callback) {
    const query = new URL(callback).searchParams;
    return { code: query.get("code"), state: query.get("state") };
  }
  function confirm(payload, client = context, headers = appJson) {
    return requestApi(confirmURL, { method: "POST", headers, body: JSON.stringify(payload) }, client);
  }
  function effects() {
    return {
      exchanges: exchangeCount,
      rows: psql("-c", `SELECT
        (SELECT array_agg(g::text ORDER BY state_hash) FROM public.github_oauth_states g),
        (SELECT count(*) FROM public.users),
        (SELECT count(*) FROM public.identities),
        (SELECT count(*) FROM public.sessions),
        (SELECT count(*) FROM public.fixture_confirmation_checks)`),
    };
  }
  async function approve(browserPage, path = returnTo) {
    await browserPage.locator("#approve").click();
    await browserPage.waitForURL((url) => url.href === appOrigin + path);
  }

  const blockedPosts = [
    { "Content-Type": "application/json" },
    { ...appJson, Origin: "null" },
    { ...appJson, Origin: "https://other.bind.test" },
    { ...appJson, Origin: "https://app.bind.test.evil.example" },
    { Origin: appOrigin },
    { ...appJson, "Content-Type": "application/x-www-form-urlencoded" },
    { ...appJson, "Content-Type": "application/json, text/plain" },
  ];
  const beforeStart = effects();
  assert.equal((await requestApi(startURL + "?return_to=/")).status(), 404);
  for (const headers of blockedPosts) {
    const body = headers["Content-Type"] ? JSON.stringify({ return_to: "/" }) : undefined;
    await expectError(requestApi(startURL, { method: "POST", headers, body }), 403, "request_rejected");
  }
  await expectError(requestApi(startURL, { method: "POST", headers: appJson, body: '{"return_to":3}' }), 400, "invalid_request");
  assert.deepEqual(effects(), beforeStart);
  console.log("PASS start requires POST JSON from the configured app origin before setting a cookie or writing state");

  const callback = await start(page);
  const { code, state } = credentials(callback);
  const cookies = await context.cookies(apiOrigin);
  const prelogin = cookies.find((cookie) => cookie.name === stateCookie);
  assert.match(prelogin.value, /^[0-9a-f]{64}$/);
  assert.equal(prelogin.domain, "api.bind.test");
  assert.equal(prelogin.secure, true);
  assert.equal(prelogin.httpOnly, true);
  assert.equal(prelogin.sameSite, "Lax");
  assert.equal(prelogin.path, "/");
  const hash = (value) => createHash("sha256").update(Buffer.from(value, "hex")).digest("hex");
  assert.equal(psql("-c", "SELECT encode(state_hash, 'hex'), encode(browser_hash, 'hex'), return_to FROM public.github_oauth_states"),
    [hash(state), hash(prelogin.value), returnTo].join("|"));

  const beforeCallback = effects();
  for (const client of [context, other, context]) {
    const redirect = await requestApi(callback, { headers: { "X-Fixture-Rate-Limit": "deny" } }, client);
    assert.equal(redirect.status(), 303);
    assert.equal(redirect.headers()["cache-control"], "no-store");
    assert.equal(redirect.headers()["referrer-policy"], "no-referrer");
    assert.equal(redirect.headers()["set-cookie"], undefined);
    assert.equal(await redirect.text(), "");
    const target = new URL(redirect.headers().location);
    assert.equal(target.origin + target.pathname + target.search, appOrigin + confirmPage);
    assert.deepEqual([...new URLSearchParams(target.hash.slice(1))], [["code", code], ["state", state]]);
  }
  for (const query of [
    "?state=" + state,
    "?code=valid",
    "?state=bad&code=valid",
    "?state=" + state + "&code=bad%0Avalue",
    "?state=" + state + "&code=%ff",
    "?state=" + state + "&code=" + "a".repeat(1025),
    "?state=" + state + "&code=valid&error=access_denied",
  ]) {
    await expectError(requestApi(callbackURL + query), 400, "github_oauth_invalid");
  }
  assert.deepEqual(effects(), beforeCallback);
  console.log("PASS repeated callback GETs, including without a cookie, only redirect valid code/state in the fragment and leave PostgreSQL and provider untouched");

  const beforeRejected = effects();
  assert.equal((await requestApi(confirmURL + new URL(callback).search)).status(), 404);
  for (const headers of blockedPosts) {
    const body = headers["Content-Type"] ? JSON.stringify({ code, state }) : undefined;
    await expectError(requestApi(confirmURL, { method: "POST", headers, body }), 403, "request_rejected");
  }
  assert.deepEqual(effects(), beforeRejected, "origin and content type checks must run before the rate check");
  await expectError(confirm({ code, state }, other), 400, "github_oauth_invalid");
  await start(otherPage);
  await expectError(confirm({ code, state }, other), 400, "github_oauth_invalid");
  await expectError(confirm({ code, state: "b".repeat(64) }), 400, "github_oauth_invalid");
  await expectError(confirm({ code: null, state }), 400, "github_oauth_invalid");
  await expectError(confirm({ code, state }, context, { ...appJson, "X-Fixture-Rate-Limit": "deny" }),
    429, "sign_in_rate_limited");
  assert.equal(exchangeCount, 0);
  console.log("PASS confirmation rejects foreign or missing origins, non-JSON, wrong credentials and rate-limited attempts before exchange");

  await approve(page);
  assert.equal(page.url(), appOrigin + "/org/project/logs?filter=a%2Bb#top", mockFailure?.stack);
  assert.deepEqual(confirmPageRequests, [{ target: confirmPage, referrer: undefined }]);
  assert.equal(await page.locator("h1").textContent(), "Bind application");
  const session = (await context.cookies(apiOrigin)).find((cookie) => cookie.name === sessionCookie);
  assert.equal(session.secure && session.httpOnly, true);
  assert.equal((await context.cookies(appOrigin)).length, 0);
  assert.equal(psql("-c", "SELECT user_id FROM public.sessions"), seededUser);
  assert.equal(psql("-c", "SELECT subject || '|' || user_id || '|' || email || '|' || email_verified FROM public.identities WHERE provider='github'"),
    "427|" + seededUser + "|Linked@Example.test|true");
  await expectError(confirm({ code, state }), 400, "github_oauth_invalid");
  assert.equal(exchangeCount, 1);
  console.log("PASS credentialed app POST after scrubbing the fragment, PKCE S256, verified email linking, session cookie and replay rejection");

  for (const path of ["//invalid.example", "/%2finvalid.example", "/%252finvalid.example",
    "/\\invalid.example", "/bad\r\nSet-Cookie:x=1", "https://invalid.example"]) {
    await start(page, path);
    await approve(page, "/");
    assert.equal(page.url(), appOrigin + "/", mockFailure?.stack);
  }
  assert.equal(psql("-c", "SELECT count(*) FROM public.users"), "1");
  console.log("PASS six unsafe return paths fall back to the configured web origin; repeat sign-ins reuse the user");

  const expired = await start(page);
  const beforeExpiry = exchangeCount;
  psql("-c", "UPDATE public.github_oauth_states SET expires_at = clock_timestamp() - interval '1 second'");
  assert.equal((await requestApi(expired)).status(), 303);
  await expectError(confirm(credentials(expired)), 400, "github_oauth_invalid");
  assert.equal(exchangeCount, beforeExpiry);
  const pruned = await requestApi(apiOrigin + "/__fixture/prune", { method: "POST" });
  assert.equal(pruned.status(), 200);
  assert.ok(Number(await pruned.text()) > 0);
  assert.equal(psql("-c", "SELECT count(*) FROM public.github_oauth_states"), "0");

  scenario = { ...defaultIdentity, id: 428, emails: [
    { email: "secondary@example.test", primary: false, verified: true },
    { email: "unverified@example.test", primary: true, verified: false },
  ] };
  const rejected = await start(page);
  await expectError(confirm(credentials(rejected)), 403, "github_verified_primary_email_required");
  assert.equal(psql("-c", "SELECT count(*) FROM public.identities WHERE subject = '428'"), "0");
  console.log("PASS expiry and pruning, verified secondary address cannot substitute for an unverified primary");

  scenario = { ...defaultIdentity, id: 429, emails: [{ email: "unverified@example.test", primary: true, verified: true }] };
  const once = await start(page);
  const beforeRace = exchangeCount;
  const payload = { ...credentials(once), return_to: "https://invalid.example/" };
  const raced = await Promise.all([confirm(payload), confirm(payload)]);
  assert.deepEqual(raced.map((response) => response.status()).sort(), [200, 400]);
  assert.deepEqual(await raced.find((response) => response.ok()).json(), { return_to: returnTo });
  assert.equal(exchangeCount, beforeRace + 1);
  const independent = psql("-c", "SELECT user_id FROM public.identities WHERE subject = '429' AND email_verified");
  assert.match(independent, /^[a-f0-9-]{36}$/);
  assert.notEqual(independent, seededUser);

  scenario = { ...defaultIdentity, id: 430, emails: [{ email: "rollback@example.test", primary: true, verified: true }] };
  const sessionsBeforeFailure = psql("-c", "SELECT count(*) FROM public.sessions");
  const rollback = await start(page);
  await expectError(confirm(credentials(rollback)), 503, "sign_in_unavailable");
  await expectError(confirm(credentials(rollback)), 400, "github_oauth_invalid");
  assert.equal(psql("-c", "SELECT count(*) FROM public.users"), "2");
  assert.equal(psql("-c", "SELECT count(*) FROM public.identities WHERE subject = '430'"), "0");
  assert.equal(psql("-c", "SELECT count(*) FROM public.sessions"), sessionsBeforeFailure);
  console.log("PASS competing confirmations exchange once, use the persisted return path and roll back identity writes on session failure");

  for (const patch of [{ tokenRedirect: true }, { scope: "repo,user:email" }]) {
    scenario = { ...defaultIdentity, ...patch };
    const refused = await start(page);
    await expectError(confirm(credentials(refused)), 503, "sign_in_unavailable");
  }
  assert.equal(psql("-c", "SELECT count(*) FROM public.sessions"), sessionsBeforeFailure);
  console.log("PASS token redirects and out-of-scope grants rejected");

  scenario = { ...defaultIdentity, id: 431, emails: [{ email: "new@example.test", primary: true, verified: true }] };
  const firstLink = await start(page);
  scenario = { ...scenario, id: 432 };
  const secondLink = await start(otherPage);
  const links = await Promise.all([confirm(credentials(firstLink)), confirm(credentials(secondLink), other)]);
  assert.deepEqual(links.map((response) => response.status()), [200, 200]);
  assert.equal(psql("-c", "SELECT count(*) || '|' || count(DISTINCT user_id) FROM public.identities WHERE email = 'new@example.test'"),
    "2|1");
  assert.equal(psql("-c", "SELECT count(*) FROM public.users"), "3");
  console.log("PASS concurrent GitHub subjects for one verified address create one user");

  scenario = { ...defaultIdentity, emails: [
    ...Array.from({ length: 100 }, (_, index) => ({ email: index + "@example.test", primary: false, verified: true })),
    defaultIdentity.emails[1],
  ] };
  await start(page);
  await approve(page);
  assert.equal(page.url(), appOrigin + "/org/project/logs?filter=a%2Bb#top");
  assert.ifError(mockFailure);
  console.log("PASS reads a verified primary email on the second GitHub response page");
} finally {
  await browser?.close();
  await close(provider);
  await close(app);
  await close(edge);
  if (api && api.exitCode === null && api.signalCode === null) {
    api.kill("SIGTERM");
    const finished = await Promise.race([apiExit.then(() => true), delay(3000, false, { ref: false })]);
    if (!finished) {
      api.kill("SIGKILL");
      await apiExit;
    }
  }
  if (pgStarted) run(join(postgres, "pg_ctl"), "-D", data, "-m", "immediate", "-w", "stop");
  await rm(directory, { recursive: true, force: true });
}
