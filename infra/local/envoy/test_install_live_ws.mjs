#!/usr/bin/env node
// Focused local ingress test for T1.8.2:
// Verifies infra/local/compose.yml + infra/local/envoy/envoy.yaml + entrypoint.sh
// route exact /v1/projects/{positive project ID}/onboarding/install/live HTTP/1.1
// WebSocket upgrades through the loopback Docker Envoy harness (using existing
// host.docker.internal:host-gateway cross-platform host routing) to the private
// Mesh WS listener, enforcing single exact configured app Origin before 101.
//
// Zero staging mutation; runs isolated Docker Compose Envoy instances with
// ephemeral project names and ephemeral loopback ports.

import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import crypto from "node:crypto";
import fs from "node:fs";
import http from "node:http";
import http2 from "node:http2";
import net from "node:net";
import path from "node:path";
import { fileURLToPath } from "node:url";

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const LOCAL_DIR = path.resolve(__dirname, "..");
const COMPOSE_FILE = path.join(LOCAL_DIR, "compose.yml");
const ENVOY_CONFIG_PATH = path.join(__dirname, "envoy.yaml");
const ENTRYPOINT_PATH = path.join(__dirname, "entrypoint.sh");
const ENVOY_IMAGE =
	"envoyproxy/envoy:v1.39.6@sha256:1fde8efee875e4e4f6a39a90fe49d9338e1caacce5762034ef9fb4bbb9ad6aed";

const APP_ORIGIN = "https://app.bind.example";
const WS_GUID = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11";

function allocatePort() {
	return new Promise((resolve, reject) => {
		const srv = net.createServer();
		srv.unref();
		srv.on("error", reject);
		srv.listen(0, "127.0.0.1", () => {
			const addr = srv.address();
			const port = typeof addr === "object" && addr ? addr.port : 0;
			srv.close((err) => (err ? reject(err) : resolve(port)));
		});
	});
}

function encodeWsTextFrame(text) {
	const payload = Buffer.from(text, "utf8");
	if (payload.length < 126) {
		return Buffer.concat([Buffer.from([0x81, payload.length]), payload]);
	}
	const hdr = Buffer.alloc(4);
	hdr[0] = 0x81;
	hdr[1] = 126;
	hdr.writeUInt16BE(payload.length, 2);
	return Buffer.concat([hdr, payload]);
}

function decodeWsFrames(buf) {
	const frames = [];
	let offset = 0;
	while (offset + 2 <= buf.length) {
		const b0 = buf[offset];
		const b1 = buf[offset + 1];
		const opcode = b0 & 0x0f;
		const masked = (b1 & 0x80) !== 0;
		let len = b1 & 0x7f;
		let headerLen = 2;
		if (len === 126) {
			if (offset + 4 > buf.length) break;
			len = buf.readUInt16BE(offset + 2);
			headerLen = 4;
		} else if (len === 127) {
			if (offset + 10 > buf.length) break;
			len = Number(buf.readBigUInt64BE(offset + 2));
			headerLen = 10;
		}
		const maskLen = masked ? 4 : 0;
		if (offset + headerLen + maskLen + len > buf.length) break;
		const payload = Buffer.from(
			buf.subarray(offset + headerLen + maskLen, offset + headerLen + maskLen + len),
		);
		if (masked) {
			const mask = buf.subarray(offset + headerLen, offset + headerLen + 4);
			for (let i = 0; i < payload.length; i += 1) {
				payload[i] ^= mask[i % 4];
			}
		}
		frames.push({ opcode, payload: payload.toString("utf8") });
		offset += headerLen + maskLen + len;
	}
	return frames;
}

