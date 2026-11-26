#!/usr/bin/env node
// Isolated end-to-end fixture test for T1.3.3 (Envoy OTLP/gRPC reverse bridge,
// HTTP/2 + ALPN h2, 1 MiB request body limit, and 400-request shared gateway
// concurrency intersection).
//
// Uses the real pinned envoyproxy/envoy:v1.39.6 image and local HTTP/1.1 fixture
// upstreams standing in for gateway (T1.3.2) and api. Zero staging changes or
// credentials; ephemeral TLS certs are generated in os.tmpdir() and cleaned up.

import assert from "node:assert/strict";
import { execFileSync, spawn } from "node:child_process";
import crypto from "node:crypto";
import fs from "node:fs";
import http from "node:http";
import http2 from "node:http2";
import net from "node:net";
import os from "node:os";
import path from "node:path";
import { fileURLToPath } from "node:url";
import zlib from "node:zlib";
import {
	OTLP_LOGS_GRPC_PATH,
	decodeExportLogsServiceRequest,
	decodeExportLogsServiceResponse,
	decodeGrpcFrame,
	encodeExportLogsServiceRequest,
	encodeExportLogsServiceResponse,
	encodeGrpcFrame,
} from "./otlp_proto.mjs";

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const ENVOY_CONFIG_PATH = path.join(__dirname, "envoy.yaml");
const ENVOY_IMAGE =
	"envoyproxy/envoy:v1.39.6@sha256:1fde8efee875e4e4f6a39a90fe49d9338e1caacce5762034ef9fb4bbb9ad6aed";

const ONE_MIB = 1048576;
const GRPC_FRAME_HEADER_BYTES = 5;
const GATEWAY_CONCURRENCY_CAP = 400;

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

function buildSampleOtlpRequest() {
	return {
		resourceLogs: [
			{
				resource: {
					attributes: {
						"service.name": "checkout-api",
						"service.version": "2026.11.26-abc123",
						"deployment.environment.name": "local-fixture",
					},
				},
				scopeLogs: [
					{
						scope: {
							name: "bind.t133.fixture",
							version: "1.0.0",
						},
						logRecords: [
							{
								timeUnixNano: 1795725600123456789n,
								observedTimeUnixNano: 1795725600223456789n,
								severityNumber: 9,
								severityText: "INFO",
								body: "order ord_991 paid 4200 cents",
								attributes: {
									"code.file.path": "src/orders/pay.ts",
									"code.line.number": 142n,
									"http.request.method": "POST",
									"retryable": false,
								},
								traceId: "0102030405060708090a0b0c0d0e0f10",
								spanId: "1112131415161718",
							},
							{
								timeUnixNano: 1795725601123456789n,
								observedTimeUnixNano: 1795725601223456789n,
								severityNumber: 17,
								severityText: "ERROR",
								body: "payment retry scheduled",
								attributes: {
									"code.file.path": "src/orders/pay.ts",
									"code.line.number": 198n,
									"retryable": true,
								},
								traceId: "0102030405060708090a0b0c0d0e0f10",
								spanId: "2122232425262728",
							},
						],
					},
				],
			},
		],
	};
}

function buildExactSizeOtlpProtobuf(targetBytes) {
	// Valid ExportLogsServiceRequest whose single LogRecord body is padded so the
	// serialized protobuf wire message equals targetBytes exactly.
	const template = (padLen) =>
		encodeExportLogsServiceRequest({
			resourceLogs: [
				{
					resource: { attributes: { "service.name": "size-probe" } },
					scopeLogs: [
						{
							logRecords: [
								{
									timeUnixNano: 1795725600000000000n,
									severityNumber: 9,
									body: "x".repeat(padLen),
								},
							],
						},
					],
				},
			],
		});

	// Binary search padLen to hit exact targetBytes despite varint length shifts.
	let lo = 0;
	let hi = targetBytes;
	while (lo <= hi) {
		const mid = Math.floor((lo + hi) / 2);
		const len = template(mid).length;
		if (len === targetBytes) {
			return template(mid);
		}
		if (len < targetBytes) lo = mid + 1;
		else hi = mid - 1;
	}
	throw new Error(`Could not construct valid OTLP protobuf of exact size ${targetBytes}`);
}

function sendGrpcRequest(
	client,
	{
		path: reqPath = OTLP_LOGS_GRPC_PATH,
		contentType = "application/grpc",
		headers = {},
		payload,
		compressedFlag = 0,
	},
) {
	return new Promise((resolve, reject) => {
		const req = client.request({
			":method": "POST",
			":path": reqPath,
			"content-type": contentType,
			te: "trailers",
			...headers,
		});
		let respHeaders = null;
		let respTrailers = null;
		const chunks = [];
		req.on("response", (h) => {
			respHeaders = h;
		});
		req.on("data", (chunk) => chunks.push(chunk));
		req.on("trailers", (t) => {
			respTrailers = t;
		});
		req.on("end", () => {
			resolve({
				headers: respHeaders ?? {},
				trailers: respTrailers,
				body: Buffer.concat(chunks),
			});
		});
		req.on("error", reject);
		req.end(encodeGrpcFrame(payload, compressedFlag));
	});
}

function getGrpcStatus(resp) {
	const raw = resp.trailers?.["grpc-status"] ?? resp.headers["grpc-status"];
	return raw === undefined ? undefined : String(raw);
}

