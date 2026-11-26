const assert = require('node:assert/strict');
const { once } = require('node:events');
const { createServer } = require('node:http');
const { LoggerProvider, SimpleLogRecordProcessor } = require('@opentelemetry/sdk-logs');
const { resourceFromAttributes } = require('@opentelemetry/resources');
const { OTLPLogExporter: JsonExporter } = require('@opentelemetry/exporter-logs-otlp-http');
const { OTLPLogExporter: ProtobufExporter } = require('@opentelemetry/exporter-logs-otlp-proto');

async function emit(Exporter, url, format) {
  const exporter = new Exporter({
    url,
    headers: { Authorization: `Bearer ${process.env.BIND_OTLP_TEST_KEY}` },
    compression: 'gzip',
  });
  const provider = new LoggerProvider({
    resource: resourceFromAttributes({
      'service.name': 'otlp-node',
      'service.version': 'node-0.301.2',
      'deployment.environment.name': 'integration',
    }),
    processors: [new SimpleLogRecordProcessor({ exporter })],
  });
  provider.getLogger('bind-gateway-interop').emit({
    body: `node ${format} exporter fixture@example.com`,
    severityNumber: 9,
    attributes: { 'code.file.path': 'fixture.cjs', 'code.line.number': 22 },
  });
  await provider.shutdown();
}

async function main() {
  const target = new URL(process.env.BIND_OTLP_URL);
  const observed = [];
  // The exporters stream chunked gzip. Buffer the original bytes as Envoy
  // does before forwarding to the pinned Mesh HTTP reader.
  const relay = createServer(async (request, response) => {
    try {
      assert.equal(request.url, target.pathname);
      const { authorization, 'content-encoding': encoding, 'content-type': type } = request.headers;
      assert.equal(request.headers['transfer-encoding'], 'chunked');
      assert.equal(encoding, 'gzip');
      const chunks = [];
      for await (const chunk of request) chunks.push(chunk);
      const body = Buffer.concat(chunks);
      const reply = await fetch(target, {
        method: 'POST',
        headers: {
          authorization,
          'content-encoding': encoding,
          'content-type': type,
          'content-length': body.length,
        },
        body,
      });
      assert.equal(reply.status, 200);
      assert.equal(reply.headers.get('content-type'), type);
      observed.push(type);
      response.writeHead(reply.status, { 'Content-Type': type });
      response.end(Buffer.from(await reply.arrayBuffer()));
    } catch (error) {
      console.error(error);
      process.exitCode = 1;
      response.writeHead(500).end();
    }
  });
  relay.listen(0, '127.0.0.1');
  await once(relay, 'listening');
  try {
    const url = `http://127.0.0.1:${relay.address().port}${target.pathname}`;
    await emit(JsonExporter, url, 'json');
    await emit(ProtobufExporter, url, 'protobuf');
    assert.deepEqual(observed, ['application/json', 'application/x-protobuf']);
  } finally {
    relay.close();
    await once(relay, 'close');
  }
}

main().catch(error => {
  console.error(error);
  process.exitCode = 1;
});