function rawHttpExchange(port, rawRequest, { expectUpgrade = false, timeoutMs = 5000 } = {}) {
	return new Promise((resolve, reject) => {
		const sock = net.connect(port, "127.0.0.1", () => {
			sock.write(rawRequest);
		});
		const chunks = [];
		let headerEnd = -1;
		let settled = false;
		const finish = (err) => {
			if (settled) return;
			settled = true;
			sock.destroy();
			if (err) {
				reject(err);
				return;
			}
			const full = Buffer.concat(chunks);
			const sep = full.indexOf("\r\n\r\n");
			const headText = sep >= 0 ? full.subarray(0, sep).toString("utf8") : full.toString("utf8");
			const rest = sep >= 0 ? full.subarray(sep + 4) : Buffer.alloc(0);
			const lines = headText.split("\r\n");
			const statusLine = lines[0] || "";
			const statusMatch = /^HTTP\/1\.1 (\d{3})/.exec(statusLine);
			const status = statusMatch ? Number(statusMatch[1]) : 0;
			const headers = {};
			for (const line of lines.slice(1)) {
				const idx = line.indexOf(":");
				if (idx > 0) {
					const k = line.slice(0, idx).trim().toLowerCase();
					const v = line.slice(idx + 1).trim();
					headers[k] = headers[k] ? `${headers[k]},${v}` : v;
				}
			}
			resolve({ status, statusLine, headers, body: rest });
		};

		sock.setTimeout(timeoutMs, () => finish(new Error(`Timed out waiting for response on :${port}`)));
		sock.on("error", (err) => finish(err));
		sock.on("data", (chunk) => {
			chunks.push(chunk);
			const full = Buffer.concat(chunks);
			if (headerEnd === -1) {
				headerEnd = full.indexOf("\r\n\r\n");
			}
			if (headerEnd !== -1 && !expectUpgrade) {
				const head = full.subarray(0, headerEnd).toString("utf8");
				const is101 = head.startsWith("HTTP/1.1 101 ");
				if (is101 || /\r\ncontent-length:\s*0(?:\r\n|$)/i.test(head)) {
					finish();
				}
			}
		});
		sock.on("end", () => finish());
		sock.on("close", () => finish());
	});
}

function buildWsUpgradeRequest(reqPath, headerLines) {
	const lines = [`GET ${reqPath} HTTP/1.1`, "Host: 127.0.0.1"];
	for (const [k, v] of headerLines) {
		lines.push(`${k}: ${v}`);
	}
	return `${lines.join("\r\n")}\r\n\r\n`;
}

function createApiHttpFixture() {
	const state = { httpRequests: [], upgradeAttempts: 0 };
	const server = http.createServer((req, res) => {
		state.httpRequests.push({
			method: req.method,
			url: req.url,
			httpVersion: req.httpVersion,
			headers: { ...req.headers },
		});
		const body = JSON.stringify({ source: "bind_api_http", path: req.url });
		res.writeHead(200, {
			"content-type": "application/json",
			"content-length": String(Buffer.byteLength(body)),
		});
		res.end(body);
	});
	server.on("upgrade", (_req, socket) => {
		state.upgradeAttempts += 1;
		socket.write("HTTP/1.1 400 Bad Request\r\n\r\n");
		socket.destroy();
	});
	return { server, state };
}

function createPrivateWsFixture() {
	const state = { httpRequests: 0, upgrades: [] };
	const server = http.createServer((_req, res) => {
		state.httpRequests += 1;
		res.writeHead(426, { "content-type": "text/plain" });
		res.end("ws-only");
	});
	server.on("upgrade", (req, socket) => {
		const rawOriginHeaders = [];
		for (let i = 0; i < req.rawHeaders.length; i += 2) {
			if (req.rawHeaders[i].toLowerCase() === "origin") {
				rawOriginHeaders.push([req.rawHeaders[i], req.rawHeaders[i + 1]]);
			}
		}
		state.upgrades.push({
			method: req.method,
			url: req.url,
			httpVersion: req.httpVersion,
			headers: { ...req.headers },
			rawOriginHeaders,
		});
		const key = req.headers["sec-websocket-key"];
		const accept = crypto.createHash("sha1").update(`${key}${WS_GUID}`).digest("base64");
		socket.write(
			`HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: ${accept}\r\n\r\n`,
		);
		socket.write(encodeWsTextFrame(JSON.stringify({ type: "install", first_record: null })));
		socket.write(
			encodeWsTextFrame(
				JSON.stringify({
					type: "install",
					first_record: {
						received_at: "2026-11-26T15:20:01.123000Z",
						service: "api",
						env: "dev",
						release: null,
						severity: 9,
						body: "first event",
						shape: { kind: "no_repo" },
					},
				}),
			),
		);
		// Close frame (normal closure 1000)
		socket.write(Buffer.from([0x88, 0x02, 0x03, 0xe8]));
		socket.end();
	});
	return { server, state };
}