function sendRawHttp1Request({ port, method = "POST", reqPath, headers = {}, body = Buffer.alloc(0) }) {
	return new Promise((resolve, reject) => {
		const req = http.request(
			{
				host: "127.0.0.1",
				port,
				method,
				path: reqPath,
				headers: {
					"content-length": String(body.length),
					...headers,
				},
				agent: false,
			},
			(res) => {
				const chunks = [];
				res.on("data", (c) => chunks.push(c));
				res.on("end", () => {
					resolve({
						status: res.statusCode,
						headers: res.headers,
						body: Buffer.concat(chunks),
					});
				});
			},
		);
		req.on("error", reject);
		req.end(body);
	});
}

function createGatewayFixture() {
	const state = {
		tcpConnections: 0,
		totalRequests: 0,
		activeRequests: 0,
		peakActiveRequests: 0,
		activeBySource: { grpc: 0, http: 0 },
		lastRequest: null,
		holdMode: false,
		heldResolvers: [],
	};

	const server = http.createServer((req, res) => {
		state.totalRequests += 1;
		state.activeRequests += 1;
		if (state.activeRequests > state.peakActiveRequests) {
			state.peakActiveRequests = state.activeRequests;
		}
		const isBridgedGrpc = req.headers["x-envoy-original-path"] === OTLP_LOGS_GRPC_PATH;
		const sourceKey = isBridgedGrpc ? "grpc" : "http";
		state.activeBySource[sourceKey] += 1;

		const chunks = [];
		req.on("data", (c) => chunks.push(c));
		req.on("end", () => {
			const rawBody = Buffer.concat(chunks);
			const complete = () => {
				state.activeRequests -= 1;
				state.activeBySource[sourceKey] -= 1;

				const mode = req.headers["x-fixture-mode"] || "ok";
				state.lastRequest = {
					method: req.method,
					url: req.url,
					httpVersion: req.httpVersion,
					headers: { ...req.headers },
					rawBody,
					decodedBody: null,
				};

				if (req.url === "/v1/batch") {
					res.writeHead(200, { "content-type": "application/json" });
					res.end(JSON.stringify({ accepted: true }));
					return;
				}

				if (req.url !== "/otlp/v1/logs") {
					res.writeHead(404, { "content-type": "application/json" });
					res.end(JSON.stringify({ error: "not_found" }));
					return;
				}

				if (mode.startsWith("error:")) {
					const [, statusStr, ct, retryAfter] = mode.split(":");
					const hdrs = { "content-type": ct };
					if (retryAfter) hdrs["retry-after"] = retryAfter;
					res.writeHead(Number(statusStr), hdrs);
					res.end(ct === "application/json" ? JSON.stringify({ error: `http_${statusStr}` }) : Buffer.alloc(0));
					return;
				}

				let protoBytes = rawBody;
				if (req.headers["content-encoding"] === "gzip") {
					try {
						protoBytes = zlib.gunzipSync(rawBody);
					} catch (err) {
						res.writeHead(400, { "content-type": "application/x-protobuf" });
						res.end(Buffer.alloc(0));
						return;
					}
				}

				if (mode !== "skip-decode") {
					try {
						state.lastRequest.decodedBody = decodeExportLogsServiceRequest(protoBytes);
					} catch {
						res.writeHead(400, { "content-type": "application/x-protobuf" });
						res.end(Buffer.alloc(0));
						return;
					}
				}

				if (mode === "partial") {
					const partialResp = encodeExportLogsServiceResponse({
						partialSuccess: {
							rejectedLogRecords: 2n,
							errorMessage: "2 records exceeded 64 KiB limit",
						},
					});
					res.writeHead(200, {
						"content-type": "application/x-protobuf",
						"x-upstream-body-bytes": String(rawBody.length),
					});
					res.end(partialResp);
					return;
				}

				res.writeHead(200, {
					"content-type": "application/x-protobuf",
					"x-upstream-body-bytes": String(rawBody.length),
				});
				res.end(encodeExportLogsServiceResponse());
			};

			if (state.holdMode) {
				state.heldResolvers.push(complete);
			} else {
				complete();
			}
		});
	});

	server.on("connection", () => {
		state.tcpConnections += 1;
	});
	// Increase listen backlog so 400+ rapid connects never stall in kernel listen queue.
	server.maxConnections = 2048;

	return {
		server,
		state,
		releaseAllHeld() {
			const batch = state.heldResolvers.splice(0, state.heldResolvers.length);
			for (const fn of batch) fn();
			return batch.length;
		},
	};
}

function createApiFixture() {
	const server = http.createServer((req, res) => {
		res.writeHead(200, { "content-type": "application/json" });
		res.end(JSON.stringify({ ok: true, path: req.url }));
	});
	server.on("upgrade", (req, socket) => {
		const key = req.headers["sec-websocket-key"];
		if (!key) {
			socket.write("HTTP/1.1 400 Bad Request\r\n\r\n");
			socket.destroy();
			return;
		}
		const accept = crypto
			.createHash("sha1")
			.update(`${key}258EAFA5-E914-47DA-95CA-C5AB0DC85B11`)
			.digest("base64");
		socket.write(
			`HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: ${accept}\r\n\r\n`,
		);
		socket.end();
	});
	return server;
}

