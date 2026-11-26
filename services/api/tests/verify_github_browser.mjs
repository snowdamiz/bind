import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import http from "node:http";
import https from "node:https";
import { createRequire } from "node:module";

const [upstreamPort, edgePort, keyFile, certFile, peerHeader, expectedUser] = process.argv.slice(2);
const webRequire = createRequire(new URL("../../../web/package.json", import.meta.url));
const { chromium } = webRequire(process.env.PLAYWRIGHT_ENTRY || "playwright");
const app = process.env.BIND_APP_ORIGIN;
const api = process.env.BIND_API_ORIGIN;
const returnTo = "/acme/payments/logs?query=a%2Bb#latest";

const edge = https.createServer({ key: readFileSync(keyFile), cert: readFileSync(certFile) }, (request, response) => {
  if (request.headers.host === new URL(app).host) {
    response.writeHead(200, { "Content-Type": "text/html", "Referrer-Policy": "no-referrer" });
    response.end("<!doctype html><title>Bind OAuth browser fixture</title>");
    return;
  }
  assert.equal(request.headers.host, new URL(api).host);
  const upstream = http.request({
    hostname: "127.0.0.1",
    port: upstreamPort,
    method: request.method,
    path: request.url,
    headers: { ...request.headers, [peerHeader]: "198.51.100.60" },
  }, (reply) => {
    response.writeHead(reply.statusCode, reply.headers);
    reply.pipe(response);
  });
  upstream.on("error", (error) => response.destroy(error));
  request.pipe(upstream);
});

let browser;
try {
  await new Promise((resolve, reject) => {
    edge.once("error", reject);
    edge.listen(Number(edgePort), "127.0.0.1", resolve);
  });
  browser = await chromium.launch({ args: [
    "--host-resolver-rules=MAP app.bind.example 127.0.0.1, MAP api.bind.example 127.0.0.1",
    "--no-proxy-server",
    "--ignore-certificate-errors",
  ] });
  const context = await browser.newContext({ ignoreHTTPSErrors: true });
  const page = await context.newPage();
  await page.goto(app + "/login");
  const authorizationUrl = await page.evaluate(async ({ api, returnTo }) => {
    const response = await fetch(api + "/v1/auth/github/start", {
      method: "POST",
      credentials: "include",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ return_to: returnTo }),
    });
    if (!response.ok) throw new Error(await response.text());
    return (await response.json()).authorization_url;
  }, { api, returnTo });
  const browserCookie = (await context.cookies(api)).find(({ name }) => name === "__Host-bind_github_oauth");
  assert.ok(browserCookie?.httpOnly && browserCookie.secure && browserCookie.sameSite === "Lax");
  await page.goto(authorizationUrl, { waitUntil: "domcontentloaded" });
  const confirmationUrl = new URL(page.url());
  assert.equal(confirmationUrl.origin + confirmationUrl.pathname, app + "/login/github/confirm");
  assert.equal(confirmationUrl.search, "");
  assert.ok(confirmationUrl.hash);
  const confirmation = await page.evaluate(async (api) => {
    const credentials = Object.fromEntries(new URLSearchParams(window.location.hash.slice(1)));
    window.history.replaceState(null, "", window.location.pathname);
    const response = await fetch(api + "/v1/auth/github/confirm", {
      method: "POST",
      credentials: "include",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify(credentials),
    });
    if (!response.ok) throw new Error(await response.text());
    return response.json();
  }, api);
  assert.deepEqual(confirmation, { return_to: returnTo });
  assert.equal(page.url(), app + "/login/github/confirm");
  const sessionCookie = (await context.cookies(api)).find(({ name }) => name === "__Host-bind_session");
  assert.ok(sessionCookie?.httpOnly && sessionCookie.secure && sessionCookie.sameSite === "Lax");
  await page.goto(new URL(confirmation.return_to, app).href);
  const user = await page.evaluate(async (api) => {
    const response = await fetch(api + "/v1/session", { credentials: "include" });
    if (!response.ok) throw new Error(await response.text());
    return (await response.json()).user;
  }, api);
  assert.equal(user.id, expectedUser);
  console.log("PASS assembled API GitHub flow in Chromium with credentialed CORS and HTTPS cookies");
} finally {
  await browser?.close();
  await new Promise((resolve) => edge.close(resolve));
}