function composeEnv(overrides) {
	const clean = {};
	for (const [k, v] of Object.entries(process.env)) {
		if (
			k.startsWith("BIND_") ||
			k === "GATEWAY_PORT" ||
			k === "API_PORT" ||
			k === "COMPOSE_PROJECT_NAME"
		) {
			continue;
		}
		clean[k] = v;
	}
	return { ...clean, ...overrides };
}

function startComposeEnvoy(projectName, envOverrides) {
	const env = composeEnv({
		COMPOSE_PROJECT_NAME: projectName,
		...envOverrides,
	});
	execFileSync(
		"docker",
		["compose", "--progress", "plain", "-f", COMPOSE_FILE, "up", "-d", "--wait", "--wait-timeout", "60", "envoy"],
		{ env, stdio: ["ignore", "pipe", "pipe"], encoding: "utf8" },
	);
	const containerId = execFileSync(
		"docker",
		["compose", "-f", COMPOSE_FILE, "ps", "-q", "envoy"],
		{ env, encoding: "utf8" },
	).trim();
	return { env, containerId };
}

function stopComposeEnvoy(projectName, env) {
	try {
		execFileSync(
			"docker",
			["compose", "-f", COMPOSE_FILE, "down", "--remove-orphans", "-t", "2"],
			{ env: env ?? composeEnv({ COMPOSE_PROJECT_NAME: projectName }), stdio: "ignore" },
		);
	} catch {}
}

function runEntrypointNegativeCase(envArgs) {
	try {
		execFileSync(
			"docker",
			[
				"run",
				"--rm",
				"--entrypoint",
				"/usr/bin/bash",
				"-v",
				`${ENVOY_CONFIG_PATH}:/etc/envoy/envoy.yaml:ro`,
				"-v",
				`${ENTRYPOINT_PATH}:/etc/envoy/entrypoint.sh:ro`,
				...envArgs,
				ENVOY_IMAGE,
				"/etc/envoy/entrypoint.sh",
				"--mode",
				"validate",
			],
			{ encoding: "utf8", stdio: ["ignore", "pipe", "pipe"] },
		);
	} catch (err) {
		assert.notEqual(err.status, 0);
		return String(err.stderr || err.stdout);
	}
	throw new Error(`Expected entrypoint to fail for args: ${envArgs.join(" ")}`);
}