function buildFixtureEnvoyConfig(baseYaml, { gwPort, apiPort }) {
	assert(
		baseYaml.includes("port_value: 8081") && baseYaml.includes("port_value: 8082"),
		"Expected infra/local/envoy/envoy.yaml to define upstream ports 8081 and 8082",
	);
	let rendered = baseYaml
		.replace("port_value: 8081", `port_value: ${gwPort}`)
		.replace("port_value: 8082", `port_value: ${apiPort}`);

	// Append an ephemeral TLS 1.2+ ALPN h2 listener mirroring the Cloudflare->Envoy
	// edge contract, sharing the exact bind_gateway cluster and reverse bridge config.
	const tlsListener = `
    - name: bind_local_https_fixture
      address:
        socket_address:
          address: 0.0.0.0
          port_value: 8443
      per_connection_buffer_limit_bytes: 1048576
      filter_chains:
        - transport_socket:
            name: envoy.transport_sockets.tls
            typed_config:
              "@type": type.googleapis.com/envoy.extensions.transport_sockets.tls.v3.DownstreamTlsContext
              common_tls_context:
                alpn_protocols:
                  - h2
                  - http/1.1
                tls_params:
                  tls_minimum_protocol_version: TLSv1_2
                tls_certificates:
                  - certificate_chain:
                      filename: /etc/envoy/tls/server.crt
                    private_key:
                      filename: /etc/envoy/tls/server.key
          filters:
            - name: envoy.filters.network.http_connection_manager
              typed_config:
                "@type": type.googleapis.com/envoy.extensions.filters.network.http_connection_manager.v3.HttpConnectionManager
                stat_prefix: bind_ingress_https
                codec_type: AUTO
                http2_protocol_options:
                  max_concurrent_streams: 512
                  initial_stream_window_size: 1048576
                  initial_connection_window_size: 2097152
                route_config:
                  name: bind_local_tls_routes
                  virtual_hosts:
                    - name: bind_local_tls
                      domains:
                        - "*"
                      routes:
                        - match:
                            path: "/opentelemetry.proto.collector.logs.v1.LogsService/Export"
                            headers:
                              - name: grpc-encoding
                                string_match:
                                  exact: gzip
                          route:
                            cluster: bind_gateway
                            prefix_rewrite: "/otlp/v1/logs"
                            timeout: 15s
                          request_headers_to_add:
                            - header:
                                key: content-encoding
                                value: gzip
                              append_action: OVERWRITE_IF_EXISTS_OR_ADD
                        - match:
                            path: "/opentelemetry.proto.collector.logs.v1.LogsService/Export"
                          route:
                            cluster: bind_gateway
                            prefix_rewrite: "/otlp/v1/logs"
                            timeout: 15s
                http_filters:
                  - name: envoy.filters.http.buffer
                    typed_config:
                      "@type": type.googleapis.com/envoy.extensions.filters.http.buffer.v3.Buffer
                      max_request_bytes: 1048576
                  - name: envoy.filters.http.grpc_http1_reverse_bridge
                    typed_config:
                      "@type": type.googleapis.com/envoy.extensions.filters.http.grpc_http1_reverse_bridge.v3.FilterConfig
                      content_type: application/x-protobuf
                      withhold_grpc_frames: true
                  - name: envoy.filters.http.router
                    typed_config:
                      "@type": type.googleapis.com/envoy.extensions.filters.http.router.v3.Router
`;

	const marker = "\n  clusters:\n";
	assert(rendered.includes(marker), "Expected clusters section in envoy.yaml");
	rendered = rendered.replace(marker, `${tlsListener}${marker}`);
	return rendered;
}

async function waitForEnvoyReady(adminPort) {
	for (let i = 0; i < 100; i += 1) {
		try {
			const resp = await fetch(`http://127.0.0.1:${adminPort}/ready`);
			if (resp.ok) return;
		} catch {}
		await new Promise((r) => setTimeout(r, 150));
	}
	throw new Error(`Envoy admin on 127.0.0.1:${adminPort} did not become ready`);
}

async function getEnvoyStat(adminPort, statName) {
	const resp = await fetch(
		`http://127.0.0.1:${adminPort}/stats?filter=${encodeURIComponent(statName)}`,
	);
	assert.equal(resp.status, 200);
	const text = await resp.text();
	for (const line of text.split("\n")) {
		const [key, val] = line.split(": ");
		if (key === statName) return Number(val);
	}
	return 0;
}