async function run() {
	const results = [];
	const pass = (name, detail) => {
		results.push({ name, detail });
		console.log(`PASS  ${name}${detail ? ` — ${detail}` : ""}`);
	};

	// 1. Validate committed envoy.yaml and compose.yml; verify WS port is never published.
	const composeText = fs.readFileSync(COMPOSE_FILE, "utf8");
	assert(!composeText.includes(":8182"), "compose.yml must never publish private WS port 8182");
	assert(
		!composeText.includes("BIND_INSTALL_WS_PORT}:"),
		"compose.yml must never publish BIND_INSTALL_WS_PORT",
	);
	execFileSync("docker", ["compose", "-f", COMPOSE_FILE, "config", "-q"], {
		env: composeEnv({}),
		stdio: ["ignore", "pipe", "pipe"],
	});
	const validateOut = execFileSync(
		"docker",
		[
			"run",
			"--rm",
			"-v",
			`${ENVOY_CONFIG_PATH}:/etc/envoy/envoy.yaml:ro`,
			ENVOY_IMAGE,
			"--mode",
			"validate",
			"-c",
			"/etc/envoy/envoy.yaml",
		],
		{ encoding: "utf8", stdio: ["ignore", "pipe", "pipe"] },
	);
	assert(validateOut.includes("configuration '/etc/envoy/envoy.yaml' OK"));
	pass("1. Static envoy.yaml and compose.yml validation (WS port unpublished)");

	// 2. Entrypoint opt-in misconfiguration guardrails fail fast.
	const errMissingOrigin = runEntrypointNegativeCase(["-e", "BIND_INSTALL_WS_PORT=8182"]);
	assert(errMissingOrigin.includes("BIND_APP_ORIGIN is required"));
	const errTrailingSlash = runEntrypointNegativeCase([
		"-e",
		"BIND_INSTALL_WS_PORT=8182",
		"-e",
		`BIND_APP_ORIGIN=${APP_ORIGIN}/`,
	]);
	assert(errTrailingSlash.includes("bare HTTP(S) origin"));
	const errPathOrigin = runEntrypointNegativeCase([
		"-e",
		"BIND_INSTALL_WS_PORT=8182",
		"-e",
		`BIND_APP_ORIGIN=${APP_ORIGIN}/login`,
	]);
	assert(errPathOrigin.includes("bare HTTP(S) origin"));
	const errSamePort = runEntrypointNegativeCase([
		"-e",
		"API_PORT=8082",
		"-e",
		"BIND_INSTALL_WS_PORT=8082",
		"-e",
		`BIND_APP_ORIGIN=${APP_ORIGIN}`,
	]);
	assert(errSamePort.includes("distinct from API_PORT"));
	pass("2. Entrypoint fails fast on misconfigured opt-in WS port or Origin");

	const apiFixture = createApiHttpFixture();
	const wsFixture = createPrivateWsFixture();
	const gwPort = await allocatePort();
	const apiPort = await allocatePort();
	const wsPort = await allocatePort();
	await new Promise((r) => apiFixture.server.listen(apiPort, "0.0.0.0", r));
	await new Promise((r) => wsFixture.server.listen(wsPort, "0.0.0.0", r));

	const projOff = `bind-t182-off-${process.pid}-${Date.now()}`;
	const projOn = `bind-t182-on-${process.pid}-${Date.now()}`;
	let envOff = null;
	let envOn = null;

	try {
		// 3. Opt-in OFF: default Compose Envoy fails closed (403 before 101) on install/live.
		const envoyOffPort = await allocatePort();
		const adminOffPort = await allocatePort();
		({ env: envOff } = startComposeEnvoy(projOff, {
			BIND_ENVOY_PORT: String(envoyOffPort),
			BIND_ENVOY_ADMIN_PORT: String(adminOffPort),
			GATEWAY_PORT: String(gwPort),
			API_PORT: String(apiPort),
		}));

		const key = crypto.randomBytes(16).toString("base64");
		for (const candidateOrigin of [APP_ORIGIN, "a^"]) {
			const resp = await rawHttpExchange(
				envoyOffPort,
				buildWsUpgradeRequest("/v1/projects/1/onboarding/install/live", [
					["Origin", candidateOrigin],
					["Upgrade", "websocket"],
					["Connection", "Upgrade"],
					["Sec-WebSocket-Key", key],
					["Sec-WebSocket-Version", "13"],
				]),
			);
			assert.equal(resp.status, 403, `Opt-in off must reject Origin=${candidateOrigin} with 403`);
		}
		assert.equal(wsFixture.state.upgrades.length, 0, "Opt-in off must never reach WS listener");

		const httpOff = await fetch(`http://127.0.0.1:${envoyOffPort}/v1/projects/1/onboarding/install`);
		assert.equal(httpOff.status, 200);
		assert.deepEqual(await httpOff.json(), {
			source: "bind_api_http",
			path: "/v1/projects/1/onboarding/install",
		});
		stopComposeEnvoy(projOff, envOff);
		envOff = null;
		pass("3. Opt-in OFF fails closed (403 before 101) while HTTP /onboarding/install still routes to bind_api");

		// 4. Opt-in ON via infra/local/compose.yml with cross-platform host.docker.internal routing.
		const envoyOnPort = await allocatePort();
		const adminOnPort = await allocatePort();
		let containerId = "";
		({ env: envOn, containerId } = startComposeEnvoy(projOn, {
			BIND_ENVOY_PORT: String(envoyOnPort),
			BIND_ENVOY_ADMIN_PORT: String(adminOnPort),
			GATEWAY_PORT: String(gwPort),
			API_PORT: String(apiPort),
			BIND_INSTALL_WS_PORT: String(wsPort),
			BIND_APP_ORIGIN: APP_ORIGIN,
		}));

		// Verify container port bindings: ONLY loopback Envoy (8080) and Admin (9901); WS port stays private.
		const inspectJson = JSON.parse(
			execFileSync("docker", ["inspect", containerId], { encoding: "utf8" }),
		);
		const portBindings = inspectJson[0].HostConfig.PortBindings;
		assert.deepEqual(Object.keys(portBindings).sort(), ["8080/tcp", "9901/tcp"]);
		assert.equal(portBindings["8080/tcp"][0].HostIp, "127.0.0.1");
		assert.equal(portBindings["8080/tcp"][0].HostPort, String(envoyOnPort));
		assert.equal(portBindings["9901/tcp"][0].HostIp, "127.0.0.1");
		assert.equal(portBindings["9901/tcp"][0].HostPort, String(adminOnPort));
		pass(
			"4. Compose Envoy opt-in ON keeps WS port private",
			`published=127.0.0.1:${envoyOnPort}->8080, 127.0.0.1:${adminOnPort}->9901; private wsPort=${wsPort}`,
		);

		// 5. Valid HTTP/1.1 WebSocket upgrades + real frame round-trip to private WS listener.
		const wsKey1 = crypto.randomBytes(16).toString("base64");
		const expectedAccept1 = crypto.createHash("sha1").update(`${wsKey1}${WS_GUID}`).digest("base64");
		const valid1 = await rawHttpExchange(
			envoyOnPort,
			buildWsUpgradeRequest("/v1/projects/1/onboarding/install/live", [
				["Origin", APP_ORIGIN],
				["Cookie", "__Host-bind_session=fixture-cookie-1"],
				["Upgrade", "websocket"],
				["Connection", "Upgrade"],
				["Sec-WebSocket-Key", wsKey1],
				["Sec-WebSocket-Version", "13"],
			]),
			{ expectUpgrade: true },
		);
		assert.equal(valid1.status, 101, `Expected 101, got ${valid1.statusLine}`);
		assert.equal(valid1.headers["sec-websocket-accept"], expectedAccept1);
		const frames1 = decodeWsFrames(valid1.body).filter((f) => f.opcode === 1);
		assert.equal(frames1.length, 2);
		assert.deepEqual(JSON.parse(frames1[0].payload), { type: "install", first_record: null });
		assert.equal(JSON.parse(frames1[1].payload).first_record.body, "first event");

		const wsKey2 = crypto.randomBytes(16).toString("base64");
		const valid2 = await rawHttpExchange(
			envoyOnPort,
			buildWsUpgradeRequest("/v1/projects/987654321/onboarding/install/live", [
				["oRiGiN", APP_ORIGIN],
				["Upgrade", "WebSocket"],
				["Connection", "keep-alive, Upgrade"],
				["Sec-WebSocket-Key", wsKey2],
				["Sec-WebSocket-Version", "13"],
			]),
			{ expectUpgrade: true },
		);
		assert.equal(valid2.status, 101, `Expected 101 for single mixed-case Origin, got ${valid2.statusLine}`);
		assert.equal(wsFixture.state.upgrades.length, 2);
		assert.equal(wsFixture.state.upgrades[0].httpVersion, "1.1");
		assert.equal(wsFixture.state.upgrades[0].url, "/v1/projects/1/onboarding/install/live");
		assert.equal(wsFixture.state.upgrades[0].headers.cookie, "__Host-bind_session=fixture-cookie-1");
		assert.deepEqual(wsFixture.state.upgrades[0].rawOriginHeaders, [["origin", APP_ORIGIN]]);
		assert.equal(wsFixture.state.upgrades[1].url, "/v1/projects/987654321/onboarding/install/live");
		assert.equal(apiFixture.state.upgradeAttempts, 0);
		pass(
			"5. Valid HTTP/1.1 WS upgrade routes to private WS listener and streams install frames",
			"tested exact Origin + single mixed-case oRiGiN + keep-alive, Upgrade",
		);

		const upgradesBeforeNegatives = wsFixture.state.upgrades.length;

		// 6. Repeated Origin (same casing + mixed casing) & comma-joined Origin -> 403 before 101.
		const repeatedOriginCases = [
			["same-case valid + valid", [["Origin", APP_ORIGIN], ["Origin", APP_ORIGIN]]],
			["same-case valid + foreign", [["Origin", APP_ORIGIN], ["Origin", "https://evil.example"]]],
			["same-case foreign + valid", [["Origin", "https://evil.example"], ["Origin", APP_ORIGIN]]],
			["same-case valid + null", [["Origin", APP_ORIGIN], ["Origin", "null"]]],
			["mixed-case Origin + oRiGiN (both valid)", [["Origin", APP_ORIGIN], ["oRiGiN", APP_ORIGIN]]],
			["mixed-case oRiGiN + ORIGIN (both valid)", [["oRiGiN", APP_ORIGIN], ["ORIGIN", APP_ORIGIN]]],
			["mixed-case oRiGiN foreign + Origin valid", [["oRiGiN", "https://evil.example"], ["Origin", APP_ORIGIN]]],
			["mixed-case Origin valid + ORIGIN foreign", [["Origin", APP_ORIGIN], ["ORIGIN", "https://evil.example"]]],
			["comma-joined valid, valid", [["Origin", `${APP_ORIGIN}, ${APP_ORIGIN}`]]],
			["comma-joined valid, foreign", [["Origin", `${APP_ORIGIN}, https://evil.example`]]],
		];
		for (const [label, originHeaders] of repeatedOriginCases) {
			const resp = await rawHttpExchange(
				envoyOnPort,
				buildWsUpgradeRequest("/v1/projects/1/onboarding/install/live", [
					...originHeaders,
					["Upgrade", "websocket"],
					["Connection", "Upgrade"],
					["Sec-WebSocket-Key", crypto.randomBytes(16).toString("base64")],
					["Sec-WebSocket-Version", "13"],
				]),
			);
			assert.equal(resp.status, 403, `Expected 403 for repeated Origin (${label}), got ${resp.statusLine}`);
		}
		assert.equal(
			wsFixture.state.upgrades.length,
			upgradesBeforeNegatives,
			"Repeated Origin must never reach private WS listener",
		);
		pass(
			"6. Repeated Origin rejected before 101 (same casing, mixed casing, comma-joined)",
			`${repeatedOriginCases.length}/${repeatedOriginCases.length} returned 403 with 0 WS upstream hits`,
		);

		// 7. Null, missing, empty, foreign, and spoofed Origin -> 403 before 101.
		const badOriginCases = [
			["missing Origin", []],
			["null Origin", [["Origin", "null"]]],
			["empty Origin", [["Origin", ""]]],
			["foreign Origin", [["Origin", "https://other.bind.example"]]],
			["http instead of https", [["Origin", "http://app.bind.example"]]],
			["trailing slash", [["Origin", `${APP_ORIGIN}/`]]],
			["prefix spoof", [["Origin", `${APP_ORIGIN}.evil.example`]]],
			["wrong case value", [["Origin", APP_ORIGIN.toUpperCase()]]],
		];
		for (const [label, originHeaders] of badOriginCases) {
			const resp = await rawHttpExchange(
				envoyOnPort,
				buildWsUpgradeRequest("/v1/projects/1/onboarding/install/live", [
					...originHeaders,
					["Upgrade", "websocket"],
					["Connection", "Upgrade"],
					["Sec-WebSocket-Key", crypto.randomBytes(16).toString("base64")],
					["Sec-WebSocket-Version", "13"],
				]),
			);
			assert.equal(resp.status, 403, `Expected 403 for bad Origin (${label}), got ${resp.statusLine}`);
		}
		assert.equal(wsFixture.state.upgrades.length, upgradesBeforeNegatives);
		pass(
			"7. Null, missing, empty, foreign, and spoofed Origin rejected before 101",
			`${badOriginCases.length}/${badOriginCases.length} returned 403 with 0 WS upstream hits`,
		);

		// 8. HTTP/1.1 upgrade enforcement (plain HTTP/1.1, POST, HTTP/2 h2c, malformed WS headers).
		const plainGet = await rawHttpExchange(
			envoyOnPort,
			`GET /v1/projects/1/onboarding/install/live HTTP/1.1\r\nHost: 127.0.0.1\r\nOrigin: ${APP_ORIGIN}\r\nConnection: close\r\n\r\n`,
		);
		assert.equal(plainGet.status, 426, `Expected 426 for plain GET, got ${plainGet.statusLine}`);

		const postReq = await rawHttpExchange(
			envoyOnPort,
			`POST /v1/projects/1/onboarding/install/live HTTP/1.1\r\nHost: 127.0.0.1\r\nOrigin: ${APP_ORIGIN}\r\nContent-Length: 0\r\nConnection: close\r\n\r\n`,
		);
		assert.equal(postReq.status, 426, `Expected 426 for POST, got ${postReq.statusLine}`);

		const h2Client = http2.connect(`http://127.0.0.1:${envoyOnPort}`);
		await new Promise((r) => h2Client.once("connect", r));
		const h2Status = await new Promise((resolve, reject) => {
			const req = h2Client.request({
				":method": "GET",
				":path": "/v1/projects/1/onboarding/install/live",
				origin: APP_ORIGIN,
			});
			req.on("response", (headers) => resolve(headers[":status"]));
			req.on("error", reject);
			req.end();
		});
		h2Client.close();
		assert.equal(h2Status, 426, `Expected 426 for HTTP/2 GET, got ${h2Status}`);

		const badWsVer = await rawHttpExchange(
			envoyOnPort,
			buildWsUpgradeRequest("/v1/projects/1/onboarding/install/live", [
				["Origin", APP_ORIGIN],
				["Upgrade", "websocket"],
				["Connection", "Upgrade"],
				["Sec-WebSocket-Key", crypto.randomBytes(16).toString("base64")],
				["Sec-WebSocket-Version", "8"],
			]),
		);
		assert.notEqual(badWsVer.status, 101);
		assert(badWsVer.status === 403 || badWsVer.status === 426, badWsVer.statusLine);

		const missingWsKey = await rawHttpExchange(
			envoyOnPort,
			buildWsUpgradeRequest("/v1/projects/1/onboarding/install/live", [
				["Origin", APP_ORIGIN],
				["Upgrade", "websocket"],
				["Connection", "Upgrade"],
				["Sec-WebSocket-Version", "13"],
			]),
		);
		assert.notEqual(missingWsKey.status, 101);
		assert(missingWsKey.status === 403 || missingWsKey.status === 426, missingWsKey.statusLine);

		assert.equal(wsFixture.state.upgrades.length, upgradesBeforeNegatives);
		assert.equal(wsFixture.state.httpRequests, 0);
		pass("8. HTTP/1.1 WebSocket upgrade enforced (plain GET/POST/h2c -> 426; bad WS version/key blocked before 101)");

		// 9. Non-matching paths rejected before 101 and never routed to private WS listener.
		const nonMatchingPaths = [
			"/v1/projects/0/onboarding/install/live",
			"/v1/projects/01/onboarding/install/live",
			"/v1/projects/-1/onboarding/install/live",
			"/v1/projects/abc/onboarding/install/live",
			"/v1/projects//onboarding/install/live",
			"/v1/projects/1/onboarding/install/live/",
			"/v1/projects/1/onboarding/install/live/extra",
			"/v1/projects/1/onboarding/install/live?foo=bar",
			"/v1/projects/1/onboarding/install/../install/live",
			"/v1/projects/1/onboarding/install",
		];
		for (const badPath of nonMatchingPaths) {
			const resp = await rawHttpExchange(
				envoyOnPort,
				buildWsUpgradeRequest(badPath, [
					["Origin", APP_ORIGIN],
					["Upgrade", "websocket"],
					["Connection", "Upgrade"],
					["Sec-WebSocket-Key", crypto.randomBytes(16).toString("base64")],
					["Sec-WebSocket-Version", "13"],
				]),
			);
			assert.notEqual(resp.status, 101, `Non-matching path ${badPath} must not upgrade`);
			assert(resp.status === 403 || resp.status === 404, `Unexpected ${resp.statusLine} for ${badPath}`);
		}
		const nonMatchPlain = await rawHttpExchange(
			envoyOnPort,
			`GET /v1/projects/0/onboarding/install/live HTTP/1.1\r\nHost: 127.0.0.1\r\nOrigin: ${APP_ORIGIN}\r\nConnection: close\r\n\r\n`,
		);
		assert.equal(nonMatchPlain.status, 404);
		assert.equal(wsFixture.state.upgrades.length, upgradesBeforeNegatives);
		assert.equal(wsFixture.state.httpRequests, 0);
		assert.equal(apiFixture.state.upgradeAttempts, 0);
		pass(
			"9. Non-matching paths rejected before 101",
			`${nonMatchingPaths.length} WS paths + plain GET /projects/0/.../live -> 0 WS upstream hits`,
		);

		// 10. HTTP install status route & private endpoint isolation coexist cleanly.
		const httpInstall = await fetch(`http://127.0.0.1:${envoyOnPort}/v1/projects/1/onboarding/install`, {
			headers: { Origin: APP_ORIGIN },
		});
		assert.equal(httpInstall.status, 200);
		assert.deepEqual(await httpInstall.json(), {
			source: "bind_api_http",
			path: "/v1/projects/1/onboarding/install",
		});
		for (const priv of ["/healthz", "/readyz", "/metrics"]) {
			const r = await rawHttpExchange(
				envoyOnPort,
				`GET ${priv} HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n`,
			);
			assert.equal(r.status, 404, `Private path ${priv} must return 404`);
		}
		pass("10. HTTP /v1/projects/{id}/onboarding/install -> bind_api and private routes -> 404 coexist cleanly");

		console.log(`\nALL ${results.length} T1.8.2 LOCAL ENVOY INGRESS CHECKS PASSED`);
	} finally {
		stopComposeEnvoy(projOff, envOff);
		stopComposeEnvoy(projOn, envOn);
		apiFixture.server.close();
		wsFixture.server.close();
	}
}

run().catch((err) => {
	console.error("FAIL:", err);
	process.exit(1);
});