async function run() {
	const results = [];
	const pass = (name, detail) => {
		results.push({ name, detail });
		console.log(`PASS  ${name}${detail ? ` — ${detail}` : ""}`);
	};

	// 1. Validate committed infra/local/envoy/envoy.yaml directly with Envoy v1.39.6
	const rawEnvoyYaml = fs.readFileSync(ENVOY_CONFIG_PATH, "utf8");
	assert(rawEnvoyYaml.includes("max_request_bytes: 1048576"));
	assert(rawEnvoyYaml.includes("max_connections: 400"));
	assert(rawEnvoyYaml.includes("max_requests: 400"));
	assert(rawEnvoyYaml.includes("max_pending_requests: 128"));
	assert(rawEnvoyYaml.includes("max_requests_per_connection: 1"));
	assert(rawEnvoyYaml.includes("withhold_grpc_frames: true"));
	assert(rawEnvoyYaml.includes("content_type: application/x-protobuf"));
	const httpFiltersSection = rawEnvoyYaml.slice(rawEnvoyYaml.indexOf("http_filters:"));
	assert(
		httpFiltersSection.indexOf("name: envoy.filters.http.buffer") !== -1 &&
			httpFiltersSection.indexOf("name: envoy.filters.http.buffer") <
				httpFiltersSection.indexOf("name: envoy.filters.http.grpc_http1_reverse_bridge") &&
			httpFiltersSection.indexOf("name: envoy.filters.http.grpc_http1_reverse_bridge") <
				httpFiltersSection.indexOf("name: envoy.filters.http.router"),
		"http_filters must be ordered: buffer -> grpc_http1_reverse_bridge -> router",
	);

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
	pass("1. envoy --mode validate on committed infra/local/envoy/envoy.yaml");

	// 2. Real OTLP protobuf wire round-trip self-check (+ protoc --decode_raw if available)
	const sampleReq = buildSampleOtlpRequest();
	const sampleReqBytes = encodeExportLogsServiceRequest(sampleReq);
	assert.deepEqual(decodeExportLogsServiceRequest(sampleReqBytes), sampleReq);
	const samplePartialBytes = encodeExportLogsServiceResponse({
		partialSuccess: {
			rejectedLogRecords: 2n,
			errorMessage: "2 records exceeded 64 KiB limit",
		},
	});
	assert.deepEqual(decodeExportLogsServiceResponse(samplePartialBytes), {
		partialSuccess: {
			rejectedLogRecords: 2n,
			errorMessage: "2 records exceeded 64 KiB limit",
		},
	});
	let protocChecked = false;
	try {
		const decodedReq = execFileSync("protoc", ["--decode_raw"], {
			input: sampleReqBytes,
			encoding: "utf8",
		});
		const decodedResp = execFileSync("protoc", ["--decode_raw"], {
			input: samplePartialBytes,
			encoding: "utf8",
		});
		assert(decodedReq.includes("checkout-api") && decodedReq.includes("order ord_991 paid 4200 cents"));
		assert(decodedResp.includes("2 records exceeded 64 KiB limit"));
		protocChecked = true;
	} catch (err) {
		if (err.code !== "ENOENT") throw err;
	}
	pass(
		"2. Real OTLP protobuf wire codec verified",
		`request=${sampleReqBytes.length}B, partial_response=${samplePartialBytes.length}B${protocChecked ? ", protoc --decode_raw OK" : ""}`,
	);

	// Prepare ephemeral fixture workspace, self-signed TLS cert, upstreams, and Envoy container.
	const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), "bind-t133-envoy-"));
	const gwPort = await allocatePort();
	const apiPort = await allocatePort();
	const envoyHttpPort = await allocatePort();
	const envoyTlsPort = await allocatePort();
	const envoyAdminPort = await allocatePort();
	const containerName = `bind-t133-envoy-${process.pid}-${Date.now()}`;

	const gw = createGatewayFixture();
	const api = createApiFixture();
	let envoyProc = null;
	let envoyStderr = "";

	try {
		const certPath = path.join(tmpDir, "server.crt");
		const keyPath = path.join(tmpDir, "server.key");
		execFileSync(
			"openssl",
			[
				"req",
				"-x509",
				"-newkey",
				"ec",
				"-pkeyopt",
				"ec_paramgen_curve:prime256v1",
				"-keyout",
				keyPath,
				"-out",
				certPath,
				"-days",
				"1",
				"-nodes",
				"-subj",
				"/CN=localhost",
				"-addext",
				"subjectAltName=DNS:localhost,IP:127.0.0.1",
			],
			{ stdio: "ignore" },
		);

		const fixtureConfigPath = path.join(tmpDir, "envoy.fixture.yaml");
		fs.writeFileSync(
			fixtureConfigPath,
			buildFixtureEnvoyConfig(rawEnvoyYaml, { gwPort, apiPort }),
		);

		await new Promise((r) => gw.server.listen(gwPort, "0.0.0.0", 1024, r));
		await new Promise((r) => api.listen(apiPort, "0.0.0.0", 512, r));

		envoyProc = spawn(
			"docker",
			[
				"run",
				"--rm",
				"--name",
				containerName,
				"--add-host=host.docker.internal:host-gateway",
				"-p",
				`127.0.0.1:${envoyHttpPort}:8080`,
				"-p",
				`127.0.0.1:${envoyTlsPort}:8443`,
				"-p",
				`127.0.0.1:${envoyAdminPort}:9901`,
				"-v",
				`${fixtureConfigPath}:/etc/envoy/envoy.yaml:ro`,
				"-v",
				`${certPath}:/etc/envoy/tls/server.crt:ro`,
				"-v",
				`${keyPath}:/etc/envoy/tls/server.key:ro`,
				ENVOY_IMAGE,
				"-c",
				"/etc/envoy/envoy.yaml",
				"--concurrency",
				"2",
				"--log-level",
				"warning",
			],
			{ stdio: ["ignore", "pipe", "pipe"] },
		);
		envoyProc.stderr.on("data", (d) => {
			envoyStderr += d.toString("utf8");
		});

		await waitForEnvoyReady(envoyAdminPort);

		const h2Client = http2.connect(`http://127.0.0.1:${envoyHttpPort}`);
		await new Promise((r) => h2Client.once("connect", r));

		// 3. OTLP/gRPC over HTTP/2 h2c -> HTTP/1.1 /otlp/v1/logs (full success)
		const fullResp = await sendGrpcRequest(h2Client, {
			contentType: "application/grpc",
			headers: { authorization: "Bearer bind_test_key_local" },
			payload: sampleReqBytes,
		});
		assert.equal(fullResp.headers[":status"], 200);
		assert.equal(fullResp.headers["content-type"], "application/grpc");
		assert.equal(getGrpcStatus(fullResp), "0");
		const fullFrame = decodeGrpcFrame(fullResp.body);
		assert.equal(fullFrame.compressedFlag, 0);
		assert.equal(fullFrame.declaredLength, 0);
		assert.deepEqual(decodeExportLogsServiceResponse(fullFrame.payload), {
			partialSuccess: null,
		});
		assert.equal(gw.state.lastRequest.method, "POST");
		assert.equal(gw.state.lastRequest.url, "/otlp/v1/logs");
		assert.equal(gw.state.lastRequest.httpVersion, "1.1");
		assert.equal(gw.state.lastRequest.headers["content-type"], "application/x-protobuf");
		assert.equal(gw.state.lastRequest.headers.accept, "application/x-protobuf");
		assert.equal(gw.state.lastRequest.headers.authorization, "Bearer bind_test_key_local");
		assert.equal(
			gw.state.lastRequest.headers["x-envoy-original-path"],
			OTLP_LOGS_GRPC_PATH,
		);
		assert(gw.state.lastRequest.rawBody.equals(sampleReqBytes));
		assert.deepEqual(gw.state.lastRequest.decodedBody, sampleReq);
		pass(
			"3. OTLP/gRPC h2c -> HTTP/1.1 /otlp/v1/logs full success",
			"real protobuf decoded intact; empty 5-byte gRPC response frame + grpc-status: 0",
		);

		// 4. OTLP/gRPC application/grpc+proto with real ExportLogsPartialSuccess response
		const partialResp = await sendGrpcRequest(h2Client, {
			contentType: "application/grpc+proto",
			headers: {
				authorization: "Bearer bind_test_key_local",
				"x-fixture-mode": "partial",
			},
			payload: sampleReqBytes,
		});
		assert.equal(partialResp.headers[":status"], 200);
		assert.equal(partialResp.headers["content-type"], "application/grpc+proto");
		assert.equal(getGrpcStatus(partialResp), "0");
		const partialFrame = decodeGrpcFrame(partialResp.body);
		assert.equal(partialFrame.compressedFlag, 0);
		assert.deepEqual(decodeExportLogsServiceResponse(partialFrame.payload), {
			partialSuccess: {
				rejectedLogRecords: 2n,
				errorMessage: "2 records exceeded 64 KiB limit",
			},
		});
		pass(
			"4. OTLP/gRPC partial_success protobuf response",
			`rejected_log_records=2, frame=${partialResp.body.length}B`,
		);

		// 5. OTLP/gRPC over TLS 1.2+ with ALPN h2 (Cloudflare -> Envoy edge contract)
		const tlsClient = http2.connect(`https://127.0.0.1:${envoyTlsPort}`, {
			ca: fs.readFileSync(certPath),
		});
		await new Promise((r) => tlsClient.once("connect", r));
		const negotiatedAlpn = tlsClient.socket.alpnProtocol;
		const tlsVersion = tlsClient.socket.getProtocol();
		assert.equal(negotiatedAlpn, "h2");
		assert(tlsVersion === "TLSv1.2" || tlsVersion === "TLSv1.3", `Unexpected TLS: ${tlsVersion}`);
		const tlsResp = await sendGrpcRequest(tlsClient, {
			contentType: "application/grpc",
			headers: {
				authorization: "Bearer bind_test_key_tls",
				"x-fixture-mode": "partial",
			},
			payload: sampleReqBytes,
		});
		assert.equal(tlsResp.headers[":status"], 200);
		assert.equal(getGrpcStatus(tlsResp), "0");
		const tlsFrame = decodeGrpcFrame(tlsResp.body);
		assert.deepEqual(decodeExportLogsServiceResponse(tlsFrame.payload), {
			partialSuccess: {
				rejectedLogRecords: 2n,
				errorMessage: "2 records exceeded 64 KiB limit",
			},
		});
		tlsClient.close();
		pass(
			"5. OTLP/gRPC over TLS + ALPN h2",
			`alpn=${negotiatedAlpn}, tls=${tlsVersion}, partial_success decoded`,
		);

		// 6. OTLP/gRPC gzip compression (flag=1 succeeds; flag=0 documents primitive limitation)
		const gzippedReqBytes = zlib.gzipSync(sampleReqBytes);
		const gzResp = await sendGrpcRequest(h2Client, {
			headers: {
				authorization: "Bearer bind_test_key_gz",
				"grpc-encoding": "gzip",
			},
			payload: gzippedReqBytes,
			compressedFlag: 1,
		});
		assert.equal(getGrpcStatus(gzResp), "0");
		assert.equal(gw.state.lastRequest.headers["content-encoding"], "gzip");
		assert.deepEqual(gw.state.lastRequest.decodedBody, sampleReq);

		// Negative primitive check: grpc-encoding: gzip with uncompressed frame (flag=0).
		// Envoy withhold_grpc_frames strips byte 0 without inspecting it, so route-level
		// content-encoding: gzip still applies and gunzip fails at upstream with HTTP 400 -> gRPC 13.
		const gzFlag0Resp = await sendGrpcRequest(h2Client, {
			headers: { "grpc-encoding": "gzip" },
			payload: sampleReqBytes,
			compressedFlag: 0,
		});
		assert.equal(getGrpcStatus(gzFlag0Resp), "13");
		pass(
			"6. OTLP/gRPC gzip compression & compressed-flag=0 limitation",
			`compressed(flag=1) -> grpc-status 0 (${gzippedReqBytes.length}B); uncompressed(flag=0)+grpc-encoding:gzip -> grpc-status 13`,
		);

		// 7. Upstream HTTP error status mapping & T1.3.2 content-type contract
		const errorMatrix = [
			{ mode: "error:401:application/x-protobuf:", expectedGrpc: "16", retryAfter: undefined },
			{ mode: "error:429:application/x-protobuf:7", expectedGrpc: "14", retryAfter: "7" },
			{ mode: "error:503:application/x-protobuf:3", expectedGrpc: "14", retryAfter: "3" },
			{ mode: "error:400:application/x-protobuf:", expectedGrpc: "13", retryAfter: undefined },
		];
		for (const row of errorMatrix) {
			const r = await sendGrpcRequest(h2Client, {
				headers: { "x-fixture-mode": row.mode },
				payload: sampleReqBytes,
			});
			assert.equal(getGrpcStatus(r), row.expectedGrpc, `mode ${row.mode}`);
			assert.equal(r.headers["retry-after"], row.retryAfter, `retry-after for ${row.mode}`);
		}
		// Negative primitive check: upstream HTTP 429 with application/json breaks reverse bridge!
		const jsonErrResp = await sendGrpcRequest(h2Client, {
			headers: { "x-fixture-mode": "error:429:application/json:7" },
			payload: sampleReqBytes,
		});
		assert.equal(getGrpcStatus(jsonErrResp), "2");
		assert.equal(jsonErrResp.headers["retry-after"], undefined);
		assert(
			String(jsonErrResp.headers["grpc-message"]).includes("unsupported content-type application/json"),
		);
		pass(
			"7. HTTP-to-gRPC error mapping & T1.3.2 content-type contract",
			"x-protobuf: 401->16, 429->14+Retry-After, 503->14+Retry-After, 400->13; json 429->2(UNKNOWN) without Retry-After",
		);

		// 8. Coexistence: HTTP/1.1 /otlp/v1/logs, /v1/batch, WebSocket upgrade, private 404s,
		// and max_requests_per_connection=1.
		const httpOtlp = await sendRawHttp1Request({
			port: envoyHttpPort,
			reqPath: "/otlp/v1/logs",
			headers: { "content-type": "application/x-protobuf" },
			body: sampleReqBytes,
		});
		assert.equal(httpOtlp.status, 200);
		assert.deepEqual(gw.state.lastRequest.decodedBody, sampleReq);

		const httpBatch = await sendRawHttp1Request({
			port: envoyHttpPort,
			reqPath: "/v1/batch",
			headers: { "content-type": "application/json" },
			body: Buffer.from(JSON.stringify({ batch_id: "b1", records: [] })),
		});
		assert.equal(httpBatch.status, 200);

		// Every gateway upstream request so far must have used its own fresh TCP connection.
		assert.equal(
			gw.state.tcpConnections,
			gw.state.totalRequests,
			`Expected 1 TCP connection per upstream request (max_requests_per_connection=1), got ${gw.state.tcpConnections} conns for ${gw.state.totalRequests} reqs`,
		);

		const wsStatusLine = await new Promise((resolve, reject) => {
			const sock = net.connect(envoyHttpPort, "127.0.0.1", () => {
				sock.write(
					`GET /v1/ws HTTP/1.1\r\nHost: 127.0.0.1:${envoyHttpPort}\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: ${crypto.randomBytes(16).toString("base64")}\r\nSec-WebSocket-Version: 13\r\n\r\n`,
				);
			});
			let raw = "";
			sock.on("data", (d) => {
				raw += d.toString("utf8");
			});
			sock.on("end", () => resolve(raw.split("\r\n")[0]));
			sock.on("error", reject);
		});
		assert.equal(wsStatusLine, "HTTP/1.1 101 Switching Protocols");

		for (const privatePath of ["/healthz", "/readyz", "/metrics"]) {
			const privResp = await sendRawHttp1Request({
				port: envoyHttpPort,
				method: "GET",
				reqPath: privatePath,
			});
			assert.equal(privResp.status, 404, `Expected ${privatePath} to return 404 at Envoy`);
		}
		pass(
			"8. HTTP/1.1, WebSocket, max_requests_per_connection=1, and private-route 404s",
			`tcpConnections=${gw.state.tcpConnections} == requests=${gw.state.totalRequests}; WS 101 OK`,
		);

		// 9. Exact 1 MiB (1,048,576 bytes) body limit for both HTTP/1.1 and gRPC
		const maxHttpProto = buildExactSizeOtlpProtobuf(ONE_MIB);
		assert.equal(maxHttpProto.length, ONE_MIB);
		const httpAtLimit = await sendRawHttp1Request({
			port: envoyHttpPort,
			reqPath: "/otlp/v1/logs",
			headers: { "content-type": "application/x-protobuf", "x-fixture-mode": "skip-decode" },
			body: maxHttpProto,
		});
		assert.equal(httpAtLimit.status, 200);
		assert.equal(httpAtLimit.headers["x-upstream-body-bytes"], String(ONE_MIB));

		const reqsBeforeHttpOver = gw.state.totalRequests;
		const httpOverLimit = await sendRawHttp1Request({
			port: envoyHttpPort,
			reqPath: "/otlp/v1/logs",
			headers: { "content-type": "application/x-protobuf", "x-fixture-mode": "skip-decode" },
			body: Buffer.alloc(ONE_MIB + 1, 0x41),
		});
		assert.equal(httpOverLimit.status, 413);
		assert.equal(gw.state.totalRequests, reqsBeforeHttpOver, "Oversize HTTP request must not hit upstream");

		const maxGrpcProtoLen = ONE_MIB - GRPC_FRAME_HEADER_BYTES;
		const maxGrpcProto = buildExactSizeOtlpProtobuf(maxGrpcProtoLen);
		assert.equal(maxGrpcProto.length, maxGrpcProtoLen);
		const grpcAtLimit = await sendGrpcRequest(h2Client, {
			headers: { "x-fixture-mode": "skip-decode" },
			payload: maxGrpcProto,
		});
		assert.equal(getGrpcStatus(grpcAtLimit), "0");
		assert.equal(grpcAtLimit.headers["x-upstream-body-bytes"], String(maxGrpcProtoLen));

		const reqsBeforeGrpcOver = gw.state.totalRequests;
		const grpcOverLimit = await sendGrpcRequest(h2Client, {
			headers: { "x-fixture-mode": "skip-decode" },
			payload: Buffer.alloc(maxGrpcProtoLen + 1, 0x42),
		});
		assert.equal(getGrpcStatus(grpcOverLimit), "2");
		assert.equal(grpcOverLimit.headers["grpc-message"], "Payload Too Large");
		assert.equal(gw.state.totalRequests, reqsBeforeGrpcOver, "Oversize gRPC request must not hit upstream");
		pass(
			"9. 1 MiB (1,048,576B) body limit enforced on HTTP/1.1 and bridged gRPC",
			`HTTP ${ONE_MIB}B->200 / ${ONE_MIB + 1}B->413; gRPC ${maxGrpcProtoLen}B(+5)->0 / ${maxGrpcProtoLen + 1}B(+5)->Payload Too Large`,
		);

		// 10. Shared 400-request concurrency intersection across HTTP and gRPC on bind_gateway
		gw.state.holdMode = true;
		gw.state.peakActiveRequests = 0;

		const heldPromises = [];
		const halfCap = GATEWAY_CONCURRENCY_CAP / 2; // 200 HTTP + 200 gRPC = 400
		const waveSize = 40; // Stay comfortably under max_pending_requests (128) during TCP connect.
		for (let offset = 0; offset < halfCap; offset += waveSize) {
			const count = Math.min(waveSize, halfCap - offset);
			for (let i = 0; i < count; i += 1) {
				heldPromises.push(
					sendRawHttp1Request({
						port: envoyHttpPort,
						reqPath: "/otlp/v1/logs",
						headers: { "content-type": "application/x-protobuf", "x-fixture-mode": "skip-decode" },
						body: sampleReqBytes,
					}).then((r) => ({ kind: "http", status: r.status })),
				);
				heldPromises.push(
					sendGrpcRequest(h2Client, {
						headers: { "x-fixture-mode": "skip-decode" },
						payload: sampleReqBytes,
					}).then((r) => ({ kind: "grpc", grpcStatus: getGrpcStatus(r) })),
				);
			}
			const targetHeld = (offset + count) * 2;
			const deadline = Date.now() + 10000;
			while (gw.state.heldResolvers.length < targetHeld && Date.now() < deadline) {
				await new Promise((r) => setTimeout(r, 15));
			}
			assert.equal(
				gw.state.heldResolvers.length,
				targetHeld,
				`Expected ${targetHeld} held requests at upstream, saw ${gw.state.heldResolvers.length}`,
			);
		}

		assert.equal(gw.state.activeRequests, GATEWAY_CONCURRENCY_CAP);
		assert.equal(gw.state.activeBySource.http, halfCap);
		assert.equal(gw.state.activeBySource.grpc, halfCap);

		// Fill all 128 pending slots (64 HTTP + 64 gRPC) while the 400 active slots are held.
		const pendingCap = 128;
		const pendingPromises = [];
		for (let i = 0; i < pendingCap / 2; i += 1) {
			pendingPromises.push(
				sendRawHttp1Request({
					port: envoyHttpPort,
					reqPath: "/otlp/v1/logs",
					headers: { "content-type": "application/x-protobuf", "x-fixture-mode": "skip-decode" },
					body: sampleReqBytes,
				}).then((r) => ({ kind: "http", status: r.status })),
			);
			pendingPromises.push(
				sendGrpcRequest(h2Client, {
					headers: { "x-fixture-mode": "skip-decode" },
					payload: sampleReqBytes,
				}).then((r) => ({ kind: "grpc", grpcStatus: getGrpcStatus(r) })),
			);
		}
		const pendingDeadline = Date.now() + 10000;
		let pendingActive = 0;
		while (Date.now() < pendingDeadline) {
			pendingActive = await getEnvoyStat(
				envoyAdminPort,
				"cluster.bind_gateway.upstream_rq_pending_active",
			);
			if (pendingActive >= pendingCap) break;
			await new Promise((r) => setTimeout(r, 20));
		}
		assert.equal(
			pendingActive,
			pendingCap,
			`Expected ${pendingCap} pending requests in bind_gateway queue, saw ${pendingActive}`,
		);

		// Now both active (400) and pending (128) are full: send 20 HTTP + 20 gRPC overflow probes.
		const overflowBefore = await getEnvoyStat(
			envoyAdminPort,
			"cluster.bind_gateway.upstream_rq_pending_overflow",
		);
		const overflowPerKind = 20;
		const overflowPromises = [];
		for (let i = 0; i < overflowPerKind; i += 1) {
			overflowPromises.push(
				sendRawHttp1Request({
					port: envoyHttpPort,
					reqPath: "/otlp/v1/logs",
					headers: { "content-type": "application/x-protobuf", "x-fixture-mode": "skip-decode" },
					body: sampleReqBytes,
				}).then((r) => ({
					kind: "http",
					status: r.status,
					overloaded: r.headers["x-envoy-overloaded"],
				})),
			);
			overflowPromises.push(
				sendGrpcRequest(h2Client, {
					headers: { "x-fixture-mode": "skip-decode" },
					payload: sampleReqBytes,
				}).then((r) => ({
					kind: "grpc",
					grpcStatus: getGrpcStatus(r),
					grpcMessage: r.headers["grpc-message"],
				})),
			);
		}

		const overflowResults = await Promise.all(overflowPromises);
		assert.equal(
			gw.state.peakActiveRequests,
			GATEWAY_CONCURRENCY_CAP,
			`Upstream active requests exceeded shared cap ${GATEWAY_CONCURRENCY_CAP}: saw ${gw.state.peakActiveRequests}`,
		);
		const overflowAfter = await getEnvoyStat(
			envoyAdminPort,
			"cluster.bind_gateway.upstream_rq_pending_overflow",
		);
		assert.equal(
			overflowAfter - overflowBefore,
			overflowPerKind * 2,
			`Expected exactly ${overflowPerKind * 2} pending overflows`,
		);

		const httpOverloaded = overflowResults.filter(
			(r) => r.kind === "http" && r.status === 503 && r.overloaded === "true",
		);
		const grpcOverloaded = overflowResults.filter((r) => r.kind === "grpc" && r.grpcStatus !== "0");
		assert.equal(httpOverloaded.length, overflowPerKind);
		assert.equal(grpcOverloaded.length, overflowPerKind);
		// Verify the documented Envoy grpc_http1_reverse_bridge local-reply quirk on gRPC overflow.
		for (const r of grpcOverloaded) {
			assert.equal(r.grpcStatus, "2");
			assert(
				String(r.grpcMessage).includes("unsupported content-type application/grpc"),
				`Unexpected gRPC overflow message: ${r.grpcMessage}`,
			);
		}

		// Release all 400 held requests and verify all 128 queued pending requests drain cleanly.
		gw.state.holdMode = false;
		gw.releaseAllHeld();

		const heldResults = await Promise.all(heldPromises);
		for (const r of heldResults) {
			if (r.kind === "http") assert.equal(r.status, 200);
			else assert.equal(r.grpcStatus, "0");
		}
		const pendingResults = await Promise.all(pendingPromises);
		for (const r of pendingResults) {
			if (r.kind === "http") assert.equal(r.status, 200);
			else assert.equal(r.grpcStatus, "0");
		}

		assert.equal(
			gw.state.peakActiveRequests,
			GATEWAY_CONCURRENCY_CAP,
			`Peak upstream concurrency after draining must stay <= ${GATEWAY_CONCURRENCY_CAP}`,
		);
		assert.equal(gw.state.activeRequests, 0);
		pass(
			"10. Shared 400-request concurrency intersection (200 HTTP + 200 gRPC + 128 pending + 40 overflow)",
			`peakActive=${gw.state.peakActiveRequests}/${GATEWAY_CONCURRENCY_CAP}, pending_overflow=${overflowAfter - overflowBefore} (http503=${httpOverloaded.length}, grpcRejected=${grpcOverloaded.length}, pendingDrained=${pendingResults.length})`,
		);

		h2Client.close();
		console.log(`\nALL ${results.length} T1.3.3 CHECKS PASSED`);
	} catch (err) {
		if (envoyStderr.trim()) {
			console.error("\n--- Envoy stderr ---\n" + envoyStderr);
		}
		throw err;
	} finally {
		try {
			execFileSync("docker", ["rm", "-f", containerName], { stdio: "ignore" });
		} catch {}
		if (envoyProc) envoyProc.kill("SIGTERM");
		gw.server.close();
		api.close();
		fs.rmSync(tmpDir, { recursive: true, force: true });
	}
}

run().catch((err) => {
	console.error("FAIL:", err);
	process.exit(1);
});
